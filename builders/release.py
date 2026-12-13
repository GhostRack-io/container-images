#!/usr/bin/env python3
"""The native builder images' inputs, checks and release file.

  release.py kernel-identity DIR
  release.py stock-inputs --slugs SLUGS_JSON --release TAG --snapshot FILE -- IMAGES_JSON [SLUG...]
  release.py verify --slugs SLUGS_JSON DIR SLUG
  release.py publish --native-dir DIR --slugs SLUGS_JSON EXPECTED...
  release.py write --native-dir DIR --slugs SLUGS_JSON --output FILE EXPECTED...
  release.py check --release TAG --images IMAGES_JSON BUILDER_IMAGES_JSON

EXPECTED is --expected-stock-release TAG --expected-stock-sha256 HEX
--expected-kernel-identity JSON: every bake must have used them. publish
pushes each bake to ghcr.io/ghostrack-io/custom-builder under the
registry login skopeo has; write writes builder-images.json, the bakes
present in DIR (a non-empty subset of the lineup) in slug order. check
is the release's last look at builder-images.json before it attaches it:
of this tag and these images.json bytes, and every reference served
anonymously by its digest.
"""

import argparse
import datetime
import hashlib
import json
import os
import re
import stat
import struct
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

STOCK_REGISTRY = "ghcr.io/ghostrack-io"
BUILDER_REPOSITORY = f"{STOCK_REGISTRY}/custom-builder"
MANIFEST_TYPE = "application/vnd.oci.image.manifest.v1+json"
CONFIG_TYPE = "application/vnd.oci.image.config.v1+json"
PLATFORM = {"os": "linux", "architecture": "amd64"}
SMOKE_MEMORY_MIB = 2496
# The CPU model a builder's smoke boots run on, per x86-64 level: the levels
# the platform takes builders of.
SMOKE_CPU = {1: "kvm64", 2: "Nehalem"}
MAX_METADATA = 1024**2
CHUNK = 1024**2
HEX = re.compile(r"[0-9a-f]{64}")
STOCK_TAG = re.compile(r"images-([0-9]{8})-([0-9]{1,4})")
SLUG = re.compile(r"[a-z0-9][a-z0-9.-]{0,63}")
KERNEL_RELEASE = re.compile(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?-gh[0-9]+")
KERNEL_UNAME = re.compile(r"[A-Za-z0-9._+-]{1,64}")
# The platform's refresh reads at most this much of builder-images.json.
MAX_RELEASE_FILE = 64 * 1024
# An anonymous read is tried READ_ATTEMPTS times, each attempt bounded and
# each retry waiting READ_DELAY seconds longer, so that a registry's passing
# error or stall does not cost a release. The runners' skopeo (1.13) retries
# network errors only (--retry-times): not a registry's 5xx answer, and no
# stalled read.
READ_ATTEMPTS = 3
READ_TIMEOUT = 60
READ_DELAY = 10


class ReleaseError(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise ReleaseError(message)


def field(obj, key, expected_type):
    value = obj.get(key) if isinstance(obj, dict) else None
    require(type(value) is expected_type, f"missing or invalid {key}")
    return value


def exact_fields(obj, expected):
    for key, value in expected.items():
        require(field(obj, key, type(value)) == value, f"unexpected {key}")


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"duplicate JSON key {key}")
        result[key] = value
    return result


def parse_json(data):
    value = json.loads(data, object_pairs_hook=unique_object)
    require(isinstance(value, dict), "expected a JSON object")
    return value


def regular_file(path):
    require(stat.S_ISREG(path.lstat().st_mode), f"expected a regular file at {path}")
    return path


def directory(path):
    require(stat.S_ISDIR(path.lstat().st_mode), f"expected a directory at {path}")
    return path


def read_small(path):
    with regular_file(path).open("rb") as file:
        data = file.read(MAX_METADATA + 1)
    require(len(data) <= MAX_METADATA, f"metadata exceeds {MAX_METADATA} bytes at {path}")
    return data


def read_json(path):
    return parse_json(read_small(path))


def validate_label(value, pattern):
    match = pattern.fullmatch(value)
    require(match and not match[2].startswith("0"), f"invalid release label {value}")
    try:
        datetime.datetime.strptime(match[1], "%Y%m%d")
    except ValueError as error:
        raise ReleaseError(f"invalid release label {value}") from error
    return value


def hex_hash(value):
    require(isinstance(value, str) and HEX.fullmatch(value), f"invalid SHA-256: {value}")
    return value


def digest_hex(value):
    require(isinstance(value, str) and value.startswith("sha256:"), f"invalid OCI digest: {value}")
    return hex_hash(value[7:])


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def read_slugs(path):
    """The lineup: {slug: {"name", "version"}}, as the platform serves it."""
    lineup = field(read_json(path), "images", dict)
    require(lineup, "the lineup names no slug")
    identities = set()
    for slug, entry in lineup.items():
        require(SLUG.fullmatch(slug), f"invalid slug {slug}")
        identity = (field(entry, "name", str), field(entry, "version", str))
        require(len(entry) == 2, f"unexpected fields for slug {slug}")
        require(identity not in identities, f"two slugs name {identity[0]}:{identity[1]}")
        identities.add(identity)
    return lineup


def validate_kernel_identity(identity):
    require(KERNEL_RELEASE.fullmatch(field(identity, "kernel_release", str)), "invalid kernel release")
    require(KERNEL_UNAME.fullmatch(field(identity, "kernel", str)), "invalid running kernel version")
    hex_hash(field(identity, "boot_sha256", str))
    require(len(identity) == 3, "unexpected kernel identity fields")
    return identity


def kernel_identity(path):
    info = read_json(path / "build-info.json")
    with regular_file(path / "bzImage").open("rb") as bzimage:
        # The x86 boot protocol points to the version string relative to
        # offset 0x200. Its first token is the kernel's UTS release.
        bzimage.seek(0x1f1)
        header = bzimage.read(0x21)
        require(len(header) == 0x21 and header[0x11:0x15] == b"HdrS", "invalid x86 kernel boot header")
        offset = 0x200 + struct.unpack_from("<H", header, 0x1d)[0]
        setup_end = (1 + (header[0] or 4)) * 512
        require(0x212 <= offset < setup_end, "invalid x86 kernel version offset")
        bzimage.seek(offset)
        version, end, _ = bzimage.read(min(setup_end - offset, 512)).partition(b"\0")
        require(end and version, "missing x86 kernel version")
        uname = version.split(b" ", 1)[0].decode("ascii")
        bzimage.seek(0)
        image_digest = hashlib.file_digest(bzimage, "sha256").digest()
    with regular_file(path / "initramfs.cpio.zst").open("rb") as initramfs:
        initramfs_digest = hashlib.file_digest(initramfs, "sha256").digest()
    return validate_kernel_identity({"kernel_release": field(info, "release", str), "kernel": uname,
                                     "boot_sha256": sha256(image_digest + initramfs_digest)})


def stock_repository(name):
    return f"{STOCK_REGISTRY}/{name}"


def validate_platform(obj, level):
    exact_fields(obj, PLATFORM)
    require(obj.get("variant", "") in ("", "v1", f"v{level}"),
            "unsupported amd64 platform variant")


def select_stock(lineup, data, release, slugs):
    """The bases of `slugs` in a release's images.json bytes `data`: each
    one's entry, checked; level and memory as the entry gives them."""
    validate_label(release, STOCK_TAG)
    asset = parse_json(data)
    if "release" in asset:
        exact_fields(asset, {"release": release})
    entries = field(asset, "images", list)
    build = release.removeprefix("images-")
    selected = {}
    for slug in slugs:
        require(slug in lineup, f"{slug} is not in the lineup")
        name, version = lineup[slug]["name"], lineup[slug]["version"]
        matches = [entry for entry in entries
                   if isinstance(entry, dict) and (entry.get("name"), entry.get("version")) == (name, version)]
        require(matches, f"missing stock base for {slug}")
        require(len(matches) == 1, f"duplicate stock entry for {slug}")
        (entry,) = matches
        try:
            digest = field(entry, "digest", str)
            digest_hex(digest)
            level = field(entry, "x86_64_level", int)
            require(level in SMOKE_CPU, f"x86-64 level {level} cannot be smoke-tested")
            memory = field(entry, "minimum_memory_bytes", int)
            require(0 < memory <= 2**63 - 1, "invalid minimum_memory_bytes")
            exact_fields(entry, {
                "reference": f"{stock_repository(name)}@{digest}",
                "tag": f"{version}-{build}",
                "init": "systemd",
                "stop_signal": 37,
                "ssh_user": "root",
            })
            if "platform" in entry:
                validate_platform(field(entry, "platform", dict), level)
            if "os" in entry or "architecture" in entry:
                validate_platform(entry, level)
            floor = entry.get("minimum_disk_bytes")
            require(floor is None or type(floor) is int and 0 < floor <= 2**63 - 1, "invalid disk floor")
        except ReleaseError as error:
            raise ReleaseError(f"stock base for {slug}: {error}") from error
        selected[slug] = {"name": name, "version": version, "digest": digest, "reference": entry["reference"],
                          "x86_64_level": level, "minimum_memory_bytes": memory,
                          "minimum_disk_bytes": floor or 0}
    return selected


def stock_inputs(lineup, path, release, slugs, *, snapshot=None):
    data = read_small(path)
    selected = select_stock(lineup, data, release, slugs or sorted(lineup))
    if snapshot is not None:
        snapshot.write_bytes(data)
    return {"release": release, "asset_sha256": sha256(data), "images": selected}


def checked_stream(file, size, digest, description):
    hasher = hashlib.sha256()
    total = 0
    while chunk := file.read(CHUNK):
        total += len(chunk)
        require(total <= size, f"size mismatch for {description}")
        hasher.update(chunk)
    require(total == size, f"size mismatch for {description}")
    require(hasher.hexdigest() == digest, f"SHA-256 mismatch for {description}")


def verify_blob(blobs, descriptor, *, metadata=False):
    digest = digest_hex(field(descriptor, "digest", str))
    size = field(descriptor, "size", int)
    path = regular_file(blobs / digest)
    require(size > 0 and path.stat().st_size == size, f"size mismatch for OCI blob {digest}")
    if metadata:
        data = read_small(path)
        require(sha256(data) == digest, f"SHA-256 mismatch for OCI blob {digest}")
        return data
    with path.open("rb") as file:
        checked_stream(file, size, digest, f"OCI blob {digest}")
    return None


@dataclass
class NativeImage:
    blobs: Path
    payloads: tuple[str, ...]
    manifest: bytes
    metadata: dict
    boot_sha256: str


def version_fields(obj, keys):
    versions = {key: field(obj, key, str) for key in keys}
    require(all(value.strip() and len(value) <= 512 for value in versions.values()),
            "missing or invalid tool versions")
    return versions


def bake_log(path, marker):
    lines = read_small(path).splitlines()
    require(marker in lines, f"missing successful smoke result in {path}")


def verify_native(root, slug, lineup):
    """The bake of `slug` in `root`, checked against the stock snapshot it
    was baked on (its stock-images.json): its builder-images.json entry."""
    require(slug in lineup, f"{slug} is not in the lineup")
    image = directory(root / slug)
    evidence = read_json(image / "manifest.json")
    release = validate_label(field(evidence, "stock_release", str), STOCK_TAG)
    asset_hash = hex_hash(field(evidence, "stock_asset_sha256", str))
    data = read_small(image / "stock-images.json")
    require(sha256(data) == asset_hash, f"stock asset SHA-256 mismatch at {image / 'stock-images.json'}")
    pin = select_stock(lineup, data, release, [slug])[slug]
    stock, level, memory = pin["digest"], pin["x86_64_level"], pin["minimum_memory_bytes"]
    repository = stock_repository(pin["name"])
    rpm = slug == "rocky-9"
    exact_fields(evidence, {
        "image": slug,
        "architecture": "amd64",
        "oci_layout": "oci",
        "oci_ref": "builder",
        "stock_digest": stock,
        "stock_reference": f"{repository}@{stock}",
        "x86_64_level": level,
        "stock_minimum_memory_bytes": memory,
        "test_memory_mib": SMOKE_MEMORY_MIB,
        "test_cpu": SMOKE_CPU[level],
        "successful_fresh_boots": 2,
        "rpm_installed_on_stock": rpm,
    })
    logs = directory(image / "logs")
    bake_log(logs / "first.log", b"Native smoke passed")
    bake_log(logs / "second.log", b"Fresh guest has no prior smoke state")
    kernel = version_fields(evidence, ("kernel", "kernel_release"))
    boot_hash = field(evidence, "boot_sha256", str)
    validate_kernel_identity({**kernel, "boot_sha256": boot_hash})
    marker = f"Running kernel: {kernel['kernel']}".encode("ascii")
    bake_log(logs / "first.log", marker)
    bake_log(logs / "second.log", marker)
    if rpm:
        bake_log(logs / "stock-rpm.log", b"Native RPM installed and ran on the clean matching stock guest")
        bake_log(logs / "stock-rpm.log", marker)
        require(regular_file(image / "fixture.rpm").stat().st_size > 0, "empty Rocky smoke RPM")

    layout = directory(image / "oci")
    exact_fields(read_json(layout / "oci-layout"), {"imageLayoutVersion": "1.0.0"})
    index = read_json(layout / "index.json")
    exact_fields(index, {"schemaVersion": 2})
    manifests = field(index, "manifests", list)
    require(len(manifests) == 1, "expected one OCI image manifest")
    (descriptor,) = manifests
    digest = field(evidence, "derived_digest", str)
    exact_fields(descriptor, {"mediaType": MANIFEST_TYPE, "digest": digest})
    exact_fields(field(descriptor, "annotations", dict), {"org.opencontainers.image.ref.name": "builder"})
    if "platform" in descriptor:
        validate_platform(field(descriptor, "platform", dict), level)
    blobs = directory(directory(layout / "blobs") / "sha256")
    raw = verify_blob(blobs, descriptor, metadata=True)
    manifest = parse_json(raw)
    exact_fields(manifest, {"schemaVersion": 2, "mediaType": MANIFEST_TYPE})
    exact_fields(field(manifest, "annotations", dict), {
        "org.opencontainers.image.base.name": repository,
        "org.opencontainers.image.base.digest": stock,
    })
    config_descriptor = field(manifest, "config", dict)
    exact_fields(config_descriptor, {"mediaType": CONFIG_TYPE})
    config = parse_json(verify_blob(blobs, config_descriptor, metadata=True))
    validate_platform(config, level)
    runtime = field(config, "config", dict)
    exact_fields(runtime, {"Cmd": ["/sbin/init"], "StopSignal": "SIGRTMIN+3"})
    require(runtime.get("User", "") in ("", "root", "0"), "OCI image does not start as root")
    exact_fields(field(runtime, "Labels", dict), {
        "io.ghostrack.init-system": "systemd",
        "io.ghostrack.ssh-user": "root",
        "io.ghostrack.minimum-memory-bytes": str(memory),
        "io.ghostrack.x86-64-level": str(level),
    })
    layers = field(manifest, "layers", list)
    require(len(layers) >= 2, "OCI image is missing stock or builder layers")
    rootfs = field(config, "rootfs", dict)
    exact_fields(rootfs, {"type": "layers"})
    diff_ids = field(rootfs, "diff_ids", list)
    require(len(diff_ids) == len(layers), "OCI layer count does not match rootfs")
    for diff_id in diff_ids:
        require(isinstance(diff_id, str), "invalid OCI rootfs layer digest")
        digest_hex(diff_id)
    exact_fields(evidence, {"additional_compressed_bytes": field(layers[-1], "size", int)})
    for layer in layers:
        verify_blob(blobs, layer)
    payloads = tuple(digest_hex(blob["digest"]) for blob in (config_descriptor, *layers))

    metadata = {
        "slug": slug,
        "reference": f"{BUILDER_REPOSITORY}@{digest}",
        "digest": digest,
        "platform": PLATFORM,
        "stock_release": release,
        "stock_asset_sha256": asset_hash,
        "stock_reference": evidence["stock_reference"],
        "stock_digest": stock,
        "stock_minimum_memory_bytes": memory,
        "stock_minimum_disk_bytes": pin["minimum_disk_bytes"],
        "x86_64_level": level,
        "tools": version_fields(evidence, ("glibc", "gcc", "g++")),
        "kernel": kernel,
        "smoke": {
            "result": "passed",
            "successful_fresh_boots": 2,
            "rpm_installed_on_stock": rpm,
            "memory_mib": SMOKE_MEMORY_MIB,
            "cpu": evidence["test_cpu"],
        },
    }
    return NativeImage(blobs.absolute(), payloads, raw, metadata, boot_hash)


def present_slugs(root, lineup):
    """The slugs baked in `root`: every entry but a bake's hidden staging
    directory must be one, and there is at least one."""
    directory(root)
    slugs = sorted(entry.name for entry in root.iterdir() if not entry.name.startswith("."))
    for slug in slugs:
        require(slug in lineup, f"{slug} is not in the lineup")
    require(slugs, f"no native bake in {root}")
    return slugs


def verified_bakes(args):
    """Every bake of the native directory, verified and bound to the
    expected stock release, asset and kernel."""
    lineup = read_slugs(args.slugs)
    expected = (validate_label(args.expected_stock_release, STOCK_TAG), hex_hash(args.expected_stock_sha256))
    native = []
    for slug in present_slugs(args.native_dir, lineup):
        try:
            image = verify_native(args.native_dir, slug, lineup)
            identity = {**image.metadata["kernel"], "boot_sha256": image.boot_sha256}
            require(identity == args.expected_kernel_identity,
                    "baked on another kernel than the expected one")
            require((image.metadata["stock_release"], image.metadata["stock_asset_sha256"]) == expected,
                    "baked on another stock release or asset than the expected one")
        except (ValueError, OSError) as error:
            raise ReleaseError(f"{slug}: {error}") from error
        native.append(image)
    require(len({(image.metadata["stock_release"], image.metadata["stock_asset_sha256"])
                 for image in native}) == 1, "native bakes use mixed stock releases")
    require(len({json.dumps({**image.metadata["kernel"], "boot_sha256": image.boot_sha256}, sort_keys=True)
                 for image in native}) == 1, "native bakes use mixed kernels")
    return native


def skopeo(*args, timeout=1800):
    return subprocess.run(["skopeo", *args], stdin=subprocess.DEVNULL, capture_output=True,
                          timeout=timeout, check=False)


def skopeo_error(result):
    return result.stderr.decode(errors="replace").strip() or f"exit status {result.returncode}"


def inspect_tag(tag, *, allow_missing=False):
    result = skopeo("inspect", "--raw", f"docker://{tag}")
    if result.returncode == 0:
        return result.stdout
    detail = skopeo_error(result)
    # containers/image reports known registry errors as name/message pairs.
    # Unknown repositories may be authorization failures on GHCR.
    if allow_missing and re.search(r": manifest unknown(?:: [^\n\r\"]+)?\"?\s*$", detail, re.I):
        return None
    raise ReleaseError(f"inspect {tag}: {detail}")


def read_anonymously(reference):
    """The manifest bytes `reference` serves without credentials, as a
    renter's host pulls it."""
    for attempt in range(1, READ_ATTEMPTS + 1):
        if attempt > 1:
            time.sleep(READ_DELAY * (attempt - 1))
        try:
            result = skopeo("inspect", "--raw", "--no-creds", f"docker://{reference}", timeout=READ_TIMEOUT)
        except subprocess.TimeoutExpired:
            detail = f"no answer in {READ_TIMEOUT} s"
            continue
        if result.returncode == 0:
            return result.stdout
        detail = skopeo_error(result)
    raise ReleaseError(f"read {reference} anonymously ({READ_ATTEMPTS} attempts): {detail}")


def publish_native(image):
    """Push a verified bake as custom-builder:sha256-<hex>, once, and read
    it back anonymously by digest."""
    reference = image.metadata["reference"]
    digest = image.metadata["digest"]
    tag = f"{BUILDER_REPOSITORY}:sha256-{digest_hex(digest)}"
    raw = inspect_tag(tag, allow_missing=True)
    if raw is None:
        # Skopeo reopens the index by name. Keep its manifest selection private
        # and point only the digest-checked config and layer entries at the bake.
        with tempfile.TemporaryDirectory(prefix="ghostrack-renter-oci-") as scratch:
            layout = Path(scratch)
            blobs = layout / "blobs" / "sha256"
            blobs.mkdir(parents=True)
            for name in set(image.payloads):
                (blobs / name).symlink_to(image.blobs / name)
            (blobs / digest_hex(digest)).write_bytes(image.manifest)
            (layout / "oci-layout").write_text('{"imageLayoutVersion":"1.0.0"}\n')
            (layout / "index.json").write_text(json.dumps({
                "schemaVersion": 2,
                "manifests": [{
                    "mediaType": MANIFEST_TYPE,
                    "digest": digest,
                    "size": len(image.manifest),
                    "annotations": {"org.opencontainers.image.ref.name": "builder"},
                }],
            }))
            result = skopeo("copy", "--retry-times", "3", "--preserve-digests",
                            f"oci:{layout}:builder", f"docker://{tag}")
        require(result.returncode == 0, f"copy {tag}: {skopeo_error(result)}")
        raw = inspect_tag(tag)
    require(raw == image.manifest, f"retention tag {tag} serves another manifest")
    require(read_anonymously(reference) == image.manifest,
            f"anonymous reference {reference} serves another manifest")


def check_release(path, images, tag):
    """The number of builder images in `path`, a builder-images.json of
    the release `tag` and its `images` file, each reference read back
    anonymously by its digest."""
    with regular_file(path).open("rb") as file:
        data = file.read(MAX_RELEASE_FILE + 1)
    require(len(data) <= MAX_RELEASE_FILE, f"{path.name} is over {MAX_RELEASE_FILE // 1024} KiB")
    document = parse_json(data)
    require(document.get("stock_release") == tag, f"{path.name} is not of {tag}")
    require(document.get("stock_asset_sha256") == sha256(regular_file(images).read_bytes()),
            f"{path.name} is not of this {images.name}")
    native = field(document, "native", list)
    require(native, f"{path.name} lists no builder image")
    for entry in native:
        digest = field(entry, "digest", str)
        digest_hex(digest)
        reference = field(entry, "reference", str)
        require(reference == f"{BUILDER_REPOSITORY}@{digest}", f"{reference} is not custom-builder@{digest}")
        served = f"sha256:{sha256(read_anonymously(reference))}"
        require(served == digest, f"{reference} serves {served}")
    return len(native)


def write_release(path, release):
    # Keep readers from observing a partly written JSON file.
    directory(path.parent)
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", encoding="utf-8",
                                     prefix=f".{path.name}.", delete=False) as file:
        temporary = Path(file.name)
        try:
            json.dump(release, file, indent=2, sort_keys=True)
            file.write("\n")
            file.flush()
            os.fsync(file.fileno())
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def handoff(native):
    ((stock_release, stock_asset_sha256),) = {(image.metadata["stock_release"], image.metadata["stock_asset_sha256"])
                                              for image in native}
    return {
        "schema": 1,
        "mode": "published",
        "stock_release": stock_release,
        "stock_asset_sha256": stock_asset_sha256,
        "native": [image.metadata for image in sorted(native, key=lambda image: image.metadata["slug"])],
    }


