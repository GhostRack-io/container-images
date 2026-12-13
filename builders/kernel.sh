#!/bin/bash
# The kernel the builder images are boot-tested with: the platform's
# current kernel-linux release, from its signed release channel.
#
#   kernel.sh fetch DEST
#       Reads https://api.ghostrack.io/v1/releases (releases.json), the
#       kernel channel's manifest (manifest.json) and its archive
#       (kernel.tar.gz) into DEST. Both must be under
#       https://apps.ghostrack.io/kernel/releases/.
#   kernel.sh verify MANIFEST ARCHIVE KEY PREFIX DEST
#       Checks MANIFEST's signature with the Ed25519 public key KEY (PEM)
#       over `jq -cS .release`, that its archive URL is
#       PREFIX<version>.tar.gz, ARCHIVE's SHA-256, that the release has
#       interface version 3, and that the extracted build-info.json is of
#       the manifest's kernel_release. Then the archive's files are
#       DEST/kernel, which must not exist, and it prints that directory.
#       DEST also keeps the signed bytes and the signature. The archive's
#       SHA256SUMS is checked where the kernel is used (bake.sh).
set -euo pipefail

releases_url=https://api.ghostrack.io/v1/releases
channel_prefix=https://apps.ghostrack.io/kernel/releases/

usage() {
    printf 'Usage: %s fetch DEST\n       %s verify MANIFEST ARCHIVE KEY PREFIX DEST\n' "$0" "$0" >&2
    exit 2
}

die() {
    printf 'kernel.sh: %s\n' "$*" >&2
    exit 1
}

# get URL FILE MAX_BYTES
get() {
    curl -fsS --proto =https --max-time 60 --retry 3 --max-filesize "$3" -o "$2" "$1" \
        || die "could not read $1"
}

fetch() {
    local dest=$1 manifest_url archive_url
    mkdir -p -- "$dest"
    get "$releases_url" "$dest/releases.json" 65536
    manifest_url=$(jq -er '.kernel.manifest_url | select(type == "string")' "$dest/releases.json") \
        || die "$releases_url names no kernel manifest"
    [[ $manifest_url == "$channel_prefix"* && ${manifest_url#"$channel_prefix"} != */* ]] \
        || die "the kernel manifest $manifest_url is not under $channel_prefix"
    get "$manifest_url" "$dest/manifest.json" 65536
    archive_url=$(jq -er '.release.archive_url | select(type == "string")' "$dest/manifest.json") \
        || die "the kernel manifest names no archive"
    [[ $archive_url == "$channel_prefix"* && ${archive_url#"$channel_prefix"} != */* ]] \
        || die "the kernel archive $archive_url is not under $channel_prefix"
    get "$archive_url" "$dest/kernel.tar.gz" 67108864
}

verify() {
    local manifest=$1 archive=$2 key=$3 prefix=$4 dest=$5 version expected sha256 release kernel
    jq -e '(.release | type == "object") and (.signature | type == "string")' "$manifest" > /dev/null \
        || die "$manifest is not a release manifest"
    # The signed bytes and the signature, as files: openssl's one-shot
    # Ed25519 verification needs the input's size.
    mkdir -p -- "$dest"
    jq -cS .release "$manifest" > "$dest/manifest.signed.json"
    jq -er .signature "$manifest" | base64 --decode > "$dest/manifest.sig" \
        || die "the signature of $manifest is not base64"
    openssl pkeyutl -verify -pubin -rawin -inkey "$key" \
        -in "$dest/manifest.signed.json" -sigfile "$dest/manifest.sig" > /dev/null \
        || die "the signature of $manifest is invalid"
    version=$(jq -er '.release.version | select(type == "string")' "$manifest") \
        || die "the manifest names no version"
    [[ $version =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid release version $version"
    expected=${prefix}${version}.tar.gz
    [[ $(jq -er '.release.archive_url | select(type == "string")' "$manifest") == "$expected" ]] \
        || die "the manifest's archive URL is not $expected"
    sha256=$(jq -er '.release.sha256 | select(type == "string")' "$manifest") \
        || die "the manifest names no archive SHA-256"
    [[ $(sha256sum < "$archive" | cut -d' ' -f1) == "$sha256" ]] \
        || die "$archive does not have the manifest's SHA-256"
    jq -e '.release.interface_versions | type == "array" and index(3) != null' "$manifest" > /dev/null \
        || die "the release does not have interface version 3"
    release=$(jq -er '.release.kernel_release | select(type == "string")' "$manifest") \
        || die "the manifest names no kernel release"
    kernel=$dest/kernel
    [[ ! -e $kernel && ! -e $dest/kernel.partial ]] || die "$kernel or $dest/kernel.partial exists already"
    # Extracted aside, and named DEST/kernel only once it is checked.
    mkdir -- "$dest/kernel.partial"
    tar -xzf "$archive" -C "$dest/kernel.partial" --no-same-owner --no-same-permissions \
        || die "$archive could not be extracted"
    [[ $(jq -er '.release' "$dest/kernel.partial/build-info.json") == "$release" ]] \
        || die "the archive's build-info.json is not of $release"
    mv -T -- "$dest/kernel.partial" "$kernel"
    realpath -- "$kernel"
}

case ${1:-} in
    fetch) (($# == 2)) || usage; fetch "$2" ;;
    verify) (($# == 6)) || usage; verify "$2" "$3" "$4" "$5" "$6" ;;
    *) usage ;;
esac
