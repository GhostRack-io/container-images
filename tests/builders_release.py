"""builders/release.py: the stock inputs, the checks of a bake, publishing
(against a fake skopeo on PATH), builder-images.json and the release's
check of it.

    python3 -I tests/builders_release.py
"""

import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location("builders_release", REPO / "builders" / "release.py")
release = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = release
SPEC.loader.exec_module(release)

# The fields the platform's builders app accepts in builder-images.json
# (its Handoff and NativeImage types, which refuse unknown fields), copied
# from the app: a field added or renamed there is added or renamed here.
HANDOFF_FIELDS = {"schema", "mode", "stock_release", "stock_asset_sha256", "native"}
NATIVE_FIELDS = {
    "slug", "reference", "digest", "x86_64_level", "stock_minimum_memory_bytes",
    "stock_minimum_disk_bytes", "stock_release", "stock_asset_sha256", "stock_reference",
    "stock_digest", "platform", "tools", "kernel", "smoke",
}
NESTED_FIELDS = {
    "platform": {"os", "architecture"},
    "tools": {"glibc", "gcc", "g++"},
    "kernel": {"kernel", "kernel_release"},
    "smoke": {"result", "successful_fresh_boots", "rpm_installed_on_stock", "memory_mib", "cpu"},
}
GOLDEN = REPO / "tests" / "fixtures" / "builder-images.json"

LINEUP = {
    "arch-rolling": {"name": "archlinux", "version": "rolling"},
    "debian-12": {"name": "debian", "version": "12"},
    "debian-13": {"name": "debian", "version": "13"},
    "rocky-9": {"name": "rockylinux", "version": "9"},
    "ubuntu-22.04": {"name": "ubuntu", "version": "22.04"},
    "ubuntu-24.04": {"name": "ubuntu", "version": "24.04"},
    "ubuntu-26.04": {"name": "ubuntu", "version": "26.04"},
}
TAG = "images-20261212-2"
KERNEL = {"kernel_release": "6.18.67-gh16", "kernel": "6.18.67-ghostrack-container", "boot_sha256": "b" * 64}

FAKE_SKOPEO = r'''#!/usr/bin/env python3
import hashlib, json, os, sys, time
from pathlib import Path
state = Path(os.environ["FAKE_SKOPEO_STATE"])
store = state / "registry"
store.mkdir(exist_ok=True)
args = sys.argv[1:]
with open(state / "calls.jsonl", "a") as log:
    log.write(json.dumps(args) + "\n")
def stored(reference):
    return store / hashlib.sha256(reference.encode()).hexdigest()
if args[0] == "copy":
    assert args[1:4] == ["--retry-times", "3", "--preserve-digests"], args
    layout = Path(args[4].removeprefix("oci:").removesuffix(":builder"))
    assert json.loads((layout / "oci-layout").read_text()) == {"imageLayoutVersion": "1.0.0"}
    (descriptor,) = json.loads((layout / "index.json").read_text())["manifests"]
    blobs = layout / "blobs" / "sha256"
    raw = (blobs / descriptor["digest"][7:]).read_bytes()
    manifest = json.loads(raw)
    for payload in (manifest["config"], *manifest["layers"]):
        data = (blobs / payload["digest"][7:]).read_bytes()
        assert len(data) == payload["size"] and hashlib.sha256(data).hexdigest() == payload["digest"][7:]
    tag = args[5].removeprefix("docker://")
    assert not stored(tag).exists(), tag
    stored(tag).write_bytes(raw)
    stored("ghcr.io/ghostrack-io/custom-builder@" + descriptor["digest"]).write_bytes(raw)
    sys.exit(0)
assert args[:2] == ["inspect", "--raw"], args
reference = args[-1].removeprefix("docker://")
if "@" in reference:
    assert args[2:-1] == ["--no-creds"], args
    # The next N anonymous reads stall, then the next M fail.
    for name in ("stalled", "flaky"):
        left = state / name
        if left.exists() and int(left.read_text()) > 0:
            left.write_text(str(int(left.read_text()) - 1))
            if name == "stalled":
                time.sleep(60)
            sys.exit('level=fatal msg="reading manifest: received unexpected HTTP status: 503 Service Unavailable"')
    if (state / "incorrect-digest").exists():
        sys.stdout.buffer.write(b"another manifest")
    else:
        sys.stdout.buffer.write(stored(reference).read_bytes())
    sys.exit(0)
assert args[2:-1] == [], args
if (state / "rejected").exists():
    sys.exit('level=fatal msg="reading manifest: ' + (state / "rejected").read_text() + '"')
if stored(reference).exists():
    sys.stdout.buffer.write(stored(reference).read_bytes())
    sys.exit(0)
sys.exit('level=fatal msg="reading manifest: manifest unknown"')
'''


