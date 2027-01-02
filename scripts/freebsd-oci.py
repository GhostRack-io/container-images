"""Build and verify a FreeBSD OCI archive without extracting its root."""

import argparse
import gzip
import hashlib
import io
import json
from pathlib import Path
import posixpath
import re
import stat
import tarfile
import zlib

MANIFEST = "application/vnd.oci.image.manifest.v1+json"
CONFIG = "application/vnd.oci.image.config.v1+json"
LAYER = "application/vnd.oci.image.layer.v1.tar+gzip"
ARCHIVE_LIMIT = 128 * 1024 * 1024
JSON_LIMIT = 16 * 1024
PROFILE_LIMIT = 16 * 1024
PROFILE_PATH = "/etc/profile.d/ghostrack-network.sh"
PROFILE_DIRS = {"/etc", "/etc/profile.d"}
DIGEST = r"sha256:[0-9a-f]{64}"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def json_member(archive, member):
    require(member.isfile() and member.size <= JSON_LIMIT, "invalid OCI JSON member")
    with archive.extractfile(member) as source:
        return json.load(source)


def verified_member(archive, members, descriptor, media_type):
    digest = descriptor["digest"]
    require(descriptor["mediaType"] == media_type, f"unexpected OCI media type for {digest}")
    require(isinstance(digest, str) and re.fullmatch(DIGEST, digest),
            "invalid OCI blob digest")
    name = "blobs/" + digest.replace(":", "/")
    require(name in members and members[name].isfile(), f"missing OCI blob {digest}")
    member = members[name]
    require(type(descriptor["size"]) is int and descriptor["size"] == member.size and member.size > 0,
            f"OCI blob size mismatch for {digest}")
    with archive.extractfile(member) as source:
        require("sha256:" + hashlib.file_digest(source, "sha256").hexdigest() == digest,
                f"OCI blob digest mismatch for {digest}")
    return member


def verify_root(archive, layer):
    needed = {"/etc/rc", "/usr/sbin/sshd"} | PROFILE_DIRS
    seen_dirs = set()
    with archive.extractfile(layer) as source, gzip.GzipFile(fileobj=source) as uncompressed:
        with tarfile.open(fileobj=uncompressed, mode="r|") as root:
            for entry in root:
                parts = entry.name.split("/")
                require(not entry.name.startswith("/") and ".." not in parts,
                        f"unsafe FreeBSD root path: {entry.name}")
                path = posixpath.normpath("/" + entry.name)
                require(not posixpath.basename(path).startswith(".wh.")
                        and path != PROFILE_PATH and not path.startswith(PROFILE_PATH + "/"),
                        f"conflicting FreeBSD root path: {path}")
                if path in PROFILE_DIRS:
                    require(entry.isdir() and path not in seen_dirs and (entry.uid, entry.gid) == (0, 0)
                            and not entry.mode & (stat.S_IWGRP | stat.S_IWOTH),
                            f"unsafe FreeBSD profile directory: {path}")
                    seen_dirs.add(path)
                    needed.discard(path)
                require(not path.startswith("/etc/ssh/ssh_host_")
                        and path not in ("/root/.ssh/authorized_keys", "/root/.ssh/authorized_keys2"),
                        f"SSH key material in the FreeBSD root at {path}")
                if entry.isfile():
                    needed.discard(path)
        # Read through the gzip trailer as tar stops at its own end marker.
        while uncompressed.read(64 * 1024):
            pass
    require(not needed, f"missing FreeBSD files: {', '.join(sorted(needed))}")


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def json_bytes(data):
    return json.dumps(data, sort_keys=True, separators=(",", ":")).encode()


def blob_name(descriptor):
    return "blobs/" + descriptor["digest"].replace(":", "/")


def descriptor(data, media_type):
    return {"mediaType": media_type, "digest": digest(data), "size": len(data)}


def write_member(archive, name, source, size):
    info = tarfile.TarInfo(name)
    info.size = size
    archive.addfile(info, source)


def write_bytes(archive, name, body):
    write_member(archive, name, io.BytesIO(body), len(body))


def profile_layer(path):
    with path.open("rb") as source:
        script = source.read(PROFILE_LIMIT + 1)
    require(0 < len(script) <= PROFILE_LIMIT, "invalid FreeBSD login profile size")
    content = io.BytesIO()
    with tarfile.open(fileobj=content, mode="w", format=tarfile.USTAR_FORMAT) as root:
        member = tarfile.TarInfo(PROFILE_PATH.lstrip("/"))
        member.mode = 0o644
        member.uname, member.gname = "root", "wheel"
        member.size = len(script)
        root.addfile(member, io.BytesIO(script))
    raw = content.getvalue()
    compressed = io.BytesIO()
    # A stored block is small here and stable across zlib versions. GzipFile
    # writes a platform-independent header when the filename and time are fixed.
    with gzip.GzipFile(filename="", fileobj=compressed, mode="wb", compresslevel=0, mtime=0) as stream:
        stream.write(raw)
    return digest(raw), compressed.getvalue()


