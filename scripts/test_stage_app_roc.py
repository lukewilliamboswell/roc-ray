"""Compare the held application stager with the existing Python stager."""

import os
from pathlib import Path, PureWindowsPath
from subprocess import CompletedProcess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from local_bundles import (
    LocalBundleError,
    ServedPackages,
    run_staged_roc_script,
    serve_packages,
    stage_app as stage_app_legacy,
    stage_platform_source,
)
from stage_app_roc import stage_app


ROOT = Path(__file__).resolve().parent.parent


class StagedRocScriptTest(unittest.TestCase):
    def test_windows_watcher_receives_checkout_relative_source(self):
        root = PureWindowsPath(r"\\?\C:\Tutorial checkout")
        scratch = PureWindowsPath(r"\\?\C:\Tutorial staging")
        script = root / "scripts" / "stage_platform_source.roc"

        with patch("local_bundles.IS_WINDOWS", True), patch("local_bundles.run_staged_worker") as run:
            run_staged_roc_script(script, str(root), str(scratch), cwd=root, capture_output=True)

        run.assert_called_once_with(
            ["roc-stable", r"scripts\stage_platform_source.roc", "--", str(root), str(scratch)],
            cwd=root,
            capture_output=True,
        )

    def test_windows_app_stager_keeps_caller_relative_paths(self):
        entry = Path("relative app with spaces/main.roc")
        platform = Path("relative platform/main.roc")
        with TemporaryDirectory() as temporary:
            scratch = Path(temporary)
            destination = scratch / "application"
            destination.mkdir()
            staged = destination / entry.name
            staged.touch()
            packages = ServedPackages("source", "", None, platform, scratch, scratch)
            with (
                patch("stage_app_roc.IS_WINDOWS", True),
                patch("local_bundles.IS_WINDOWS", True),
                patch("local_bundles.run_staged_worker") as run,
            ):
                run.return_value = CompletedProcess([], 0)
                self.assertEqual(staged, stage_app(entry, packages, destination))

            run.assert_called_once_with(
                ["roc-stable", str(Path("scripts/stage_app.roc")), "--", str(entry.absolute()),
                 str(destination), "source", str(platform.absolute())],
                cwd=ROOT, env=None, capture_output=True,
            )


def contents(directory: Path) -> dict[Path, bytes]:
    return {
        file.relative_to(directory): file.read_bytes()
        for file in directory.rglob("*")
        if file.is_file()
    }


