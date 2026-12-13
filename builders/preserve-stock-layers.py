#!/usr/bin/env python3
"""Use the original stock blobs in a derived OCI layout."""

import hashlib
import json
import shutil
import sys
from pathlib import Path


def read_json(path):
    return json.loads(path.read_bytes())


def encode_json(value):
    return json.dumps(value, separators=(",", ":")).encode()


def blob_path(layout, descriptor):
    algorithm, digest = descriptor["digest"].split(":")
    return layout / "blobs" / algorithm / digest


def read_layout(layout):
    (descriptor,) = read_json(layout / "index.json")["manifests"]
    manifest = read_json(blob_path(layout, descriptor))
    config = read_json(blob_path(layout, manifest["config"]))
    return manifest, config, descriptor


def write_blob(layout, value, media_type):
    data = encode_json(value)
    descriptor = {
        "mediaType": media_type,
        "digest": f"sha256:{hashlib.sha256(data).hexdigest()}",
        "size": len(data),
    }
    blob_path(layout, descriptor).write_bytes(data)
    return descriptor


def copy_blob(source, output, descriptor):
    src = blob_path(source, descriptor)
    dst = blob_path(output, descriptor)
    if src.stat().st_size != descriptor["size"]:
        raise ValueError(f"OCI blob size mismatch: {src}")
    with src.open("rb") as blob:
        if hashlib.file_digest(blob, "sha256").hexdigest() != dst.name:
            raise ValueError(f"OCI blob digest mismatch: {src}")
    shutil.copyfile(src, dst)


def export(stock, built, output, reference):
    base_manifest, base_config, base_descriptor = read_layout(stock)
    built_manifest, built_config, _ = read_layout(built)
    if reference.rsplit("@", 1)[-1] != base_descriptor["digest"]:
        raise ValueError("stock layout manifest changed from the pinned digest")

    base_layers = base_manifest["layers"]
    base_diff_ids = base_config["rootfs"]["diff_ids"]
    built_diff_ids = built_config["rootfs"]["diff_ids"]
    if (
        len(base_layers) != len(base_diff_ids)
        or len(built_diff_ids) != len(base_diff_ids) + 1
        or built_diff_ids[:-1] != base_diff_ids
        or len(built_manifest["layers"]) != len(built_diff_ids)
    ):
        raise ValueError("builder must add one layer above the unchanged stock root filesystem")

    # Podman can recompress inherited layers during export. Keep the stock
    # descriptors and files, and take only its new layer. The uncompressed
    # layer IDs still identify exactly the same root filesystem.
    payload = built_manifest["layers"][-1]
    manifest = base_manifest.copy()
    manifest["layers"] = [*base_layers, payload]
    manifest.setdefault("annotations", {}).update({
        "org.opencontainers.image.base.name": reference.split("@")[0],
        "org.opencontainers.image.base.digest": base_descriptor["digest"],
    })
    base_config["rootfs"]["diff_ids"] = built_diff_ids
    base_config["history"].append(built_config["history"][-1])

    (output / "blobs" / "sha256").mkdir(parents=True)
    shutil.copyfile(stock / "oci-layout", output / "oci-layout")
    for layer in base_layers:
        copy_blob(stock, output, layer)
    copy_blob(built, output, payload)
    manifest["config"] = write_blob(output, base_config, base_manifest["config"]["mediaType"])
    descriptor = write_blob(output, manifest, base_descriptor["mediaType"])
    descriptor["annotations"] = {"org.opencontainers.image.ref.name": "builder"}
    (output / "index.json").write_bytes(
        encode_json({"schemaVersion": 2, "manifests": [descriptor]})
    )
    print(json.dumps({
        "stock_digest": base_descriptor["digest"],
        "derived_digest": descriptor["digest"],
        "architecture": base_config["architecture"],
        "additional_compressed_bytes": payload["size"],
    }))


if __name__ == "__main__":
    stock, built, output = map(Path, sys.argv[1:4])
    export(stock, built, output, sys.argv[4])
