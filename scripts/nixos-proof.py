#!/usr/bin/env python3
"""Attach NixOS build evidence to the standard image release bytes."""

import argparse
import base64
import binascii
import hashlib
import json
from pathlib import Path
import re
import sys

SLUG = "nixos-26.11"
MAX_PROOF = 24 * 1024
FIELDS = {"slug", "digest", "nixos_version", "system", "public_base", "upstream_revision",
          "lock_base64", "lock_sha256"}


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def build_proof(path, digest):
    with path.open("rb") as file:
        raw = file.read(MAX_PROOF + 1)
    if not 0 < len(raw) <= MAX_PROOF:
        raise ValueError("NixOS proof exceeds its size bound")
    proof = json.loads(raw)
    lock = base64.b64decode(proof["lock_base64"], validate=True)
    if (proof.keys() != FIELDS or proof["slug"] != SLUG or proof["digest"] != digest
            or not re.fullmatch(r"sha256:[0-9a-f]{64}", digest)
            or not all(re.fullmatch(r"[0-9a-f]{40}", proof[key]) for key in ("public_base", "upstream_revision"))
            or not re.fullmatch(r"26\.11\.[0-9A-Za-z.+-]{1,89}", proof["nixos_version"])
            or not re.fullmatch(r"/nix/store/[0-9a-z]{32}-[A-Za-z0-9._+-]{1,188}", proof["system"])
            or not 0 < len(lock) <= 16384 or sha(lock) != proof["lock_sha256"]
            or base64.b64encode(lock).decode() != proof["lock_base64"]):
        raise ValueError("NixOS proof conflicts with the tested image")
    return proof


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--proof", type=Path, required=True)
    parser.add_argument("--digest")
    parser.add_argument("--images", type=Path)
    parser.add_argument("--release")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.digest:
        build_proof(args.proof, args.digest)
        return
    images_raw = args.images.read_bytes()
    images = json.loads(images_raw)["images"]
    entry, = [image for image in images if f"{image['name']}-{image['version']}" == SLUG]
    if "carried_from" in entry or entry["tag"] != "26.11-" + args.release.removeprefix("images-"):
        raise ValueError("this release has no fresh NixOS image")
    digest = entry["digest"]
    if entry["reference"] != f"ghcr.io/ghostrack-io/nixos@{digest}":
        raise ValueError("NixOS reference conflicts with the digest")
    proof = build_proof(args.proof, digest)
    proof.update(release=args.release, images_sha256=sha(images_raw))
    args.output.write_text(json.dumps(proof, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, binascii.Error) as error:
        sys.exit(f"nixos-proof: {error}")