class AppStageTest(unittest.TestCase):
    def test_windows_source_stage_materializes_linker_inputs(self):
        with TemporaryDirectory(prefix="rr-stage-win-targets-") as temporary:
            root = Path(temporary)
            platform = root / "platform"
            host = platform / "targets/x64win/host.lib"
            host.parent.mkdir(parents=True)
            host.write_bytes(b"native host")
            (platform / "main.roc").write_text("fixture\n", encoding="utf-8")
            sysroot = platform / "targets/macos-sysroot/usr/lib"
            sysroot.mkdir(parents=True)
            (sysroot / "libSystem.tbd").write_bytes(b"original interfaces")
            override = root / "candidate"
            (override / "usr/lib").mkdir(parents=True)
            (override / "usr/lib/libSystem.tbd").write_bytes(b"candidate interfaces")

            for interfaces, expected in [("", b"original interfaces"), (str(override), b"candidate interfaces")]:
                with self.subTest(interfaces=interfaces):
                    staged = root / ("override" if interfaces else "ordinary")
                    with (
                        patch("local_bundles.IS_WINDOWS", True),
                        patch.dict(os.environ, ROC_RAY_MACOS_INTERFACES_DIR=interfaces),
                    ):
                        self.assertEqual(staged / "main.roc", stage_platform_source(root, staged))

                    targets = staged / "targets"
                    self.assertFalse(targets.is_symlink())
                    self.assertFalse((targets / "x64win").is_symlink())
                    self.assertEqual((targets / "x64win/host.lib").read_bytes(), host.read_bytes())
                    self.assertEqual((targets / "macos-sysroot/usr/lib/libSystem.tbd").read_bytes(), expected)

    def compare(self, entry: Path, packages: ServedPackages) -> Path:
        scratch = packages.scratch_dir
        old = scratch / "legacy" / entry.parent.name
        new = scratch / "roc" / entry.parent.name
        original = contents(entry.parent)

        self.assertEqual(stage_app_legacy(entry, packages, old), old / entry.name)
        staged = stage_app(entry, packages, new)
        self.assertEqual(staged, new / entry.name)
        self.assertEqual(contents(old), contents(new))
        self.assertEqual(contents(entry.parent), original)
        return staged

    def test_real_source_staging(self):
        with serve_packages(ROOT, mode="source", stable_port=False) as packages:
            for name in ("live_plot", "cave_climb", "roc-doom-e1m1"):
                with self.subTest(example=name):
                    self.compare(ROOT / "examples" / name / "main.roc", packages)
        self.assertFalse(packages.scratch_dir.exists())

    def test_bundle_reference_and_nested_embed(self):
        with TemporaryDirectory(prefix="rr-stage-app-test-") as temporary:
            root = Path(temporary)
            source = root / "application with spaces"
            nested = source / "modules"
            nested.mkdir(parents=True)
            data = source / "assets"
            data.mkdir()
            entry = source / "alternate.roc"
            dependency = b'https://example.test/other.tar.zst'
            entry.write_bytes(
                b'app [main!] { rr: platform "old", other: "' + dependency
                + b'" }\r\nimport Nested\r\n'
            )
            (nested / "Nested.roc").write_bytes(
                'import Other\rimport "../assets/snø data.bin" as data : List(U8)\r'.encode()
            )
            payload = b"\0\xff\x1b"
            (data / "snø data.bin").write_bytes(payload)
            (data / "runtime.png").write_bytes(b"opened only at runtime")
            # Keep the module filename and up-level embed resolvable from the
            # staged entry's directory layout.
            (nested / "Other.roc").write_text("Other := [].{}\n", encoding="utf-8")
            scratch = root / "scratch"
            scratch.mkdir()
            url = "http://127.0.0.1:8765/platform.tar.zst"
            packages = ServedPackages("bundle", url, url, None, scratch, scratch)

            staged = self.compare(entry, packages)
            self.assertIn(url.encode(), staged.read_bytes())
            self.assertIn(dependency, staged.read_bytes())
            self.assertEqual((staged.parent / "assets/snø data.bin").read_bytes(), payload)
            self.assertFalse((staged.parent / "assets/runtime.png").exists())

    @unittest.skipUnless(os.name == "nt", "requires native Windows file access")
    def test_verbatim_entry_stages_nested_relative_embed(self):
        with TemporaryDirectory(prefix="rr-stage-app-verbatim-") as temporary:
            scratch = Path(temporary).resolve()
            source = scratch / "app with spaces"
            fonts = source / "assets/fonts"
            (source / "modules").mkdir(parents=True)
            fonts.mkdir(parents=True)
            entry = source / "main.roc"
            entry.write_text('app [main!] { rr: platform "old" }\n', encoding="utf-8")
            (source / "modules/Nested.roc").write_text(
                'import "../assets/fonts/fixture.bin" as font : List(U8)\n', encoding="utf-8"
            )
            payload = b"\0\xfffont"
            (fonts / "fixture.bin").write_bytes(payload)
            windows_path = str(entry)
            if windows_path.startswith("\\\\?\\"):
                verbatim = entry
            elif windows_path.startswith("\\\\"):
                verbatim = Path("\\\\?\\UNC\\" + windows_path[2:])
            else:
                verbatim = Path("\\\\?\\" + windows_path)
            url = "http://127.0.0.1:8765/platform.tar.zst"
            packages = ServedPackages("bundle", url, url, None, scratch, scratch)

            staged = stage_app(verbatim, packages, scratch / "staged")

            self.assertEqual(staged, scratch / "staged/main.roc")
            self.assertEqual((staged.parent / "assets/fonts/fixture.bin").read_bytes(), payload)

    def test_refusal_keeps_source_and_existing_destination(self):
        with TemporaryDirectory(prefix="rr-stage-app-test-") as temporary:
            root = Path(temporary)
            source = root / "source"
            source.mkdir()
            scratch = root / "scratch"
            scratch.mkdir()
            entry = source / "main.roc"
            entry.write_text('app [main!] { rr: platform "old" }\n', encoding="utf-8")
            imported = source / "Data.roc"
            url = "http://127.0.0.1:8765/platform.tar.zst"
            packages = ServedPackages("bundle", url, url, None, scratch, scratch)
            destination = scratch / "app"

            for embed, refusal in [
                ("missing.bin", "which does not exist"),
                ("../outside.bin", "which is outside"),
                ("missing/../../outside.bin", "which is outside"),
            ]:
                with self.subTest(embed=embed):
                    imported.write_text(f'import "{embed}" as data : List(U8)\n', encoding="utf-8")
                    with self.assertRaisesRegex(LocalBundleError, refusal):
                        stage_app_legacy(entry, packages, scratch / "legacy")
                    original = contents(source)
                    with self.assertRaisesRegex(LocalBundleError, refusal):
                        stage_app(entry, packages, destination)
                    self.assertFalse(destination.exists())
                    self.assertEqual(list(scratch.glob("rr-app-stage-*")), [])
                    self.assertEqual(contents(source), original)

            with self.assertRaisesRegex(LocalBundleError, "overlaps the source"):
                stage_app(entry, packages, source / "scratch")
            destination.mkdir()
            sentinel = destination / "already-present"
            sentinel.write_bytes(b"must remain")
            with self.assertRaisesRegex(LocalBundleError, "already exists"):
                stage_app(entry, packages, destination)
            self.assertEqual(contents(destination), {Path("already-present"): b"must remain"})


if __name__ == "__main__":
    unittest.main()
