#!/usr/bin/env python3
"""Focused tests for the release workflow helpers."""

from __future__ import annotations

import importlib.util
import argparse
import hashlib
import json
import subprocess
import sys
import tempfile
import os
import shutil
import unittest
import unittest.mock
import zipfile
from pathlib import Path

import setup_roc_release


SPEC = importlib.util.spec_from_file_location(
    "release_helpers", Path(__file__).with_name("release_helpers.py")
)
assert SPEC and SPEC.loader
helpers = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = helpers
SPEC.loader.exec_module(helpers)
markdown = sys.modules["release_notes_markdown"]

BUNDLE_URL = "https://github.com/lukewilliamboswell/roc-ray/releases/download/0.9.0/roc-ray-0.9.0.tar.zst"
NEXT_URL = "https://github.com/lukewilliamboswell/roc-ray/releases/download/0.10.0/roc-ray-0.10.0.tar.zst"

APP_HEADER = 'app [init!, render!] {{ rr: platform "{ref}" }}\n\nmain = 1\n'


ARCHIVE = "roc-ray-examples-0.10.0"


def SPEC_CASE(path: str) -> dict:
    return {"path": path, "cases": [{"name": "headless", "args": ["--host-headless"], "stdin": "", "stdout": "", "stderr": "", "exit_code": 0}]}


def git(root: Path, *arguments: str) -> None:
    subprocess.run(["git", *arguments], cwd=root, check=True, capture_output=True, text=True)


