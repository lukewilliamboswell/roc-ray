"""Verify the macOS interface installer with the pinned Roc script compiler."""

import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

if __package__:
    from .test_dependency_artifacts import archive
else:
    from test_dependency_artifacts import archive


ROOT = Path(__file__).resolve().parents[1]


class PrepareDependenciesWorkerTests(unittest.TestCase):
    def test_installs_exact_interface_inventory_and_replaces_old_tree(self) -> None:
        self.check_interface_install()

    def test_rejects_locked_archive_with_inconsistent_embedded_inventory(self) -> None:
        self.check_interface_install(invalid="inventory")

    def test_rejects_locked_archive_with_incorrect_catalog_digest(self) -> None:
        self.check_interface_install(invalid="catalog")

    def check_interface_install(self, *, invalid: str | None = None) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            output = root / "installed interfaces"
            output.mkdir()
            (output / "old").write_bytes(b"previous interface tree")
            files = {
                "interfaces.json": b'{"schema_version":1}\n',
                "manifest.json": b"{}\n",
                "PROVENANCE.md": b"reviewed\n",
                "usr/lib/libSystem.tbd": b"--- !tapi-tbd\n",
            }
            members = {f"targets/macos-sysroot/{name}": data for name, data in files.items()}
            inventory = {
                name: {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
                for name, data in members.items()
            }
            if invalid == "inventory":
                del inventory["targets/macos-sysroot/interfaces.json"]
            catalog_digest = hashlib.sha256(files["interfaces.json"]).hexdigest()
            if invalid == "catalog":
                catalog_digest = "0" * 64
            manifest = {
                "schema_version": 1, "name": "macos-interfaces", "target": "macos-sysroot",
                "catalog_sha256": catalog_digest,
                "files": inventory,
            }

            cache = root / "dependency cache"
            cache.mkdir()
            packed = root / "fixture.tar"
            archive(packed, manifest, members)
            packed_bytes = packed.read_bytes()
            digest = hashlib.sha256(packed_bytes).hexdigest()
            cached = cache / f"{digest}.tar"
            packed.rename(cached)
            lock = root / "dependencies.lock.json"
            lock.write_text(json.dumps({
                "schema_version": 1,
                "artifacts": {
                    "macos-interfaces-macos-sysroot": {
                        "name": "macos-interfaces", "target": "macos-sysroot",
                        "repository": "fixture/project", "release": "fixture",
                        "asset": "fixture.tar", "sha256": digest, "size": len(packed_bytes),
                        "source_sha": "a" * 40, "source_ref": "refs/heads/main",
                        "signer_workflow": "fixture/project/.github/workflows/interfaces.yml",
                        "input_fingerprint": "b" * 64,
                    }
                },
            }), encoding="utf-8")

            result = subprocess.run(
                ["roc-stable", "scripts/prepare_dependencies.roc",
                 "--lock", str(lock), "--cache", str(cache), "--output", str(output)],
                cwd=ROOT, capture_output=True, text=True,
            )
            if invalid is None:
                self.assertEqual(0, result.returncode, result.stderr)
            else:
                self.assertEqual(1, result.returncode, result.stderr)
                error = {
                    "inventory": "dependency file inventory differs from archive",
                    "catalog": "macOS interface release differs from its catalog or inventory",
                }[invalid]
                self.assertIn(error, result.stderr)
            installed = {
                path.relative_to(output).as_posix(): path.read_bytes()
                for path in output.rglob("*") if path.is_file()
            }
            self.assertEqual(files if invalid is None else {"old": b"previous interface tree"}, installed)
            self.assertEqual([], list(root.glob(".macos-interfaces-install-*")))
            self.assertEqual([cached], list(cache.iterdir()))
            self.assertEqual(packed_bytes, cached.read_bytes())


if __name__ == "__main__":
    unittest.main()
