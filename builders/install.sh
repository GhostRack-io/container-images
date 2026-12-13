#!/bin/sh
set -eu
# shellcheck source=/dev/null
. /etc/os-release

case "$ID" in
    debian|ubuntu)
        export DEBIAN_FRONTEND=noninteractive
        systemctl mask apt-daily.timer apt-daily-upgrade.timer
        printf '%s\n' 'APT::Periodic::Enable "0";' >/etc/apt/apt.conf.d/99ghostrack-builder
        apt-get update
        apt-get install -y --no-install-recommends \
            git git-lfs openssh-client rsync curl ca-certificates \
            bash coreutils findutils sed grep mawk jq file patch \
            tar gzip bzip2 xz-utils zstd zip unzip \
            build-essential pkgconf cmake ninja-build python3 python3-venv
        apt-get clean
        rm -rf /var/lib/apt/lists/* /var/log/apt/* /var/log/dpkg.log
        ;;
    arch)
        # Refresh the trust chain, then upgrade and install from that same
        # repository view. First boot generates each guest's private keyring.
        pacman-key --init
        pacman-key --populate archlinux
        pacman -Sy --noconfirm --needed archlinux-keyring
        pacman-key --populate archlinux
        pacman -Su --noconfirm --needed \
            git git-lfs openssh rsync curl ca-certificates \
            bash coreutils diffutils findutils sed grep gawk jq file patch \
            tar gzip bzip2 xz zstd zip unzip \
            gcc make glibc pkgconf cmake ninja python
        gpgconf --homedir /etc/pacman.d/gnupg --kill all
        rm -rf /etc/pacman.d/gnupg /var/cache/pacman/pkg/* /var/lib/pacman/sync/* /var/log/pacman.log
        ;;
    rocky)
        dnf -y --setopt=install_weak_deps=False --enablerepo=crb install \
            git git-lfs openssh-clients rsync ca-certificates \
            bash diffutils findutils sed grep gawk jq file patch \
            tar gzip bzip2 xz zstd zip unzip \
            gcc gcc-c++ make glibc-devel pkgconf-pkg-config cmake ninja-build \
            python3 python3-pip-wheel rpm-build
        dnf clean all
        rm -rf /var/cache/dnf/* /var/log/dnf* /var/log/hawkey.log
        ;;
    *)
        printf 'Unsupported builder base: %s\n' "$ID" >&2
        exit 1
        ;;
esac

git lfs install --system
sh /run/ghostrack-builder-input/install-nix-ghostd.sh
# Package postinst scripts can generate host keys even during an offline
# upgrade. Keep the stock image's first-boot identity behavior.
rm -f /etc/ssh/ssh_host_* /var/lib/systemd/random-seed
test ! -s /etc/machine-id
test ! -e /root/.ssh/authorized_keys
test ! -e /var/lib/ghostd/host-id
test -z "$(ls -A /run/lock)"
