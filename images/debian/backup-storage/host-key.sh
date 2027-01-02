#!/bin/sh
# Keeps the instance's SSH host key in a directory that redeploys keep.
# When there is none yet, it is the key /etc/ssh holds (the platform writes
# one there at creation), or a new one. Run at boot before sshd.
set -eu
umask 077
kept=/var/lib/ghostrack-backup/ssh_host_ed25519_key
given=/etc/ssh/ssh_host_ed25519_key
new=${kept}.new

[ ! -s "${kept}" ] || exit 0
mkdir -p "${kept%/*}"
rm -f "${new}" "${new}.pub"
if [ -s "${given}" ]; then
    cp "${given}" "${new}"
    ssh-keygen -y -f "${new}" > "${new}.pub"
else
    ssh-keygen -q -t ed25519 -N '' -C "$(uname -n)" -f "${new}"
fi
# The private key is renamed last: a boot that stops before it starts over.
sync "${new}" "${new}.pub"
mv "${new}.pub" "${kept}.pub"
mv "${new}" "${kept}"
sync "${kept%/*}"