class PackageExamplesTests(unittest.TestCase):
    def run_cli(self, *arguments: str, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(Path(__file__).with_name("release_helpers.py")), *arguments],
            text=True,
            capture_output=True,
            check=False,
            cwd=cwd,
        )

    def make_repo(self, root: Path) -> Path:
        """A miniature repository with two examples, an asset, and junk to exclude."""
        (root / "platform").mkdir()
        (root / "platform" / "main.roc").write_text('platform "" packages {}\n')
        examples = root / "examples"
        (examples / "pong" / "assets").mkdir(parents=True)
        (examples / "gallery").mkdir(parents=True)
        (examples / "snake").mkdir(parents=True)
        (examples / "README.md").write_text("# Example gallery\n", encoding="utf-8")
        (examples / "pong" / "main.roc").write_text(
            APP_HEADER.format(ref="../../platform/main.roc"), encoding="utf-8"
        )
        (examples / "pong" / "assets" / "ball.png").write_bytes(b"\x89PNG ball")
        (examples / "snake" / "main.roc").write_text(
            APP_HEADER.format(ref=BUNDLE_URL), encoding="utf-8"
        )
        (examples / "snake" / "Board.roc").write_text("module []\n", encoding="utf-8")
        (examples / "gallery" / "pong.webp").write_bytes(b"RIFF gallery")
        (root / "test").mkdir()
        (root / "test" / "examples-spec.json").write_text(
            json.dumps({"_readme": ["recorded output"], "apps": [SPEC_CASE("examples/pong/main.roc"), SPEC_CASE("examples/snake/main.roc")]}),
            encoding="utf-8",
        )

        git(root, "init", "-q")
        git(root, "config", "user.email", "test@example.com")
        git(root, "config", "user.name", "Test")
        # A scratch repository: never ask the developer's signing key.
        git(root, "config", "commit.gpgsign", "false")
        git(root, "add", "examples", "test")
        git(root, "commit", "-qm", "examples")

        # Untracked build output and capture junk must not reach the archive.
        (examples / "pong" / "main").write_bytes(b"ELF")
        (examples / "snake" / "captures").mkdir()
        (examples / "snake" / "captures" / "run.gif").write_bytes(b"GIF")
        return examples

    def package(self, root: Path, output: Path, url: str = NEXT_URL, tag: str = "0.10.0"):
        return self.run_cli(
            "package-examples",
            "--bundle-url",
            url,
            "--tag",
            tag,
            "--examples-dir",
            "examples",
            "--output",
            str(output),
            cwd=root,
        )

    def test_zip_holds_tracked_files_with_rewritten_headers(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.make_repo(root)
            output = root / "out" / f"{ARCHIVE}.zip"

            # The helper reads the working tree it is run from, so the scratch
            # repository stands in for a release checkout.
            result = self.run_cli(
                "package-examples",
                "--bundle-url",
                NEXT_URL,
                "--tag",
                "0.10.0",
                "--output",
                str(output),
                cwd=root,
            )
            self.assertEqual(0, result.returncode, result.stderr)

            with zipfile.ZipFile(output) as archive:
                names = sorted(archive.namelist())
                pong = archive.read(f"{ARCHIVE}/examples/pong/main.roc").decode("utf-8")
                snake = archive.read(f"{ARCHIVE}/examples/snake/main.roc").decode("utf-8")
                ball = archive.read(f"{ARCHIVE}/examples/pong/assets/ball.png")
                spec = json.loads(archive.read(f"{ARCHIVE}/spec.json"))
                readme = archive.read(f"{ARCHIVE}/README.md").decode("utf-8")
                stamps = {info.date_time for info in archive.infolist()}
                modes = {info.external_attr >> 16 for info in archive.infolist()}

            # One root folder, named for the archive, as the nightly
            # compatibility runner requires.
            self.assertEqual(
                [
                    f"{ARCHIVE}/README.md",
                    f"{ARCHIVE}/examples/README.md",
                    f"{ARCHIVE}/examples/pong/assets/ball.png",
                    f"{ARCHIVE}/examples/pong/main.roc",
                    f"{ARCHIVE}/examples/snake/Board.roc",
                    f"{ARCHIVE}/examples/snake/main.roc",
                    f"{ARCHIVE}/spec.json",
                ],
                names,
            )
            self.assertIn(f'platform "{NEXT_URL}"', pong)
            self.assertIn(f'platform "{NEXT_URL}"', snake)
            self.assertNotIn("../../platform/main.roc", pong)
            self.assertNotIn(BUNDLE_URL, snake)
            # The archive differs from the checkout only in the platform URL.
            self.assertEqual(APP_HEADER.format(ref=NEXT_URL), pong)
            self.assertEqual(APP_HEADER.format(ref=NEXT_URL), snake)
            self.assertNotIn("roc:", pong)
            self.assertEqual(
                APP_HEADER.format(ref="../../platform/main.roc"),
                (root / "examples/pong/main.roc").read_text(),
            )
            self.assertEqual(b"\x89PNG ball", ball)
            self.assertNotIn(f"{ARCHIVE}/examples/gallery/pong.webp", names)
            self.assertEqual({(1980, 1, 1, 0, 0, 0)}, stamps)
            # Every member is a regular file: the nightly compatibility
            # runner rejects any other type, and so a missing type field.
            self.assertEqual({0o100644}, modes)
            self.assertEqual(
                {
                    "schema_version": 1,
                    "release": "0.10.0",
                    "dependencies": [NEXT_URL],
                    "apps": [SPEC_CASE("examples/pong/main.roc"), SPEC_CASE("examples/snake/main.roc")],
                },
                spec,
            )
            self.assertIn(NEXT_URL, readme)

    def test_archived_launcher_runs_the_built_app_beside_its_assets(self) -> None:
        import test_examples_archive as runner

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            examples = self.make_repo(root)
            launcher = examples / "pong" / "fixture.py"
            launcher.write_text(
                "import subprocess, sys\n"
                "raise SystemExit(subprocess.call([sys.executable, *sys.argv[1:], 'fixture']))\n",
                encoding="utf-8",
            )
            git(root, "add", "examples")
            spec_path = root / "test" / "examples-spec.json"
            recorded = json.loads(spec_path.read_text())
            app = recorded["apps"][0]
            app["run"] = [sys.executable, "{suite}/examples/pong/fixture.py", "{executable}"]
            app["build_args"] = ["--specialize=yes"]
            app["cases"][0].update(
                args=["case"], stdin="input", stdout="89504e472062616c6c input case fixture\n",
            )
            spec_path.write_text(json.dumps(recorded), encoding="utf-8")
            output = root / f"{ARCHIVE}.zip"
            self.assertEqual(0, self.package(root, output).returncode)
            suite = runner.extract(output, root / "extracted")
            spec = json.loads((suite / "spec.json").read_text())
            # Execute a real asset reader. Only compiler work is simulated;
            # neither the case's working directory nor file access is mocked.
            spec["apps"] = spec["apps"][:1]
            real_run = runner.run
            compiler_directories = []

            def compile_or_run(argv, cwd, env, stdin, timeout):
                if argv[0] == "fixture-roc":
                    compiler_directories.append(cwd)
                    if argv[1] == "build":
                        self.assertIn("--specialize=yes", argv)
                    else:
                        self.assertNotIn("--specialize=yes", argv)
                    if argv[1] == "build":
                        executable = Path(next(arg.removeprefix("--output=") for arg in argv if arg.startswith("--output=")))
                        executable.write_text(
                            "from pathlib import Path\n"
                            "import sys\n"
                            "print(Path('assets/ball.png').read_bytes().hex(), sys.stdin.read(), *sys.argv[1:])\n"
                        )
                    return subprocess.CompletedProcess(argv, 0, b"", b"")
                return real_run(argv, cwd, env, stdin, timeout)

            with unittest.mock.patch.object(runner, "run", side_effect=compile_or_run):
                failures = runner.run_suite(
                    "fixture-roc", suite, spec, NEXT_URL, "http://127.0.0.1/bundle.tar.zst",
                    root / "bin", dict(os.environ),
                )
            self.assertEqual([], failures)
            self.assertEqual([suite, suite], compiler_directories)
            self.assertFalse((suite / "assets/ball.png").exists())

    def test_other_app_roots_are_rewritten_too(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            examples = self.make_repo(root)
            (examples / "pong" / "replay.roc").write_text(
                APP_HEADER.format(ref="../../platform/main.roc"), encoding="utf-8"
            )
            git(root, "add", "examples")
            git(root, "commit", "-qm", "replay")
            output = root / f"{ARCHIVE}.zip"
            self.assertEqual(0, self.package(root, output).returncode)
            with zipfile.ZipFile(output) as archive:
                replay = archive.read(f"{ARCHIVE}/examples/pong/replay.roc").decode("utf-8")
            self.assertEqual(APP_HEADER.format(ref=NEXT_URL), replay)

    def test_spec_must_list_every_packaged_app(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.make_repo(root)
            (root / "test" / "examples-spec.json").write_text(
                json.dumps({"apps": [SPEC_CASE("examples/pong/main.roc"), SPEC_CASE("examples/gone/main.roc")]}),
                encoding="utf-8",
            )
            result = self.package(root, root / f"{ARCHIVE}.zip")
            self.assertEqual(1, result.returncode)
            self.assertIn("examples/snake/main.roc", result.stderr)
            self.assertIn("examples/gone/main.roc", result.stderr)
            self.assertFalse((root / f"{ARCHIVE}.zip").exists())

    def test_default_output_name_uses_the_tag(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.make_repo(root)
            result = self.run_cli(
                "package-examples",
                "--bundle-url",
                NEXT_URL,
                "--tag",
                "0.10.0",
                "--output-dir",
                str(root / ".release"),
                cwd=root,
            )
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertTrue((root / ".release" / f"{ARCHIVE}.zip").is_file())

    def test_unrecognized_header_fails_loudly(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            examples = self.make_repo(root)
            (examples / "snake" / "main.roc").write_text(
                APP_HEADER.format(ref="https://example.com/other.tar.zst"), encoding="utf-8"
            )
            output = root / f"{ARCHIVE}.zip"
            result = self.package(root, output)
            self.assertEqual(1, result.returncode)
            self.assertIn("examples/snake/main.roc", result.stderr)
            self.assertIn("found 0", result.stderr)

    def test_example_directory_without_a_main_roc_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            examples = self.make_repo(root)
            (examples / "orphan").mkdir()
            (examples / "orphan" / "Notes.roc").write_text("module []\n", encoding="utf-8")
            git(root, "add", "examples")
            git(root, "commit", "-qm", "orphan")

            output = root / f"{ARCHIVE}.zip"
            result = self.package(root, output)
            self.assertEqual(1, result.returncode)
            self.assertIn("orphan", result.stderr)
            self.assertFalse(output.exists())

    def test_bundle_url_is_validated(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.make_repo(root)
            result = self.package(root, root / "out.zip", url="http://example.com/not-a-bundle")
            self.assertEqual(1, result.returncode)
            self.assertIn("invalid previous release URL", result.stderr)

    def test_url_is_resolved_from_release_bundle_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.make_repo(root)
            bundles = root / "release-bundles.json"
            bundles.write_text(
                json.dumps(
                    [
                        {"name": "default", "artifact_file": "roc-ray-0.10.0.tar.zst"},
                        {"name": "wayland", "artifact_file": "roc-ray-wayland-0.10.0.tar.zst"},
                    ]
                ),
                encoding="utf-8",
            )
            output = root / f"{ARCHIVE}.zip"
            result = self.run_cli(
                "package-examples",
                "--release-version",
                "0.10.0",
                "--release-bundles",
                str(bundles),
                "--repo",
                "lukewilliamboswell/roc-ray",
                "--output",
                str(output),
                cwd=root,
            )
            self.assertEqual(0, result.returncode, result.stderr)
            with zipfile.ZipFile(output) as archive:
                pong = archive.read(f"{ARCHIVE}/examples/pong/main.roc").decode("utf-8")
            self.assertIn(f'platform "{NEXT_URL}"', pong)


class ResolveDefaultBundleUrlTests(unittest.TestCase):
    def test_prefixed_assets_identify_default_without_release_notes(self) -> None:
        url = "https://example.com/default-abc.tar.zst"
        release = {"assets": [
            {"name": "wayland-def.tar.zst", "browser_download_url": "https://example.com/wayland-def.tar.zst"},
            {"name": "default-abc.tar.zst", "browser_download_url": url},
        ]}
        self.assertEqual(url, helpers.default_url_from_release(release))

    def test_legacy_release_notes_still_identify_default(self) -> None:
        release = {"body": f'### Default bundle\napp [main!] {{ pf: platform "{BUNDLE_URL}" }}\n### Wayland bundle\n'}
        self.assertEqual(BUNDLE_URL, helpers.default_url_from_release(release))

    def test_multiple_default_assets_are_ambiguous(self) -> None:
        release = {"assets": [
            {"name": "default-abc.tar.zst", "browser_download_url": "https://example.com/default-abc.tar.zst"},
            {"name": "default-def.tar.zst", "browser_download_url": "https://example.com/default-def.tar.zst"},
        ]}
        with self.assertRaisesRegex(RuntimeError, "multiple default"):
            helpers.default_url_from_release(release)

    def test_explicit_url_wins(self) -> None:
        self.assertEqual(
            NEXT_URL, helpers.resolve_default_bundle_url(NEXT_URL, "", "", "")
        )

    def test_missing_version_is_reported(self) -> None:
        # CI exports RELEASE_VERSION, which the helper falls back to; clear it
        # so the test sees the same environment everywhere.
        with unittest.mock.patch.dict(os.environ, {}, clear=True):
            with self.assertRaises(RuntimeError):
                helpers.resolve_default_bundle_url("", "", "bundles.json", "owner/repo")


class LatestPlatformReleaseTests(unittest.TestCase):
    def test_skips_dependency_releases_and_keeps_prereleases(self) -> None:
        releases = [
            {"tag_name": "link-inputs-sha256-30c1", "published_at": "2026-09-28T00:46:01Z"},
            {"tag_name": "deps-macos-interfaces-1-20260923.1", "published_at": "2026-09-23T08:56:14Z"},
            {"tag_name": "0.10.0-rc6", "prerelease": True, "published_at": "2026-09-19T10:44:51Z"},
            {"tag_name": "types-0.9.0", "published_at": "2026-08-26T01:07:54Z"},
            {"tag_name": "0.9.0", "published_at": "2026-08-01T00:00:00Z"},
            {"tag_name": "0.11.0", "draft": True, "published_at": None},
        ]
        self.assertEqual(helpers.latest_platform_release(releases)["tag_name"], "0.10.0-rc6")

    def test_no_platform_release(self) -> None:
        self.assertIsNone(helpers.latest_platform_release([{"tag_name": "types-0.9.0"}]))


class AssemblePagesTests(unittest.TestCase):
    def test_manual_at_root_api_beneath_and_old_links_answered(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "manual").mkdir()
            (root / "manual" / "index.html").write_text("manual", encoding="utf-8")
            (root / "api" / "App").mkdir(parents=True)
            (root / "api" / "index.html").write_text("api", encoding="utf-8")
            (root / "api" / "App" / "index.html").write_text("app", encoding="utf-8")
            (root / "site").mkdir()
            (root / "site" / "0.9.0").mkdir()
            args = argparse.Namespace(manual=str(root / "manual"), api=str(root / "api"), repo="owner/repo", output=str(root / "site"))
            helpers.cmd_assemble_pages(args)
            site = root / "site"
            self.assertEqual((site / "index.html").read_text(encoding="utf-8"), "manual")
            self.assertEqual((site / "api" / "App" / "index.html").read_text(encoding="utf-8"), "app")
            self.assertIn('url=../"', (site / "manual" / "index.html").read_text(encoding="utf-8"))
            self.assertIn("https://github.com/owner/repo/releases", (site / "404.html").read_text(encoding="utf-8"))
            self.assertFalse((site / "0.9.0").exists())

    def test_missing_input_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            args = argparse.Namespace(manual=str(root / "none"), api=str(root / "none"), repo="o/r", output=str(root / "site"))
            with self.assertRaises(RuntimeError):
                helpers.cmd_assemble_pages(args)


class PackageDocsTests(unittest.TestCase):
    def make_inputs(self, root: Path) -> argparse.Namespace:
        (root / "site" / "images").mkdir(parents=True)
        (root / "site" / "index.html").write_text("manual", encoding="utf-8")
        (root / "site" / "images" / "a.png").write_bytes(b"png")
        (root / "api" / "App").mkdir(parents=True)
        (root / "api" / "index.html").write_text("api", encoding="utf-8")
        (root / "api" / "App" / "index.html").write_text("app", encoding="utf-8")
        (root / "roc-ray.pdf").write_bytes(b"%PDF-2.0")
        return argparse.Namespace(
            release_version="0.11.0", manual=str(root / "site"), api=str(root / "api"),
            pdf=str(root / "roc-ray.pdf"), output_dir=str(root / "out"),
        )

    def test_one_site_archive_and_one_pdf(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            helpers.cmd_package_docs(self.make_inputs(root))
            out = root / "out"
            self.assertEqual(sorted(path.name for path in out.iterdir()), ["roc-ray-0.11.0.pdf", "roc-ray-docs-0.11.0.zip"])
            self.assertEqual((out / "roc-ray-0.11.0.pdf").read_bytes(), b"%PDF-2.0")
            with zipfile.ZipFile(out / "roc-ray-docs-0.11.0.zip") as archive:
                self.assertEqual(archive.namelist(), [
                    "roc-ray-docs-0.11.0/api/App/index.html",
                    "roc-ray-docs-0.11.0/api/index.html",
                    "roc-ray-docs-0.11.0/images/a.png",
                    "roc-ray-docs-0.11.0/index.html",
                ])

    def test_missing_pdf_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            args = self.make_inputs(root)
            (root / "roc-ray.pdf").unlink()
            with self.assertRaisesRegex(RuntimeError, "no manual PDF"):
                helpers.cmd_package_docs(args)

    def test_missing_api_reference_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            args = self.make_inputs(root)
            shutil.rmtree(root / "api")
            with self.assertRaisesRegex(RuntimeError, "API reference"):
                helpers.cmd_package_docs(args)


class ZipTreeTests(unittest.TestCase):
    def test_files_sit_under_one_prefix_in_a_stable_order(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "site" / "b").mkdir(parents=True)
            (root / "site" / "index.html").write_text("<p>hi</p>", encoding="utf-8")
            (root / "site" / "b" / "a.css").write_text("p{}", encoding="utf-8")
            output = root / "out.zip"
            helpers.zip_tree(root / "site", output, "manual-0.10.0")
            with zipfile.ZipFile(output) as archive:
                self.assertEqual(archive.namelist(), ["manual-0.10.0/b/a.css", "manual-0.10.0/index.html"])

    def test_an_empty_tree_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "site").mkdir()
            with self.assertRaises(RuntimeError):
                helpers.zip_tree(root / "site", root / "out.zip", "manual")


class CompilerVersionTests(unittest.TestCase):
    def test_tested_compiler_prefers_the_resolved_tag(self) -> None:
        self.assertEqual("nightly-2026-10-24-0123456", helpers.tested_compiler(" nightly-2026-10-24-0123456 "))

    def test_tested_compiler_asks_roc_on_path(self) -> None:
        completed = subprocess.CompletedProcess(
            ["roc", "version"], 0, stdout="Roc compiler version nightly-2026-10-24-0123456\n", stderr=""
        )
        with unittest.mock.patch.object(helpers.subprocess, "run", return_value=completed):
            self.assertEqual("nightly-2026-10-24-0123456", helpers.tested_compiler(""))

    def test_tested_compiler_without_roc_fails(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "--roc-version"):
            helpers.tested_compiler("", roc="definitely-not-a-roc-binary")

    def test_stable_compiler_reads_blueprint(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "Blueprint.roc").write_text(
                'Programs([Fetch("roc-stable", Recipes.roc_nightly("nightly-2026-10-23-18478ff"))]),\n',
                encoding="utf-8",
            )
            self.assertEqual("nightly-2026-10-23-18478ff", helpers.stable_compiler("", root))
            self.assertEqual("given", helpers.stable_compiler("given", root))
            (root / "Blueprint.roc").write_text("config = []\n", encoding="utf-8")
            with self.assertRaisesRegex(RuntimeError, "roc-stable"):
                helpers.stable_compiler("", root)

    def test_stable_compiler_matches_this_repository(self) -> None:
        root = Path(__file__).resolve().parent.parent
        self.assertTrue(helpers.stable_compiler("", root).startswith("nightly-"))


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


class ReleaseNotesTests(unittest.TestCase):
    def make_notes(self, root: Path, version: str) -> str:
        bundles = root / "bundles.json"
        bundles.write_text(json.dumps([
            {"name": "default", "artifact_file": f"roc-ray-{version}.tar.zst"},
            {"name": "wayland", "artifact_file": f"roc-ray-wayland-{version}.tar.zst"},
        ]), encoding="utf-8")
        output = root / "release.md"
        args = argparse.Namespace(
            release_version=version, release_bundles=str(bundles), output_file=str(output),
            docs_url="https://example.com/docs/", notes_dir=str(root / "notes"),
            roc_version="nightly-2026-10-24-0123456", roc_stable_version="nightly-2026-10-23-18478ff",
            roc_release_version="0.1.0",
        )
        with unittest.mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "owner/repo"}):
            helpers.cmd_make_release_notes(args)
        return output.read_text(encoding="utf-8")

    def test_uses_versioned_notes_and_keeps_generated_links(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "notes").mkdir()
            (root / "notes" / "0.10.0.md").write_text("# Highlights\n\nNew API.\n", encoding="utf-8")
            body = self.make_notes(root, "0.10.0")
            self.assertTrue(body.startswith("# Highlights\n\nNew API.\n"))
            self.assertIn('platform "https://github.com/owner/repo/releases/download/0.10.0/roc-ray-0.10.0.tar.zst"', body)
            self.assertIn("https://example.com/docs/", body)
            self.assertIn("Built with Roc `nightly-2026-10-24-0123456`", body)
            self.assertIn("verified with Roc `nightly-2026-10-24-0123456` and Roc `0.1.0`", body)
            self.assertIn("`roc-stable` `nightly-2026-10-23-18478ff`", body)
            self.assertNotIn("Supported compiler", body)
            for asset in ("roc-ray-0.10.0.pdf", "roc-ray-docs-0.10.0.zip"):
                self.assertIn(f"https://github.com/owner/repo/releases/download/0.10.0/{asset}", body)
            for retired in ("roc-ray-manual-", "roc-ray-api-docs-"):
                self.assertNotIn(retired, body)

    def test_missing_versioned_notes_uses_generated_intro(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            body = self.make_notes(Path(temporary), "0.11.0")
            self.assertTrue(body.startswith("Release 0.11.0.\n"))

    def test_empty_versioned_notes_are_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "notes").mkdir()
            (root / "notes" / "0.10.0.md").write_text("  \n", encoding="utf-8")
            with self.assertRaisesRegex(RuntimeError, "release notes are empty"):
                self.make_notes(root, "0.10.0")

    def test_asciidoc_notes_are_converted_to_markdown(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "notes").mkdir()
            (root / "notes" / "0.10.0.adoc").write_text(
                "[#release-0.10.0]\n= Highlights\n\n*New* API, see https://example.com[the docs].\n",
                encoding="utf-8",
            )
            body = self.make_notes(root, "0.10.0")
            self.assertTrue(body.startswith("# Highlights\n\n**New** API, see [the docs](https://example.com).\n"))

    def test_notes_in_both_formats_are_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "notes").mkdir()
            (root / "notes" / "0.10.0.adoc").write_text("= A\n", encoding="utf-8")
            (root / "notes" / "0.10.0.md").write_text("# A\n", encoding="utf-8")
            with self.assertRaisesRegex(RuntimeError, "keep one"):
                self.make_notes(root, "0.10.0")

    def test_unsupported_asciidoc_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "notes").mkdir()
            (root / "notes" / "0.10.0.adoc").write_text("= A\n\nimage::shot.png[]\n", encoding="utf-8")
            with self.assertRaisesRegex(RuntimeError, "unsupported"):
                self.make_notes(root, "0.10.0")


class AsciiDocToMarkdownTests(unittest.TestCase):
    def convert(self, source: str) -> str:
        return markdown.convert(source)

    def test_titles_lists_and_continuations(self) -> None:
        source = "\n".join([
            "= Title",
            "",
            "== Section",
            "",
            "* *Bold `code` inside.* Plain text.",
            "+",
            "[source,roc]",
            "----",
            "expect 1 == 1",
            "----",
            "",
            ". First",
            ". Second",
        ])
        self.assertEqual(self.convert(source), "\n".join([
            "# Title",
            "",
            "## Section",
            "",
            "- **Bold `code` inside.** Plain text.",
            "",
            "  ```roc",
            "  expect 1 == 1",
            "  ```",
            "",
            "1. First",
            "1. Second",
            "",
        ]))

    def test_tables_keep_escaped_pipes(self) -> None:
        source = "\n".join([
            '[cols="1,1",options="header"]',
            "|===",
            "|Old |New",
            "|`f(x)` |`App.init(config, \\|io\\| ...)`",
            "|===",
        ])
        self.assertEqual(self.convert(source), "\n".join([
            "| Old | New |",
            "| --- | --- |",
            "| `f(x)` | `App.init(config, \\|io\\| ...)` |",
            "",
        ]))

    def test_links_cross_references_and_breaks(self) -> None:
        source = "See <<upgrading,the guide>> and https://example.com/a[`a`].\n\n'''\n"
        self.assertEqual(
            self.convert(source),
            "See [the guide](#upgrading) and [`a`](https://example.com/a).\n\n---\n",
        )

    def test_xref_macros_keep_only_the_section(self) -> None:
        source = "See xref:releases.adoc#upgrading-from-09[the upgrade guide] and xref:#fixes[fixes].\n"
        self.assertEqual(
            self.convert(source),
            "See [the upgrade guide](#upgrading-from-09) and [fixes](#fixes).\n",
        )

    def test_xref_without_text_fails(self) -> None:
        with self.assertRaises(markdown.ConversionError):
            self.convert("See xref:releases.adoc#fixes[].\n")

    def test_code_spans_are_left_alone(self) -> None:
        self.assertEqual(self.convert("Use `+*_from_bytes!*+` and `gen_*`.\n"), "Use `*_from_bytes!*` and `gen_*`.\n")

    def test_unsupported_constructs_fail(self) -> None:
        for source in ("include::other.adoc[]\n", ":toc: left\n", "....\nx\n....\n", "See <<only-id>>.\n"):
            with self.subTest(source=source):
                with self.assertRaises(markdown.ConversionError):
                    self.convert(source)

    def test_published_notes_convert(self) -> None:
        notes = sorted(Path(__file__).resolve().parents[1].joinpath("docs", "releases").glob("*.*.*.adoc"))
        self.assertTrue(notes, "no release notes found")
        for path in notes:
            with self.subTest(path=path.name):
                self.assertTrue(markdown.convert_file(path).startswith("# "))


if __name__ == "__main__":
    unittest.main()