def write_json(path, data):
    path.write_text(json.dumps(data) + "\n")


def write_blob(blobs, media_type, data):
    digest = release.sha256(data)
    (blobs / digest).write_bytes(data)
    return {"digest": f"sha256:{digest}", "size": len(data), "mediaType": media_type}


def as_json(data):
    return json.dumps(data, separators=(",", ":")).encode()


def stock_digest(slug, tag=TAG):
    return f"sha256:{release.sha256(f'{tag} {slug}'.encode())}"


def stock_entries(tag=TAG, **changes):
    """images.json entries for every slug, as a release writes them; a
    slug's keyword argument updates its entry."""
    entries = []
    for slug, pin in LINEUP.items():
        digest = stock_digest(slug, tag)
        entry = {
            **pin, "display_name": slug, "reference": f"ghcr.io/ghostrack-io/{pin['name']}@{digest}",
            "digest": digest, "tag": f"{pin['version']}-{tag.removeprefix('images-')}", "init": "systemd",
            "stop_signal": 37, "ssh_user": "root",
            "minimum_memory_bytes": (512 if slug == "rocky-9" else 256) << 20,
            "x86_64_level": 2 if slug == "rocky-9" else 1,
        }
        entry.update(changes.get(slug.replace("-", "_").replace(".", "_"), {}))
        entries.append(entry)
    return entries


