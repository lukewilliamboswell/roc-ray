#!/usr/bin/env python3
"""Focused tests for the release workflow helpers."""

from __future__ import annotations

import binascii
import hashlib
import json
import stat
import struct
import subprocess
import sys
import tempfile
import os
import shutil
import unittest
import unittest.mock
import urllib.request
import warnings
import zipfile
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
ROC_STABLE = shutil.which("roc-stable")


def run_roc(script: str, *arguments: str, cwd: Path | None = None, env=None):
    if ROC_STABLE is None:
        raise RuntimeError("the release command tests require roc-stable")
    return subprocess.run(
        [ROC_STABLE, str(SCRIPTS / script), *arguments],
        cwd=cwd, env=env, capture_output=True, text=True,
    )


class ReleaseCommandTests(unittest.TestCase):
    def command(self, script, args, *, error=None, cwd=None, env=None):
        result = run_roc(script, *args, cwd=cwd, env=env)
        if error is None:
            self.assertEqual(0, result.returncode, result.stderr)
        else:
            self.assertEqual(1, result.returncode, result.stderr)
            self.assertIn(error, result.stderr)
        return result.stdout


BUNDLE_URL = "https://github.com/lukewilliamboswell/roc-ray/releases/download/0.9.0/roc-ray-0.9.0.tar.zst"
NEXT_URL = "https://github.com/lukewilliamboswell/roc-ray/releases/download/0.10.0/roc-ray-0.10.0.tar.zst"

APP_HEADER = 'app [init!, render!] {{ rr: platform "{ref}" }}\n\nmain = 1\n'


ARCHIVE = "roc-ray-examples-0.10.0"


def SPEC_CASE(path: str) -> dict:
    return {"path": path, "cases": [{"name": "headless", "args": ["--host-headless"], "stdin": "", "stdout": "", "stderr": "", "exit_code": 0}]}


def git(root: Path, *arguments: str) -> None:
    subprocess.run(["git", *arguments], cwd=root, check=True, capture_output=True, text=True)


