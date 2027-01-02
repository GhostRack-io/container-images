# shellcheck shell=bash
# The QEMU boot harness shared by tests/boot.sh and the builder bake
# (builders/boot-native.sh): a container machine booted the way the
# platform boots one, with a kernel-linux release (interface version 3),
# the platform's kernel command line, its fw_cfg config and a user-mode
# network that forwards a local port to the guest's sshd. Source it; it
# sets no variables of its own and never exits the caller.

# cpu_model LEVEL: QEMU's oldest CPU model with every feature of x86-64
# level LEVEL, and nothing of the next (`,enforce` is added when QEMU
# starts). PCID is no part of any level, and a nested KVM guest may lack
# it, which `enforce` refuses. Fails for an unknown level.
cpu_model() {
    case $1 in
        1) echo kvm64 ;;
        2) echo Nehalem ;;
        3) echo Haswell-noTSX,-pcid ;;
        4) echo Skylake-Server-noTSX-IBRS,-pcid ;;
        *) return 1 ;;
    esac
}

# free_port: a TCP port on 127.0.0.1 nothing listens on.
free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

# make_disk RAW SIZE IMAGE [PODMAN_ARGS...]: an ext4 file system of SIZE
# at RAW holding the image's files, owned as in the image. PODMAN_ARGS
# (such as --root, --runroot and --storage-driver) name the image's store;
# without them it is podman's default store.
make_disk() {
    local raw=$1 size=$2 image=$3
    shift 3
    # shellcheck disable=SC2016 # expanded by the inner shell
    podman "$@" unshare sh -euc '
        raw=$1 size=$2 image=$3
        shift 3
        mount=$(podman "$@" image mount "${image}")
        status=0
        mkfs.ext4 -q -F -L root -d "${mount}" "${raw}" "${size}" > /dev/null || status=$?
        podman "$@" image unmount "${image}" > /dev/null
        exit "${status}"
    ' sh "${raw}" "${size}" "${image}" "$@"
}

# boot_machine PID_VAR PORT_VAR CASE_DIR KERNEL_DIR DISK FORMAT CPU MEMORY_MIB
#              SMP TIMEOUT HOSTNAME STOP_SIGNAL PUBLIC_KEY_FILE QEMU_OUTPUT [PROFILE [SSH_USER]]
# Starts QEMU in the background, ended after TIMEOUT seconds, and sets the
# caller's variables PID_VAR and PORT_VAR to its process and to the local
# port forwarded to the guest's port 22.
#   CASE_DIR     the machine's config.json, serial.log and hvc.log
#   KERNEL_DIR   a kernel-linux release's bzImage and initramfs.cpio.zst
#   DISK FORMAT  the root disk and its QEMU format (raw, qcow2)
#   CPU          a QEMU CPU model (cpu_model), with every feature enforced
#   HOSTNAME     the guest's host name; STOP_SIGNAL the init's stop signal
#   PUBLIC_KEY_FILE  the key SSH_USER's authorized_keys gets
#   QEMU_OUTPUT  "log" for CASE_DIR/qemu.log, "inherit" for the caller's output
#   PROFILE      "systemd" or "openrc" for stock disks that pass discard
#   SSH_USER     the image's SSH user (root without it)
# The config goes out under the fw_cfg names of current and older kernels.
boot_machine() {
    local bm_pid_var=$1 bm_port_var=$2 bm_case_dir=$3 bm_kernel_dir=$4 bm_disk=$5 bm_format=$6 bm_cpu=$7 bm_memory=$8
    local bm_smp=$9 bm_timeout=${10} bm_hostname=${11} bm_stop_signal=${12} bm_public_key_file=${13} bm_output=${14}
    local bm_profile=${15:-} bm_ssh_user=${16:-root} bm_discard='' bm_port bm_cmdline
    if [[ ${bm_profile} == systemd || ${bm_profile} == openrc ]]; then
        bm_discard=,discard=unmap
    fi
    bm_port=$(free_port)
    python3 -I - "${bm_stop_signal}" "${bm_public_key_file}" "${bm_profile}" "${bm_ssh_user}" > "${bm_case_dir}/config.json" << 'PYTHON'
import json, sys
key = open(sys.argv[2]).read().rstrip("\n")
config = {"version": 3, "argv": ["/sbin/init"], "init_system": True,
          "stop_signal": int(sys.argv[1]),
          "authorized_keys": {"user": sys.argv[4], "keys": [key]}}
if sys.argv[3] == "systemd":
    config["env"] = ["container="]
print(json.dumps(config))
PYTHON
    bm_cmdline="console=ttyS0 quiet gh.v=3 gh.hostname=${bm_hostname} gh.ip4=10.115.0.15/24 gh.gw4=10.115.0.1 gh.dns=10.115.0.3 gh.vsock=1024"
    # shellcheck disable=SC2054 # QEMU options take commas
    local bm_qemu=(
        timeout "${bm_timeout}" qemu-system-x86_64
        -M pc -enable-kvm -cpu "${bm_cpu},enforce" -m "${bm_memory}" -smp "${bm_smp}" -nodefaults -no-user-config
        -display none -no-reboot
        -kernel "${bm_kernel_dir}/bzImage" -initrd "${bm_kernel_dir}/initramfs.cpio.zst" -append "${bm_cmdline}"
        -serial "file:${bm_case_dir}/serial.log"
        -device virtio-serial-pci,id=serial0
        -chardev "file,id=hvc,path=${bm_case_dir}/hvc.log"
        -device virtconsole,chardev=hvc
        -drive "file=${bm_disk},format=${bm_format},if=none,id=disk${bm_discard}"
        -device virtio-blk-pci,drive=disk
        -netdev "user,id=net0,net=10.115.0.0/24,host=10.115.0.1,dns=10.115.0.3,hostfwd=tcp:127.0.0.1:${bm_port}-10.115.0.15:22"
        -device virtio-net-pci,netdev=net0
        -object rng-random,id=rng0,filename=/dev/urandom
        -device virtio-rng-pci,rng=rng0
        -fw_cfg "name=opt/ghostrack/config,file=${bm_case_dir}/config.json"
        -fw_cfg "name=opt/gigahost/config,file=${bm_case_dir}/config.json"
    )
    case ${bm_output} in
        log) "${bm_qemu[@]}" > "${bm_case_dir}/qemu.log" 2>&1 & ;;
        inherit) "${bm_qemu[@]}" & ;;
        *) return 2 ;;
    esac
    printf -v "${bm_pid_var}" '%s' "$!"
    printf -v "${bm_port_var}" '%s' "${bm_port}"
}

# ssh_run KEY PORT KNOWN_HOSTS [timeout SECONDS] [tty] [COMMAND...]: SSH as
# root to the machine at PORT. KNOWN_HOSTS /dev/null takes any host key;
# a file records the first one and holds the machine to it.
ssh_run() {
    local key=$1 port=$2 known_hosts=$3 limit=() tty=() check=accept-new
    shift 3
    if [[ ${1:-} == timeout ]]; then
        limit=(timeout "$2")
        shift 2
    fi
    if [[ ${1:-} == tty ]]; then
        tty=(-tt)
        shift
    fi
    [[ ${known_hosts} != /dev/null ]] || check=no
    "${limit[@]}" ssh "${tty[@]}" -q -i "${key}" -p "${port}" \
        -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=3 \
        -o "StrictHostKeyChecking=${check}" -o "UserKnownHostsFile=${known_hosts}" -o LogLevel=ERROR \
        root@127.0.0.1 "$@"
}
