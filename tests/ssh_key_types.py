#!/usr/bin/env python3
"""How an image's SSH key types get from its sshd into images.json."""

import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tests"))
from freebsd_stock import run, workflow_step  # noqa: E402

MLDSA = "ssh-mldsa44-ed25519"
DIGEST = "sha256:" + "a" * 64


class SshKeyTypes(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name)
        self.path = f"{self.work}:{os.environ['PATH']}"

    def stub(self, tool, shell):
        path = self.work / tool
        path.write_text("#!/bin/sh\n" + shell + "\n")
        path.chmod(0o755)

    def measure(self, line, status=0):
        """The lines of the check for an sshd that prints `line`, and the file saved."""
        self.stub("sshd", f"""[ "$1" = -T ] || exit 9
printf '%s\\n' 'port 22' '{line}' 'hostkeyalgorithms {MLDSA}'
exit {status}""")
        saved = self.work / "types"
        script = '''. "$1/scripts/lib.sh"
lines=$(sh -c "$ssh_key_types_check")
save_ssh_key_types <<< "$lines" >&2
printf %s "$lines"'''
        result = run("bash", "-euo", "pipefail", "-c", script, "bash", str(ROOT),
                     PATH=self.path, SSH_KEY_TYPES_FILE=str(saved))
        self.assertEqual(0, result.returncode, result.stderr)
        return result.stdout.splitlines(), saved.read_text().split()

    def test_the_keyword_is_read_in_either_case_and_names_are_whole(self):
        for line, types in (
            (f"pubkeyacceptedalgorithms ssh-ed25519,{MLDSA},rsa-sha2-512", [MLDSA]),
            (f"PubkeyAcceptedAlgorithms {MLDSA}", [MLDSA]),
            (f"PubkeyAcceptedAlgorithms ssh-ed25519,{MLDSA}-cert,{MLDSA}@openssh.com", []),
            ("pubkeyacceptedalgorithms ssh-ed25519,rsa-sha2-512", []),
            ("permitrootlogin no", []),
        ):
            with self.subTest(line=line):
                lines, saved = self.measure(line)
                self.assertEqual("ssh_key_types measured", lines[-1])
                self.assertEqual(types, saved)

    def test_a_failing_sshd_is_not_measured(self):
        self.assertEqual(([], []), self.measure(f"pubkeyacceptedalgorithms {MLDSA}", status=255))

    def publish(self, image, types):
        """The entry that the publish job writes for `image`."""
        (self.work / "ssh-key-types").write_text("".join(f"{kind}\n" for kind in types))
        self.stub("gh", "echo 0")
        self.stub("skopeo", f"""case "$1 $2 $3" in
    "copy --retry-times 3") [ "$4" != --digestfile ] || printf %s {DIGEST} > "$5" ;;
    "inspect --format "*) echo {DIGEST} ;;
esac""")
        step = workflow_step("Push to GHCR").replace("repo=$PWD\n. scripts/lib.sh\n",
                                                     'repo=$SOURCE_ROOT\n. "$repo/scripts/lib.sh"\n')
        result = run("bash", "-euo", "pipefail", "-c", step, cwd=self.work, PATH=self.path, SELECTED=image,
                     SOURCE_ROOT=str(ROOT), DATE="20261230", NUMBER="1", GITHUB_REPOSITORY="fixtures/stock",
                     REGISTRY_USER="fixture", REGISTRY_TOKEN="fixture")
        self.assertEqual(0, result.returncode, result.stderr)
        return json.loads((self.work / "pushed.json").read_text())

    def test_the_entry_names_the_types_only_when_there_are_any(self):
        self.assertEqual([MLDSA], self.publish("archlinux:rolling", [MLDSA])["extra_ssh_key_types"])
        # The platform compares NixOS's entry whole.
        self.assertNotIn("extra_ssh_key_types", self.publish("debian:13", []))


if __name__ == "__main__":
    unittest.main()
