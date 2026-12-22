import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[1]
CI = (ROOT / ".github/workflows/ci.yml").read_text()
MANIFEST = "application/vnd.oci.image.manifest.v1+json"
CONFIG = "application/vnd.oci.image.config.v1+json"
LAYER = "application/vnd.oci.image.layer.v1.tar+gzip"


def run(*command, cwd=ROOT, **env):
    return subprocess.run(command, cwd=cwd, env={**os.environ, **env},
                          capture_output=True, text=True, check=False)


def workflow_step(name):
    # Run the real workflow command with local inputs and no GitHub calls.
    step = CI.split(f"      - name: {name}\n", 1)[1]
    block = step.split("        run: |\n", 1)[1]
    lines = []
    for line in block.splitlines():
        if line and not line.startswith("          "):
            break
        lines.append(line[10:])
    return "\n".join(lines)


def descriptor(body, media_type):
    return {"mediaType": media_type, "digest": "sha256:" + hashlib.sha256(body).hexdigest(), "size": len(body)}


def json_bytes(data):
    return json.dumps(data).encode()


def write_member(archive, name, contents):
    entry = tarfile.TarInfo(name)
    entry.size = len(contents)
    archive.addfile(entry, io.BytesIO(contents))


def fixture_layer(paths):
    member_bytes = io.BytesIO()
    with tarfile.open(fileobj=member_bytes, mode="w") as root:
        for path in paths:
            write_member(root, path, b"fixture")
    return gzip.compress(member_bytes.getvalue())


class FreeBSDStockTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.work = Path(scratch.name)
        self.archive = self.work / "image.tar"
        self.bin = self.work / "bin"
        self.bin.mkdir()
        self.path = str(self.bin) + os.pathsep + os.environ["PATH"]

    def stub(self, tool, shell):
        path = self.bin / tool
        path.write_text("#!/bin/bash\n" + shell + "\n")
        path.chmod(0o755)

    def assert_success(self, result):
        self.assertEqual(0, result.returncode, result.stderr)
        return result.stdout

    def assert_failure(self, result, reason):
        self.assertNotEqual(0, result.returncode, result.stdout)
        self.assertIn(reason, result.stderr)

    def test_check_and_publish_matrices(self):
        inventory = tomllib.loads((ROOT / "images.toml").read_text())["image"]
        linux = {f"{row['name']}:{row['version']}" for row in inventory if row["family"] not in ("nixos", "freebsd")}
        for publish, nixos, expected in (
            ("false", "", {"freebsd:15.2", "nixos:26.11"}),
            ("true", "true", {"nixos:26.11"}),
            ("true", "false", set()),
            ("true", "", set()),
        ):
            with self.subTest(publish=publish, nixos=nixos):
                output = self.work / "matrix"
                output.write_text("")
                self.assert_success(run("bash", "-euo", "pipefail", "-c", workflow_step("List the images"),
                                        GITHUB_OUTPUT=str(output), PUBLISH=publish, NIXOS_RELEASE=nixos))
                lines = dict(line.split("=", 1) for line in output.read_text().splitlines())
                names = json.loads(lines["images"])
                self.assertCountEqual(linux | expected, names)
                self.assertEqual(publish, lines["publish"])
                self.assertEqual("true" if nixos == "true" else "false", lines["nixos_release"])

    def test_release_ignores_uploaded_freebsd_metadata(self):
        for name, version in (("debian", "13"), ("freebsd", "15.2"), ("nixos", "26.11")):
            file = self.work / "pushed" / name / "pushed.json"
            file.parent.mkdir(parents=True)
            file.write_text(json.dumps({"name": name, "version": version}))
        # Use the inventory of the checked-out repo, with all generated assets in scratch.
        step = workflow_step("Write images.json").replace("repo=$PWD\n. scripts/lib.sh\n",
                                                         'repo=$SOURCE_ROOT\n. "$repo/scripts/lib.sh"\n')
        for nixos, expected in (("true", ["debian", "nixos"]), ("false", ["debian"])):
            with self.subTest(nixos=nixos):
                self.assert_success(run("bash", "-euo", "pipefail", "-c", step, cwd=self.work,
                                        NIXOS_RELEASE=nixos, SOURCE_ROOT=str(ROOT)))
                release = json.loads((self.work / "images.json").read_text())
                self.assertEqual(expected, [entry["name"] for entry in release["images"]])

    def test_freebsd_in_prior_release_does_not_supply_linux_carry(self):
        (self.work / "latest.json").write_text(json.dumps(
            {"images": [{"name": "freebsd", "version": "15.2", "reference": "ignored"}]}))
        self.stub("gh", '''
case "$1 $2" in
    "api repos/"*/git/matching-refs/tags/*) echo 0 ;;
    "api repos/"*/releases/latest) echo images-20261215-1 ;;
    "release download") test -f latest.json ;;
    *) exit 99 ;;
esac''')
        self.stub("skopeo", "exit 99")
        self.assert_success(run("bash", "-euo", "pipefail", "-c", workflow_step("Carry the latest release's image"),
                                cwd=self.work, PATH=self.path, DATE="20261222", NUMBER="1",
                                SELECTED="debian:13", GITHUB_REPOSITORY="fixtures/stock"))
        self.assertFalse((self.work / "pushed.json").exists())

    def make_archive(self, *, operating_system="freebsd", architecture="amd64", layer=None, altered=None):
        if layer is None:
            layer = fixture_layer(("./etc/rc", "usr/sbin/sshd"))
        config = json_bytes({"os": operating_system, "architecture": architecture})
        manifest = json_bytes({"schemaVersion": 2, "config": descriptor(config, CONFIG),
                               "layers": [descriptor(layer, LAYER)]})
        leaf = descriptor(manifest, MANIFEST)
        index = {"schemaVersion": 2, "manifests": [leaf]}
        with tarfile.open(self.archive, "w") as archive:
            write_member(archive, "index.json", json_bytes(index))
            for media_type, blob in ((MANIFEST, manifest), (CONFIG, config), (LAYER, layer)):
                pin = descriptor(blob, media_type)["digest"]
                if altered == (media_type, "size"):
                    blob = blob[:-1]
                if altered == (media_type, "digest"):
                    blob = bytes([blob[0] ^ 1]) + blob[1:]
                write_member(archive, "blobs/" + pin.replace(":", "/"), blob)
        return leaf["digest"]

    def verify(self, pin):
        return run(sys.executable, "-I", ROOT / "scripts/freebsd-oci.py", "--structure", self.archive, pin)

    def test_archive_checksum_before_skopeo_and_preserves_existing_output(self):
        wrong = self.work / "wrong.txz"
        wrong.write_bytes(b"unqualified")
        self.archive.write_bytes(b"previous")
        self.stub("skopeo", 'touch "$TOOL_WAS_CALLED"; exit 99')
        called = self.work / "skopeo-called"
        self.assert_failure(run(ROOT / "scripts/build.sh", "freebsd:15.2", PATH=self.path,
                                FREEBSD_SOURCE_ARCHIVE=str(wrong), FREEBSD_ARTIFACT_DIR=str(self.work),
                                TOOL_WAS_CALLED=str(called)), "source archive SHA-256 mismatch")
        self.assertFalse(called.exists())
        self.assertEqual(b"previous", self.archive.read_bytes())

    def test_manifest_and_actual_blob_sizes_and_digests(self):
        self.assert_success(self.verify(self.make_archive()))
        self.assert_failure(self.verify("sha256:" + "0" * 64), "OCI manifest digest")
        for media_type in (MANIFEST, CONFIG, LAYER):
            for field in ("size", "digest"):
                with self.subTest(media_type=media_type, field=field):
                    self.assert_failure(self.verify(self.make_archive(altered=(media_type, field))),
                                        f"OCI blob {field} mismatch")

    def test_strict_platform(self):
        for os_name, arch in (("linux", "amd64"), ("freebsd", "arm64"), ("FreeBSD", "amd64")):
            with self.subTest(os=os_name, arch=arch):
                self.assert_failure(self.verify(self.make_archive(operating_system=os_name, architecture=arch)),
                                    "expected the FreeBSD OCI platform freebsd/amd64")

    def test_corrupt_gzip_with_matching_descriptor(self):
        blob = bytearray(fixture_layer(("etc/rc", "usr/sbin/sshd")))
        blob[-8] ^= 1  # Corrupt the CRC and compute the descriptors from these exact bytes.
        self.assert_failure(self.verify(self.make_archive(layer=bytes(blob))), "CRC check failed")

    def test_structure_requires_rc_and_sshd_and_rejects_baked_keys(self):
        for missing in ("etc/rc", "usr/sbin/sshd"):
            with self.subTest(missing=missing):
                layer = fixture_layer(path for path in ("etc/rc", "usr/sbin/sshd") if path != missing)
                self.assert_failure(self.verify(self.make_archive(layer=layer)), f"missing FreeBSD files: /{missing}")
        for key in ("etc/ssh/ssh_host_ed25519_key", "./root/.ssh/authorized_keys"):
            with self.subTest(key=key):
                layer = fixture_layer(("etc/rc", "usr/sbin/sshd", key))
                self.assert_failure(self.verify(self.make_archive(layer=layer)), "SSH key material")

    def test_freebsd_refuses_linux_check_paths(self):
        self.assert_failure(run(ROOT / "tests/structure.sh", "freebsd:15.2", STRUCTURE_IMAGE="linux:fixture"),
                            "without STRUCTURE_IMAGE")
        for selection in (("freebsd",), ("debian:13", "freebsd:15.2"), ("freebsd:15.2", "debian:13")):
            with self.subTest(selection=selection):
                self.assert_failure(run(ROOT / "tests/boot.sh", "--kernel", self.work, *selection),
                                    "FreeBSD needs the FreeBSD appliance proof")


if __name__ == "__main__":
    unittest.main()
