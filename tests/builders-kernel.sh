#!/bin/bash
# builders/kernel.sh verify against a manifest signed here, with a
# throwaway Ed25519 key and a local prefix: a good manifest passes; a bad
# signature, another archive URL, another SHA-256, a release without
# interface version 3 and an archive of another kernel release fail.
# Needs openssl, jq and python3.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/container-images-kernel.XXXXXX")
trap 'rm -rf "${work}"' EXIT
prefix=https://kernel.test/releases/
version=20261212T090637Z-4c818fd1e7f7

openssl genpkey -algorithm ed25519 -out "${work}/signing.pem" 2> /dev/null
openssl pkey -in "${work}/signing.pem" -pubout -out "${work}/public.pem"
openssl genpkey -algorithm ed25519 -out "${work}/other.pem" 2> /dev/null
mkdir "${work}/archive"
printf 'bzImage\n' > "${work}/archive/bzImage"
printf 'initramfs\n' > "${work}/archive/initramfs.cpio.zst"
printf '{"release": "6.18.67-gh16", "interface_versions": [1, 2, 3]}\n' > "${work}/archive/build-info.json"
(cd "${work}/archive" && sha256sum bzImage initramfs.cpio.zst build-info.json > SHA256SUMS)
tar -czf "${work}/kernel.tar.gz" -C "${work}/archive" .
digest=$(sha256sum < "${work}/kernel.tar.gz" | cut -d' ' -f1)

# manifest NAME KEY JQ_FILTER: a manifest of the archive, changed by the
# filter, signed with KEY.
manifest() {
    local name=$1 key=$2 filter=$3
    jq -n --arg url "${prefix}${version}.tar.gz" --arg sha256 "${digest}" --arg version "${version}" \
        '{archive_url: $url, sha256: $sha256, version: $version, kernel_release: "6.18.67-gh16",
          interface_versions: [1, 2, 3, 4]}' | jq "${filter}" > "${work}/${name}.release.json"
    jq -cS . "${work}/${name}.release.json" > "${work}/${name}.signed"
    openssl pkeyutl -sign -rawin -inkey "${key}" -in "${work}/${name}.signed" -out "${work}/${name}.sig"
    jq --arg signature "$(base64 -w0 < "${work}/${name}.sig")" '{release: ., signature: $signature}' \
        "${work}/${name}.release.json" > "${work}/${name}.json"
}

failures=0
# check NAME WANT [ARCHIVE]: kernel.sh verify of manifest NAME passes (ok)
# or fails with WANT in its message.
check() {
    local name=$1 want=$2 archive=${3:-${work}/kernel.tar.gz} out status=0
    out=$("${repo}/builders/kernel.sh" verify "${work}/${name}.json" "${archive}" "${work}/public.pem" \
        "${prefix}" "${work}/dest-${name}" 2>&1) || status=$?
    if [[ ${want} == ok ]]; then
        if [[ ${status} == 0 && ${out} == "${work}/dest-${name}/kernel" && -f ${out}/bzImage ]]; then
            echo "ok: ${name}"
            return
        fi
    elif [[ ${status} != 0 && ${out} == *"${want}"* && ! -e ${work}/dest-${name}/kernel/bzImage ]]; then
        echo "ok: ${name} refused (${out})"
        return
    fi
    echo "FAIL: ${name}: exit ${status}: ${out}"
    failures=$((failures + 1))
}

manifest good "${work}/signing.pem" .
check good ok
manifest bad-signature "${work}/other.pem" .
check bad-signature "signature"
manifest tampered "${work}/signing.pem" .
jq '.release.kernel_release = "6.18.68-gh17"' "${work}/tampered.json" > "${work}/tampered.edit"
mv "${work}/tampered.edit" "${work}/tampered.json"
check tampered "signature"
manifest other-url "${work}/signing.pem" '.archive_url = "https://kernel.test/elsewhere/'"${version}"'.tar.gz"'
check other-url "archive URL"
manifest other-version "${work}/signing.pem" '.version = "20261213T000000Z-000000000000"'
check other-version "archive URL"
manifest other-sha256 "${work}/signing.pem" '.sha256 = "'"$(printf '0%.0s' {1..64})"'"'
check other-sha256 "SHA-256"
manifest no-interface-3 "${work}/signing.pem" '.interface_versions = [1, 2, 4]'
check no-interface-3 "interface version 3"
manifest other-release "${work}/signing.pem" '.kernel_release = "6.18.68-gh17"'
check other-release "build-info.json"

if [[ ${failures} != 0 ]]; then
    echo "builders-kernel.sh: ${failures} check(s) failed"
    exit 1
fi
echo "builders-kernel.sh: all checks passed"
