#!/usr/bin/env python3
"""The optional fields of images.toml, and what images.json says of them."""

import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tests"))
from freebsd_stock import run  # noqa: E402

DIGEST = "sha256:" + "a" * 64
BASE = f"docker.io/library/debian:13@{DIGEST}"
IMAGE = f"""[[image]]
name = "NAME"
version = "13"
display_name = "An image"
family = "debian"
init = "systemd"
stop_signal = 37
base = "{BASE}"
minimum_memory_bytes = 268_435_456
x86_64_level = 1
"""


class ImageFields(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name)

    def rows(self, text):
        (self.work / "images.toml").write_text(text)
        return run("bash", "-euo", "pipefail", "-c", 'repo=$1; . "$2/scripts/lib.sh"; images_tsv',
                   "bash", str(self.work), str(ROOT))

    def entry(self, selected):
        """The images.json entry of an image of the repository's images.toml."""
        (self.work / "ssh-key-types").write_text("")
        name, version = selected.split(":")
        script = '''repo=$1; . "$repo/scripts/lib.sh"; cd "$2"
stock_release_entry "$(select_images "$3")" "ghcr.io/ghostrack-io/$4" "$5" "$6"'''
        result = run("bash", "-euo", "pipefail", "-c", script, "bash", str(ROOT), str(self.work),
                     selected, name, f"{version}-20270102-1", DIGEST)
        self.assertEqual(0, result.returncode, result.stderr)
        return json.loads(result.stdout)

    def test_an_entry_names_only_the_fields_its_image_has(self):
        debian = {
            "name": "debian", "version": "13", "display_name": "Debian 13",
            "reference": f"ghcr.io/ghostrack-io/debian@{DIGEST}", "digest": DIGEST,
            "tag": "13-20270102-1", "init": "systemd", "ssh_user": "root",
            "minimum_memory_bytes": 268435456, "x86_64_level": 1, "stop_signal": 37,
        }
        self.assertEqual(debian, self.entry("debian:13"))
        self.assertEqual(debian | {
            "name": "backup-storage", "display_name": "Backup storage",
            "reference": f"ghcr.io/ghostrack-io/backup-storage@{DIGEST}",
            "ssh_user": "ghostrack-backup", "template_only": True, "os_family": "debian",
        }, self.entry("backup-storage:13"))

    def test_the_fields_are_optional_and_checked(self):
        plain = IMAGE.replace("NAME", "debian")
        result = self.rows(plain)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(["root", "false", "-"], result.stdout.rstrip("\n").split("\t")[-3:])
        for line in ('ssh_user = ""', 'ssh_user = "a b"', "ssh_user = 1", 'template_only = "true"',
                     "template_only = 1", 'os_family = "De bian"', 'os_family = ""', 'other = "x"'):
            with self.subTest(line=line):
                self.assertNotEqual(0, self.rows(plain + line + "\n").returncode)

    def test_a_name_may_hold_single_dashes(self):
        for name, accepted in (("backup-storage", True), ("-a", False), ("a-", False), ("a--b", False), ("a_b", False)):
            with self.subTest(name=name):
                self.assertEqual(accepted, self.rows(IMAGE.replace("NAME", name)).returncode == 0)

    def test_the_stale_base_build_takes_the_level_of_the_entry(self):
        # A podman that keeps the arguments of the build and ends the script.
        podman = self.work / "podman"
        podman.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$PODMAN_ARGUMENTS"\nexit 1\n')
        podman.chmod(0o755)
        arguments = self.work / "arguments"
        result = run("tests/arch-stale-base.sh", PATH=f"{self.work}:{os.environ['PATH']}",
                     PODMAN_ARGUMENTS=str(arguments))
        self.assertTrue(arguments.exists(), result.stderr)
        passed = arguments.read_text().splitlines()
        self.assertEqual("build", passed[0])
        self.assertIn("VERSION=rolling", passed)
        self.assertIn("X86_64_LEVEL=1", passed)


if __name__ == "__main__":
    unittest.main()
