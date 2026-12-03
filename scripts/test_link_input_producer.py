"""Run the real linker-input composer and installer against synthetic inputs."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest

from test_link_inputs import candidate_fixture, fingerprint, lock_for, producer_tree, release, retar


def compose(tree: Path, output: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["roc-stable", "scripts/link_input_release.roc", "--tree", str(tree), "--output", str(output)],
        cwd=release.ROOT,
        capture_output=True,
        text=True,
        check=False,
    )


class LinkInputComposerTests(unittest.TestCase):
    def test_candidate_is_byte_reproducible(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tree = producer_tree(root)
            first, second = root / "first", root / "second"
            for output in (first, second):
                result = compose(tree, output)
                self.assertEqual(result.returncode, 0, result.stderr)

            name = "build-input-release.json"
            manifest = (first / name).read_bytes()
            self.assertEqual(manifest, (second / name).read_bytes())
            assets = json.loads(manifest)["assets"]
            self.assertEqual(set(assets), set(release.PROFILES))
            self.assertEqual({path.name for path in first.iterdir()},
                             {name, *(record["asset"] for record in assets.values())})
            for record in assets.values():
                content = (first / record["asset"]).read_bytes()
                self.assertEqual(content, (second / record["asset"]).read_bytes())
                self.assertEqual(len(content), record["size"])
                self.assertEqual(hashlib.sha256(content).hexdigest(), record["sha256"])

    def test_producer_rejects_a_build_that_misses_a_declared_input(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tree = producer_tree(root)
            (tree / "x64win/targets/x64win/ws2_32.lib").unlink()
            candidate = root / "candidate"
            result = compose(tree, candidate)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("ws2_32.lib", result.stderr)
            self.assertFalse(candidate.exists())


class LinkInputConsumerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.producer = self.root / "fixture producer"
        platform = self.producer / "platform"
        platform.mkdir(parents=True)
        for name in ("main.roc", "main-wayland.roc"):
            shutil.copyfile(release.ROOT / "platform" / name, platform / name)
        marker = self.producer / fingerprint.MARKER
        marker.parent.mkdir(parents=True)
        marker.write_bytes((release.ROOT / fingerprint.MARKER).read_bytes())
        (self.producer / fingerprint.INVENTORY).write_text(
            "\n".join([fingerprint.MARKER, fingerprint.INVENTORY,
                       "platform/main-wayland.roc", "platform/main.roc", ""]),
            encoding="utf-8",
        )
        for arguments in (
            ["init", "-q"],
            ["add", "--", "dependencies", "platform"],
            ["-c", "user.email=test@example.com", "-c", "user.name=Test",
             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "fixture producer"],
        ):
            subprocess.run(["git", "-C", str(self.producer), *arguments], check=True, capture_output=True)

        self.candidate = self.root / "candidate"
        self.manifest = candidate_fixture(self.root, input_fingerprint=fingerprint.input_fingerprint(self.producer))
        self.cache = self.root / "locked cache"
        self.cache.mkdir()
        self.staging = self.root / "temporary stages"
        self.staging.mkdir()
        self.destination = self.root / "installed files"
        host = self.destination / "targets/x64v1glibc/libhost.a"
        host.parent.mkdir(parents=True)
        host.write_bytes(b"existing host archive")
        (self.destination / "unrelated.txt").write_bytes(b"unrelated")

    def archive(self, profile: str) -> Path:
        return self.candidate / self.manifest["assets"][profile]["asset"]

    def reseal(self, profile: str, archive: bytes) -> None:
        self.archive(profile).write_bytes(archive)
        self.manifest["assets"][profile].update(size=len(archive), sha256=hashlib.sha256(archive).hexdigest())
        (self.candidate / "build-input-release.json").write_text(json.dumps(self.manifest), encoding="utf-8")

    def seed_locked_cache(self) -> Path:
        for profile, asset in self.manifest["assets"].items():
            shutil.copyfile(self.archive(profile), self.cache / f"{asset['sha256']}-{asset['asset']}")
        return lock_for(self.root, self.manifest)

    def install(self, *profiles: str, lock: Path | None = None, targets_only: bool = True) -> subprocess.CompletedProcess:
        source = (["install-candidate", str(self.producer), str(self.candidate)] if lock is None
                  else ["install", str(self.producer), str(lock), str(self.cache)])
        mode = ["--targets-only"] if targets_only else []
        selectors = [arg for profile in profiles for arg in ("--profile", profile)]
        result = subprocess.run(
            ["roc-stable", "scripts/install_link_inputs.roc", "--", *source, str(self.destination),
             *mode, *selectors],
            cwd=release.ROOT,
            env=os.environ | {key: str(self.staging) for key in ("TMPDIR", "TEMP", "TMP")},
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual([], list(self.staging.iterdir()))
        return result

    @staticmethod
    def snapshot(directory: Path) -> dict[Path, bytes | None]:
        return {item.relative_to(directory): None if item.is_dir() else item.read_bytes()
                for item in directory.rglob("*")}

    def assert_refusal(self, diagnostic: str, *profiles: str, lock: Path | None = None) -> None:
        installed = self.snapshot(self.destination)
        cached = self.snapshot(self.cache)
        result = self.install(*profiles, lock=lock)
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn(diagnostic, result.stderr)
        self.assertEqual(installed, self.snapshot(self.destination))
        self.assertEqual(cached, self.snapshot(self.cache))

    def assert_archive_refusal(self, profile: str, diagnostic: str) -> None:
        lock = self.seed_locked_cache()
        # Admit a good profile first so an early merge would change the destination.
        for mode, reviewed in (("candidate", None), ("locked cache", lock)):
            with self.subTest(mode=mode):
                self.assert_refusal(diagnostic, "arm64mac", profile, lock=reviewed)

    def test_sealed_candidate_and_locked_profile_preserve_existing_output(self):
        profile = "x64v1glibc-x11"
        lock = self.seed_locked_cache()
        host = Path("targets/x64v1glibc/libhost.a")
        unrelated = {host: b"existing host archive", Path("unrelated.txt"): b"unrelated"}
        existing = self.destination
        for mode, reviewed, targets_only in (
            ("candidate", None, True), ("candidate", None, False),
            ("locked cache", lock, True), ("locked cache", lock, False),
        ):
            with self.subTest(mode=mode, targets_only=targets_only):
                expected = unrelated | {Path(name): f"{profile}:{name}".encode()
                                        for name in release.inventory(profile)
                                        if not targets_only or name.startswith("targets/")}
                self.destination = self.root / f"{mode} targets-only={targets_only}"
                shutil.copytree(existing, self.destination)
                result = self.install(profile, lock=reviewed, targets_only=targets_only)
                self.assertEqual(0, result.returncode, result.stderr)
                files = {name: value for name, value in self.snapshot(self.destination).items() if value is not None}
                self.assertEqual(expected, files)

    def test_refuses_x11_and_wayland_in_the_same_install_before_writes(self):
        lock = self.seed_locked_cache()
        for mode, reviewed in (("candidate", None), ("locked cache", lock)):
            with self.subTest(mode=mode):
                self.assert_refusal(
                    "profiles sharing a Roc target cannot be installed together",
                    "x64v1glibc-x11", "x64v1glibc-wayland", lock=reviewed,
                )

    def test_refuses_unsafe_members_in_a_sealed_archive_before_writes(self):
        profile = "x64mac"
        clean = self.root / "clean.tar"
        clean.write_bytes(self.archive(profile).read_bytes())
        altered = self.root / "altered.tar"
        link = tarfile.TarInfo("targets/x64mac/linked.a")
        link.type, link.linkname = tarfile.SYMTYPE, "../outside"
        device = tarfile.TarInfo("targets/x64mac/device")
        device.type = tarfile.CHRTYPE
        traversal = tarfile.TarInfo("../outside")
        for variant, edit in (
            ("symlink", lambda members: members + [(link, b"")]),
            ("device", lambda members: members + [(device, b"")]),
            ("traversal", lambda members: members + [(traversal, b"")]),
            ("duplicate", lambda members: members + [members[0]]),
        ):
            with self.subTest(variant=variant):
                retar(clean, altered, edit)
                self.reseal(profile, altered.read_bytes())
                self.assert_archive_refusal(profile, "unsafe or duplicate archive member")

    def test_refuses_manifest_declared_extra_file_before_writes(self):
        profile = "x64mac"
        extra = tarfile.TarInfo("targets/x64mac/extra.a")
        payload = b"unexpected bytes"
        extra.size = len(payload)

        def add_extra(members):
            for entry, data in members:
                if entry.name == release.MANIFEST:
                    manifest = json.loads(data)
                    manifest["files"][extra.name] = {"sha256": hashlib.sha256(payload).hexdigest(), "size": len(payload)}
                    data = json.dumps(manifest).encode()
                    entry.size = len(data)
                yield entry, data
            yield extra, payload

        altered = self.root / "altered.tar"
        retar(self.archive(profile), altered, add_extra)
        self.reseal(profile, altered.read_bytes())
        self.assert_archive_refusal(profile, "undeclared ['targets/x64mac/extra.a']")

    def test_refuses_wayland_resealed_as_x11_before_writes(self):
        profile = "x64v1glibc-x11"
        self.reseal(profile, self.archive("x64v1glibc-wayland").read_bytes())
        self.assert_archive_refusal(profile, "does not identify the locked x64v1glibc-x11 profile")

    def test_refuses_stale_or_incomplete_lock_before_writes(self):
        lock = self.seed_locked_cache()
        original = lock.read_bytes()
        for variant, diagnostic in (
            ("stale", "link-inputs.lock.json is stale"),
            ("incomplete", "linker-input lock must select every profile exactly once"),
        ):
            with self.subTest(variant=variant):
                modified = json.loads(original)
                if variant == "stale":
                    modified["source"]["input_fingerprint"] = "0" * 64
                else:
                    del modified["targets"]["x64v1glibc-wayland"]
                lock.write_text(json.dumps(modified), encoding="utf-8")
                self.assert_refusal(diagnostic, "x64mac", lock=lock)


if __name__ == "__main__":
    unittest.main()