class Fixture(unittest.TestCase):
    """A lineup, a stock release and a verified bake of every slug on it."""

    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.native = self.root / "native"
        self.native.mkdir()
        self.parked = {}
        self.output = self.root / "builder-images.json"
        self.slugs = self.root / "slugs.json"
        write_json(self.slugs, {"images": LINEUP})
        self.asset = as_json({"images": stock_entries()})
        self.state = self.root / "skopeo"
        self.state.mkdir()
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "skopeo").write_text(FAKE_SKOPEO)
        (bin_dir / "skopeo").chmod(0o755)
        self.enterContext(patch.dict(os.environ, {
            "PATH": f"{bin_dir}:{os.environ['PATH']}", "FAKE_SKOPEO_STATE": str(self.state),
        }))
        for slug in LINEUP:
            self.create_native(slug)

    def create_native(self, slug, *, asset=None, tag=TAG, kernel=KERNEL):
        asset = self.asset if asset is None else asset
        pin = release.select_stock(LINEUP, asset, tag, [slug])[slug]
        root = self.native / slug
        logs = root / "logs"
        logs.mkdir(parents=True)
        layout = root / "oci"
        blobs = layout / "blobs" / "sha256"
        blobs.mkdir(parents=True)
        write_json(layout / "oci-layout", {"imageLayoutVersion": "1.0.0"})
        marker = f"Running kernel: {kernel['kernel']}\n"
        (logs / "first.log").write_text(marker + "Native smoke passed\n")
        (logs / "second.log").write_text(marker + "Fresh guest has no prior smoke state\n")
        rpm = slug == "rocky-9"
        if rpm:
            (root / "fixture.rpm").write_bytes(b"rpm")
            (logs / "stock-rpm.log").write_text(
                marker + "Native RPM installed and ran on the clean matching stock guest\n")
        payloads = (f"{pin['digest']} stock layer".encode(), f"{slug} builder layer".encode())
        layers = [write_blob(blobs, "application/vnd.oci.image.layer.v1.tar+gzip", data) for data in payloads]
        level = pin["x86_64_level"]
        config = write_blob(blobs, release.CONFIG_TYPE, as_json({
            **release.PLATFORM,
            "config": {
                "Cmd": ["/sbin/init"], "StopSignal": "SIGRTMIN+3",
                "Labels": {
                    "io.ghostrack.init-system": "systemd",
                    "io.ghostrack.ssh-user": "root",
                    "io.ghostrack.minimum-memory-bytes": str(pin["minimum_memory_bytes"]),
                    "io.ghostrack.x86-64-level": str(level),
                },
            },
            "rootfs": {"type": "layers", "diff_ids": [layer["digest"] for layer in layers]},
        }))
        descriptor = write_blob(blobs, release.MANIFEST_TYPE, as_json({
            "schemaVersion": 2, "mediaType": release.MANIFEST_TYPE,
            "layers": layers, "config": config,
            "annotations": {
                "org.opencontainers.image.base.name": release.stock_repository(pin["name"]),
                "org.opencontainers.image.base.digest": pin["digest"],
            },
        }))
        descriptor["annotations"] = {"org.opencontainers.image.ref.name": "builder"}
        write_json(layout / "index.json", {"schemaVersion": 2, "manifests": [descriptor]})
        (root / "stock-images.json").write_bytes(asset)
        write_json(root / "manifest.json", {
            "image": slug, "oci_layout": "oci", "oci_ref": "builder", "architecture": "amd64",
            "stock_release": tag, "stock_asset_sha256": release.sha256(asset),
            "stock_digest": pin["digest"], "stock_reference": pin["reference"],
            "stock_minimum_memory_bytes": pin["minimum_memory_bytes"],
            "derived_digest": descriptor["digest"], "additional_compressed_bytes": len(payloads[-1]),
            "x86_64_level": level, "test_cpu": release.SMOKE_CPU[level],
            "glibc": "glibc 2.41", "gcc": "14.2.0", "g++": "14.2.0",
            "test_memory_mib": release.SMOKE_MEMORY_MIB,
            "successful_fresh_boots": 2, "rpm_installed_on_stock": rpm, **kernel,
        })

    def remove_bakes(self, *slugs):
        """Move the bakes aside; restore_bake puts one back."""
        parked = Path(tempfile.mkdtemp(dir=self.root, prefix="parked-"))
        for slug in slugs:
            (self.native / slug).rename(parked / slug)
            self.parked[slug] = parked / slug

    def restore_bake(self, slug):
        self.parked.pop(slug).rename(self.native / slug)

    def calls(self):
        log = self.state / "calls.jsonl"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def run_release(self, command="write", *, error=None, tag=TAG, asset=None, kernel=KERNEL):
        args = [command, "--native-dir", str(self.native), "--slugs", str(self.slugs),
                "--expected-stock-release", tag,
                "--expected-stock-sha256", release.sha256(self.asset if asset is None else asset),
                "--expected-kernel-identity", json.dumps(kernel)]
        if command == "write":
            args += ["--output", str(self.output)]
        stdout = io.StringIO()
        if error:
            stderr = io.StringIO()
            with self.assertRaises(SystemExit) as status, contextlib.redirect_stderr(stderr), \
                    contextlib.redirect_stdout(stdout):
                release.main(args)
            self.assertEqual(status.exception.code, 1)
            self.assertIn(error, stderr.getvalue())
        else:
            with contextlib.redirect_stdout(stdout):
                release.main(args)
        return stdout.getvalue()


