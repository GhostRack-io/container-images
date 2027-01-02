#!/bin/sh
# Run by the Debian Containerfile after the stock image's own setup, for
# the backup-storage variant: the SFTP-only user, its chroot, and sshd's
# settings and host key (README.md, "Backup storage").
set -eu
build=$(dirname "$0")

# The IDs are fixed: a redeploy keeps /srv/backup, whose files belong to
# them, and gives it a later image. The password field "*" matches no
# password and does not lock the account, so its keys work.
groupadd --gid 1000 ghostrack-backup
useradd --uid 1000 --gid 1000 --no-create-home --home-dir /home/ghostrack-backup \
    --shell /usr/sbin/nologin --password '*' ghostrack-backup
install -d -m 0700 -o ghostrack-backup -g ghostrack-backup /home/ghostrack-backup

# sshd takes a chroot only when root owns it and nobody else can write it.
install -d -m 0755 /srv/backup
install -d -m 0700 -o ghostrack-backup -g ghostrack-backup /srv/backup/ghostrack

install -d -m 0700 /var/lib/ghostrack-backup
install -m 0755 "${build}/host-key.sh" /usr/local/sbin/ghostrack-backup-host-key
install -m 0644 "${build}/ghostrack-backup-host-key.service" /etc/systemd/system/
systemctl enable ghostrack-backup-host-key.service

# At the end of the file, as the Match block runs to it.
cat "${build}/sshd_config" >> /etc/ssh/sshd_config
