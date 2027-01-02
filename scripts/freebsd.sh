#!/bin/bash
# Prepare the pinned FreeBSD OCI userland with the GhostRack login profile.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
action=$1
source=$2
profile="$repo/common/guest-login.sh"
fields=$(python3 -I -c '
import json, sys
pin = json.loads(sys.argv[1])
print(pin["url"], pin["sha256"], pin["manifest"], pin["stock_digest"], sep="\t")
' "$source")
IFS=$'\t' read -r url archive_digest manifest_digest stock_digest <<< "$fields"

if [[ $action == verify ]]; then
    exec python3 -I "$repo/scripts/freebsd-oci.py" "$3" "$stock_digest" "$profile"
fi

[[ $action == build ]] || { echo "freebsd.sh: expected build or verify" >&2; exit 2; }
version=$3
artifacts=$4
command -v skopeo >/dev/null || { echo "freebsd.sh: skopeo is not installed" >&2; exit 1; }

mkdir -p -- "$artifacts"
work=$(mktemp -d "${TMPDIR:-/tmp}/ghostrack-freebsd.XXXXXX")
staged=
trap 'rm -rf -- "$work"; if [[ -n $staged ]]; then rm -f -- "$staged"; fi' EXIT
archive="$work/official.txz"
max_archive_bytes=134217728
if [[ -n ${FREEBSD_SOURCE_ARCHIVE:-} ]]; then
    [[ -f $FREEBSD_SOURCE_ARCHIVE ]] || { echo "freebsd.sh: source archive must be a regular file" >&2; exit 1; }
    # Keep the checked bytes in the build directory for Skopeo.
    head -c "$((max_archive_bytes + 1))" < "$FREEBSD_SOURCE_ARCHIVE" > "$archive"
else
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 180 --retry 2 --retry-max-time 240 \
        --max-filesize "$max_archive_bytes" --output "$archive" "$url"
fi
if [[ $(stat -c %s -- "$archive") -gt $max_archive_bytes ]]; then
    echo "freebsd.sh: source archive exceeds $max_archive_bytes bytes" >&2
    exit 1
fi
actual=$(sha256sum < "$archive")
if [[ ${actual%% *} != "$archive_digest" ]]; then
    echo "freebsd.sh: source archive SHA-256 mismatch" >&2
    exit 1
fi

staged=$(mktemp "$artifacts/.freebsd-image.XXXXXX")
skopeo --tmpdir "$work" --override-os freebsd --override-arch amd64 \
    copy --preserve-digests "oci-archive:$archive" "oci-archive:$work/base.tar:$version"
python3 -I "$repo/scripts/freebsd-oci.py" "$work/base.tar" "$manifest_digest" "$profile" --build "$staged"
python3 -I "$repo/scripts/freebsd-oci.py" "$staged" "$stock_digest" "$profile"
mv -fT -- "$staged" "$artifacts/image.tar"
staged=
