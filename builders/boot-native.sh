#!/bin/bash
# One boot of a builder image's root disk as a container machine, for the
# bake (bake.sh), with the boot harness of scripts/boot-lib.sh:
#
#   boot-native.sh MODE KERNEL_DIR DISK BOOT_DIR CPU MEMORY_MIB NAME VERSION
#                  NIX_VERSION FIXTURE KERNEL_UNAME
#
# MODE smoke runs native-smoke.sh in the guest and collects its tool
# versions, packages and (Rocky) the RPM it built into FIXTURE; clean checks
# that a fresh guest holds nothing of an earlier one; stock-rpm installs
# FIXTURE on the unchanged stock image and runs it. Each boot must run
# KERNEL_UNAME and end with a poweroff report.
set -euo pipefail

mode=$1
kernel=$2
disk=$3
boot=$4
cpu=$5
memory_mib=$6
name=$7
version=$8
nix_version=$9
fixture=${10}
kernel_uname=${11}
recipe=$(cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=scripts/boot-lib.sh
. "$recipe/../scripts/boot-lib.sh"
mkdir -- "$boot"
ssh-keygen -q -t ed25519 -N '' -C renter-image-smoke -f "$boot/key"

qemu_pid=
port=
stop_guest() {
    if [[ -n $qemu_pid ]]; then
        kill "$qemu_pid" 2>/dev/null || true
        wait "$qemu_pid" 2>/dev/null || true
    fi
}
trap stop_guest EXIT
# Use the stock systemd boot profile so the guest powers off through the
# kernel instead of exiting its init in container mode.
boot_machine qemu_pid port "$boot" "$kernel" "$disk" qcow2 "$cpu" "$memory_mib" 2 420 \
    renter-image-smoke 37 "$boot/key.pub" log systemd

guest() {
    ssh_run "$boot/key" "$port" "$boot/known_hosts" "$@"
}
for ((try = 0; try < 120; try++)); do
    if guest true 2>/dev/null; then break; fi
    kill -0 "$qemu_pid"
    sleep 1
done
((try < 120))
guest 'cat /etc/ssh/ssh_host_ed25519_key.pub | cut -d " " -f 1,2' > "$boot/host-key.txt"
guest cat /etc/machine-id > "$boot/machine-id.txt"
running_kernel=$(guest uname -r)
[[ $running_kernel == "$kernel_uname" ]]
printf 'Running kernel: %s\n' "$running_kernel"

case $mode in
    smoke)
        guest timeout 150 sh -s -- "$name" "$version" "$nix_version" "$kernel_uname" < "$recipe/native-smoke.sh"
        printf '%s\n' 'Native smoke passed'
        guest sh -s <<'SH' > "$boot/versions.tsv"
set -eu
printf '%s\t%s\n' architecture "$(uname -m)" kernel "$(uname -r)" \
    glibc "$(getconf GNU_LIBC_VERSION)" gcc "$(gcc -dumpfullversion)" g++ "$(g++ -dumpfullversion)" \
    python "$(python3 --version)" nix "$(nix --version)" ghostd "$(ghostd --version)" \
    git_lfs "$(git lfs version)" cmake "$(cmake --version | head -n1)"
SH
        guest sh -s <<'SH' > "$boot/packages.txt"
set -eu
if command -v dpkg-query >/dev/null; then
    dpkg-query -W
elif command -v pacman >/dev/null; then
    pacman -Q
else
    rpm -qa | sort
fi
SH
        if [[ $name == rocky ]]; then
            guest cat /tmp/renter-smoke.rpm > "$fixture"
        fi
        guest 'touch /root/renter-image-sentinel; sync'
        ;;
    clean)
        # shellcheck disable=SC2016 # expanded in the guest
        guest 'test "$(id -u)" = 0 && test ! -e /root/renter-image-sentinel && test ! -e /var/lib/ghostd/host-id'
        printf '%s\n' 'Fresh guest has no prior smoke state'
        ;;
    stock-rpm)
        guest 'cat >/tmp/renter-smoke.rpm' < "$fixture"
        # shellcheck disable=SC2016 # expanded in the guest
        guest 'rpm -U /tmp/renter-smoke.rpm && test "$(/usr/bin/ghostrack-renter-smoke)" = native-rpm'
        printf '%s\n' 'Native RPM installed and ran on the clean matching stock guest'
        ;;
    *) exit 2 ;;
esac

guest poweroff >/dev/null 2>&1 || true
wait "$qemu_pid"
qemu_pid=
if ! grep -aqE '(gigahost|ghostrack)-init: report .*"event":"exited".*"reason":"poweroff"' "$boot/serial.log"; then
    printf '%s: no poweroff report after %s boot\n' "$name" "$mode" >&2
    tail -n 20 "$boot/serial.log" >&2
    exit 1
fi