class PackageExamplesTests(unittest.TestCase):
    def make_repo(self, root: Path) -> Path:
        """A miniature repository with two examples, an asset, and junk to exclude."""
        (root / "platform").mkdir()
        (root / "platform" / "main.roc").write_text('platform "" packages {}\n')
        examples = root / "examples"
        (examples / "pong" / "assets").mkdir(parents=True)
        gallery = root / "docs" / "gallery"
        gallery.mkdir(parents=True)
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
        (gallery / "pong.webp").write_bytes(b"RIFF gallery")
        (root / "tests").mkdir()
        (root / "tests" / "spec.json").write_text(
            json.dumps({"_readme": ["recorded output"], "apps": [SPEC_CASE("examples/pong/main.roc"), SPEC_CASE("examples/snake/main.roc")]}),
            encoding="utf-8",
        )

        git(root, "init", "-q")
        git(root, "config", "user.email", "test@example.com")
        git(root, "config", "user.name", "Test")
        # A scratch repository: never ask the developer's signing key.
        git(root, "config", "commit.gpgsign", "false")
        git(root, "add", "examples", "tests", "docs")
        git(root, "commit", "-qm", "examples")

        # Untracked build output and capture junk must not reach the archive.
        (examples / "pong" / "main").write_bytes(b"ELF")
        (examples / "snake" / "captures").mkdir()
        (examples / "snake" / "captures" / "run.gif").write_bytes(b"GIF")
        return examples

    def package(self, root: Path, output: Path, url: str = NEXT_URL, tag: str = "0.10.0"):
        return run_roc(
            "package_examples.roc",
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
            result = run_roc(
                "package_examples.roc",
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
            self.assertNotIn(f"{ARCHIVE}/docs/gallery/pong.webp", names)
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
            root = Path(temporary).resolve()
            examples = self.make_repo(root)
            launcher = examples / "pong" / "fixture.py"
            launcher.write_text(
                "import subprocess, sys\n"
                "raise SystemExit(subprocess.call([sys.executable, *sys.argv[1:], 'fixture']))\n",
                encoding="utf-8",
            )
            git(root, "rm", "-r", "examples/snake")
            shutil.rmtree(examples / "snake")
            git(root, "add", str(launcher.relative_to(root)))
            spec_path = root / "tests" / "spec.json"
            recorded = json.loads(spec_path.read_text())
            app = recorded["apps"][0]
            app["run"] = [sys.executable, "{suite}/examples/pong/fixture.py", "{executable}"]
            app["build_args"] = ["--specialize=yes"]
            app["cases"][0].update(
                args=["case"], stdin="input", stdout="89504e472062616c6c input case fixture\n",
                stderr="fixture diagnostic\n", exit_code=7,
            )
            recorded["apps"] = [app]
            spec_path.write_text(json.dumps(recorded), encoding="utf-8")
            output = root / f"{ARCHIVE}.zip"
            packaged = self.package(root, output)
            self.assertEqual(0, packaged.returncode, packaged.stdout + packaged.stderr)

            # Execute a real asset reader. Only compiler work is simulated;
            # neither the case's working directory nor file access is mocked.
            asset_reader = (
                "from pathlib import Path\n"
                "import sys\n"
                "sys.stdout.reconfigure(newline='\\n')\n"
                "sys.stderr.reconfigure(newline='\\n')\n"
                "print(Path('assets/ball.png').read_bytes().hex(), sys.stdin.read(), *sys.argv[1:])\n"
                "print('fixture diagnostic', file=sys.stderr)\n"
                "raise SystemExit(7)\n"
            )
            compiler = (
                "import json, os, sys\n"
                "from pathlib import Path\n"
                "verb = Path(__file__).name\n"
                "args = sys.argv[1:]\n"
                "receipt = [str(Path.cwd()), os.environ['ROC_CACHE_DIR'], os.environ.get('XDG_CACHE_HOME'), args]\n"
                "Path(verb + '.json').write_text(json.dumps(receipt), encoding='utf-8')\n"
                "if verb == 'build':\n"
                "    output = next(arg.removeprefix('--output=') for arg in args if arg.startswith('--output='))\n"
                f"    Path(output).write_text({asset_reader!r}, encoding='utf-8')\n"
            )
            replacement = "http://127.0.0.1/bundle.tar.zst"
            bundle = NEXT_URL.rsplit("/", 1)[1]
            suite = runner.extract(output, root / "suite")
            bin_dir = root / "bin"
            cache = root / "cache"
            for verb in ("check", "build"):
                (suite / verb).write_text(compiler, encoding="utf-8")

            result = run_roc(
                "test_examples_archive.roc", "--", "staged", str(suite), bundle,
                replacement, str(bin_dir), str(cache), sys.executable,
            )
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            self.assertIn("headless: ok", result.stdout)
            self.assertIn("The 0.10.0 examples archive passes as published.", result.stdout)
            self.assertEqual([], list(bin_dir.iterdir()))

            executable = bin_dir / ("pong.exe" if runner.IS_WINDOWS else "pong")
            source = "examples/pong/main.roc"
            replace_args = ["--replace-dep", NEXT_URL, replacement]
            self.assertEqual(
                [str(suite), str(cache), str(cache), [source, *replace_args]],
                json.loads((suite / "check.json").read_text(encoding="utf-8")),
            )
            self.assertEqual(
                [
                    str(suite), str(cache), str(cache),
                    [source, "--specialize=yes", "--opt=dev", f"--output={executable}", *replace_args],
                ],
                json.loads((suite / "build.json").read_text(encoding="utf-8")),
            )
            self.assertFalse((suite / "assets/ball.png").exists())

    def test_windows_archive_worker_uses_checkout_and_caller_compiler_path(self) -> None:
        import local_bundles
        import test_examples_archive as runner

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "examples.zip"
            with zipfile.ZipFile(archive, "w") as zipped:
                spec = zipfile.ZipInfo("examples/spec.json")
                spec.external_attr = (stat.S_IFREG | 0o644) << 16
                zipped.writestr(spec, "{}")
            bundle = root / "default-test.tar.zst"
            bundle.write_bytes(b"bundle")
            compiler = "./tools with spaces/fixture-roc.exe"

            def verify_stage(command, *, cwd):
                if command[3] == "staged":
                    with urllib.request.urlopen(command[6], timeout=5) as response:
                        self.assertEqual(bundle.read_bytes(), response.read())
                return subprocess.CompletedProcess(command, 0)

            with (
                unittest.mock.patch.object(runner, "IS_WINDOWS", True),
                unittest.mock.patch.object(local_bundles, "IS_WINDOWS", True),
                unittest.mock.patch.object(local_bundles, "run_staged_worker", side_effect=verify_stage) as run_worker,
                unittest.mock.patch.object(sys, "argv", [
                    str(runner.__file__), "--archive", str(archive), "--bundle", str(bundle),
                    "--roc", compiler, "--port", "0",
                ]),
            ):
                self.assertEqual(0, runner.main())

            admission, staged = run_worker.call_args_list
            worker = str(Path("scripts/test_examples_archive.roc"))
            self.assertEqual(["roc-stable", worker, "--", "admit"], admission.args[0][:4])
            self.assertEqual(["roc-stable", worker, "--", "staged"], staged.args[0][:4])
            self.assertEqual(SCRIPTS.parent, admission.kwargs["cwd"])
            self.assertEqual(SCRIPTS.parent, staged.kwargs["cwd"])
            self.assertEqual(os.path.abspath(compiler), staged.args[0][-1])

    def test_archive_cli_refuses_a_symlink_before_starting_the_worker(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            archive = root / "examples.zip"
            with zipfile.ZipFile(archive, "w") as zipped:
                link = zipfile.ZipInfo("examples/spec.json")
                link.create_system = 3
                link.external_attr = (stat.S_IFLNK | 0o777) << 16
                zipped.writestr(link, "outside.json")

            result = subprocess.run(
                [sys.executable, str(SCRIPTS / "test_examples_archive.py"), "--archive", str(archive),
                 "--bundle", str(root / "not-needed.tar.zst")], capture_output=True, text=True,
            )

            self.assertEqual(1, result.returncode, result.stdout + result.stderr)
            self.assertEqual(
                "error: examples/spec.json is not a regular file or directory in examples.zip\n",
                result.stderr,
            )
            self.assertEqual("", result.stdout)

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
            (root / "tests" / "spec.json").write_text(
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
            result = run_roc(
                "package_examples.roc",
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
            result = run_roc(
                "package_examples.roc",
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


class ExamplesArchiveAdmissionTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.archive = root / "examples.zip"
        self.destination = root / "staged"

    def write_members(self, members: list[tuple[str, bytes]], *, dos: bool = False) -> None:
        with zipfile.ZipFile(self.archive, "w") as zipped:
            for name, data in members:
                entry = zipfile.ZipInfo("placeholder")
                # Preserve the wire spelling, even on Windows.
                entry.filename = name
                entry.create_system = 0 if dos else 3
                directory = name.endswith("/")
                if dos:
                    entry.external_attr = 0x10 if directory else 0x20
                else:
                    entry.external_attr = (stat.S_IFDIR | 0o755 if directory else stat.S_IFREG | 0o644) << 16
                zipped.writestr(entry, data)

    def test_archive_preserves_regular_assets_and_explicit_directories(self) -> None:
        import test_examples_archive as runner

        for dos in (False, True):
            with self.subTest(dos=dos):
                self.write_members([
                    ("examples/", b""),
                    ("examples/assets/café notes.txt", b"fixture"),
                    ("examples/assets/", b""),
                    ("examples/empty/", b""),
                ], dos=dos)
                root = runner.extract(self.archive, self.destination)
                self.assertEqual(b"fixture", (root / "assets" / "café notes.txt").read_bytes())
                self.assertTrue((root / "empty").is_dir())
                shutil.rmtree(self.destination)

    def test_aliases_and_conflicts_are_refused_before_extracting(self) -> None:
        import test_examples_archive as runner

        for names, message in (
            (("assets/color.txt", "assets/color.txt"), "duplicate or aliased ZIP member"),
            (("assets/color.txt", "assets/COLOR.txt"), "duplicate or aliased ZIP member"),
            (("assets/café.txt", "assets/cafe\u0301.txt"), "duplicate or aliased ZIP member"),
            (("Assets/color.txt", "assets/other.txt"), "conflicting ZIP path"),
            (("assets", "assets/color.txt"), "conflicting ZIP path"),
            (("assets/color.txt", "assets"), "conflicting ZIP path"),
        ):
            with self.subTest(names=names), warnings.catch_warnings():
                warnings.simplefilter("ignore", UserWarning)
                self.write_members([(f"examples/{name}", bytes([index])) for index, name in enumerate(names)])
                with self.assertRaisesRegex(SystemExit, message):
                    runner.extract(self.archive, self.destination)
                self.assertFalse(self.destination.exists())

    def test_noncanonical_zip_paths_are_refused_before_extracting(self) -> None:
        import test_examples_archive as runner

        for name in (
            "assets//color.txt", "assets/./color.txt", "assets/color.txt. ",
            "assets/color?.txt", "assets/nul.txt", "assets/cOm¹.txt",
            "assets/one\\two.txt", "assets/color.txt\0suffix",
        ):
            with self.subTest(name=name):
                self.write_members([
                    ("examples/assets/color.txt", b"fixture"), (f"examples/{name}", b"alternate"),
                ])
                with self.assertRaisesRegex(SystemExit, "noncanonical ZIP path"):
                    runner.extract(self.archive, self.destination)
                self.assertFalse(self.destination.exists())

    def test_unicode_path_metadata_cannot_rename_a_member(self) -> None:
        import test_examples_archive as runner

        name = "examples/assets/color.txt"
        for alternate in ("examples/assets/couleur.txt", name):
            with self.subTest(alternate=alternate):
                entry = zipfile.ZipInfo(name)
                entry.create_system = 3
                entry.external_attr = (stat.S_IFREG | 0o644) << 16
                value = struct.pack("<BI", 1, binascii.crc32(name.encode())) + alternate.encode()
                entry.extra = struct.pack("<HH", 0x7075, len(value)) + value
                with zipfile.ZipFile(self.archive, "w") as zipped:
                    zipped.writestr(entry, b"fixture")

                if alternate == name:
                    root = runner.extract(self.archive, self.destination)
                    self.assertEqual(b"fixture", (root / "assets/color.txt").read_bytes())
                else:
                    with self.assertRaisesRegex(SystemExit, "noncanonical ZIP path"):
                        runner.extract(self.archive, self.destination)
                    self.assertFalse(self.destination.exists())


class BundleLaunchTests(unittest.TestCase):
    def test_standalone_windows_builds_relative_source_and_inherits_caller_directory(self) -> None:
        import bundle_platform

        arguments = [
            "--root", "candidate checkout", "--output-dir=relative output",
            "--macos-interfaces-dir", "relative SDK", "--roc", r".\tools with spaces\roc.exe",
            "--", "--forwarded-argument",
        ]
        configured = {
            "ROC": r".\environment compiler\roc.exe",
            "ROC_RAY_MACOS_INTERFACES_DIR": "environment SDK",
            "ROC_RAY_LINK_INPUT_CANDIDATE": "linker candidate",
        }
        for build_status in (0, 7):
            with self.subTest(build_status=build_status), tempfile.TemporaryDirectory() as temporary:
                checkout = Path(temporary).resolve() / "checkout with spaces"
                checkout.mkdir()
                caller = checkout.parent / "caller directory"
                caller.mkdir()
                worker = None
                bundle_stage = None

                def launch(command, *, cwd, **options):
                    nonlocal worker, bundle_stage
                    self.assertEqual(caller, Path.cwd())
                    if cwd == checkout:
                        self.assertEqual(["roc-stable", "build", str(Path("scripts") / "bundle.roc")], command[:3])
                        self.assertEqual(4, len(command))
                        self.assertTrue(command[3].startswith("--output="))
                        worker = Path(command[3].removeprefix("--output="))
                        self.assertEqual("bundle.exe", worker.name)
                        self.assertEqual(checkout, worker.parent.parent)
                        self.assertTrue(worker.parent.is_dir())
                        worker.write_bytes(b"fixture executable")
                        return subprocess.CompletedProcess(command, build_status)
                    self.assertIsNone(cwd)
                    self.assertEqual([str(worker), "--root", str(checkout), *arguments], command)
                    self.assertTrue(worker.is_file())
                    env = options["env"]
                    self.assertEqual(configured, {key: env[key] for key in configured})
                    bundle_stage = Path(env["ROC_RAY_BUNDLE_STAGE_PARENT"])
                    self.assertEqual(checkout, bundle_stage.parent)
                    return subprocess.CompletedProcess(command, 0)

                previous = Path.cwd()
                try:
                    os.chdir(caller)
                    with (
                        unittest.mock.patch.object(bundle_platform, "__file__", str(checkout / "scripts/bundle_platform.py")),
                        unittest.mock.patch.object(bundle_platform, "IS_WINDOWS", True),
                        unittest.mock.patch.object(bundle_platform, "run_staged_worker", side_effect=launch) as run,
                        unittest.mock.patch.dict(os.environ, configured),
                    ):
                        self.assertEqual(build_status, bundle_platform.main(arguments))
                    self.assertEqual(1 if build_status else 2, run.call_count)
                finally:
                    os.chdir(previous)
                self.assertFalse(worker.parent.exists())
                if bundle_stage is not None:
                    self.assertFalse(bundle_stage.exists())

    def test_windows_default_and_precompiled_bundlers_keep_checkout_working_directory(self) -> None:
        import bundle_platform
        import local_bundles

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            output = root / "output"
            prebuilt = root / "prebuilt worker.exe"
            source = ["roc-stable", str(Path("scripts") / "bundle.roc")]
            compiler = r"D:\roc tools\roc.exe"
            for profile, program, worker in (
                ("default", source, None), ("wayland", source, None), ("default", [str(prebuilt)], prebuilt),
            ):
                filename = f"{profile}-fixture.tar.zst"
                created = subprocess.CompletedProcess([], 0, f"Created: D:\\fixture output\\{filename}\n", "")
                with (
                    self.subTest(profile=profile, worker=worker),
                    unittest.mock.patch.object(local_bundles, "IS_WINDOWS", True),
                    unittest.mock.patch.object(bundle_platform, "run_bundle", return_value=created) as run,
                ):
                    self.assertEqual(filename, local_bundles.bundle_platform(root, output, profile, compiler, worker=worker))
                    self.assertEqual(
                        (root, [*program, "--root", str(root), "--platform", profile,
                                "--output-dir", str(output), "--roc", compiler]),
                        run.call_args.args,
                    )
                    self.assertEqual(root, run.call_args.kwargs["cwd"])
                    self.assertTrue(run.call_args.kwargs["capture_output"])
                    env = run.call_args.kwargs["env"]
                    self.assertEqual([str(output)] * 3, [env[key] for key in ("TEMP", "TMP", "TMPDIR")])
                    run.assert_called_once()


class BundleArtifactWorkerTests(unittest.TestCase):
    def test_accepts_only_newly_built_executables(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            scratch = root / "stage"
            scratch.mkdir()
            executable = "main.exe" if os.name == "nt" else "main"
            pong = root / "examples" / "pong"
            snake = root / "examples" / "snake"
            for example in (pong, snake):
                example.mkdir(parents=True)
                (example / "main.roc").write_text(APP_HEADER.format(ref=BUNDLE_URL), encoding="utf-8")
            (pong / executable).write_bytes(b"stale executable")
            (pong / "build").write_text("raise SystemExit(0)\n", encoding="utf-8")
            (snake / "build").write_text(
                f"from pathlib import Path\nPath({executable!r}).write_bytes(b'new executable')\n",
                encoding="utf-8",
            )
            result = run_roc(
                "test_bundle_artifact.roc", "--", "staged", str(root), str(scratch),
                sys.executable, "http://127.0.0.1:8765/default.tar.zst", "dev", "pong", "snake",
            )
            self.assertEqual(1, result.returncode, result.stderr)
            self.assertIn("Building:", result.stdout)
            self.assertIn("Bundle test failed:\n  - pong: build did not write", result.stdout)
            self.assertNotIn("  - snake", result.stdout)
            self.assertEqual(b"stale executable", (pong / executable).read_bytes())
            self.assertEqual([], list(scratch.rglob(executable)))

    def test_only_builds_examples_with_an_artifact_platform_header(self) -> None:
        local = "../../platform/main.roc"
        release = "https://github.com/lukewilliamboswell/roc-ray/releases/download/0.14.0/default.tar.zst"
        served = "http://127.0.0.1:8765/default.tar.zst"
        cases = {
            "local": (
                f'# old source: "{local}"\r\napp [main!] {{\r\n\trr: platform "{local}",\r\n}}\r\n'
                f'other = "{release}"\n',
                f'# old source: "{local}"\r\napp [main!] {{\r\n\trr: platform "{served}",\r\n}}\r\n'
                f'other = "{release}"\n',
            ),
            "release": (
                f'# local default: "{local}"\napp [main!] {{ rr: platform "{release}" }}\nother = "{local}"\n',
                f'# local default: "{local}"\napp [main!] {{ rr: platform "{served}" }}\nother = "{local}"\n',
            ),
            "missing": (f'app [main!] {{}}\nother = "{local}"\n', None),
            "unsupported": (
                f'app [main!] {{ rr: platform "../../platform/main-wayland.roc" }}\nother = "{local}"\n',
                None,
            ),
            "ambiguous": (
                f'app [main!] {{ rr: platform "{local}", other: platform "{release}" }}\n',
                None,
            ),
        }
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            scratch = root / "stage"
            scratch.mkdir()
            platform = root / "platform"
            platform.mkdir()
            (platform / "main-wayland.roc").write_text("platform [] {}", encoding="utf-8")
            calls = root / "compiler-calls.txt"
            cache_dir = scratch / "roc-cache"
            executable = "main.exe" if os.name == "nt" else "main"
            for name, (source, expected) in cases.items():
                example = root / "examples" / name
                example.mkdir(parents=True)
                (example / "main.roc").write_bytes(source.encode())
                expected_bytes = expected.encode() if expected is not None else None
                (example / "build").write_text(
                    "import os\n"
                    "from pathlib import Path\n"
                    f"with Path({str(calls)!r}).open('a') as log:\n"
                    f"    print({name!r}, file=log)\n"
                    "cache = Path(os.environ['XDG_CACHE_HOME'])\n"
                    f"assert cache == Path({str(cache_dir)!r})\n"
                    "assert Path(os.environ['ROC_CACHE_DIR']) == cache\n"
                    "cache.mkdir(exist_ok=True)\n"
                    "marker = cache / 'fixture artifact digest'\n"
                    f"assert marker.exists() == {name == 'release'!r}\n"
                    "marker.touch()\n"
                    f"assert Path('main.roc').read_bytes() == {expected_bytes!r}\n"
                    f"Path({executable!r}).write_bytes(b'new executable')\n",
                    encoding="utf-8",
                )
            result = run_roc(
                "test_bundle_artifact.roc", "--", "staged", str(root), str(scratch),
                sys.executable, served, "dev", *cases,
            )
            self.assertEqual(1, result.returncode, result.stderr)
            self.assertEqual(["local", "release"], calls.read_text().splitlines())
            self.assertIn("Bundle test failed:\n  - missing: app header has no platform dependency", result.stdout)
            self.assertIn("  - unsupported: app header uses an unsupported platform reference", result.stdout)
            self.assertIn("  - ambiguous: app header has more than one platform dependency", result.stdout)
            self.assertNotIn("  - local", result.stdout)
            self.assertNotIn("  - release", result.stdout)
            self.assertFalse((scratch / "platform").exists())
            for name, (source, _) in cases.items():
                self.assertEqual(source.encode(), (root / "examples" / name / "main.roc").read_bytes())


class ExamplesArchiveWorkerTests(unittest.TestCase):
    def test_reports_successful_compiler_without_executable(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "spec.json").write_text(json.dumps({
                "release": "0.10.0",
                "dependencies": [NEXT_URL],
                "apps": [SPEC_CASE("examples/pong/main.roc"), SPEC_CASE("examples/snake/main.roc")],
            }), encoding="utf-8")
            (root / "check").write_text("raise SystemExit(0)\n", encoding="utf-8")
            (root / "build").write_text(
                "import sys\nprint('compiler stdout')\nprint('compiler stderr', file=sys.stderr)\n",
                encoding="utf-8",
            )
            result = run_roc(
                "test_examples_archive.roc", "--", "staged", str(root),
                NEXT_URL.rsplit("/", 1)[1], "http://127.0.0.1:8765/default.tar.zst",
                str(root / "bin"), str(root / "cache"), sys.executable,
            )
            self.assertEqual(1, result.returncode, result.stderr)
            self.assertIn("FAILED: 2 of the archive's checks", result.stdout)
            self.assertIn("`build examples/pong/main.roc` did not write", result.stdout)
            self.assertIn("`build examples/snake/main.roc` did not write", result.stdout)
            self.assertEqual(2, result.stdout.count("compiler stdout"))
            self.assertEqual(2, result.stdout.count("compiler stderr"))
            self.assertEqual([], list((root / "bin").iterdir()))


class PrepareDependenciesWorkerTests(ReleaseCommandTests):
    def test_installs_exact_interface_inventory_and_replaces_old_tree(self) -> None:
        self.check_interface_install(inventory_matches=True)

    def test_rejects_locked_archive_with_inconsistent_embedded_inventory(self) -> None:
        self.check_interface_install(inventory_matches=False)

    def check_interface_install(self, *, inventory_matches: bool) -> None:
        from test_dependency_artifacts import archive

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
            if not inventory_matches:
                del inventory["targets/macos-sysroot/interfaces.json"]
            manifest = {
                "schema_version": 1, "name": "macos-interfaces", "target": "macos-sysroot",
                "catalog_sha256": hashlib.sha256(files["interfaces.json"]).hexdigest(),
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

            error = None if inventory_matches else "dependency file inventory differs from archive"
            self.command(
                "prepare_dependencies.roc",
                ["--lock", str(lock), "--cache", str(cache), "--output", str(output)],
                cwd=root, error=error,
            )
            installed = {
                path.relative_to(output).as_posix(): path.read_bytes()
                for path in output.rglob("*") if path.is_file()
            }
            self.assertEqual(files if inventory_matches else {"old": b"previous interface tree"}, installed)
            self.assertEqual([], list(root.glob(".macos-interfaces-install-*")))
            self.assertEqual([cached], list(cache.iterdir()))
            self.assertEqual(packed_bytes, cached.read_bytes())


class LinkInputInstallerWorkerTests(ReleaseCommandTests):
    def test_locked_install_evicts_bad_warm_archive_and_requires_a_retry(self) -> None:
        from test_link_inputs import candidate_fixture, fingerprint, lock_for

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            producer = root / "fixture producer"
            (producer / "platform").mkdir(parents=True)
            shutil.copyfile(SCRIPTS.parent / "platform/main.roc", producer / "platform/main.roc")
            marker = producer / fingerprint.MARKER
            marker.parent.mkdir(parents=True)
            marker.write_bytes((SCRIPTS.parent / fingerprint.MARKER).read_bytes())
            inventory = producer / fingerprint.INVENTORY
            inventory.write_text(
                "\n".join([fingerprint.MARKER, fingerprint.INVENTORY, "platform/main.roc", ""]),
                encoding="utf-8",
            )
            git(producer, "init", "-q")
            git(producer, "add", "--", "dependencies", "platform")
            git(
                producer, "-c", "user.email=test@example.com", "-c", "user.name=Test",
                "-c", "commit.gpgsign=false", "commit", "-qm", "fixture producer",
            )
            manifest = candidate_fixture(root, input_fingerprint=fingerprint.input_fingerprint(producer))
            lock = lock_for(root, manifest)
            record = manifest["assets"]["x64mac"]
            cache = root / "reviewed cache"
            cache.mkdir()
            cached = cache / f"{record['sha256']}-{record['asset']}"
            original = (root / "candidate" / record["asset"]).read_bytes()
            cached.write_bytes(original)

            destination = root / "installed inputs"
            target = destination / "targets/x64mac"
            target.mkdir(parents=True)
            (target / "libhost.a").write_bytes(b"existing host")
            workspace = root / "temporary stages"
            workspace.mkdir()
            env = dict(os.environ, TMPDIR=str(workspace), TEMP=str(workspace), TMP=str(workspace))
            args = [
                "install", str(producer), str(lock), str(cache), str(destination),
                "--targets-only", "--profile", "x64mac",
            ]
            self.command("install_link_inputs.roc", args, cwd=root, env=env)
            self.assertEqual(b"x64mac:targets/x64mac/libvpx.a", (target / "libvpx.a").read_bytes())
            self.assertEqual(b"existing host", (target / "libhost.a").read_bytes())
            self.assertEqual(original, cached.read_bytes())
            installed = {
                path.relative_to(destination): path.read_bytes()
                for path in destination.rglob("*") if path.is_file()
            }

            # Change padding only so the TAR payload and locked length still match.
            cached.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
            self.command(
                "install_link_inputs.roc", args, cwd=root, env=env,
                error=f"cached {record['asset']} failed verification and was removed; rerun to download it",
            )
            self.assertEqual([], list(cache.iterdir()))
            self.assertEqual(installed, {
                path.relative_to(destination): path.read_bytes()
                for path in destination.rglob("*") if path.is_file()
            })
            self.assertEqual([], list(workspace.glob(".roc-ray-link-inputs-*")))


class ReleaseBundleUrlTests(ReleaseCommandTests):
    def test_provided_previous_default_url_is_used_without_lookup(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "previous.txt"
            self.command("release_bundle_metadata.roc", [
                "resolve-previous", "--provided-url", NEXT_URL, "--output-file", str(output),
            ], env=os.environ | {"GITHUB_REPOSITORY": ""})
            self.assertEqual(f"{NEXT_URL}\n", output.read_text(encoding="utf-8"))

    def test_package_requires_a_version_for_release_metadata(self) -> None:
        result = run_roc("package_examples.roc", "--release-bundles", "bundles.json",
                         "--repo", "owner/repo", env=os.environ | {"RELEASE_VERSION": ""})
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn("release tag is required", result.stderr)


class AssemblePagesTests(ReleaseCommandTests):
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
            self.command("assemble_pages.roc", [
                "--manual", str(root / "manual"), "--api", str(root / "api"),
                "--repo", "owner/repo", "--output", str(root / "site"),
            ])
            site = root / "site"
            self.assertEqual((site / "index.html").read_text(encoding="utf-8"), "manual")
            self.assertEqual((site / "api" / "App" / "index.html").read_text(encoding="utf-8"), "app")
            self.assertIn('url=../"', (site / "manual" / "index.html").read_text(encoding="utf-8"))
            self.assertIn("https://github.com/owner/repo/releases", (site / "404.html").read_text(encoding="utf-8"))
            self.assertFalse((site / "0.9.0").exists())

    def test_missing_input_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.command("assemble_pages.roc", [
                "--manual", str(root / "none"), "--api", str(root / "none"),
                "--repo", "o/r", "--output", str(root / "site"),
            ], error="manual")
            self.assertFalse((root / "site").exists())


class PackageDocsTests(ReleaseCommandTests):
    def make_inputs(self, root: Path) -> list[str]:
        (root / "site" / "images").mkdir(parents=True)
        (root / "site" / "index.html").write_text("manual", encoding="utf-8")
        (root / "site" / "images" / "a.png").write_bytes(b"png")
        (root / "api" / "App").mkdir(parents=True)
        (root / "api" / "index.html").write_text("api", encoding="utf-8")
        (root / "api" / "App" / "index.html").write_text("app", encoding="utf-8")
        (root / "roc-ray.pdf").write_bytes(b"%PDF-2.0")
        return [
            "--release-version", "0.11.0", "--manual", str(root / "site"),
            "--api", str(root / "api"), "--pdf", str(root / "roc-ray.pdf"),
            "--output-dir", str(root / "out"),
        ]

    def test_one_site_archive_and_one_pdf(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.command("package_docs.roc", self.make_inputs(root))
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
            self.command("package_docs.roc", args, error="no manual PDF")
            self.assertFalse((root / "out").exists())

    def test_missing_api_reference_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            args = self.make_inputs(root)
            shutil.rmtree(root / "api")
            self.command("package_docs.roc", args, error="API reference")
            self.assertFalse((root / "out").exists())


    def test_an_empty_manual_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            args = self.make_inputs(root)
            shutil.rmtree(root / "site")
            (root / "site").mkdir()
            self.command("package_docs.roc", args, error="index.html")
            self.assertFalse((root / "out").exists())


class ReleaseNotesTests(ReleaseCommandTests):
    def make_notes(self, root: Path, version: str, *,
                   nightly="nightly-2026-10-24-0123456", stable="nightly-2026-10-23-18478ff",
                   error=None, env=None) -> str:
        bundles = root / "bundles.json"
        bundles.write_text(json.dumps([
            {"name": "default", "artifact_file": f"roc-ray-{version}.tar.zst"},
            {"name": "wayland", "artifact_file": f"roc-ray-wayland-{version}.tar.zst"},
        ]), encoding="utf-8")
        output = root / "release.md"
        args = [
            "--release-version", version, "--release-bundles", str(bundles),
            "--output-file", str(output), "--docs-url", "https://example.com/docs/",
            "--notes-dir", str(root / "notes"), "--roc-version", nightly,
            "--roc-stable-version", stable, "--roc-release-version", "0.1.0",
        ]
        environment = (os.environ if env is None else env) | {"GITHUB_REPOSITORY": "owner/repo"}
        previous = output.read_bytes() if output.exists() else None
        self.command("make_release_notes.roc", args, error=error, cwd=root, env=environment)
        if error is not None:
            current = output.read_bytes() if output.exists() else None
            self.assertEqual(previous, current)
            return ""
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
            self.make_notes(root, "0.10.0", error="release notes are empty")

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
            self.make_notes(root, "0.10.0", error="keep one")

    def test_unsupported_asciidoc_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "notes").mkdir()
            (root / "notes" / "0.10.0.adoc").write_text("= A\n\nimage::shot.png[]\n", encoding="utf-8")
            self.make_notes(root, "0.10.0", error="unsupported")


    def test_nightly_selection(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            title = "nightly-2026-10-24-0123456"
            body = self.make_notes(root, "0.10.0", nightly=f" {title} ", env=os.environ | {"PATH": ""})
            self.assertIn(f"Built with Roc `{title}`", body)

            version = subprocess.check_output(["roc", "version"], text=True).strip().removeprefix("Roc compiler version ")
            body = self.make_notes(root, "0.10.0", nightly="")
            self.assertIn(f"Built with Roc `{version}`", body)

    def test_nightly_without_roc_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            self.make_notes(Path(temporary), "0.10.0", nightly="", error="--roc-version",
                            env=os.environ | {"PATH": ""})

    def test_stable_reads_blueprint(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            blueprint = root / "Blueprint.roc"
            pin = "nightly-2026-10-23-18478ff"
            blueprint.write_text(f'Programs([Fetch("roc-stable", Recipes.roc_nightly("{pin}"))])\n')
            body = self.make_notes(root, "0.10.0", stable="")
            self.assertIn(f"`roc-stable` `{pin}`", body)
            self.assertIn("`roc-stable` `given`", self.make_notes(root, "0.10.0", stable="given"))

            blueprint.write_text("config = []\n")
            self.make_notes(root, "0.10.0", stable="", error="roc-stable")

    def test_stable_reads_this_repository(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            shutil.copyfile(SCRIPTS.parent / "Blueprint.roc", root / "Blueprint.roc")
            body = self.make_notes(root, "0.10.0", stable="")
            self.assertRegex(body, r"`roc-stable` `(nightly-[^`]+|[0-9]+\.[0-9]+\.[0-9]+)`")


class AsciiDocToMarkdownTests(ReleaseCommandTests):
    def convert(self, source: str, *, error=None) -> str:
        with tempfile.TemporaryDirectory() as temporary:
            notes = Path(temporary) / "notes.adoc"
            notes.write_text(source, encoding="utf-8")
            return self.command("release_notes_markdown.roc", [str(notes)], error=error)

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
        self.convert("See xref:releases.adoc#fixes[].\n", error="line 1")

    def test_code_spans_are_left_alone(self) -> None:
        self.assertEqual(self.convert("Use `+*_from_bytes!*+` and `gen_*`.\n"), "Use `*_from_bytes!*` and `gen_*`.\n")

    def test_unsupported_constructs_fail(self) -> None:
        for source in ("include::other.adoc[]\n", ":toc: left\n", "....\nx\n....\n", "See <<only-id>>.\n"):
            with self.subTest(source=source):
                self.convert(source, error="line ")

    def test_published_notes_convert(self) -> None:
        notes = sorted(Path(__file__).resolve().parents[1].joinpath("docs", "releases").glob("*.*.*.adoc"))
        self.assertTrue(notes, "no release notes found")
        for path in notes:
            with self.subTest(path=path.name):
                self.assertTrue(self.command("release_notes_markdown.roc", [str(path)]).startswith("# "))


if __name__ == "__main__":
    unittest.main()
