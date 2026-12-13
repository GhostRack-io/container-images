#!/bin/bash
# Bakes and boot-tests the native builder images: each stock base of a
# container-images release, with the platform's renter installer and the
# build tools on top (Containerfile, install.sh), checked in two fresh
# guests under QEMU with KVM (boot-native.sh, native-smoke.sh), and (Rocky)
# an RPM built in it installed on the unchanged stock image.
#
#   bake.sh OUTPUT_DIR KERNEL_DIR INSTALL_SCRIPT SLUGS_JSON STOCK_RELEASE
#           STOCK_IMAGES_JSON [SLUG...]
#
# KERNEL_DIR is a verified kernel-linux release (kernel.sh verify);
# INSTALL_SCRIPT the platform's renter-oci-install script; SLUGS_JSON its
# lineup ({"images": {slug: {"name", "version"}}}); STOCK_RELEASE and
# STOCK_IMAGES_JSON the release whose stock images are the bases, and its
# images.json. No SLUG bakes every slug of SLUGS_JSON. Each slug's result
# is OUTPUT_DIR/SLUG, put in place only once its checks pass. Scratch goes
# under TMPDIR (/tmp without it) and is removed when every slug passed.
set -euo pipefail

usage() {
    printf 'Usage: %s OUTPUT_DIR KERNEL_DIR INSTALL_SCRIPT SLUGS_JSON STOCK_RELEASE STOCK_IMAGES_JSON [SLUG...]\n' "$0" >&2
    exit 2
}
(($# >= 6)) || usage
recipe=$(cd -- "$(dirname -- "$0")" && pwd)
output_arg=$1
kernel_arg=$2
install_arg=$3
slugs_file=$4
stock_release=$5
stock_images=$6
shift 6
slugs=("$@")

work=$(mktemp -d "${TMPDIR:-/tmp}/ghostrack-renter-native.XXXXXXXX")
printf 'Build scratch and diagnostics: %s\n' "$work"
asset=$work/stock-images.json
# The bases, checked, and the exact bytes they were read from: the sha256
# of those bytes is the release's stock_asset_sha256.
selected=$(python3 -I "$recipe/release.py" stock-inputs --slugs "$slugs_file" --release "$stock_release" \
    --snapshot "$asset" -- "$stock_images" "${slugs[@]}")

for tool in jq podman skopeo python3 qemu-img qemu-system-x86_64 mkfs.ext4 ssh ssh-keygen timeout; do
    command -v "$tool" >/dev/null
done
kernel=$(realpath -- "$kernel_arg")
[[ $(id -u) != 0 && -r /dev/kvm && -w /dev/kvm ]]
(cd -- "$kernel" && sha256sum --check SHA256SUMS)
kernel_identity=$(python3 -I "$recipe/release.py" kernel-identity -- "$kernel")
kernel_uname=$(jq -er .kernel <<<"$kernel_identity")
kernel_release=$(jq -er 'select(.interface_versions | index(3)) | .release
    | select(test("^[0-9]+\\.[0-9]+(\\.[0-9]+)?-gh[0-9]+$"))' "$kernel/build-info.json")
if ((${#slugs[@]} == 0)); then
    mapfile -t slugs < <(jq -r '.images | keys[]' <<<"$selected")
fi
mkdir -p -- "$output_arg"
output=$(realpath -- "$output_arg")
for slug in "${slugs[@]}"; do
    jq -e --arg slug "$slug" '.images[$slug] != null' <<<"$selected" >/dev/null
    if [[ -e $output/$slug ]]; then
        printf 'Use another output directory for %s, which already exists in %s\n' "$slug" "$output" >&2
        exit 1
    fi
done

podman_store=(--root "$work/store" --runroot "$work/run" --storage-driver vfs)
podman=(podman "${podman_store[@]}")
# Match the full VM smoke budget, below the 2528 MiB of the smallest native tier.
test_memory_mib=2496
release=$(jq -er .release <<<"$selected")
stock_sha256=$(jq -er .asset_sha256 <<<"$selected")

mkdir -- "$work/context"
cp -- "$recipe/Containerfile" "$recipe/install.sh" "$work/context/"
cp -- "$install_arg" "$work/context/install-nix-ghostd.sh"
sh -n "$work/context/install-nix-ghostd.sh"
nix_version=$(sed -n 's,^.*nix-\([0-9][0-9.]*\)-x86_64-linux.tar.xz.*$,\1,p' "$work/context/install-nix-ghostd.sh")
[[ -n $nix_version ]]

boot_guest() {
    local mode=$1 disk_base=$2 label=$3
    qemu-img create -q -f qcow2 -F raw -b "$disk_base" "$case_dir/$label.qcow2"
    "$recipe/boot-native.sh" "$mode" "$kernel" "$case_dir/$label.qcow2" "$case_dir/$label" \
        "$cpu" "$test_memory_mib" "$name" "$version" "$nix_version" "$case_dir/fixture.rpm" \
        "$kernel_uname" 2>&1 | tee "$case_dir/$label.log"
}

# shellcheck source=scripts/boot-lib.sh
. "$recipe/../scripts/boot-lib.sh"
for slug in "${slugs[@]}"; do
    printf '\nBuilding %s\n' "$slug"
    pin=$(jq -ec --arg slug "$slug" '.images[$slug]' <<<"$selected")
    reference=$(jq -er .reference <<<"$pin")
    level=$(jq -er .x86_64_level <<<"$pin")
    name=$(jq -er .name <<<"$pin")
    version=$(jq -er .version <<<"$pin")
    case $name in archlinux) name=arch ;; rockylinux) name=rocky ;; esac
    # The platform takes builders smoke-tested on the oldest CPU of level 1 or 2.
    [[ $level == 1 || $level == 2 ]]
    cpu=$(cpu_model "$level")

    case_dir=$work/$slug
    mkdir -- "$case_dir"
    staged=$(mktemp -d "$output/.$slug.XXXXXXXX")
    mkdir -- "$staged/logs"
    stock=$case_dir/stock
    printf 'Staging %s, publishing locally only after its smoke checks pass\n' "$staged"
    skopeo copy --retry-times 3 --preserve-digests "docker://$reference" "oci:$stock:stock" \
        > "$staged/logs/stock-copy.log" 2>&1
    skopeo inspect --config "oci:$stock:stock" | jq -e --argjson pin "$pin" '
        .os == "linux" and .architecture == "amd64"
        and ((.variant // "") | IN("", "v1", "v\($pin.x86_64_level)"))
        and .config.Cmd == ["/sbin/init"] and .config.StopSignal == "SIGRTMIN+3"
        and ((.config.User // "") | IN("", "root", "0"))
        and .config.Labels["io.ghostrack.init-system"] == "systemd"
        and .config.Labels["io.ghostrack.ssh-user"] == "root"
        and .config.Labels["io.ghostrack.x86-64-level"] == ($pin.x86_64_level | tostring)
        and .config.Labels["io.ghostrack.minimum-memory-bytes"] == ($pin.minimum_memory_bytes | tostring)
    ' >/dev/null
    stock_id=$("${podman[@]}" pull --quiet "oci:$stock:stock")
    base_tag=localhost/ghostrack-renter-stock:$slug
    "${podman[@]}" tag "$stock_id" "$base_tag"
    built_tag=localhost/ghostrack-renter-built:$slug
    "${podman[@]}" build --pull=never --no-cache --format oci \
        --build-arg "BASE=$base_tag" --tag "$built_tag" "$work/context" 2>&1 | tee "$staged/logs/build.log"
    "${podman[@]}" push --compression-format gzip "$built_tag" "oci:$case_dir/built:builder" \
        > "$staged/logs/podman-export.log" 2>&1
    python3 -I "$recipe/preserve-stock-layers.py" "$stock" "$case_dir/built" "$staged/oci" "$reference" \
        > "$case_dir/digests.json"

    # Import the exported layout for real boot tests. Use a fresh writable
    # overlay for each run, including the matching unmodified RPM target.
    derived_id=$("${podman[@]}" pull --quiet "oci:$staged/oci:builder")
    make_disk "$case_dir/builder.raw" 6G "$derived_id" "${podman_store[@]}"
    boot_guest smoke "$case_dir/builder.raw" first
    boot_guest clean "$case_dir/builder.raw" second
    if cmp -s "$case_dir/first/machine-id.txt" "$case_dir/second/machine-id.txt" ||
        cmp -s "$case_dir/first/host-key.txt" "$case_dir/second/host-key.txt"; then
        printf '%s reused first-boot identity across fresh guests\n' "$slug" >&2
        exit 1
    fi
    if [[ $slug == rocky-9 ]]; then
        make_disk "$case_dir/stock.raw" 6G "$stock_id" "${podman_store[@]}"
        boot_guest stock-rpm "$case_dir/stock.raw" stock-rpm
        cp -- "$case_dir/fixture.rpm" "$staged/"
    fi
    for boot_dir in "$case_dir"/{first,second,stock-rpm}; do
        [[ -r $boot_dir/serial.log ]] || continue
        boot_name=${boot_dir##*/}
        cp -- "$case_dir/$boot_name.log" "$staged/logs/$boot_name.log"
        for log in serial hvc qemu; do
            cp -- "$boot_dir/$log.log" "$staged/logs/$boot_name-$log.log"
        done
    done
    cp -- "$case_dir/first/packages.txt" "$staged/"
    cp -- "$asset" "$staged/stock-images.json"
    jq -Rne '[inputs | split("\t") | {key:.[0], value:.[1]}] | from_entries' \
        "$case_dir/first/versions.tsv" > "$staged/tool-versions.json"
    [[ $(jq -er .kernel "$staged/tool-versions.json") == "$kernel_uname" ]]
    [[ $(jq -er .kernel_release <<<"$kernel_identity") == "$kernel_release" ]]
    jq -ne --arg image "$slug" --arg release "$release" --arg stock_sha256 "$stock_sha256" \
        --arg cpu "$cpu" --argjson kernel_identity "$kernel_identity" \
        --argjson test_memory "$test_memory_mib" --argjson pin "$pin" \
        --slurpfile digests "$case_dir/digests.json" --slurpfile tools "$staged/tool-versions.json" '
        $digests[0] + {image:$image, stock_reference:$pin.reference, stock_release:$release,
            stock_asset_sha256:$stock_sha256,
            oci_layout:"oci", oci_ref:"builder", x86_64_level:$pin.x86_64_level,
            stock_minimum_memory_bytes:$pin.minimum_memory_bytes, test_memory_mib:$test_memory,
            test_cpu:$cpu, glibc:$tools[0].glibc, gcc:$tools[0].gcc, "g++":$tools[0]["g++"],
            successful_fresh_boots:2, rpm_installed_on_stock:($image == "rocky-9") } + $kernel_identity
    ' > "$staged/manifest.json"
    mv -T --no-clobber -- "$staged" "$output/$slug"
    [[ ! -e $staged ]]
    printf '%s verified in %s\n' "$slug" "$output/$slug"
done

# The VFS store contains files owned by subordinate IDs. Remove this run's
# scratch tree in the same namespace after the verified outputs are in place.
# Leave the scratch tree available for inspection if any build or boot failed.
"${podman[@]}" unshare rm -rf --one-file-system -- "$work"
# Podman may recreate its empty storage bookkeeping as unshare exits.
rm -rf --one-file-system -- "$work"
[[ ! -e $work ]]