class Write(Fixture):
    def test_write_emits_exactly_the_apps_fields(self):
        golden = release.read_json(GOLDEN)
        for document in (golden, self.written()):
            self.assertEqual(set(document), HANDOFF_FIELDS)
            self.assertTrue(document["native"])
            for entry in document["native"]:
                self.assertEqual(set(entry), NATIVE_FIELDS)
                for key, fields in NESTED_FIELDS.items():
                    self.assertEqual(set(entry[key]), fields, key)

    def test_the_golden_file_is_what_write_makes(self):
        self.remove_bakes(*(slug for slug in LINEUP if slug not in ("debian-13", "rocky-9")))
        self.assertEqual(self.written(), release.read_json(GOLDEN))

    def written(self):
        self.run_release()
        return release.read_json(self.output)

    def test_every_bake_in_slug_order_bound_to_its_stock(self):
        document = self.written()
        self.assertEqual(document["schema"], 1)
        self.assertEqual(document["mode"], "published")
        self.assertEqual(document["stock_release"], TAG)
        self.assertEqual(document["stock_asset_sha256"], release.sha256(self.asset))
        self.assertEqual([entry["slug"] for entry in document["native"]], sorted(LINEUP))
        for entry in document["native"]:
            pin = LINEUP[entry["slug"]]
            level = 2 if entry["slug"] == "rocky-9" else 1
            self.assertEqual(entry["reference"], f"{release.BUILDER_REPOSITORY}@{entry['digest']}")
            self.assertEqual(entry["stock_digest"], stock_digest(entry["slug"]))
            self.assertEqual(entry["stock_reference"],
                             f"ghcr.io/ghostrack-io/{pin['name']}@{entry['stock_digest']}")
            self.assertNotEqual(entry["digest"], entry["stock_digest"])
            self.assertEqual(entry["x86_64_level"], level)
            self.assertEqual(entry["stock_minimum_disk_bytes"], 0)
            self.assertEqual(entry["smoke"], {
                "result": "passed", "successful_fresh_boots": 2, "memory_mib": 2496,
                "rpm_installed_on_stock": entry["slug"] == "rocky-9", "cpu": {1: "kvm64", 2: "Nehalem"}[level],
            })
            self.assertEqual(entry["kernel"], {"kernel": KERNEL["kernel"], "kernel_release": KERNEL["kernel_release"]})
        self.assertFalse(self.calls())

    def test_write_takes_a_subset(self):
        self.remove_bakes(*(slug for slug in LINEUP if slug not in ("debian-12", "ubuntu-24.04")))
        self.assertEqual([entry["slug"] for entry in self.written()["native"]], ["debian-12", "ubuntu-24.04"])

    def test_write_refuses_an_empty_set_or_an_unknown_slug(self):
        self.remove_bakes(*LINEUP)
        self.run_release(error="no native bake")
        self.restore_bake("debian-12")
        # A bake's hidden staging directory is not a result.
        (self.native / ".debian-13.abcdefgh").mkdir()
        self.run_release()
        (self.native / "fedora-41").mkdir()
        self.run_release(error="fedora-41 is not in the lineup")
        self.assertFalse(self.calls())

    def test_write_refuses_mixed_releases_or_kernels(self):
        other = "images-20261213-1"
        other_asset = as_json({"images": stock_entries(other)})
        self.remove_bakes("ubuntu-26.04")
        self.create_native("ubuntu-26.04", asset=other_asset, tag=other)
        self.run_release(error="ubuntu-26.04: baked on another stock release")
        self.run_release(tag=other, asset=other_asset, error="arch-rolling: baked on another stock release")
        self.remove_bakes(*(slug for slug in LINEUP if slug != "ubuntu-26.04"))
        self.run_release(tag=other, asset=other_asset)
        self.assertEqual(release.read_json(self.output)["stock_release"], other)

        self.remove_bakes("ubuntu-26.04")
        self.restore_bake("rocky-9")
        self.create_native("debian-13", kernel=KERNEL | {"boot_sha256": "c" * 64})
        self.run_release(error="debian-13: baked on another kernel")
        self.run_release(kernel=KERNEL | {"boot_sha256": "c" * 64}, error="rocky-9: baked on another kernel")
        self.assertFalse(self.calls())

    def test_invalid_bakes_are_refused_before_remote_access(self):
        path = self.native / "ubuntu-26.04" / "logs" / "second.log"
        good = path.read_bytes()
        path.write_bytes(b"broken")
        self.run_release("publish", error="smoke result")
        path.write_bytes(good)
        path.write_text(good.decode().replace(KERNEL["kernel"], "6.18.57-ghostrack-container"))
        self.run_release("publish", error="second.log")
        path.write_bytes(good)
        layout = self.native / "ubuntu-26.04" / "oci"
        descriptor, = release.read_json(layout / "index.json")["manifests"]
        blobs = layout / "blobs" / "sha256"
        manifest = release.read_json(blobs / release.digest_hex(descriptor["digest"]))
        layer = blobs / release.digest_hex(manifest["layers"][-1]["digest"])
        good = layer.read_bytes()
        layer.write_bytes(good[::-1])
        self.run_release("publish", error="SHA-256 mismatch for OCI blob")
        layer.unlink()
        external = self.root / "layer"
        external.write_bytes(good)
        layer.symlink_to(external)
        self.run_release("publish", error="expected a regular file")
        self.assertFalse(self.calls())
        self.assertFalse(self.output.exists())

    def test_noncanonical_build_numbers_are_refused(self):
        tag = "images-20261202-01"
        self.run_release(tag=tag, error=f"invalid release label {tag}")
        self.assertFalse(self.output.exists())

    def test_a_level_3_base_still_lets_another_slug_be_selected_baked_and_written(self):
        # One leg per slug: rocky-9's base cannot be tested; debian-13's leg
        # selects its own base, bakes (here, the fixture's bake) and is
        # written alone.
        asset = as_json({"images": stock_entries(rocky_9={"x86_64_level": 3})})
        images = self.root / "images.json"
        images.write_bytes(asset)
        with self.assertRaisesRegex(release.ReleaseError, "x86-64 level 3"):
            release.stock_inputs(LINEUP, images, TAG, ["rocky-9"])
        selected = release.stock_inputs(LINEUP, images, TAG, ["debian-13"], snapshot=self.root / "snapshot")
        self.assertEqual(list(selected["images"]), ["debian-13"])
        self.remove_bakes(*LINEUP)
        self.create_native("debian-13", asset=(self.root / "snapshot").read_bytes())
        self.run_release(asset=asset)
        document = release.read_json(self.output)
        self.assertEqual([entry["slug"] for entry in document["native"]], ["debian-13"])
        self.assertEqual(document["stock_asset_sha256"], selected["asset_sha256"])

    def test_floors_come_from_the_snapshot(self):
        asset = as_json({"images": stock_entries(debian_13={"minimum_disk_bytes": 3 << 30})})
        for slug in LINEUP:
            self.remove_bakes(slug)
            self.create_native(slug, asset=asset)
        self.run_release(asset=asset)
        floors = {entry["slug"]: entry["stock_minimum_disk_bytes"]
                  for entry in release.read_json(self.output)["native"]}
        self.assertEqual(floors, {slug: (3 << 30) if slug == "debian-13" else 0 for slug in LINEUP})


