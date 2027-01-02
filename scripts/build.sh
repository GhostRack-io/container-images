#!/bin/bash
# Builds the stock images in images.toml. Tags Linux images with Podman
# and saves the FreeBSD check image as an OCI archive.
#
#   scripts/build.sh [NAME[:VERSION]...]     (every image without arguments)
#
# A bare name builds every version of it (debian: Debian 13 and 12).
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=scripts/lib.sh
. "${repo}/scripts/lib.sh"

selected=$(select_images "$@")
if has_linux_images <<< "${selected}"; then
    command -v podman > /dev/null || { echo "build.sh: podman is not installed" >&2; exit 1; }
fi
revision=$(git -C "${repo}" rev-parse HEAD 2> /dev/null || echo unknown)

while IFS=$'\t' read -r -u 3 name version family _init _stop base display_name memory level ssh_user template_only _os_family; do
    tag=$(image_tag "${name}" "${version}")
    echo "build.sh: ${tag} from ${base}"
    if [[ ${family} == freebsd ]]; then
        artifact_dir=${FREEBSD_ARTIFACT_DIR:-${TMPDIR:-/tmp}/ghostrack-freebsd}
        "$repo/scripts/freebsd.sh" build "$base" "$version" "$artifact_dir"
        continue
    fi
    if [[ ${family} == nixos ]]; then
        artifact_dir=${NIXOS_ARTIFACT_DIR:-${TMPDIR:-/tmp}/ghostrack-nixos}
        mkdir -p -- "$artifact_dir"
        "$repo/scripts/nixos.sh" "$base" "$artifact_dir"
        podman load --input "$artifact_dir/image.tar"
        config_id=$(skopeo inspect --raw "oci-archive:$artifact_dir/image.tar" | jq -er .config.digest)
        podman tag "$config_id" "$tag"
        continue
    fi
    variant=()
    if [[ ${template_only} == true ]]; then
        variant=(--build-arg "VARIANT=${name}" --build-arg "SSH_USER=${ssh_user}")
    fi
    podman build \
        --platform linux/amd64 \
        --squash \
        --file "${repo}/images/${family}/Containerfile" \
        --build-arg "BASE=${base}" \
        --build-arg "VERSION=${version}" \
        --build-arg "TITLE=${display_name}" \
        --build-arg "REVISION=${revision}" \
        --build-arg "MINIMUM_MEMORY_BYTES=${memory}" \
        --build-arg "X86_64_LEVEL=${level}" \
        "${variant[@]}" \
        --tag "${tag}" \
        "${repo}"
done 3<<< "${selected}"
