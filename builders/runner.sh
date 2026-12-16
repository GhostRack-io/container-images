#!/bin/bash
# Prepare a hosted runner for the stock floor or a native builder bake.
set -euo pipefail
case "${1:-}" in
    kvm)
        echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' \
            | sudo tee /etc/udev/rules.d/99-kvm4all.rules
        sudo udevadm control --reload-rules
        sudo udevadm trigger --name-match=kvm --settle
        test -r /dev/kvm && test -w /dev/kvm
        ;;
    scratch)
        sudo mkdir -p "$TMPDIR"
        sudo chown "$(id -u):$(id -g)" "$TMPDIR"
        free=$(df --output=avail -B1 "$TMPDIR" | tail -n 1)
        if (( free < 40 * 1024 ** 3 )); then
            echo "$TMPDIR has $(( free / 1024 ** 3 )) GiB free; this job needs 40 GiB" >&2
            exit 1
        fi
        ;;
    *) exit 2 ;;
esac
