#!/bin/bash
# Boots built stock images as container machines under QEMU with KVM, with
# a kernel-linux release (interface version 3, init_system), and checks
# what an instance does: the image's init reaches running with nothing
# failed, sshd accepts the account's key for root, cron and the package
# mirrors work (reporting the pending package updates), the services of the image's
# timers run, the network and DNS are the ones the platform's init set up,
# each instance makes its own host keys, machine ID and (Arch) pacman
# keyring and keeps them, and a poweroff inside ends the machine with a
# poweroff report. An image whose SSH user is not root (backup storage)
# is checked through a second login for root, which the test writes on its
# disks, and its own user's login must give SFTP in its chroot only, with
# the host key given at creation, also after /etc/ssh lost it.
#
#   tests/boot.sh --kernel DIR [NAME[:VERSION]...]   (every Linux image without names)
#
# Three instances an image, each at the image's minimum memory
# (images.toml): a first one and a second from fresh disks (an Arch one
# with a half-made pacman keyring on it), then the first again, which
# reaches the mirrors and starts the service of every timer.
# The second runs on the oldest CPU model of the image's x86-64 level, the
# others on the host's CPU.
#
# DIR holds a kernel-linux release's bzImage and initramfs.cpio.zst. Each
# image is the one scripts/build.sh tagged. Its root disk is the image's
# files on ext4 (mkfs.ext4 -d); the init's unpack mode, which an agent
# uses, is kernel-linux's to test. Needs podman, qemu-system-x86_64,
# /dev/kvm, mkfs.ext4, ssh, ssh-keygen, python3 and network access for the
# mirrors. There is no vsock device here, so the reports are read from the
# serial console. SSH_KEY_TYPES_FILE=FILE, for a single image, saves the SSH
# key types only some images take that its sshd takes.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=scripts/lib.sh
. "${repo}/scripts/lib.sh"
# shellcheck source=scripts/boot-lib.sh
. "${repo}/scripts/boot-lib.sh"

usage() {
    echo "usage: tests/boot.sh --kernel DIR [NAME[:VERSION]...]" >&2
    exit 2
}

die() {
    echo "boot.sh: $*" >&2
    exit 1
}

