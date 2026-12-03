"""Compiler-free linker-input inventory tests and shared release fixtures."""

import hashlib
import io
import json
from pathlib import Path
import re
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import link_input_fingerprint as fingerprint  # noqa: E402
import link_input_release as release  # noqa: E402

FINGERPRINT = "f" * 64


def producer_tree(root: Path) -> Path:
    """A fake `zig build link-inputs` output: distinct bytes per profile and file."""
    tree = root / "tree"
    for profile in release.PROFILES:
        for name in release.inventory(profile):
            path = tree / profile / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(f"{profile}:{name}".encode())
    return tree


def candidate_fixture(root: Path, input_fingerprint: str = FINGERPRINT) -> dict:
    """Write synthetic linker-input archives for consumer tests."""
    tree = producer_tree(root)
    directory = root / "candidate"
    directory.mkdir()
    assets = {}
    for profile, target in release.PROFILES.items():
        files = {name: (tree / profile / name).read_bytes() for name in release.inventory(profile)}
        info = {
            "schema_version": 1, "kind": release.KIND, "profile": profile, "target": target,
            "input_fingerprint": input_fingerprint,
            "files": {name: {"sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}
                      for name, data in files.items()},
        }
        files[release.MANIFEST] = json.dumps(info).encode()
        archive = directory / f"link-inputs-{profile}.tar"
        with tarfile.open(archive, "w", format=tarfile.USTAR_FORMAT) as packed:
            for name, data in sorted(files.items()):
                member = tarfile.TarInfo(name)
                member.size = len(data)
                packed.addfile(member, io.BytesIO(data))
        assets[profile] = {"asset": archive.name, "size": archive.stat().st_size,
                           "sha256": hashlib.sha256(archive.read_bytes()).hexdigest()}
    source = {"repository": release.REPOSITORY, "sha": "a" * 40, "ref": "refs/heads/link-inputs",
              "workflow": release.WORKFLOW, "input_fingerprint": input_fingerprint}
    manifest = {"schema_version": 1, "kind": release.KIND, "source": source, "assets": assets}
    (directory / "build-input-release.json").write_text(json.dumps(manifest), encoding="utf-8")
    return manifest


def lock_for(root: Path, manifest: dict) -> Path:
    digest = hashlib.sha256((root / "candidate/build-input-release.json").read_bytes()).hexdigest()
    lock = {
        "schema_version": 1, "kind": release.KIND, "repository": release.REPOSITORY,
        "release": f"link-inputs-sha256-{digest}",
        "manifest": {"asset": "build-input-release.json", "sha256": digest},
        "source": manifest["source"], "targets": manifest["assets"],
    }
    path = root / "link-inputs.lock.json"
    path.write_text(json.dumps(lock))
    return path


def retar(source: Path, output: Path, edit) -> None:
    """Rewrite an archive's members through `edit(list of (TarInfo, bytes))`."""
    with tarfile.open(source) as packed:
        members = [(m, packed.extractfile(m).read()) for m in packed]
    with tarfile.open(output, "w", format=tarfile.USTAR_FORMAT) as packed:
        for member, data in edit(members):
            packed.addfile(member, io.BytesIO(data) if member.isfile() else None)


class ProfileHeaderTests(unittest.TestCase):
    def test_every_platform_input_except_host_and_app_is_released(self):
        for header in ("platform/main.roc", "platform/main-wayland.roc"):
            text = (release.ROOT / header).read_text()
            self.assertIn('"libhost.a"', text)
        self.assertEqual(release.declared_inputs("x64v1glibc-x11"), sorted(
            ["Scrt1.o", "crti.o", "libraylib.a", "libmsf_gif.a", "libvpx.a", "libsqlite3.a",
             "libm.so", "libX11.so", "libc.so", "crtn.o"]))
        self.assertNotIn("libX11.so", release.declared_inputs("x64v1glibc-wayland"))
        self.assertIn("bcryptprimitives.lib", release.declared_inputs("x64win"))
        self.assertNotIn("host.lib", release.declared_inputs("x64win"))


class ProducerInventoryTests(unittest.TestCase):
    def test_roc_executable_import_closure_is_fingerprinted(self):
        inventory = set(fingerprint.source_paths((release.ROOT / fingerprint.INVENTORY).read_bytes()))
        pending = [
            "scripts/install_link_inputs.roc",
            "scripts/link_input_release.roc",
            "scripts/verify_link_inputs.roc",
        ]
        walked = set()
        while pending:
            source = pending.pop()
            if source in walked:
                continue
            walked.add(source)
            contents = (release.ROOT / source).read_text()
            for name in re.findall(r"^import (?:src/)?([A-Z][A-Za-z0-9_]*)$", contents, re.MULTILINE):
                pending.append(f"scripts/src/{name}.roc")
        self.assertFalse(walked - inventory, sorted(walked - inventory))

    def test_v2_keeps_controls_and_rejects_paths_outside_the_checkout(self):
        inventory = f"{fingerprint.MARKER}\n{fingerprint.INVENTORY}\n"
        self.assertEqual(fingerprint.source_paths(inventory.encode()),
                         [fingerprint.MARKER, fingerprint.INVENTORY])
        for malformed in (f"../elsewhere\n{inventory}", f"{inventory}{fingerprint.INVENTORY}\n",
                          f"{fingerprint.INVENTORY}\n"):
            with self.subTest(malformed=malformed):
                with self.assertRaisesRegex(ValueError, "invalid linker-input producer source inventory"):
                    fingerprint.source_paths(malformed.encode())


if __name__ == "__main__":
    unittest.main()