class Verify(Fixture):
    def verify(self, slug, error=None):
        args = ["verify", "--slugs", str(self.slugs), str(self.native), slug]
        stderr = io.StringIO()
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(stderr):
            if error is None:
                release.main(args)
                return
            with self.assertRaises(SystemExit):
                release.main(args)
        self.assertIn(error, stderr.getvalue())

    def test_verify_refuses_a_bake_whose_snapshot_differs(self):
        self.verify("arch-rolling")
        snapshot = self.native / "arch-rolling" / "stock-images.json"
        snapshot.write_bytes(self.asset + b"\n")
        self.verify("arch-rolling", "stock asset SHA-256 mismatch")
        # Another stock image for the slug: the bake is not on it.
        moved = as_json({"images": stock_entries(arch_rolling={
            "digest": stock_digest("next"), "reference": f"ghcr.io/ghostrack-io/archlinux@{stock_digest('next')}"})})
        snapshot.write_bytes(moved)
        path = self.native / "arch-rolling" / "manifest.json"
        write_json(path, {**release.read_json(path), "stock_asset_sha256": release.sha256(moved)})
        self.verify("arch-rolling", "unexpected stock_digest")
        self.verify("fedora-41", "fedora-41 is not in the lineup")


class Publish(Fixture):
    def test_publish_pushes_each_bake_once_then_write(self):
        out = self.run_release("publish")
        self.assertEqual(out.count(" published as "), len(LINEUP))
        copies = [call for call in self.calls() if call[0] == "copy"]
        self.assertEqual(len(copies), len(LINEUP))
        for call in copies:
            self.assertEqual(call[:4], ["copy", "--retry-times", "3", "--preserve-digests"])
            self.assertRegex(call[5], r"^docker://ghcr\.io/ghostrack-io/custom-builder:sha256-[0-9a-f]{64}$")
        # Pushed already: read back, not pushed again.
        (self.state / "calls.jsonl").unlink()
        self.run_release("publish")
        self.assertFalse(any(call[0] == "copy" for call in self.calls()))
        self.run_release()
        self.assertEqual(len(release.read_json(self.output)["native"]), len(LINEUP))

    def test_anonymous_mismatch_fails_and_a_retry_reuses_the_tag(self):
        (self.state / "incorrect-digest").write_text("")
        self.run_release("publish", error="arch-rolling: anonymous reference")
        (pushed,) = [call[5] for call in self.calls() if call[0] == "copy"]
        (self.state / "incorrect-digest").unlink()
        (self.state / "calls.jsonl").unlink()
        self.run_release("publish")
        copied = [call[5] for call in self.calls() if call[0] == "copy"]
        self.assertEqual(len(copied), len(LINEUP) - 1)
        self.assertNotIn(pushed, copied)

    def test_a_failed_anonymous_read_is_tried_again(self):
        self.enterContext(patch.object(release, "READ_DELAY", 0))
        (self.state / "flaky").write_text("1")
        out = self.run_release("publish")
        self.assertEqual(out.count(" published as "), len(LINEUP))

    def test_conflicting_tag_and_auth_error_never_upload(self):
        self.run_release("publish")
        (self.state / "calls.jsonl").unlink()
        (self.state / "rejected").write_text("unauthorized: authentication required")
        self.run_release("publish", error="unauthorized")
        self.assertTrue(all(call[0] == "inspect" for call in self.calls()))
        (self.state / "rejected").unlink()
        for stored in (self.state / "registry").iterdir():
            stored.write_bytes(b"wrong manifest")
        self.run_release("publish", error="retention tag")
        self.assertFalse(any(call[0] == "copy" for call in self.calls()))

    def test_copy_uses_the_verified_manifest_after_the_index_is_replaced(self):
        image = release.verify_native(self.native, "arch-rolling", LINEUP)
        index = self.native / "arch-rolling" / "oci" / "index.json"
        other_layout = self.native / "debian-12" / "oci"
        for blob in (other_layout / "blobs" / "sha256").iterdir():
            (index.parent / "blobs" / "sha256" / blob.name).write_bytes(blob.read_bytes())
        index.write_bytes((other_layout / "index.json").read_bytes())
        release.publish_native(image)
        tag = f"{release.BUILDER_REPOSITORY}:sha256-{release.digest_hex(image.metadata['digest'])}"
        self.assertEqual([call[5] for call in self.calls() if call[0] == "copy"], [f"docker://{tag}"])
        result = subprocess.run(["skopeo", "inspect", "--raw", "--no-creds", f"docker://{image.metadata['reference']}"],
                                capture_output=True, check=True)
        self.assertEqual(result.stdout, image.manifest)

    def test_no_authfile_and_no_prepared_mode(self):
        for flag in ("--authfile", "--publish"):
            with self.subTest(flag=flag):
                stderr = io.StringIO()
                with self.assertRaises(SystemExit), contextlib.redirect_stderr(stderr):
                    release.main(["write", "--native-dir", str(self.native), "--slugs", str(self.slugs),
                                  "--output", str(self.output), "--expected-stock-release", TAG,
                                  "--expected-stock-sha256", release.sha256(self.asset),
                                  "--expected-kernel-identity", json.dumps(KERNEL), flag, str(self.root)])
                self.assertIn("unrecognized arguments", stderr.getvalue())