def bakes_parser(name, description, subparsers):
    parser = subparsers.add_parser(name, description=description)
    parser.add_argument("--native-dir", type=Path, required=True, help="the bakes, one directory per slug")
    parser.add_argument("--slugs", type=Path, required=True, help="the lineup")
    parser.add_argument("--expected-stock-release", required=True, help="the stock tag every bake must use")
    parser.add_argument("--expected-stock-sha256", required=True, help="that release's images.json SHA-256")
    parser.add_argument("--expected-kernel-identity", required=True,
                        help="the kernel every bake must have booted (kernel-identity)")
    return parser


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    subparsers = parser.add_subparsers(dest="command", required=True)
    identity = subparsers.add_parser("kernel-identity", description="The boot identity of a verified kernel.")
    identity.add_argument("directory", type=Path)
    inputs = subparsers.add_parser("stock-inputs", description="The stock bases of the slugs named (all without).")
    inputs.add_argument("--slugs", type=Path, required=True, help="the lineup")
    inputs.add_argument("--release", required=True, help="the stock release's tag")
    inputs.add_argument("--snapshot", type=Path, required=True, help="save the exact verified asset here")
    inputs.add_argument("images", type=Path, help="the release's images.json")
    inputs.add_argument("slug", nargs="*")
    verify = subparsers.add_parser("verify", description="Verify one bake.")
    verify.add_argument("--slugs", type=Path, required=True, help="the lineup")
    verify.add_argument("directory", type=Path)
    verify.add_argument("slug")
    bakes_parser("publish", "Push every bake to the builder repository.", subparsers)
    write = bakes_parser("write", "Write builder-images.json for every bake.", subparsers)
    write.add_argument("--output", type=Path, required=True, help="builder-images.json")
    check = subparsers.add_parser("check", description="Check builder-images.json before a release attaches it.")
    check.add_argument("--release", required=True, help="the release's tag")
    check.add_argument("--images", type=Path, required=True, help="the images.json it releases")
    check.add_argument("file", type=Path, help="builder-images.json")
    args = parser.parse_args(sys.argv[1:] if argv is None else argv)
    try:
        if args.command == "kernel-identity":
            print(json.dumps(kernel_identity(args.directory), sort_keys=True))
        elif args.command == "stock-inputs":
            selected = stock_inputs(read_slugs(args.slugs), args.images, args.release, args.slug,
                                    snapshot=args.snapshot)
            print(json.dumps(selected, sort_keys=True))
        elif args.command == "verify":
            verify_native(args.directory, args.slug, read_slugs(args.slugs))
            print(f"{args.slug} verified")
        elif args.command == "check":
            count = check_release(args.file, args.images, args.release)
            print(f"{args.file.name}: {count} builder images, each served by its digest")
        else:
            args.expected_kernel_identity = validate_kernel_identity(parse_json(args.expected_kernel_identity))
            native = verified_bakes(args)
            if args.command == "publish":
                for image in native:
                    try:
                        publish_native(image)
                    except (ValueError, OSError, subprocess.SubprocessError) as error:
                        raise ReleaseError(f"{image.metadata['slug']}: {error}") from error
                    print(f"{image.metadata['slug']} published as {image.metadata['reference']}")
            else:
                write_release(args.output, handoff(native))
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        parser.exit(1, f"release.py {args.command}: {error}\n")


if __name__ == "__main__":
    main()
