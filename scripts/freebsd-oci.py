"""Verify the pinned FreeBSD OCI archive without extracting its files."""

import argparse
import gzip
import hashlib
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
    require(isinstance(digest, str) and re.fullmatch(r"sha256:[0-9a-f]{64}", digest),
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
    needed = {"/etc/rc", "/usr/sbin/sshd"}
    with archive.extractfile(layer) as source, gzip.GzipFile(fileobj=source) as uncompressed:
        with tarfile.open(fileobj=uncompressed, mode="r|") as root:
            for entry in root:
                path = posixpath.normpath("/" + entry.name.lstrip("/"))
                require(not path.startswith("/etc/ssh/ssh_host_")
                        and path not in ("/root/.ssh/authorized_keys", "/root/.ssh/authorized_keys2"),
                        f"SSH key material in the FreeBSD root at {path}")
                if entry.isfile():
                    needed.discard(path)
        # Read through the gzip trailer as tar stops at its own end marker.
        while uncompressed.read(64 * 1024):
            pass
    require(not needed, f"missing FreeBSD files: {', '.join(sorted(needed))}")


def verify(path, expected, structure):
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
        manifest_member = verified_member(archive, members, descriptors[0], MANIFEST)
        manifest = json_member(archive, manifest_member)
        require(manifest["schemaVersion"] == 2, "unexpected OCI manifest version")
        config_member = verified_member(archive, members, manifest["config"], CONFIG)
        config = json_member(archive, config_member)
        require((config["os"], config["architecture"]) == ("freebsd", "amd64"),
                "expected the FreeBSD OCI platform freebsd/amd64")
        require(len(manifest["layers"]) == 1, "expected a single FreeBSD OCI layer")
        layer = verified_member(archive, members, manifest["layers"][0], LAYER)
        if structure:
            verify_root(archive, layer)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("manifest")
    parser.add_argument("--structure", action="store_true")
    args = parser.parse_args()
    try:
        verify(args.archive, args.manifest, args.structure)
    except (OSError, EOFError, ValueError, KeyError, TypeError, tarfile.TarError, zlib.error) as error:
        parser.exit(1, f"freebsd-oci.py: {error}\n")


if __name__ == "__main__":
    main()