class Check(Fixture):
    """The release's check of builder-images.json before it attaches it."""

    def setUp(self):
        super().setUp()
        self.enterContext(patch.object(release, "READ_DELAY", 0))
        self.remove_bakes(*(slug for slug in LINEUP if slug not in ("debian-13", "rocky-9")))
        self.run_release("publish")
        self.run_release()
        self.images = self.root / "images.json"
        self.images.write_bytes(self.asset)
        (self.state / "calls.jsonl").unlink()

    def check(self, *, tag=TAG, error=None):
        args = ["check", "--release", tag, "--images", str(self.images), str(self.output)]
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            if error is None:
                release.main(args)
                return stdout.getvalue()
            with self.assertRaises(SystemExit) as status:
                release.main(args)
        self.assertEqual(status.exception.code, 1)
        self.assertIn(error, stderr.getvalue())
        return None

    def reads(self):
        return [call[-1] for call in self.calls() if call[:3] == ["inspect", "--raw", "--no-creds"]]

    def edit(self, change):
        document = release.read_json(self.output)
        change(document)
        write_json(self.output, document)

    def test_this_releases_file_passes_with_each_reference_read(self):
        self.assertIn("2 builder images", self.check())
        self.assertEqual(self.reads(), [f"docker://{entry['reference']}"
                                        for entry in release.read_json(self.output)["native"]])

    def test_a_failed_or_stalled_read_is_tried_again(self):
        (self.state / "flaky").write_text("2")
        self.check()
        self.assertEqual(len(self.reads()), 4)
        (self.state / "calls.jsonl").unlink()
        (self.state / "stalled").write_text("1")
        with patch.object(release, "READ_TIMEOUT", 0.5):
            self.check()
        self.assertEqual(len(self.reads()), 3)

    def test_a_read_failing_every_attempt_fails_the_check(self):
        (self.state / "flaky").write_text(str(release.READ_ATTEMPTS))
        self.check(error=f"({release.READ_ATTEMPTS} attempts): level=fatal")
        self.assertEqual(len(self.reads()), release.READ_ATTEMPTS)

    def test_a_reference_must_be_served_by_its_digest(self):
        (self.state / "incorrect-digest").write_text("")
        self.check(error=f"serves sha256:{release.sha256(b'another manifest')}")

    def test_a_file_of_another_release_or_images_json_is_refused_unread(self):
        self.check(tag="images-20261213-1", error="builder-images.json is not of images-20261213-1")
        self.images.write_bytes(self.asset + b"\n")
        self.check(error="builder-images.json is not of this images.json")
        self.assertFalse(self.reads())

    def test_a_bad_reference_an_empty_list_or_over_64_kib_is_refused(self):
        good = self.output.read_bytes()
        self.edit(lambda document: document["native"][0].update(reference=f"{release.BUILDER_REPOSITORY}:latest"))
        self.check(error="is not custom-builder@sha256:")
        self.edit(lambda document: document.update(native=[]))
        self.check(error="lists no builder image")
        self.assertFalse(self.reads())
        padded = good.rstrip(b"\n") + b" " * (release.MAX_RELEASE_FILE - len(good)) + b"\n"
        self.output.write_bytes(padded)
        self.assertEqual(len(padded), 64 * 1024)
        self.check()
        self.output.write_bytes(b" " + padded)
        self.check(error="builder-images.json is over 64 KiB")


