# shellcheck shell=bash
# Shared by the scripts and tests: images.toml as tab-separated lines, and
# the local tag of a built image. Source it after setting ${repo}.

# images_tsv: one line per image of images.toml, checked, in its order:
# name, version, family, init, stop signal, source, display name, minimum
# memory in bytes, x86-64 level, SSH user, whether only a template offers it
# (true or false), OS family (- when the entry names none), separated by tabs.
# The source is a base image or flake URL, or a JSON archive pin for FreeBSD
# (whose stop signal is null).
images_tsv() {
    # shellcheck disable=SC2154 # the sourcing script sets repo
    python3 - "${repo}/images.toml" << 'PYTHON'
import json, re, sys, tomllib

FIELDS = ["name", "version", "family", "init", "stop_signal", "base", "display_name",
          "minimum_memory_bytes", "x86_64_level"]
OPTIONAL = {"ssh_user": "root", "template_only": False, "os_family": "-"}
MIB = 1048576
INITS = {"systemd": ("debian", "ubuntu", "rhel", "arch", "nixos"),
         "openrc": ("alpine",), "rc": ("freebsd",)}
STOP = {"systemd": 37, "openrc": 12, "rc": None}

def die(message):
    sys.exit(f"images.toml: {message}")

with open(sys.argv[1], "rb") as source:
    images = tomllib.load(source).get("image", [])
if not images:
    die("no [[image]] entry")
seen = set()
for image in images:
    family = image.get("family")
    optional = {field: image.pop(field) for field in OPTIONAL if field in image}
    if optional and family in ("nixos", "freebsd"):
        die(f"{family} takes no {sorted(optional)}")
    if family == "freebsd" and set(image) == set(FIELDS) - {"base", "stop_signal"} | {"archive", "stock_digest"}:
        archive = image.pop("archive")
        if not isinstance(archive, dict) or set(archive) != {"url", "sha256", "manifest"} or \
                not all(isinstance(value, str) for value in archive.values()) or \
                not re.fullmatch(r"https://download\.freebsd\.org/[a-zA-Z0-9./_-]+\.txz", archive["url"]) or \
                not re.fullmatch(r"[0-9a-f]{64}", archive["sha256"]) or \
                not re.fullmatch(r"sha256:[0-9a-f]{64}", archive["manifest"]):
            die("FreeBSD requires an official HTTPS archive with archive and manifest digests")
        stock_digest = image.pop("stock_digest")
        if not isinstance(stock_digest, str) or not re.fullmatch(r"sha256:[0-9a-f]{64}", stock_digest) or \
                stock_digest == archive["manifest"]:
            die("FreeBSD requires a separate stock manifest digest")
        image["base"] = json.dumps({**archive, "stock_digest": stock_digest}, separators=(",", ":"))
        image["stop_signal"] = None
    elif family == "nixos" and set(image) == set(FIELDS) - {"base"} | {"flake"}:
        image["base"] = image.pop("flake")
        if image["base"] != "https://github.com/GhostRack-io/nixos-ghostrack.git":
            die("NixOS requires the GhostRack public flake")
    elif set(image) != set(FIELDS) or family in ("nixos", "freebsd"):
        die(f"unexpected image fields {sorted(image)}")
    key = f"{image['name']}:{image['version']}"
    if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", image["name"]) or not re.fullmatch(r"[0-9][0-9.]*|edge|rolling", image["version"]):
        die(f"{key}: the name or the version is not a plain tag")
    if key in seen:
        die(f"{key} is listed twice")
    seen.add(key)
    if image["family"] not in INITS.get(image["init"], ()):
        die(f"{key}: init {image['init']} does not fit family {image['family']}")
    if image["stop_signal"] != STOP[image["init"]]:
        die(f"{key}: the stop signal of {image['init']} is {STOP[image['init']]}")
    if family not in ("nixos", "freebsd") and not re.fullmatch(r"docker\.io/[a-z0-9._/-]+:[a-z0-9._-]+@sha256:[0-9a-f]{64}", image["base"]):
        die(f"{key}: the base is not a Docker Hub image by tag and digest")
    if "\t" in image["display_name"]:
        die(f"{key}: the display name holds a tab")
    memory = image["minimum_memory_bytes"]
    if type(memory) is not int or memory % MIB or memory < 256 * MIB:
        die(f"{key}: minimum_memory_bytes is not a whole number of MiB, at least 256 MiB")
    level = image["x86_64_level"]
    if type(level) is not int or level not in (1, 2, 3, 4):
        die(f"{key}: x86_64_level is not 1, 2, 3 or 4")
    for field, pattern in (("ssh_user", r"[a-z_][a-z0-9_-]{0,31}"), ("os_family", r"[a-z0-9]+")):
        if field in optional and not (isinstance(optional[field], str) and re.fullmatch(pattern, optional[field])):
            die(f"{key}: {field} is not a plain name")
    if type(optional.get("template_only", False)) is not bool:
        die(f"{key}: template_only is not true or false")
    image.update(OPTIONAL | optional)
    image["template_only"] = str(image["template_only"]).lower()
    print("\t".join("null" if image[field] is None else str(image[field]) for field in [*FIELDS, *OPTIONAL]))
PYTHON
}