kernel_dir=
while [[ $# -gt 0 ]]; do
    case $1 in
        --kernel)
            [[ $# -ge 2 ]] || usage
            kernel_dir=$2
            shift 2
            ;;
        --kernel=*)
            kernel_dir=${1#--kernel=}
            shift
            ;;
        -*) usage ;;
        *) break ;;
    esac
done
[[ -n ${kernel_dir} ]] || usage
if [[ $# == 0 ]]; then
    selected=$(linux_images_tsv true)
else
    selected=$(select_images "$@")
    if awk -F '\t' '$3 == "freebsd" { found=1 } END { exit !found }' <<< "${selected}"; then
        die "FreeBSD needs the FreeBSD appliance proof"
    fi
fi
[[ -z ${SSH_KEY_TYPES_FILE:-} || $(wc -l <<< "${selected}") == 1 ]] || die "SSH_KEY_TYPES_FILE is of one image; select one NAME:VERSION"
[[ -f ${kernel_dir}/bzImage && -f ${kernel_dir}/initramfs.cpio.zst ]] || die "no bzImage and initramfs.cpio.zst in ${kernel_dir}"
for tool in podman qemu-system-x86_64 mkfs.ext4 ssh ssh-keygen timeout python3; do
    command -v "${tool}" > /dev/null || die "${tool} is not installed"
done
[[ -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm is not usable"

disk_size=2G
ssh_wait_seconds=180
poweroff_wait_seconds=60
machine_timeout=900

work=$(mktemp -d "${TMPDIR:-/tmp}/container-images-boot.XXXXXX")
qemu_pid=
cleanup() {
    if [[ -n ${qemu_pid} ]]; then
        kill "${qemu_pid}" 2> /dev/null || true
    fi
    rm -rf "${work}" 2> /dev/null || podman unshare rm -rf "${work}"
}
trap cleanup EXIT

# A throwaway key: the account's key, which the platform's init writes to
# the image's SSH user's authorized_keys.
ssh-keygen -q -t ed25519 -N '' -C boot-test -f "${work}/key"

failures=0
image_failures=0
fail() {
    echo "  FAIL: $*"
    failures=$((failures + 1))
    image_failures=$((image_failures + 1))
}

# compressed_mib IMAGE: the image's size as a registry stores it: its
# config and its layers, gzip-compressed, in MiB.
compressed_mib() {
    rm -rf "${work}/oci"
    podman push -q --compression-format gzip --force-compression "$1" "oci:${work}/oci" > /dev/null
    python3 - "${work}/oci" << 'PYTHON'
import json, sys
oci = sys.argv[1]
def blob(digest):
    return f"{oci}/blobs/{digest.replace(':', '/')}"
index = json.load(open(f"{oci}/index.json"))
manifest = json.load(open(blob(index["manifests"][0]["digest"])))
size = manifest["config"]["size"] + sum(layer["size"] for layer in manifest["layers"])
print(f"{size / 1048576:.1f}")
PYTHON
    rm -rf "${work}/oci"
}

# instance_ssh [timeout SECONDS] [tty] [COMMAND...]: SSH as root in the
# instance.
instance_ssh() {
    ssh_run "${work}/key" "${port}" /dev/null "$@"
}

# own_user_disk DISK [HOST_KEY]: prepares the disk of an image whose SSH
# user is not root: root takes the test's key too, and HOST_KEY is the host
# key the platform gives at creation.
own_user_disk() {
    local commands
    commands=$(printf '%s\n' 'mkdir /root/.ssh' "write ${work}/key.pub /root/.ssh/authorized_keys" \
        'set_inode_field /root/.ssh mode 040700' 'set_inode_field /root/.ssh/authorized_keys mode 0100600')
    if [[ -n ${2:-} ]]; then
        commands+=$(printf '\n%s' "write $2 /etc/ssh/ssh_host_ed25519_key" "write $2.pub /etc/ssh/ssh_host_ed25519_key.pub" \
            'set_inode_field /etc/ssh/ssh_host_ed25519_key mode 0100600')
    fi
    debugfs -w -f - "$1" <<< "${commands}" > /dev/null 2>&1
}

# check_own_user CASE: the login of the image's SSH user in the running
# instance, held to the host key given to the first one.
check_own_user() {
    local name=$1 known_hosts=${case_dir}/known_hosts answer options last
    case ${name} in
        *-b) : > "${known_hosts}" ;;
        *) echo "instance $(cut -d' ' -f1,2 "${work}/host-key.pub")" > "${known_hosts}" ;;
    esac
    options=(-i "${work}/key" -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=10 -o LogLevel=ERROR
        -o HostKeyAlias=instance -o "UserKnownHostsFile=${known_hosts}" -o StrictHostKeyChecking=accept-new)
    echo "${name}" > "${case_dir}/put"
    # The first boot leaves a file, which the second finds.
    last="rename object kept"
    [[ ${name} != *-again ]] || last="get kept ${case_dir}/kept"
    printf '%s\n' pwd "put ${case_dir}/put object" "get object ${case_dir}/got" "${last}" > "${case_dir}/batch"
    answer=$(timeout 60 sftp -q "${options[@]}" -P "${port}" -b "${case_dir}/batch" "${ssh_user}@127.0.0.1" 2>&1) \
        || fail "${name}: SFTP as ${ssh_user} does not work: ${answer}"
    [[ ${answer} == *"Remote working directory: /ghostrack"* ]] || fail "${name}: SFTP does not start in /ghostrack: ${answer}"
    cmp -s "${case_dir}/put" "${case_dir}/got" || fail "${name}: SFTP does not give back the file it took"
    [[ ${name} != *-again || -s ${case_dir}/kept ]] || fail "${name}: the file of the first boot is gone"
    echo "put ${case_dir}/put /outside" > "${case_dir}/batch"
    ! timeout 60 sftp -q "${options[@]}" -P "${port}" -b "${case_dir}/batch" "${ssh_user}@127.0.0.1" > /dev/null 2>&1 \
        || fail "${name}: SFTP writes outside /ghostrack"
    answer=$(timeout 60 ssh "${options[@]}" -p "${port}" "${ssh_user}@127.0.0.1" 'echo shell' < /dev/null 2>&1) || true
    [[ ${answer} == "This service allows sftp connections only." ]] || fail "${name}: ${ssh_user} runs a command: ${answer}"
}

# The checks inside an instance, as POSIX sh; the arguments: the init
# system, then "mirrors" to reach the package mirrors, count the pending
# updates and start the service of every timer. Lines of KEY VALUE.
# shellcheck disable=SC2016 # expanded by the instance's shell
inside='
init=$1
mirrors=${2:-}
family=$3
settled() {
    [ "$(cat /run/openrc/softlevel 2> /dev/null)" = default ] \
        && ! rc-status --all 2> /dev/null | grep -q -E "starting|stopping"
}
if [ "${init}" = systemd ]; then
    state=$(systemctl is-system-running --wait 2> /dev/null)
    echo "state ${state}"
    if systemctl is-enabled --quiet fstrim.timer && systemctl is-active --quiet fstrim.timer; then
        echo "trim_schedule ok"
    fi
    echo "boot_seconds $(systemctl show -p FinishTimestampMonotonic --value | awk "{ printf \"%.1f\", \$1 / 1000000 }")"
    systemctl list-units --failed --no-legend --plain 2> /dev/null | awk "{ print \"failed\", \$1 }"
    for unit in cron.service crond.service cronie.service; do
        if systemctl cat "${unit}" > /dev/null 2>&1; then
            echo "cron_daemon $(systemctl is-active "${unit}")"
        fi
    done
else
    tries=300
    while [ "${tries}" -gt 0 ] && ! settled; do
        tries=$((tries - 1))
        sleep 0.2
    done
    if settled; then echo "state running"; else echo "state starting"; fi
    echo "boot_seconds $(cut -d" " -f1 /proc/uptime)"
    for level in boot default; do
        for service in $(rc-update show "${level}" | awk "{ print \$1 }"); do
            rc-service "${service}" status > /dev/null 2>&1 || echo "failed ${service}"
        done
    done
    rc-status --crashed 2> /dev/null | awk "NF { print \"failed\", \$1 }"
    if pidof crond > /dev/null; then echo "cron_daemon active"; else echo "cron_daemon inactive"; fi
    if [ -x /usr/local/sbin/ghostrack-fstrim ] && [ -e /etc/runlevels/default/crond ] \
        && [ "$(grep -cxF "0 0 * * * /usr/local/sbin/ghostrack-fstrim" /etc/crontabs/root)" = 1 ]; then
        echo "trim_schedule ok"
    fi
    # A service that needs net, as packaged daemons do, starts.
    printf "%s\n" "#!/sbin/openrc-run" "depend() { need net; }" "start() { return 0; }" > /etc/init.d/ghostrack-needs-net
    chmod 755 /etc/init.d/ghostrack-needs-net
    if rc-service ghostrack-needs-net start > /dev/null 2>&1 && rc-service ghostrack-needs-net status > /dev/null 2>&1; then
        echo "needs_net started"
    else
        echo "needs_net failed"
    fi
    rc-service ghostrack-needs-net stop > /dev/null 2>&1
    rm -f /etc/init.d/ghostrack-needs-net
fi
echo "uptime $(cut -d" " -f1 /proc/uptime)"
echo "pid1 $(cat /proc/1/comm)"
echo "mem_available_kib $(awk "/^MemAvailable:/ { print \$2 }" /proc/meminfo)"
had_crontab=no
if old_crontab=$(crontab -l 2> /dev/null && printf .); then
    old_crontab=${old_crontab%.}
    had_crontab=yes
fi
cron_proof=no
if printf "%s\n@daily true\n" "${old_crontab}" | crontab - 2> /dev/null \
    && crontab -l 2> /dev/null | grep -q -x "@daily true"; then
    cron_proof=yes
fi
if [ "${had_crontab}" = yes ]; then
    printf "%s" "${old_crontab}" | crontab - 2> /dev/null || cron_proof=no
else
    crontab -r 2> /dev/null || cron_proof=no
fi
if [ "${cron_proof}" = yes ]; then
    echo "crontab ok"
else
    echo "crontab fail"
fi
echo "hostname $(cat /proc/sys/kernel/hostname)"
echo "eth0 $(ip -4 -o addr show dev eth0 | awk "{ print \$4 }" | tr "\n" " ")"
echo "route $(ip -4 route show default | tr "\n" " ")"
echo "dns $(grep "^nameserver" /etc/resolv.conf | awk "{ print \$2 }" | tr "\n" " ")"
host_key=/var/lib/ghostrack-backup/ssh_host_ed25519_key.pub
[ -e "${host_key}" ] || host_key=/etc/ssh/ssh_host_ed25519_key.pub
echo "hostkey $(ssh-keygen -l -f "${host_key}" | awk "{ print \$2 }")"
echo "machine_id $(cat /etc/machine-id 2> /dev/null)"
if command -v pacman-key > /dev/null; then
    echo "pacman_secret $(gpg --homedir /etc/pacman.d/gnupg --list-secret-keys --with-colons 2> /dev/null | awk -F: "/^fpr/ { print \$10; exit }")"
fi
if [ "${family}" = nixos ]; then
    if nixos-version | grep -Eq "^26\.11\.[A-Za-z0-9.+-]+" \
        && test -x /run/current-system/sw/bin/ghostd \
        && nix --offline store info --store daemon >/dev/null; then
        echo "nixos ok"
    fi
fi
if [ "${mirrors}" = mirrors ] && [ "${family}" != nixos ]; then
    if command -v apt-get > /dev/null; then
        apt-get -q -q update > /dev/null 2>&1 && echo "mirrors ok" || echo "mirrors fail"
        if simulated=$(apt-get -s -q dist-upgrade 2> /dev/null); then
            echo "pending_updates $(echo "${simulated}" | grep -c "^Inst ")"
        fi
    elif command -v pacman > /dev/null; then
        pacman -Sy --noconfirm > /dev/null 2>&1 && echo "mirrors ok" || echo "mirrors fail"
        echo "pending_updates $(pacman -Qu 2> /dev/null | wc -l)"
    elif command -v dnf > /dev/null; then
        dnf -q -y makecache > /dev/null 2>&1 && echo "mirrors ok" || echo "mirrors fail"
        listed=$(dnf -q check-update 2> /dev/null)
        case $? in
            0) echo "pending_updates 0" ;;
            100) echo "pending_updates $(echo "${listed}" | awk "NF == 3 && \$1 ~ /[.]/" | wc -l)" ;;
        esac
    else
        apk update -q > /dev/null 2>&1 && echo "mirrors ok" || echo "mirrors fail"
        if simulated=$(apk upgrade --simulate 2> /dev/null); then
            echo "pending_updates $(echo "${simulated}" | grep -c " Upgrading ")"
        fi
    fi
    # What a timer starts later, at any time in the life of the instance,
    # must work at this memory too.
    if [ "${init}" = systemd ]; then
        for timer in $(systemctl list-units --type=timer --state=active --no-legend --plain | awk "{ print \$1 }"); do
            for service in $(systemctl show -p Triggers --value "${timer}"); do
                timeout 600 systemctl start "${service}" > /dev/null 2>&1
                echo "timer ${timer} ${service} $(systemctl show -p Result --value "${service}")"
            done
        done
        echo "state_after_timers $(systemctl is-system-running 2> /dev/null)"
    fi
fi
true
'

# value KEY: the value of KEY in the instance's lines.
value() {
    sed -n "s/^$1 //p" "${case_dir}/inside.txt" | head -n 1 | sed 's/ *$//'
}

# boot_instance CASE DISK MEMORY_MIB CPU INIT STOP_SIGNAL HOSTNAME [mirrors]:
# boots DISK on QEMU's CPU model CPU, runs the checks inside over SSH
# (their lines in $case_dir/inside.txt), then powers the instance off from
# inside and checks it ends. With "mirrors" the instance also reaches the
# package mirrors and starts its timers' services.
boot_instance() {
    local name=$1 disk=$2 memory=$3 cpu=$4 init=$5 stop_signal=$6 hostname=$7 mirrors=${8:-}
    case_dir=${work}/${name}
    mkdir -p "${case_dir}"
    boot_machine qemu_pid port "${case_dir}" "${kernel_dir}" "${disk}" raw "${cpu}" "${memory}" 1 \
        "${machine_timeout}" "${hostname}" "${stop_signal}" "${work}/key.pub" inherit "${init}" "${ssh_user}"
    local waited=0 up=
    while [[ ${waited} -lt $((ssh_wait_seconds * 2)) ]]; do
        kill -0 "${qemu_pid}" 2> /dev/null || break
        if instance_ssh true 2> /dev/null; then
            up=1
            break
        fi
        sleep 0.5
        waited=$((waited + 1))
    done
    if [[ -z ${up} ]]; then
        fail "${name}: no SSH login with the account's key within ${ssh_wait_seconds} s"
        kill "${qemu_pid}" 2> /dev/null || true
        wait "${qemu_pid}" 2> /dev/null || true
        qemu_pid=
        show_logs
        return
    fi
    instance_ssh sh -s "${init}" "${mirrors:-no-mirrors}" "${family}" <<< "${inside}${ssh_key_types_check}" > "${case_dir}/inside.txt" 2>&1 || true
    local login
    login=$(TERM=xterm instance_ssh timeout 10 tty <<< '[ -t 0 ] && exit 0' 2>&1) || fail "${name}: interactive SSH login failed"
    [[ ${login} == *"_____"*"_____"* && ${login} == *$'\e[1;95m'* ]] \
        || fail "${name}: interactive SSH did not show the colored login wordmark"
    [[ ${login} == *"  CPU "* && ${login} == *"  OS "* ]] \
        || fail "${name}: interactive SSH did not show CPU and OS"
    [[ $(instance_ssh 'printf login-check') == login-check ]] \
        || fail "${name}: a noninteractive SSH command printed login output"
    if [[ ${ssh_user} != root ]]; then
        check_own_user "${name}"
        # A redeploy replaces /etc/ssh: the next boot has the kept key alone.
        instance_ssh 'rm /etc/ssh/ssh_host_*' || fail "${name}: the host keys in /etc/ssh could not be removed"
    fi
    # The instance powers itself off; the session may end before it answers.
    instance_ssh timeout 20 poweroff > /dev/null 2>&1 || true
    waited=0
    while kill -0 "${qemu_pid}" 2> /dev/null && [[ ${waited} -lt $((poweroff_wait_seconds * 2)) ]]; do
        sleep 0.5
        waited=$((waited + 1))
    done
    if kill -0 "${qemu_pid}" 2> /dev/null; then
        fail "${name}: the machine did not end within ${poweroff_wait_seconds} s of poweroff"
        kill "${qemu_pid}" 2> /dev/null || true
    fi
    wait "${qemu_pid}" 2> /dev/null || true
    qemu_pid=
    check_instance "${name}" "${init}" "${hostname}" "${mirrors}"
}

# check_instance CASE INIT HOSTNAME [mirrors]: the instance's lines and reports.
check_instance() {
    local name=$1 init=$2 hostname=$3 mirrors=${4:-} failed
    local before=${image_failures}
    # systemd writes to the console (hvc.log); the init and the kernel to
    # the serial port.
    if grep -a -q -s -F 'Directory /run/lock to mount over is not empty' "${case_dir}/hvc.log" "${case_dir}/serial.log"; then
        fail "${name}: /run/lock was populated before its runtime mount"
    fi
    [[ $(value state) == running ]] || fail "${name}: the init's state is $(value state), not running"
    failed=$(sed -n 's/^failed //p' "${case_dir}/inside.txt" | tr '\n' ' ')
    [[ -z ${failed} ]] || fail "${name}: failed: ${failed}"
    case ${init} in
        systemd) [[ $(value pid1) == systemd ]] || fail "${name}: PID 1 is $(value pid1)" ;;
        openrc)
            [[ $(value pid1) == init ]] || fail "${name}: PID 1 is $(value pid1)"
            [[ $(value needs_net) == started ]] || fail "${name}: a service that needs net does not start"
            ;;
    esac
    if [[ ${family} == nixos ]]; then
        [[ $(value nixos) == ok ]] || fail "${name}: NixOS version, daemon or packaged ghostd failed"
    else
        [[ $(value cron_daemon) == active ]] || fail "${name}: cron is $(value cron_daemon)"
        [[ $(value crontab) == ok ]] || fail "${name}: crontab does not work"
    fi
    [[ $(value trim_schedule) == ok ]] || fail "${name}: the trim schedule is not enabled and active"
    [[ $(value hostname) == "${hostname}" ]] || fail "${name}: the host name is $(value hostname), not ${hostname}"
    [[ $(value eth0) == 10.115.0.15/24 ]] || fail "${name}: eth0 has $(value eth0)"
    [[ $(value route) == "default via 10.115.0.1 dev eth0"* ]] || fail "${name}: the default route is $(value route)"
    [[ $(value dns) == 10.115.0.3 ]] || fail "${name}: the name servers are $(value dns)"
    [[ $(value hostkey) == SHA256:* ]] || fail "${name}: no ed25519 host key"
    [[ $(value ssh_key_types) == measured ]] || fail "${name}: sshd -T does not say which SSH key types it takes"
    save_ssh_key_types < "${case_dir}/inside.txt"
    if [[ ${family} == arch && ! $(value pacman_secret) =~ ^[0-9A-F]{40}$ ]]; then
        fail "${name}: the first-boot unit made no pacman keyring (secret key: '$(value pacman_secret)')"
    fi
    if [[ ${init} == systemd && ! $(value machine_id) =~ ^[0-9a-f]{32}$ ]]; then
        fail "${name}: the machine ID is '$(value machine_id)'"
    fi
    if [[ ${mirrors} == mirrors && ${family} != nixos ]]; then
        [[ $(value mirrors) == ok ]] || fail "${name}: the package mirrors are not reached"
        case $(value pending_updates) in
            '') fail "${name}: the pending package updates are not counted" ;;
            # Mirrors publish at any hour, so a count above zero says when the
            # test ran, not that the image is broken: reported, not failed.
            *) echo "  ${name}: $(value pending_updates) package updates pending" ;;
        esac
        local timer
        while read -r timer; do
            [[ ${timer} == *" success" ]] || fail "${name}: a timer's service fails: ${timer}"
        done < <(sed -n 's/^timer //p' "${case_dir}/inside.txt")
        if [[ ${init} == systemd && $(value state_after_timers) != running ]]; then
            fail "${name}: the state after the timers' services is $(value state_after_timers)"
        fi
    fi
    # The init's prefix is ghostrack-init from kernel-linux gh8 on.
    grep -a -q -E '(gigahost|ghostrack)-init: report \{"v":3,"event":"started","pid":[0-9]+,' "${case_dir}/serial.log" \
        || fail "${name}: no started report"
    local reports
    reports=$(grep -a -c '"event":"exited"' "${case_dir}/serial.log" || true)
    if [[ ${reports} != 1 ]] || ! grep -a -q -E '(gigahost|ghostrack)-init: report \{"v":3,"event":"exited","code":null,"signal":2,"reason":"poweroff"\}' "${case_dir}/serial.log"; then
        fail "${name}: not one poweroff report: $(grep -a -o '"event":"exited".*' "${case_dir}/serial.log" | tr '\n' ' ')"
    fi
    echo "  ${name}: $(value state) at $(value boot_seconds) s (uptime $(value uptime) s at login), MemAvailable $(value mem_available_kib) KiB"
    [[ ${image_failures} == "${before}" ]] || show_logs
}

