import base64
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
        (self.work / "scripts").symlink_to(ROOT / "scripts", target_is_directory=True)
        (self.work / "images.toml").write_bytes((ROOT / "images.toml").read_bytes())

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
            ("true", "true", {"freebsd:15.2", "nixos:26.11"}),
            ("true", "false", {"freebsd:15.2"}),
            ("true", "", {"freebsd:15.2"}),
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
        for selector, expected in (("true", linux | {"nixos:26.11"}), ("false", linux)):
            result = run("bash", "-euo", "pipefail", "-c", f'repo=$PWD; . scripts/lib.sh; linux_images_tsv {selector}')
            self.assertCountEqual(expected, (":".join(line.split("\t")[:2])
                                             for line in self.assert_success(result).splitlines()))

    def test_release_lists_verified_freebsd_and_still_requires_a_fresh_linux_image(self):
        for name, version in (("debian", "13"), ("freebsd", "15.2"), ("nixos", "26.11")):
            file = self.work / "pushed" / name / "pushed.json"
            file.parent.mkdir(parents=True)
            file.write_text(json.dumps({"name": name, "version": version}))
        step = workflow_step("Write images.json")
        for nixos in ("true", "false"):
            with self.subTest(nixos=nixos):
                self.assert_success(run("bash", "-euo", "pipefail", "-c", step, cwd=self.work,
                                        NIXOS_RELEASE=nixos))
                release = json.loads((self.work / "images.json").read_text())
                names = {entry["name"] for entry in release["images"]}
                self.assertEqual({"debian", "freebsd"} | ({"nixos"} if nixos == "true" else set()), names)
        (self.work / "pushed/debian/pushed.json").write_text(json.dumps(
            {"name": "debian", "version": "13", "carried_from": "images-20261215-1"}))
        self.assert_failure(run("bash", "-euo", "pipefail", "-c", step, cwd=self.work,
                                NIXOS_RELEASE="true"), "no ordinary Linux image was built")

    def test_freebsd_in_prior_release_does_not_supply_linux_carry(self):
        (self.work / "latest.json").write_text(json.dumps(
            {"images": [{"name": "freebsd", "version": "15.2", "reference": "ignored"}]}))
        self.stub("gh", '''
case "$1 $2" in
    "api repos/"*/git/matching-refs/tags/*) echo 0 ;;
    "api repos/"*/releases/latest) echo images-20261215-1 ;;
    "release download") cat latest.json ;;
    *) exit 99 ;;
esac''')
        self.stub("skopeo", "exit 99")
        self.assert_success(run("bash", "-euo", "pipefail", "-c", workflow_step("Carry the latest release's image"),
                                cwd=self.work, PATH=self.path, DATE="20261222", NUMBER="1",
                                SELECTED="debian:13", GITHUB_REPOSITORY="fixtures/stock"))
        self.assertFalse((self.work / "pushed.json").exists())

    def fake_registry(self):
        self.stub("gh", '''
case "$1 $2" in
    "api repos/"*/git/matching-refs/tags/*) echo "${RELEASED:-0}" ;;
    "api repos/"*/releases/latest) echo images-20261215-1 ;;
    "api --paginate") echo 17 ;;
    "release download") cat latest.json ;;
    "release create"|"release edit") printf '%s\\n' "$*" >> gh-release.log ;;
    "api -X") ;;
    *) exit 99 ;;
esac''')
        self.stub("skopeo", '''
set -eu
printf '%s\\n' "$*" >> skopeo.log
if [[ $SELECTED == freebsd:* && $1 != login && $1 != logout ]]; then
    [[ $1 == --override-os && $2 == freebsd && $3 == --override-arch && $4 == amd64 ]]
    shift 4
fi
case "$1" in
    login) cat >/dev/null ;;
    logout) ;;
    copy)
        if [[ ${FAIL_COPY:-0} == 1 ]]; then exit 1; fi
        while (($#)); do
            if [[ $1 == --digestfile ]]; then printf '%s\\n' "$DIGEST" > "$2"; break; fi
            shift
        done ;;
    inspect)
        case "$2 $3" in
            "--no-creds --raw")
                if [[ ${FAIL_READ:-} == "${4##*/}" || ${FAIL_READ:-} == any ]]; then
                    printf '%s' 'wrong manifest'
                else
                    cat manifest.raw
                fi ;;
            "--no-creds --config") echo '{"os":"freebsd","architecture":"amd64"}' ;;
            "--raw oci-archive:image.tar") cat manifest.raw ;;
            "--format {{.Digest}}") echo "$DIGEST" ;;
            *) exit 99 ;;
        esac ;;
    *) exit 99 ;;
esac''')

    def job(self, step, selected, digest, **env):
        return run("bash", "-euo", "pipefail", "-c", workflow_step(step), cwd=self.work,
                   PATH=self.path, SELECTED=selected, DATE="20261224", NUMBER="1",
                   DIGEST=digest, REGISTRY_TOKEN="fixture", REGISTRY_USER="fixture",
                   GITHUB_REPOSITORY="fixtures/stock", **env)

    def pin_inventory(self, pin):
        stock = tomllib.loads((ROOT / "images.toml").read_text())["image"]
        pinned = next(image["archive"]["manifest"] for image in stock if image["family"] == "freebsd")
        (self.work / "images.toml").write_text((ROOT / "images.toml").read_text().replace(pinned, pin))

    def test_push_checks_platform_archive_and_anonymous_manifest_before_writing_metadata(self):
        self.fake_registry()
        (self.work / "ssh-key-types").touch()
        pin = self.make_archive()
        self.pin_inventory(pin)
        self.assert_success(self.job("Push to GHCR", "freebsd:15.2", pin))
        metadata = self.work / "pushed.json"
        entry = json.loads(metadata.read_text())
        self.assertEqual({"name": "freebsd", "version": "15.2", "display_name": "FreeBSD 15.2",
                          "reference": f"ghcr.io/ghostrack-io/freebsd@{pin}", "digest": pin,
                          "tag": "15.2-20261224-1", "init": "rc", "ssh_user": "root",
                          "minimum_memory_bytes": 512 * 1024**2, "minimum_disk_bytes": 2 * 1024**3,
                          "x86_64_level": 1, "os_family": "freebsd"}, entry)
        calls = (self.work / "skopeo.log").read_text()
        self.assertIn("--preserve-digests --digestfile digest", calls)
        for ref in ("freebsd:15.2-20261224-1", f"freebsd@{pin}"):
            self.assertIn(f"inspect --no-creds --raw docker://ghcr.io/ghostrack-io/{ref}", calls)
        for settings, words in (({"FAIL_READ": "any"}, "does not anonymously serve"),
                                ({"RELEASED": "1"}, "is released already")):
            metadata.write_text("stale")
            self.assert_failure(self.job("Push to GHCR", "freebsd:15.2", pin, **settings), words)
            self.assertFalse(metadata.exists())
        for build, words in (({"architecture": "arm64"}, "freebsd/amd64"),
                             ({"altered": (LAYER, "digest")}, "OCI blob digest mismatch")):
            pin = self.make_archive(**build)
            self.pin_inventory(pin)
            self.assert_failure(self.job("Push to GHCR", "freebsd:15.2", pin), words)
            self.assertFalse(metadata.exists())

    def test_carry_keeps_only_the_qualified_verified_entry(self):
        self.fake_registry()
        (self.work / "ssh-key-types").touch()
        pin = self.make_archive()
        self.pin_inventory(pin)
        self.assert_success(self.job("Push to GHCR", "freebsd:15.2", pin))
        metadata = self.work / "pushed.json"
        prior = json.loads(metadata.read_text())
        latest = self.work / "latest.json"
        latest.write_text(json.dumps({"images": [prior]}))
        step = "Carry the latest release's image"
        self.assert_success(self.job(step, "freebsd:15.2", pin))
        self.assertEqual({**prior, "carried_from": "images-20261215-1"}, json.loads(metadata.read_text()))
        for settings in ({"FAIL_COPY": "1"}, {"FAIL_READ": "freebsd:15.2-20261224-1"}):
            metadata.write_text(json.dumps(prior))
            self.assertNotEqual(self.job(step, "freebsd:15.2", pin, **settings).returncode, 0)
            self.assertFalse(metadata.exists())
        latest.write_text(json.dumps({"images": [{**prior, "stop_signal": 0}]}))
        self.assertNotEqual(self.job(step, "freebsd:15.2", pin).returncode, 0)
        self.assertFalse(metadata.exists())
        latest.write_text('{"images": []}')
        self.assert_success(self.job(step, "freebsd:15.2", pin))
        self.assertFalse(metadata.exists())

    def test_linux_and_nixos_keep_the_measured_ssh_metadata(self):
        self.fake_registry()
        raw = b"manifest bytes"
        (self.work / "manifest.raw").write_bytes(raw)
        digest = "sha256:" + hashlib.sha256(raw).hexdigest()
        (self.work / "ssh-key-types").write_text("ssh-mldsa44-ed25519\n")
        lock = b'{}'
        (self.work / "nixos-build.json").write_text(json.dumps({
            "slug": "nixos-26.11", "digest": digest, "nixos_version": "26.11.20261215.c0ffee",
            "system": "/nix/store/" + "b" * 32 + "-nixos-system-ghostrack",
            "public_base": "c" * 40, "upstream_revision": "d" * 40,
            "lock_base64": base64.b64encode(lock).decode(), "lock_sha256": hashlib.sha256(lock).hexdigest(),
        }))
        for selected in ("debian:13", "nixos:26.11"):
            self.assert_success(self.job("Push to GHCR", selected, digest))
            entry = json.loads((self.work / "pushed.json").read_text())
            self.assertEqual(37, entry["stop_signal"])
            self.assertEqual(["ssh-mldsa44-ed25519"], entry["extra_ssh_key_types"])
            if selected.startswith("nixos:"):
                self.assertEqual("nixos", entry["os_family"])
                self.assertEqual(4 * 1024**3, entry["minimum_disk_bytes"])

    def test_release_attaches_the_source_notice_when_it_lists_freebsd(self):
        self.fake_registry()
        self.assertIn("            FREEBSD-SOURCE.md\n", CI.split("name: stock-images\n", 1)[1])
        (self.work / "FREEBSD-SOURCE.md").write_bytes((ROOT / "FREEBSD-SOURCE.md").read_bytes())
        for name, asset in (("debian", "images.json"), ("freebsd", "images.json FREEBSD-SOURCE.md")):
            (self.work / "images.json").write_text(json.dumps({"images": [{"name": name}]}))
            self.assert_success(self.job("Release", "", "", BUILDERS="0", GITHUB_SHA="fixture"))
            self.assertIn(f"release create images-20261224-1 {asset} --draft",
                          (self.work / "gh-release.log").read_text())

    def make_archive(self, *, operating_system="freebsd", architecture="amd64", layer=None, altered=None):
        if layer is None:
            layer = fixture_layer(("./etc/rc", "usr/sbin/sshd"))
        config = json_bytes({"os": operating_system, "architecture": architecture})
        manifest = json_bytes({"schemaVersion": 2, "config": descriptor(config, CONFIG),
                               "layers": [descriptor(layer, LAYER)]})
        (self.work / "manifest.raw").write_bytes(manifest)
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