# release_images_tsv INCLUDE_NIXOS: image candidates for the stock release.
release_images_tsv() {
    images_tsv | awk -F '\t' -v nixos="$1" '$3 != "nixos" || nixos == "true"'
}

# linux_images_tsv INCLUDE_NIXOS: the stock fixture boots Linux guests; the
# Docker Hub updater uses only Linux registry bases and excludes NixOS too.
linux_images_tsv() {
    release_images_tsv "$1" | awk -F '\t' '$3 != "freebsd"'
}

# stock_release_entry TSV REPOSITORY TAG DIGEST: the published stock metadata.
stock_release_entry() {
    python3 -I -c '
import json, sys
row, repository, tag, digest = sys.argv[1:]
name, version, family, init, stop, _base, display, memory, level, ssh_user, template_only, os_family = row.split("\t")
entry = {"name": name, "version": version, "display_name": display,
         "reference": f"{repository}@{digest}", "digest": digest, "tag": tag,
         "init": init, "ssh_user": ssh_user, "minimum_memory_bytes": int(memory),
         "x86_64_level": int(level)}
if family == "freebsd":
    entry.update(os_family="freebsd", minimum_disk_bytes=2 * 1024**3)
else:
    entry["stop_signal"] = int(stop)
    if family == "nixos":
        entry.update(os_family="nixos", minimum_disk_bytes=4 * 1024**3)
    with open("ssh-key-types") as source:
        if key_types := source.read().split():
            entry["extra_ssh_key_types"] = key_types
if os_family != "-":
    entry["os_family"] = os_family
if template_only == "true":
    entry["template_only"] = True
json.dump(entry, sys.stdout)
' "$@"
}

# verify_public_image DIGEST REFERENCE...: check the exact manifest even
# when the registry's default platform differs from the selected platform.
# The caller sets the optional Skopeo flags in platform.
verify_public_image() {
    local digest=$1 reference shown
    shift
    for reference in "$@"; do
        # shellcheck disable=SC2154 # the sourcing script sets platform
        shown=$(skopeo "${platform[@]}" inspect --no-creds --raw "docker://${reference}" | sha256sum) || return
        [[ "sha256:${shown%% *}" == "$digest" ]] || {
            echo "$reference does not anonymously serve $digest" >&2
            return 1
        }
    done
}

# has_linux_images reads selected TSV lines on standard input.
has_linux_images() {
    awk -F '\t' '$3 != "freebsd" { found=1 } END { exit !found }'
}

# image_tag NAME VERSION: the tag scripts/build.sh gives the image.
image_tag() {
    echo "localhost/ghostrack-images/$1:$2"
}

# select_images [NAME[:VERSION]...]: the lines of images_tsv the arguments
# name (a bare name selects every version of it), all of them without
# arguments; an argument that selects nothing is an error.
select_images() {
    local all line want found
    all=$(images_tsv) || return
    if [[ $# == 0 ]]; then
        echo "${all}"
        return
    fi
    for want in "$@"; do
        found=
        while IFS= read -r line; do
            local name=${line%%$'\t'*} rest=${line#*$'\t'}
            local version=${rest%%$'\t'*}
            if [[ ${want} == "${name}" || ${want} == "${name}:${version}" ]]; then
                echo "${line}"
                found=1
            fi
        done <<< "${all}"
        [[ -n ${found} ]] || { echo "no image ${want} in images.toml" >&2; return 1; }
    done
}

# ssh_key_types_check: which SSH key types the sshd of an image takes for
# root of those that only some images take, as POSIX sh for inside the image
# or an instance of it. Prints `ssh_key_type TYPE` for each it takes, then
# `ssh_key_types measured`; without that line `sshd -T` failed. OpenSSH
# prints the keyword in lower case up to 10.5 and in its usual case since;
# an sshd that does not print it takes none.
# shellcheck disable=SC2016,SC2034 # expanded by the image's shell; the tests use it
ssh_key_types_check='
sshd=$(command -v sshd || echo /usr/sbin/sshd)
if settings=$("${sshd}" -T -C user=root,host=localhost,addr=127.0.0.1 2> /dev/null); then
    accepted=$(echo "${settings}" | awk "tolower(\$1) == \"pubkeyacceptedalgorithms\" { print \$2 }")
    for type in ssh-mldsa44-ed25519; do
        case ",${accepted}," in
            *",${type},"*) echo "ssh_key_type ${type}" ;;
        esac
    done
    echo "ssh_key_types measured"
fi
'

# save_ssh_key_types: prints the types in the lines of ssh_key_types_check
# on standard input, and saves them, one a line, in SSH_KEY_TYPES_FILE when
# it is set, for the image's entry in images.json.
save_ssh_key_types() {
    local types
    types=$(sed -n 's/^ssh_key_type //p')
    echo "  extra SSH key types: ${types:-none}"
    if [[ -n ${SSH_KEY_TYPES_FILE:-} ]]; then
        echo "${types}" > "${SSH_KEY_TYPES_FILE}"
    fi
}
