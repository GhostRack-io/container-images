#!/bin/bash
# Build the NixOS flake in an isolated guest and save its floor-tested OCI archive.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
source_url=$1
artifacts=$2
work=$(mktemp -d "${TMPDIR:-/tmp}/nixos.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
git -C "$work" init -q source
git -C "$work/source" -c core.hooksPath=/dev/null fetch --no-tags --depth 1 "$source_url" 1c6e7bac625060581fd28b1f64659279ca44017e
git -C "$work/source" switch --quiet --detach FETCH_HEAD

"$repo/builders/kernel.sh" fetch "$work/inputs"
kernel=$("$repo/builders/kernel.sh" verify "$work/inputs/manifest.json" "$work/inputs/kernel.tar.gz" \
    "$repo/builders/release-public-key.pem" https://apps.ghostrack.io/kernel/releases/ "$work/inputs")
python3 "$work/source/tests/floor/run.py" --kernel "$kernel" --work "$work/floor" \
    --archive "$artifacts/image.tar" --proof "$artifacts/nixos-build.json"
cp -a "$kernel" "$artifacts/nixos-kernel"
