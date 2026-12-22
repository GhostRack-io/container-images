#!/bin/bash
# Collect and verify the unmodified FreeBSD OCI userland for the check build.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
action=$1
source=$2
fields=$(python3 -I -c '
import json, sys
pin = json.loads(sys.argv[1])
print(pin["url"], pin["sha256"], pin["manifest"], sep="\t")
' "$source")
IFS=$'\t' read -r url archive_digest manifest_digest <<< "$fields"

if [[ $action == verify ]]; then
    exec python3 -I "$repo/scripts/freebsd-oci.py" --structure "$3" "$manifest_digest"
fi

[[ $action == build ]] || { echo "freebsd.sh: expected build or verify" >&2; exit 2; }
version=$3
artifacts=$4
command -v skopeo >/dev/null || { echo "freebsd.sh: skopeo is not installed" >&2; exit 1; }

mkdir -p -- "$artifacts"
work=$(mktemp -d "${TMPDIR:-/tmp}/ghostrack-freebsd.XXXXXX")
staged=
trap 'rm -rf -- "$work"; if [[ -n $staged ]]; then rm -f -- "$staged"; fi' EXIT
if [[ -n ${FREEBSD_SOURCE_ARCHIVE:-} ]]; then
    archive=$FREEBSD_SOURCE_ARCHIVE
    [[ -f $archive ]] || { echo "freebsd.sh: source archive must be a regular file" >&2; exit 1; }
else
    archive="$work/official.txz"
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 15 --max-time 180 --retry 2 --retry-max-time 240 \
        --max-filesize 134217728 --output "$archive" "$url"
fi
actual=$(sha256sum < "$archive")
if [[ ${actual%% *} != "$archive_digest" ]]; then
    echo "freebsd.sh: source archive SHA-256 mismatch" >&2
    exit 1
fi

staged=$(mktemp "$artifacts/.freebsd-image.XXXXXX")
skopeo --tmpdir "$work" --override-os freebsd --override-arch amd64 \
    copy --preserve-digests "oci-archive:$archive" "oci-archive:$staged:$version"
python3 -I "$repo/scripts/freebsd-oci.py" "$staged" "$manifest_digest"
mv -fT -- "$staged" "$artifacts/image.tar"
staged=