def build(output, archive, index, leaf, manifest, config, base, profile_diff_id, profile):
    config["rootfs"]["diff_ids"].append(profile_diff_id)
    if "history" in config:
        config["history"].append({"created_by": "Install the GhostRack login profile"})
    config_body = json_bytes(config)
    manifest["config"] = descriptor(config_body, CONFIG)
    manifest["layers"].append(descriptor(profile, LAYER))
    manifest_body = json_bytes(manifest)
    index["manifests"] = [{**leaf, **descriptor(manifest_body, MANIFEST)}]
    with tarfile.open(output, "w", format=tarfile.USTAR_FORMAT) as stock:
        for path in ("blobs", "blobs/sha256"):
            directory = tarfile.TarInfo(path)
            directory.type = tarfile.DIRTYPE
            directory.mode = 0o755
            stock.addfile(directory)
        write_bytes(stock, "index.json", json_bytes(index))
        write_bytes(stock, "oci-layout", b'{"imageLayoutVersion":"1.0.0"}')
        with archive.extractfile(base) as source:
            write_member(stock, base.name, source, base.size)
        write_bytes(stock, blob_name(manifest["config"]), config_body)
        write_bytes(stock, blob_name(manifest["layers"][1]), profile)
        write_bytes(stock, blob_name(index["manifests"][0]), manifest_body)
    print(index["manifests"][0]["digest"])


def prepare(path, expected, profile_path, output):
    metadata = path.stat()
    require(stat.S_ISREG(metadata.st_mode) and 0 < metadata.st_size <= ARCHIVE_LIMIT,
            "invalid FreeBSD OCI archive size or type")
    with tarfile.open(path, "r:") as archive:
        entries = archive.getmembers()
        members = {entry.name: entry for entry in entries}
        require(len(entries) == len(members), "duplicate OCI archive members")
        index = json_member(archive, members["index.json"])
        descriptors = index["manifests"]
        require(index["schemaVersion"] == 2 and len(descriptors) == 1 and descriptors[0]["digest"] == expected,
                "unexpected FreeBSD OCI manifest digest")
        leaf = descriptors[0]
        manifest_member = verified_member(archive, members, leaf, MANIFEST)
        manifest = json_member(archive, manifest_member)
        require(manifest["schemaVersion"] == 2, "unexpected OCI manifest version")
        config_member = verified_member(archive, members, manifest["config"], CONFIG)
        config = json_member(archive, config_member)
        require((config["os"], config["architecture"]) == ("freebsd", "amd64"),
                "expected the FreeBSD OCI platform freebsd/amd64")
        layers = manifest["layers"]
        layer_count = 1 if output else 2
        require(len(layers) == layer_count, f"expected {layer_count} FreeBSD OCI layers")
        base = verified_member(archive, members, layers[0], LAYER)
        rootfs = config["rootfs"]
        diff_ids = rootfs["diff_ids"]
        require(rootfs["type"] == "layers" and isinstance(diff_ids, list) and len(diff_ids) == layer_count
                and all(isinstance(diff_id, str) and re.fullmatch(DIGEST, diff_id) for diff_id in diff_ids),
                "unexpected FreeBSD OCI rootfs")
        verify_root(archive, base)
        profile_diff_id, profile = profile_layer(profile_path)
        if output:
            build(output, archive, index, leaf, manifest, config, base, profile_diff_id, profile)
        else:
            # Exact comparison covers the single file, contents, type, mode
            # and ownership as well as the layer encoding.
            verified_member(archive, members, layers[1], LAYER)
            require(diff_ids[1] == profile_diff_id and layers[1] == descriptor(profile, LAYER),
                    "unexpected FreeBSD login profile layer")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("manifest")
    parser.add_argument("profile", type=Path)
    parser.add_argument("--build", type=Path, metavar="OUTPUT")
    args = parser.parse_args()
    try:
        prepare(args.archive, args.manifest, args.profile, args.build)
    except (AttributeError, OSError, EOFError, ValueError, KeyError, TypeError, tarfile.TarError, zlib.error) as error:
        parser.exit(1, f"freebsd-oci.py: {error}\n")


if __name__ == "__main__":
    main()