class StockInputs(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.slugs = self.root / "slugs.json"
        write_json(self.slugs, {"images": LINEUP})
        self.images = self.root / "images.json"
        self.snapshot = self.root / "snapshot.json"

    def select(self, entries, *slugs, tag=TAG, error=None):
        self.images.write_bytes(as_json({"images": entries}))
        args = ["stock-inputs", "--slugs", str(self.slugs), "--release", tag, "--snapshot", str(self.snapshot),
                "--", str(self.images), *slugs]
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            if error is None:
                release.main(args)
                return json.loads(stdout.getvalue())
            with self.assertRaises(SystemExit):
                release.main(args)
        self.assertIn(error, stderr.getvalue())
        return None

    def test_level_and_memory_come_from_the_entry(self):
        selected = self.select(stock_entries(debian_12={"minimum_memory_bytes": 384 << 20}))
        self.assertEqual(selected["release"], TAG)
        self.assertEqual(selected["asset_sha256"], release.sha256(self.images.read_bytes()))
        self.assertEqual(self.snapshot.read_bytes(), self.images.read_bytes())
        self.assertEqual(set(selected["images"]), set(LINEUP))
        self.assertEqual(selected["images"]["debian-12"]["minimum_memory_bytes"], 384 << 20)
        self.assertEqual(selected["images"]["rocky-9"]["x86_64_level"], 2)
        self.assertEqual(selected["images"]["rocky-9"]["minimum_memory_bytes"], 512 << 20)
        self.assertEqual(selected["images"]["rocky-9"]["minimum_disk_bytes"], 0)
        self.assertEqual(selected["images"]["rocky-9"]["digest"], stock_digest("rocky-9"))

    def test_a_named_slug_is_refused_for_a_bad_entry(self):
        good = stock_entries()
        rocky = next(index for index, entry in enumerate(good) if entry["name"] == "rockylinux")
        for entries, tag, reason in (
            (stock_entries(rocky_9={"x86_64_level": 3}), TAG, "x86-64 level 3 cannot be smoke-tested"),
            (stock_entries(rocky_9={"minimum_memory_bytes": 0}), TAG, "invalid minimum_memory_bytes"),
            (good[:rocky] + good[rocky + 1:], TAG, "missing stock base for rocky-9"),
            (good + [good[rocky]], TAG, "duplicate stock entry for rocky-9"),
            (stock_entries(rocky_9={"tag": "9-20261205-1"}), TAG, "unexpected tag"),
            (good, "images-20261213-1", "unexpected tag"),
            (stock_entries(rocky_9={"digest": "sha256:" + "z" * 64}), TAG, "invalid SHA-256"),
            (stock_entries(rocky_9={"digest": stock_digest("other")}), TAG, "unexpected reference"),
            (stock_entries(rocky_9={"init": "openrc"}), TAG, "unexpected init"),
        ):
            with self.subTest(reason=reason):
                self.assertFalse(self.snapshot.exists())
                self.select(entries, "rocky-9", tag=tag, error=reason)
                # Every slug at once is refused for it too.
                self.select(entries, tag=tag, error=reason)

    def test_another_slugs_bad_base_does_not_stop_a_slug(self):
        entries = stock_entries(rocky_9={"x86_64_level": 3}, debian_13={"tag": "wrong"})
        del entries[0]
        selected = self.select(entries, "debian-12")
        self.assertEqual(list(selected["images"]), ["debian-12"])
        self.select(entries, "fedora-41", error="fedora-41 is not in the lineup")

    def test_the_snapshot_is_the_bytes_that_were_checked(self):
        asset = as_json({"images": stock_entries()})
        self.images.write_bytes(asset)
        read_small = release.read_small

        def read_and_replace(path):
            original = read_small(path)
            if path == self.images:
                self.images.write_bytes(b"different asset")
            return original

        with patch.object(release, "read_small", side_effect=read_and_replace), \
                contextlib.redirect_stdout(io.StringIO()) as stdout:
            release.main(["stock-inputs", "--slugs", str(self.slugs), "--release", TAG,
                          "--snapshot", str(self.snapshot), "--", str(self.images)])
        self.assertEqual(self.snapshot.read_bytes(), asset)
        self.assertEqual(json.loads(stdout.getvalue())["asset_sha256"], release.sha256(asset))

    def test_bake_stops_before_podman_on_a_refused_base(self):
        output = self.root / "baked"
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        marker = self.root / "podman-called"
        (bin_dir / "podman").write_text('#!/bin/sh\ntouch "$PODMAN_MARKER"\nexit 99\n')
        (bin_dir / "podman").chmod(0o755)
        good = stock_entries()
        for entries, slug, reason in (
            (stock_entries(rocky_9={"x86_64_level": 3}), "rocky-9", "x86-64 level 3"),
            (good[1:], "arch-rolling", "missing stock base for arch-rolling"),
            (good + good[:1], "arch-rolling", "duplicate stock entry"),
            ([{**good[0], "reference": "ghcr.io/ghostrack-io/archlinux:latest"}, *good[1:]], "arch-rolling",
             "unexpected reference"),
        ):
            with self.subTest(reason=reason):
                self.images.write_bytes(as_json({"images": entries}))
                result = subprocess.run([
                    "bash", str(REPO / "builders" / "bake.sh"), str(output), str(self.root / "kernel"),
                    str(self.root / "install.sh"), str(self.slugs), TAG, str(self.images), slug,
                ], env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "PODMAN_MARKER": str(marker),
                        "TMPDIR": str(self.root)}, capture_output=True, text=True, check=False)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(reason, result.stderr)
                self.assertFalse(marker.exists())
                self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
