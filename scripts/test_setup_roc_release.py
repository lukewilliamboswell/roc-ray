#!/usr/bin/env python3
"""Tests for the compiler installer used by the Windows release lane."""

import hashlib
import json
import os
import shutil
import tempfile
import unittest
import unittest.mock
import zipfile
from pathlib import Path

import setup_roc_release


class NumberedCompilerTests(unittest.TestCase):
    def test_rejects_unpinned_version(self) -> None:
        with self.assertRaisesRegex(ValueError, "expected a numbered Roc release"):
            setup_roc_release.install("latest", Path("."), Path("path"), Path("env"))

    def test_verifies_windows_archive_before_exposing_compiler_and_cache(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            name = "roc-windows_x86_64-0.1.0"
            archive = root / f"{name}.zip"
            with zipfile.ZipFile(archive, "w") as bundle:
                bundle.writestr(f"{name}/roc.exe", b"compiler fixture")
                bundle.writestr(f"{name}/LICENSE", "license fixture")
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            github_path = root / "github-path"
            github_env = root / "github-env"
            release = {
                "tag_name": "0.1.0",
                "immutable": True,
                "draft": False,
                "prerelease": False,
                "assets": [{"name": archive.name, "digest": "sha256:" + "0" * 64}],
            }

            def download(args, *, check):
                self.assertTrue(check)
                self.assertEqual(["gh", "release", "download", "0.1.0"], args[:4])
                self.assertEqual(archive.name, args[args.index("--pattern") + 1])
                shutil.copy2(archive, Path(args[args.index("--dir") + 1]) / archive.name)

            with (
                unittest.mock.patch.dict(os.environ, {"RUNNER_OS": "Windows", "RUNNER_ARCH": "X64"}),
                unittest.mock.patch.object(
                    setup_roc_release.subprocess, "check_output", side_effect=lambda _: json.dumps(release).encode()
                ),
                unittest.mock.patch.object(setup_roc_release.subprocess, "run", side_effect=download),
            ):
                with self.assertRaisesRegex(ValueError, "expected sha256"):
                    setup_roc_release.install("0.1.0", root, github_path, github_env)
                self.assertFalse(github_path.exists())
                self.assertFalse(github_env.exists())
                release["assets"][0]["digest"] = f"sha256:{digest}"
                setup_roc_release.install("0.1.0", root, github_path, github_env)

            compiler = Path(github_path.read_text().strip())
            self.assertEqual(b"compiler fixture", (compiler / "roc.exe").read_bytes())
            self.assertEqual("license fixture", (compiler / "LICENSE").read_text())
            cache = Path(github_env.read_text().strip().removeprefix("ROC_CACHE_DIR="))
            self.assertEqual(compiler.parent, cache.parent)
            self.assertEqual([], list(cache.iterdir()))


if __name__ == "__main__":
    unittest.main()