show_logs() {
    echo "  --- ${case_dir##*/}: checks inside ---"
    sed 's/^/  | /' "${case_dir}/inside.txt" 2> /dev/null | tail -n 30 || true
    echo "  --- serial console ---"
    sed 's/^/  | /' "${case_dir}/serial.log" 2> /dev/null | tail -n 15 || true
    echo "  --- hvc0 ---"
    tr -d '\r' < "${case_dir}/hvc.log" 2> /dev/null | sed 's/^/  | /' | tail -n 40 || true
}

summary=()
while IFS=$'\t' read -r -u 3 name version family init stop_signal _base display_name memory level ssh_user _template_only _os_family; do
    image=$(image_tag "${name}" "${version}")
    memory_mib=$((memory / 1048576))
    image_failures=0
    echo "boot.sh: ${image} (${display_name})"
    podman image exists "${image}" || { fail "${image} is not built"; continue; }
    slug=${name}-${version//./-}
    stock_disk_size=$disk_size
    [[ ${family} != nixos ]] || stock_disk_size=4G
    make_disk "${work}/${slug}.img" "${stock_disk_size}" "${image}"
    cp --sparse=always "${work}/${slug}.img" "${work}/${slug}-a.img"
    mv "${work}/${slug}.img" "${work}/${slug}-b.img"
    if [[ ${family} == arch ]]; then
        # The second instance starts with a keyring that a first boot left
        # half made (it stopped after pacman-key --init made the directory
        # and some of its files): its unit makes the keyring again.
        command -v debugfs > /dev/null || die "debugfs is not installed"
        printf 'mkdir /etc/pacman.d/gnupg\nmkdir /etc/pacman.d/gnupg/private-keys-v1.d\nwrite /dev/null /etc/pacman.d/gnupg/pubring.kbx\n' \
            | debugfs -w -f - "${work}/${slug}-b.img" > /dev/null
    fi

    if [[ ${ssh_user} != root ]]; then
        command -v debugfs > /dev/null || die "debugfs is not installed"
        ssh-keygen -q -t ed25519 -N '' -C given -f "${work}/host-key"
        own_user_disk "${work}/${slug}-a.img" "${work}/host-key"
        own_user_disk "${work}/${slug}-b.img"
    fi

    # A first instance, a second one from a fresh disk on the oldest CPU
    # the image is for, the first again.
    oldest_cpu=$(cpu_model "${level}") || die "no CPU model for x86-64 level ${level}"
    boot_instance "${slug}-a" "${work}/${slug}-a.img" "${memory_mib}" host "${init}" "${stop_signal}" "${slug}-a"
    a_dir=${case_dir}
    boot_seconds=$(value boot_seconds)
    mem_kib=$(value mem_available_kib)
    mem_mib=$(( ${mem_kib:-0} / 1024 ))
    a_key=$(value hostkey)
    a_id=$(value machine_id)
    a_pacman=$(value pacman_secret)
    boot_instance "${slug}-b" "${work}/${slug}-b.img" "${memory_mib}" "${oldest_cpu}" "${init}" "${stop_signal}" "${slug}-b"
    [[ -n ${a_key} && $(value hostkey) != "${a_key}" ]] || fail "${slug}: two instances have the same host key"
    if [[ ${init} == systemd ]]; then
        [[ -n ${a_id} && $(value machine_id) != "${a_id}" ]] || fail "${slug}: two instances have the same machine ID"
    fi
    if [[ ${family} == arch ]]; then
        [[ -n ${a_pacman} && $(value pacman_secret) != "${a_pacman}" ]] || fail "${slug}: two instances have the same pacman keyring"
    fi
    boot_instance "${slug}-a-again" "${work}/${slug}-a.img" "${memory_mib}" host "${init}" "${stop_signal}" "${slug}-a" mirrors
    [[ $(value hostkey) == "${a_key}" ]] || fail "${slug}: the host key changed between two boots of one instance"
    [[ $(value machine_id) == "${a_id}" ]] || fail "${slug}: the machine ID changed between two boots of one instance"
    if [[ ${family} == arch ]]; then
        [[ $(value pacman_secret) == "${a_pacman}" ]] || fail "${slug}: the pacman keyring changed between two boots of one instance"
    fi
    rm -f "${work}/${slug}-a.img" "${work}/${slug}-b.img"
    rm -rf "${a_dir}"

    size=$(compressed_mib "${image}")
    if [[ ${image_failures} == 0 ]]; then result=ok; else result="${image_failures} failed"; fi
    summary+=("$(printf '%-18s %8s %8s %10s %10s  %s' "${name}:${version}" "${memory_mib}" "${boot_seconds:-?}" "${mem_mib}" "${size}" "${result}")")
    echo "  ${summary[-1]}"
done 3<<< "${selected}"

echo
printf '%-18s %8s %8s %10s %10s  %s\n' image mem_MiB boot_s avail_MiB gzip_MiB result
printf '%s\n' "${summary[@]}"
if [[ ${failures} != 0 ]]; then
    echo "boot.sh: ${failures} check(s) failed"
    exit 1
fi
echo "boot.sh: all images passed"
