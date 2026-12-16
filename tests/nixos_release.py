#!/usr/bin/env python3
"""Exercise how the optional lock proof is bound to the ordinary release."""

import base64
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class Proof(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        work = Path(scratch.name)
        self.proof = work / "nixos-build.json"
        self.images = work / "images.json"
        self.output = work / "nixos-lock.json"
        lock = b'{"exact": "lock bytes"}\n'
        digest = "sha256:" + "a" * 64
        self.build = {
            "slug": "nixos-26.11", "digest": digest, "nixos_version": "26.11.20261215.c0ffee",
            "system": "/nix/store/" + "b" * 32 + "-nixos-system-ghostrack",
            "public_base": "c" * 40, "upstream_revision": "d" * 40,
            "lock_base64": base64.b64encode(lock).decode(), "lock_sha256": hashlib.sha256(lock).hexdigest(),
        }
        self.entries = [
            {"name": "debian", "version": "13", "tag": "13-20261215-1"},
            {"name": "nixos", "version": "26.11", "tag": "26.11-20261215-1", "digest": digest,
             "reference": f"ghcr.io/ghostrack-io/nixos@{digest}"},
        ]

    def assemble(self):
        self.images.write_text(json.dumps({"images": self.entries}, indent=3) + "\n")
        self.proof.write_text(json.dumps(self.build))
        return subprocess.run(
            [sys.executable, "-I", ROOT / "scripts/nixos-proof.py", "--proof", self.proof,
             "--images", self.images, "--release", "images-20261215-1", "--output", self.output],
            capture_output=True, text=True, check=False,
        )

    def test_original_assets_are_preserved(self):
        result = self.assemble()
        self.assertEqual(result.returncode, 0, result.stderr)
        asset = json.loads(self.output.read_bytes())
        self.assertEqual(asset, {**self.build, "release": "images-20261215-1",
                                 "images_sha256": hashlib.sha256(self.images.read_bytes()).hexdigest()})

    def test_absent_or_carried_nixos_does_not_emit_a_proof(self):
        row = self.entries.pop()
        self.assertNotEqual(self.assemble().returncode, 0)
        self.entries.append({**row, "carried_from": "images-20261208-1"})
        self.assertNotEqual(self.assemble().returncode, 0)
        self.assertFalse(self.output.exists())

    def test_bad_lock_or_post_push_digest_does_not_emit_a_proof(self):
        for field in ("lock_sha256", "digest"):
            with self.subTest(field=field):
                old = self.build[field]
                self.build[field] = old[:-1] + "0"
                self.assertNotEqual(self.assemble().returncode, 0)
                self.assertFalse(self.output.exists())
                self.build[field] = old


if __name__ == "__main__":
    unittest.main()
