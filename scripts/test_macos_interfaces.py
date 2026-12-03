import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

if __package__:
    from .dependency_artifacts import unpack_verified
else:
    from dependency_artifacts import unpack_verified


ROOT = Path(__file__).resolve().parent.parent
GENERATOR = ROOT / "scripts" / "build_macos_interfaces.roc"
CATALOG = json.loads((ROOT / "dependencies/macos-interfaces/interfaces.json").read_text(encoding="utf-8"))
ARCHIVE_NAME = "macos-interfaces-macos-sysroot.tar"
ARCHIVES = ("libhost.a", "libraylib.a", "libmsf_gif.a", "libvpx.a", "libsqlite3.a")


def files(root: Path) -> dict[str, bytes]:
    return {
        item.relative_to(root).as_posix(): item.read_bytes()
        for item in root.rglob("*")
        if item.is_file()
    }


class MacOSInterfaceTests(unittest.TestCase):
    def generate(self, *arguments: str) -> None:
        process = subprocess.run(
            ["roc-stable", str(GENERATOR), *arguments],
            cwd=ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(process.returncode, 0, process.stderr)

    def test_catalog_is_rocray_specific_and_dual_architecture(self):
        self.assertEqual(CATALOG["target"], "x86_64-macos+arm64-macos")
        serialized = json.dumps(CATALOG).lower()
        for foreign_name in ("roc gui", "roc-gui", "gpui", "_objc_msgsend$"):
            self.assertNotIn(foreign_name, serialized)
        self.assertGreater(sum(len(item["symbols"]) for item in CATALOG["libraries"]), 0)
        libraries = {item["name"]: item for item in CATALOG["libraries"]}
        self.assertIn(libraries["Foundation"]["install_name"], libraries["AppKit"]["reexports"])

    def test_generation_is_deterministic_and_binds_all_archives(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archives = root / "archives"
            archives.mkdir()
            expected_hashes = {}
            for name in ARCHIVES:
                contents = name.encode()
                (archives / name).write_bytes(contents)
                expected_hashes[name] = hashlib.sha256(contents).hexdigest()

            self.generate("--archives", str(archives), "--output", str(root / "first"))
            self.generate("--archives", str(archives), "--output", str(root / "second"))
            first = files(root / "first")
            self.assertEqual(first, files(root / "second"))
            self.assertEqual(json.loads(first["manifest.json"])["host_archives_sha256"], expected_hashes)
            for name, content in first.items():
                if name.endswith(".tbd"):
                    self.assertIn(b"x86_64-macos", content)
                    self.assertIn(b"arm64-macos", content)

    def test_release_archive_is_deterministic_and_complete(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.generate("--output", str(root / "first"))
            self.generate("--output", str(root / "second"))
            archive = root / "first" / ARCHIVE_NAME
            self.assertEqual(archive.read_bytes(), (root / "second" / ARCHIVE_NAME).read_bytes())
            entry = {"name": "macos-interfaces", "target": "macos-sysroot"}
            manifest = unpack_verified(archive, entry, root / "unpacked")
            expected = {item["path"] for item in CATALOG["libraries"]}
            expected.update({"interfaces.json", "PROVENANCE.md", "manifest.json"})
            self.assertEqual(set(manifest["files"]), {"targets/macos-sysroot/" + item for item in expected})
            self.assertEqual(set(files(root / "unpacked/targets/macos-sysroot")), expected)
            provenance = json.loads((root / "unpacked/targets/macos-sysroot/manifest.json").read_bytes())
            self.assertNotIn("host_archives_sha256", provenance)
            self.assertEqual(provenance["generator_sha256"], hashlib.sha256(GENERATOR.read_bytes()).hexdigest())

    def test_source_tree_is_the_release_payload(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.generate("--tree", str(root / "tree"))
            self.generate("--output", str(root / "release"))
            entry = {"name": "macos-interfaces", "target": "macos-sysroot"}
            unpack_verified(root / "release" / ARCHIVE_NAME, entry, root / "unpacked")
            self.assertEqual(files(root / "tree"), files(root / "unpacked/targets/macos-sysroot"))


if __name__ == "__main__":
    unittest.main()
