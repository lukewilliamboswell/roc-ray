#!/usr/bin/env python3
"""
Run all tests for the roc-ray platform.

Each app is copied to a scratch directory and points at a locally served
platform bundle containing the complete API and native inputs. Checks exercise
the release dependency shape without rewriting tracked files.

This script runs:
- zig build       - Build the native host libraries
- libvpx check    - Verify the vendored encoder's per-architecture source lists
- roc check       - Type check all examples against the served platform bundle
- roc fmt --check - Verify formatting of the checked-in examples
- roc test        - Run inline tests
- roc build       - Build executables against the served platform bundle
- glibc baseline  - On Linux, no built example needs a glibc 2.38-only symbol
- headless runs   - Run each built example for a few frames
- windowed sweep  - Run the cases in `tests/windowed-spec.json` against the real
                    raylib backend, with a real (hidden) window, so the window,
                    GL, texture, font, audio and capture paths `--host-headless`
                    stubs out actually execute on every OS. Cases can script
                    keys and typed text, and assert output, exit code and files
                    written. Pixels are not compared; `zig build
                    graphical-smoke` is the pixel-level test. The MSAA probe
                    also verifies PNG screenshot and recording output and the
                    requested/granted sample counts in Observatory.
- cli args        - Build and run the argv bridge probe
- model alloc     - Measure what a frame costs a large collection in the model
- task delivery   - Spawn one task per Msg variant and assert every message
                    arrives with the right tag and payload (tests/task_delivery).
- task cap        - Spawn a hundred tasks against the host's cap of 32 and
                    assert every one of them still answers (tests/task_cap).
- observatory     - Record an annotated headless run and query its metadata,
                    cycle, annotation, gap and recorder-health tables.
- file write      - Write files from a task, read them back, and compare
                    (tests/file_write).
- close request   - Script the close button under each `CloseRequest` and assert
                    Exit ends the app before update! sees it, Deliver reports
                    each request once and waits for the app's own save, and
                    the exit key still ends a Deliver app; also that a
                    headless run honours --host-keys and --host-text
                    (tests/close_request).
- designation     - Read a dropped file and one named on the command line with
                    no permission declared, and refuse anything else
                    (tests/designation).
- udp sockets     - Send datagrams between two loopback sockets and assert the
                    bytes, the sender address, and that a parked receive lets
                    the frame loop keep running (tests/udp).
- virtual keys    - Script a keyboard and typed text and assert the edges and
                    UTF-8 text the next cycle is handed (tests/virtual_keys).
- subprocess      - Run six commands through the machine's own shell from a
                    task and assert the output, the deadline, the output caps,
                    the error naming, and that the frame loop kept going
                    (tests/cmd).
- http client     - Serve a known file on localhost, fetch it from a task, and
                    check the response, the size cap, and the timeout
- platform values - Run the platform's pure helper tests from source
- platform API    - Retain public inputs and resources across application modules
- wayland bundle  - Bundle, inspect and build the Linux-only Wayland package

Usage:
    ./scripts/all_tests.py                       # Run all tests
    ./scripts/all_tests.py --only pong,snake     # Restrict to some examples
    ./scripts/all_tests.py --skip-platform-build # Reuse existing host libraries
    ./scripts/all_tests.py --skip-roc-build      # Skip roc build
    ./scripts/all_tests.py --skip-runtime        # Skip running built examples
    ./scripts/all_tests.py --skip-roc-test       # Skip roc test
    ./scripts/all_tests.py --runtime-only        # Only build and run examples
    ./scripts/all_tests.py --skip-windowed       # Skip the windowed sweep (needs a display)
    ./scripts/all_tests.py --windowed-dll-dir=DIR # Copy DIR/*.dll beside each binary first
    ./scripts/all_tests.py --skip-bundle-test    # Skip the Wayland bundle package test
    ./scripts/all_tests.py --platform-mode=source # Use staged platform sources
    ./scripts/all_tests.py --copy-executables    # Also leave binaries beside each main.roc
    ./scripts/all_tests.py --verbose             # Show all output

Nothing tracked is written at any point, so `git status` stays clean however the
run ends -- including SIGKILL. Built executables and staged sources live in a
scratch directory under the system temp directory.

TODO replace me with a Roc script when basic-cli is implemented
"""

import argparse
import io
import json
import os
import platform
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import tarfile
import time
from collections.abc import Callable
from functools import partial
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import local_bundles  # noqa: E402  (needs the sys.path entry above)
import check_integration_probes  # noqa: E402
from roc_options import PLATFORM_ROOTS, compiler_args
import test_http_client  # noqa: E402  (needs the sys.path entry above)

IS_WINDOWS = platform.system() == "Windows"
IS_LINUX = platform.system() == "Linux"

# Re-exported for callers that import them from here (see .github/workflows).
LOCAL_PLATFORM_REF = local_bundles.LOCAL_PLATFORM_REF
RELEASE_PLATFORM_REF_RE = local_bundles.RELEASE_PLATFORM_REF_RE
_rewrite_platform_ref = local_bundles.rewrite_platform_ref
# See `local_bundles.PACKAGE_LIMIT_ARGS`: a locally built platform bundle is
# bigger than roc's default transitive-dependency budget.
LIMITS = local_bundles.PACKAGE_LIMIT_ARGS
# Routine validation uses the native dev backend. The optimized Windows smoke
# check explicitly selects speed to cover the separate LLVM code-generation path.
ROC_BUILD_ARGS = [f"--opt={os.environ.get('ROC_BUILD_OPT', 'dev')}"]

# Examples to skip in the bundled-platform build test, mapping example name ->
# reason. Use this when a specific example can't build against the bundled
# platform yet (e.g. a known upstream issue); it is reported as SKIPPED, not
# FAILED.
#   e.g. "example": "blocked on roc-lang/roc#NNNN (record-update lowering)"
BUNDLE_TEST_SKIP: dict[str, str] = {}


# The longest any one command may run: a whole build of the largest example on
# a slow hosted runner is well under this. Without a bound, a hung probe held a
# CI job until its two-hour limit and never said which command hung.
COMMAND_TIMEOUT_SECONDS = float(os.environ.get("ROC_RAY_TEST_TIMEOUT", 20 * 60))


def run_cmd(
    cmd: list[str],
    desc: str,
    verbose: bool = False,
    env: dict | None = None,
    cwd: Path | None = None,
    *,
    show_output: bool = False,
) -> bool:
    """Run a command and return True if it succeeded within the time limit."""
    if verbose:
        print(f"  Running: {' '.join(cmd)}" + (f" (in {cwd})" if cwd else ""))

    merged_env = {**os.environ, **(env or {})}
    stream_output = verbose or show_output

    # On Windows, use the shell for PATH lookup when the executable is not
    # the already-resolved Python interpreter.
    try:
        result = subprocess.run(
            cmd,
            capture_output=not stream_output,
            text=True,
            env=merged_env,
            cwd=cwd,
            shell=IS_WINDOWS and cmd[0] != sys.executable,
            timeout=COMMAND_TIMEOUT_SECONDS,
        )
    except subprocess.TimeoutExpired as timeout:
        print(f"\n{desc}: timed out after {COMMAND_TIMEOUT_SECONDS:.0f}s: {' '.join(cmd)}")
        for stream, sink in ((timeout.stdout, sys.stdout), (timeout.stderr, sys.stderr)):
            if stream:
                text = stream.decode(errors="replace") if isinstance(stream, bytes) else stream
                print(text, file=sink)
        return False

    if result.returncode != 0:
        if not stream_output:
            # Show output on failure
            if result.stdout:
                print(result.stdout)
            if result.stderr:
                print(result.stderr, file=sys.stderr)
        return False
    return True


def find_examples(examples_dir: Path) -> list[Path]:
    """Find each example application's conventional entrypoint."""
    return sorted(examples_dir.glob("*/main.roc"))


def example_name(example: Path) -> str:
    return example.parent.name


def select_examples(examples: list[Path], only: list[str]) -> list[Path]:
    """Restrict `examples` to the names in `only`."""
    if not only:
        return examples

    wanted: list[str] = []
    for entry in only:
        wanted.extend(part.strip() for part in entry.split(",") if part.strip())

    by_name = {example_name(example): example for example in examples}
    selected: list[Path] = []
    unknown: list[str] = []
    for name in wanted:
        example = by_name.get(name.rstrip("/"))
        if example is None:
            unknown.append(name)
        elif example not in selected:
            selected.append(example)

    if unknown:
        available = ", ".join(sorted(by_name))
        raise SystemExit(
            f"error: unknown example(s): {', '.join(unknown)}\navailable: {available}"
        )
    return selected


def executable_for(entry: Path) -> Path:
    """Return the executable `roc build` produces beside an app's `main.roc`."""
    suffix = ".exe" if IS_WINDOWS else ""
    return entry.with_name(f"{entry.stem}{suffix}")


def check_linux_pie(built: list[tuple[Path, Path]]) -> list[str]:
    """Require every Linux example to be a PIE without text relocations."""
    if not IS_LINUX or not built:
        return []
    if shutil.which("readelf") is None:
        return ["Linux PIE: readelf is required to inspect the built examples"]
    failures = []
    print("\nChecking Linux PIE executables...", end=" ", flush=True)
    for example, staged in built:
        result = subprocess.run(
            ["readelf", "--file-header", "--dynamic", "-W", str(executable_for(staged))],
            capture_output=True, text=True,
        )
        if result.returncode != 0:
            failures.append(f"{example_name(example)}: readelf failed: {result.stderr.strip()}")
        elif not re.search(r"Type:\s+DYN\b", result.stdout) or not re.search(r"\(FLAGS_1\).*\bPIE\b", result.stdout):
            failures.append(f"{example_name(example)} is not a position-independent executable")
        elif "TEXTREL" in result.stdout:
            failures.append(f"{example_name(example)} requires text relocations")
    print("ok" if not failures else "FAILED")
    return [f"Linux PIE: {failure}" for failure in failures]


def check_glibc_baseline(built: list[tuple[Path, Path]]) -> list[str]:
    """Fail if a built Linux example leaves a glibc 2.38-only symbol for the
    dynamic linker.

    The prebuilt raylib references C23 aliases (`__isoc23_strtoul` and so on)
    that only glibc 2.38 and later export. The host defines them, so they must
    resolve inside the executable; an undefined one aborts every app on older
    glibc the moment raylib initialises, and headless runs never reach it.
    """
    if not IS_LINUX or not built or shutil.which("readelf") is None:
        return []
    print("\nChecking the glibc baseline of built examples...", end=" ", flush=True)
    failures = []
    for example, staged in built:
        result = subprocess.run(
            ["readelf", "--dyn-syms", "-W", str(executable_for(staged))],
            capture_output=True, text=True,
        )
        undefined = [
            line.split()[-1]
            for line in result.stdout.splitlines()
            if " UND " in line and line.split()[-1].startswith("__isoc23_")
        ]
        if undefined:
            failures.append(f"{example_name(example)} needs glibc 2.38 for {', '.join(sorted(set(undefined)))}")
    print("ok" if not failures else "FAILED")
    for failure in failures:
        print(f"  {failure}")
    return [f"glibc baseline: {failure}" for failure in failures]


def run_headless_examples(
    root: Path, built: list[tuple[Path, Path]], frames: int, verbose: bool
) -> list[str]:
    """Run each already-built example executable in bounded headless mode.

    `built` pairs the checked-in entrypoint with the staged copy that was built.
    The executables live in the scratch directory but are run beside each
    checked-in app, matching the published examples runner and asset roots.
    """
    failed: list[str] = []

    print(f"\nRunning built examples headlessly ({frames} frame(s))...")
    for example, staged in built:
        executable = executable_for(staged)
        name = example_name(example)
        print(f"  Running {name}...", end=" ", flush=True)
        if not executable.is_file():
            print("FAILED (missing executable)")
            failed.append(f"headless run {name} (missing executable)")
            continue

        # The HTTP case allows the task to deliver its response before exiting.
        case_frames = max(frames, 240) if name == "http_fetch" else frames
        args = ["--host-headless", f"--host-headless-frames={case_frames}"]
        ok = run_cmd(
            example_runtime(example.parent, executable, args),
            f"headless run {name}",
            verbose,
            cwd=example.parent,
        )
        if ok:
            print("ok")
        else:
            print("FAILED")
            failed.append(f"headless run {name}")

    return failed


def example_runtime(directory: Path, executable: Path, args: list[str]) -> list[str]:
    if directory.name == "http_fetch":
        return [sys.executable, str(directory / "smoke.py"), str(executable), *args]
    return [str(executable), *args]


TEST_SPEC_PATH = Path("tests") / "windowed-spec.json"

# Lines that mean a windowed run went wrong even though the process exited 0.
# raylib logs its own failures at ERROR/WARNING level rather than failing the
# process, so a missing texture or a dead GL context is only visible here.
_CRASH_MARKER = "[ROC CRASHED]"
_RAYLIB_ERROR_RE = re.compile(r"^\s*ERROR:", re.MULTILINE)
_RAYLIB_WARNING_FAILED_RE = re.compile(r"^[^\S\n]*WARNING:[^\n]*failed[^\n]*", re.MULTILINE | re.IGNORECASE)

_PLATFORM_KEY = "windows" if IS_WINDOWS else ("linux" if IS_LINUX else "darwin")


def load_test_spec(root: Path) -> dict:
    """Load tests/windowed-spec.json and check it names every example exactly once.

    The spec is validated against the whole `examples/` directory even when
    `--only` narrowed this run, so a new example cannot be added without a case.
    """
    spec_path = root / TEST_SPEC_PATH
    spec = json.loads(spec_path.read_text())
    listed = [app["path"] for app in spec["apps"]]
    duplicates = sorted({name for name in listed if listed.count(name) > 1})
    if duplicates:
        raise SystemExit(f"error: {TEST_SPEC_PATH.as_posix()} lists {', '.join(duplicates)} more than once")

    on_disk = {example.parent.relative_to(root).as_posix() for example in find_examples(root / "examples")}
    missing = sorted(on_disk - set(listed))
    extra = sorted(set(listed) - on_disk)
    if missing or extra:
        problems = []
        if missing:
            problems.append(f"missing: {', '.join(missing)}")
        if extra:
            problems.append(f"not an example: {', '.join(extra)}")
        raise SystemExit(f"error: {TEST_SPEC_PATH.as_posix()} does not match examples/ ({'; '.join(problems)})")
    return spec


def has_display() -> bool:
    """Can a real window be opened here?

    macOS and Windows always have a window server; X11/Wayland is the case that
    can genuinely be absent, and a run without one has to say so rather than
    fail with a raylib GLFW error.
    """
    if not IS_LINUX:
        return True
    return bool(os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"))


def _png_dimensions(path: Path) -> tuple[int, int] | None:
    """Width and height from a PNG's IHDR, or None if it is not a PNG."""
    header = path.read_bytes()[:24]
    if len(header) < 24 or header[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    return int.from_bytes(header[16:20], "big"), int.from_bytes(header[20:24], "big")


def _check_windowed_case(
    root: Path,
    executable: Path,
    case: dict,
    defaults: dict,
    verbose: bool,
    *,
    allow_missing_audio: bool = False,
) -> list[str]:
    """Run one spec case against the real backend and check what it produced."""
    frames = case.get("frames", defaults["frames"])
    expected_exit = case.get("exit_code", defaults["exit_code"])
    timeout = case.get("timeout_seconds", defaults["timeout_seconds"])

    expect_png = case.get("expect_png")
    if expect_png:
        # A stale picture from an earlier run must not pass for this one's.
        for stale in root.glob(expect_png["glob"]):
            stale.unlink()

    args = ["--host-hidden", f"--host-frames={frames}"]
    if "keys" in case:
        args.append(f"--host-keys={case['keys']}")
    if "text" in case:
        args.append(f"--host-text={case['text']}")
    args.extend(case.get("args", []))
    cmd = example_runtime(root, executable, args)

    if verbose:
        print(f"    Running: {' '.join(cmd)}")
    try:
        result = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            cwd=root,
            timeout=timeout,
            shell=IS_WINDOWS and cmd[0] != sys.executable,
        )
    except subprocess.TimeoutExpired:
        return [f"timed out after {timeout}s"]

    output = (result.stdout or "") + (result.stderr or "")
    problems: list[str] = []
    if result.returncode != expected_exit:
        problems.append(f"exit code {result.returncode}, expected {expected_exit}")
    if _CRASH_MARKER in output:
        problems.append("output contains [ROC CRASHED]")
    if _RAYLIB_ERROR_RE.search(output):
        problems.append("output contains a raylib ERROR line")
    failed_warnings = _RAYLIB_WARNING_FAILED_RE.findall(output)
    if any(
        not (allow_missing_audio and warning.strip() == "WARNING: AUDIO: Failed to initialize playback device")
        for warning in failed_warnings
    ):
        problems.append("output contains a raylib WARNING ... failed line")
    for needle in case.get("contains", []):
        if needle not in output:
            problems.append(f"output does not contain {needle!r}")

    if expect_png:
        written = sorted(root.glob(expect_png["glob"]))
        if not written:
            problems.append(f"no file matched {expect_png['glob']}")
        else:
            size = _png_dimensions(written[-1])
            wanted = (expect_png["width"], expect_png["height"])
            # A screenshot is framebuffer pixels, and a HighDPI window's
            # framebuffer is an integer multiple of the logical window size --
            # 2x on this Mac's Retina display. The property worth asserting is
            # the shape of the window, not the density of the monitor CI drew on.
            if size is None or size[0] % wanted[0] or size[1] % wanted[1] or (
                size[0] // wanted[0] != size[1] // wanted[1]
            ):
                problems.append(f"{written[-1].name} is {size}, expected {wanted} at some integer scale")
            for picture in written:
                picture.unlink()

    if problems and not verbose and output:
        print(output)
    return problems


def _install_runtime_dlls(dll_dir: Path, staged_dirs: set[Path]) -> None:
    """Copy loader-visible DLLs beside each built executable.

    Windows resolves a DLL from the executable's own directory first, and CI
    runners ship an `opengl32.dll` that only offers GL 1.1, so a Mesa drop-in
    has to sit beside the binary rather than anywhere on the path.
    """
    for library in sorted(dll_dir.glob("*.dll")):
        for directory in staged_dirs:
            shutil.copyfile(library, directory / library.name)


def run_windowed_examples(
    root: Path,
    built: list[tuple[Path, Path]],
    spec: dict,
    verbose: bool,
    dll_dir: Path | None = None,
) -> list[str]:
    """Run the spec's cases against the real backend, with a real hidden window.

    This is the stage that executes the raylib window, GL, texture, font, audio
    and capture paths that `--host-headless` stubs out entirely. Pixels are
    deliberately not compared -- `zig build graphical-smoke` is the pixel test;
    this one asserts that every example survives real frames on every OS.
    """
    failed: list[str] = []
    if not has_display():
        print("\nSkipping windowed runtime (no DISPLAY or WAYLAND_DISPLAY; use xvfb-run)")
        return failed

    cases_by_example = {Path(app["path"]).name: app for app in spec["apps"]}
    defaults = spec["defaults"]

    if dll_dir is not None:
        _install_runtime_dlls(dll_dir, {executable_for(staged).parent for _, staged in built})

    print("\nRunning built examples in a real hidden window...")
    for example, staged in built:
        name = example_name(example)
        app = cases_by_example[name]
        for case in app["cases"]:
            label = f"{name}/{case['name']}"
            excluded = {**app.get("platforms", {}), **case.get("platforms", {})}.get(_PLATFORM_KEY)
            if excluded is not None and not excluded.get("run", True):
                reason = case.get("reason") or app.get("reason") or "excluded by spec"
                print(f"  {label}... SKIPPED ({reason})")
                continue

            print(f"  {label}...", end=" ", flush=True)
            executable = executable_for(staged)
            if not executable.is_file():
                print("FAILED (missing executable)")
                failed.append(f"windowed run {label} (missing executable)")
                continue

            problems = _check_windowed_case(example.parent, executable, case, defaults, verbose)
            if problems:
                print(f"FAILED ({'; '.join(problems)})")
                failed.append(f"windowed run {label}")
            else:
                print("ok")

    return failed


def run_graphical_observatory_probe(
    root: Path, built: list[tuple[Path, Path]], verbose: bool
) -> list[str]:
    """Verify graphical backend/presentation facts separately from headless timing."""
    if not has_display() or not built:
        return []

    example, staged = next(
        ((example, entry) for example, entry in built if example_name(example) == "hello_world"),
        built[0],
    )
    executable = executable_for(staged)
    capture = staged.parent / "graphical-observatory.rrstats"
    print("\nRunning graphical Observatory probe...", end=" ", flush=True)
    frames = 240 if example_name(example) == "http_fetch" else 3
    graphical_run = subprocess.run(
        example_runtime(example.parent, executable, [
            "--host-hidden",
            f"--host-frames={frames}",
            f"--host-stats-output={capture}",
            "--host-stats-detail=full",
        ]),
        # Match the ordinary windowed sweep and the published examples runner.
        cwd=example.parent,
        stdout=None if verbose else subprocess.PIPE,
        stderr=None if verbose else subprocess.PIPE,
        text=True,
        check=False,
        timeout=COMMAND_TIMEOUT_SECONDS,
    )
    if graphical_run.returncode != 0:
        if not verbose:
            print(graphical_run.stdout or "")
            print(graphical_run.stderr or "", file=sys.stderr)
        diagnostic = "capture unavailable"
        try:
            failure_db = sqlite3.connect(f"file:{capture}?mode=ro", uri=True)
            try:
                outcome = failure_db.execute(
                    "SELECT value FROM metadata WHERE key='application_outcome'"
                ).fetchone()
                callbacks = failure_db.execute(
                    "SELECT cycle,phase,outcome FROM callback_summaries "
                    "WHERE outcome<>0 ORDER BY id"
                ).fetchall()
                diagnostic = f"application_outcome={outcome!r}, callback_errors={callbacks!r}"
            finally:
                failure_db.close()
        except sqlite3.Error as err:
            diagnostic = f"capture query failed: {err}"
        print("FAILED")
        return [
            f"run graphical Observatory probe (exit {graphical_run.returncode}; {diagnostic})"
        ]

    failures: list[str] = []
    try:
        db = sqlite3.connect(f"file:{capture}?mode=ro", uri=True)
        try:
            metadata = dict(db.execute("SELECT key,value FROM metadata"))
            facts = dict(
                db.execute(
                    "SELECT name,count(*) FROM gpu_facts "
                    "WHERE name IN "
                    "('render_callback','begin_drawing','host_draw_submission',"
                    "'end_drawing_including_presentation_and_pacing') GROUP BY name"
                )
            )
            render_totals = db.execute(
                "SELECT "
                "(SELECT coalesce(sum(duration_ns),0) FROM callback_summaries WHERE phase=2), "
                "(SELECT coalesce(sum(render_callback_ns),0) FROM cycles), "
                "(SELECT coalesce(sum(duration_ns),0) FROM gpu_facts WHERE name='render_callback')"
            ).fetchone()
        finally:
            db.close()
        if metadata.get("target_profile") != "native-graphical":
            failures.append("graphical Observatory target profile is not native-graphical")
        if metadata.get("backend") != "raylib_native":
            failures.append("graphical Observatory backend is not raylib_native")
        if metadata.get("clean_shutdown") != "1" or metadata.get("final_state") != "complete":
            failures.append("graphical Observatory capture is incomplete")
        expected = {
            "render_callback",
            "begin_drawing",
            "host_draw_submission",
            "end_drawing_including_presentation_and_pacing",
        }
        if set(facts) != expected or any(count < 1 for count in facts.values()):
            failures.append(f"graphical Observatory backend facts are incomplete: {facts!r}")
        if render_totals is None or render_totals[0] <= 0 or len(set(render_totals)) != 1:
            failures.append(
                "graphical Observatory render duration disagrees across callbacks, cycles, "
                f"and backend facts: {render_totals!r}"
            )
    except (OSError, sqlite3.Error) as err:
        failures.append(f"query graphical Observatory capture: {err}")

    print("ok" if not failures else "FAILED")
    return failures


def run_msaa_capture_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool, dll_dir: Path | None,
    *, roc_verifier: bool = False, tooling_env: dict[str, str] | None = None,
) -> list[str]:
    """Check zero frames, a full screenshot, a Half recording, and the sample count."""
    if not has_display():
        return []

    print("\nRunning MSAA capture probe...")
    entry = root / "tests" / "msaa_capture" / "main.roc"
    staged = local_bundles.stage_app(entry, packages, packages.scratch_dir / "msaa_capture")
    if roc_verifier:
        source = root / "scripts" / "inspect_msaa_capture.roc"
        suffix = ".exe" if IS_WINDOWS else ""
        worker = packages.scratch_dir / f"inspect_msaa_capture{suffix}"
        if not _build_roc_worker(source, worker, verbose, tooling_env if tooling_env is not None else dict(os.environ)):
            return ["build Roc MSAA worker"]
        if dll_dir is not None:
            _install_runtime_dlls(dll_dir, {staged.parent})
        opt = ROC_BUILD_ARGS[0].removeprefix("--opt=")
        trace = "verbose" if verbose else "quiet"
        result = local_bundles.run_staged_worker(
            [str(worker), "run", str(staged), opt, str(COMMAND_TIMEOUT_SECONDS), trace],
        )
        return [f"Roc MSAA probe exited with code {result.returncode}"] if result.returncode else []

    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS],
        "build MSAA capture probe",
        verbose,
        cwd=staged.parent,
    ):
        return ["build MSAA capture probe"]
    if dll_dir is not None:
        _install_runtime_dlls(dll_dir, {staged.parent})

    capture = staged.parent / "msaa.rrstats"
    failures = _check_windowed_case(
        staged.parent,
        executable_for(staged),
        {"args": [f"--host-stats-output={capture}"]},
        {"frames": 601, "exit_code": 0, "timeout_seconds": 60},
        verbose,
        # Hosted runners can lack a playback device. This app does not use audio.
        allow_missing_audio=True,
    )
    if failures:
        return [f"MSAA capture probe: {failure}" for failure in failures]

    return verify_msaa_capture_outputs(staged.parent, capture)


def verify_msaa_capture_outputs(directory: Path, capture: Path) -> list[str]:
    """Check the stopped probe's images and sample-count fact."""
    try:
        images = directory / "captures"
        if (images / "empty.gif").exists():
            return ["MSAA zero-frame recording created an empty.gif"]
        full_size = _png_dimensions(images / "screenshot.png")
        if full_size is None:
            return ["MSAA screenshot is not a PNG"]
        density, extra_width = divmod(full_size[0], 320)
        if density == 0 or extra_width or full_size[1] != density * 240:
            return [f"MSAA screenshot has invalid dimensions: {full_size}"]
        half_size = (full_size[0] // 2, full_size[1] // 2)
        frames = {path.name: _png_dimensions(path) for path in images.glob("half_*.png")}
        if frames != {"half_00000.png": half_size, "half_00001.png": half_size}:
            return [f"MSAA Half recording expected two {half_size} PNGs, found {frames}"]

        db = sqlite3.connect(capture.as_uri() + "?mode=ro", uri=True)
        try:
            facts = db.execute(
                "SELECT cycle, name, value_a, value_b FROM gpu_facts WHERE kind=8"
            ).fetchall()
        finally:
            db.close()
    except (OSError, sqlite3.Error) as err:
        return [f"read MSAA capture probe output: {err}"]

    if len(facts) != 1 or facts[0][:3] != (0, "default_framebuffer_samples", 4) or facts[0][3] < 0:
        return [f"MSAA Observatory sample counts are missing or invalid: {facts}"]
    granted = facts[0][3]
    if os.environ.get("ROC_RAY_REQUIRE_MULTISAMPLING") == "1" and granted < 2:
        return [f"MSAA probe requested 4 samples but the driver granted {granted}"]
    print(f"    requested 4 samples, granted {granted}; screenshot {full_size}, two Half frames {half_size}")
    return []


# Each undeclared use must stop the app, and the message must name the fix.
UNDECLARED_PROBES = {
    "http": ["declares no permission", "HttpOrigin"],
    "udp": ["declares no permission", "UdpBind"],
    "command": ["declares no permission", "Command"],
    "env": ["declares no permission", "EnvVar"],
    "clipboard-read": ["declares no permission", "ClipboardRead"],
    "clipboard-write": ["declares no permission", "ClipboardWrite"],
    "files": ["declares no permission", "WorkingDirectory"],
    "app-id": ["no app id", "AppId"],
}


def run_capability_probe(root: Path, packages: local_bundles.ServedPackages, verbose: bool) -> list[str]:
    """Declared scopes admit, undeclared targets refuse, undeclared facilities stop the app."""
    print("\nRunning capability probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(
        root / "tests/capabilities/main.roc", packages, packages.scratch_dir / "capabilities"
    )
    if not run_cmd(["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS],
                   "build capability probe", verbose, cwd=staged.parent):
        return ["build capability probe"]
    executable = str(executable_for(staged))
    failures = []

    def probe(name: str, *args: str) -> tuple[subprocess.CompletedProcess, Path]:
        cwd = staged.parent / name
        cwd.mkdir()
        result = subprocess.run(
            [executable, "--host-headless", "--host-headless-frames=200", *args],
            cwd=cwd, capture_output=True, text=True, timeout=60,
        )
        return result, cwd

    scoped, cwd = probe("scoped", "--probe=scoped")
    if scoped.returncode != 0:
        failures.append(f"capability probe scoped: exit {scoped.returncode} {scoped.stderr}")
    if "OWN_STDOUT_WRITTEN" not in scoped.stdout:
        failures.append("capability probe scoped: standard output was not written without a declaration")
    if (cwd / "stub.txt").exists() or not (cwd / "task.txt").exists():
        failures.append("capability probe scoped: a stub wrote, or a declared task write did not")
    if Path("/tmp/roc-ray-caps-must-not-exist.txt").exists():
        failures.append("capability probe scoped: an out-of-scope write reached the disk")

    for facility, expected in UNDECLARED_PROBES.items():
        result, _ = probe(f"undeclared-{facility}", f"--probe=undeclared-{facility}")
        stderr = result.stderr
        if result.returncode == 0 or any(text not in stderr for text in expected):
            failures.append(
                f"capability probe undeclared {facility}: expected a failure naming {expected}, "
                f"got exit {result.returncode}: {stderr[-400:]}"
            )

    invalid_startup_configs = {
        "invalid-directory": "InvalidDirectory",
        "escaping-output": "InvalidOutputDirectory",
        "invalid-size": "InvalidSize",
    }
    for name, expected_error in invalid_startup_configs.items():
        result, _ = probe(name, f"--probe={name}")
        if result.returncode != 1 or expected_error not in result.stderr or "CAPABILITY_PROBE_INIT" in result.stdout:
            failures.append(f"capability probe {name}: startup was not refused: {result.returncode} {result.stderr[-400:]}")

    # An error init! returns stops the app and says which callback and what.
    init_error, _ = probe("init-error", "--probe=init-error")
    if init_error.returncode == 0 or "init! returned an error" not in init_error.stderr or "init failed on purpose" not in init_error.stderr:
        failures.append(f"capability probe init-error: the error was not reported: {init_error.returncode} {init_error.stderr[-400:]}")

    crashed, _ = probe("crash", "--probe-crash")
    if crashed.returncode != 1 or "CRASH_PAYLOAD_VISIBLE" not in crashed.stdout + crashed.stderr:
        failures.append("capability probe crash: the failure or its payload was lost")
    print("ok" if not failures else "FAILED")
    return failures


def run_cli_args_integration(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Build and run the argv bridge probe against the served platform."""
    fixture = root / "tests" / "cli_args" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning CLI argument integration probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "cli_args")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build CLI argument probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build CLI argument probe"]

    ok = run_cmd(
        [
            str(executable_for(staged)),
            "--host-headless",
            "--host-headless-frames=3",
            "--cli-args-config",
            "--headless",
        ],
        "run CLI argument probe",
        verbose,
        cwd=root,
    )
    print("ok" if ok else "FAILED")
    return [] if ok else ["run CLI argument probe"]


def run_task_delivery_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Check that a task's message survives the trip back into `update!`.

    A headless run only asserts an exit code, so an example whose messages never
    arrive still passes every other step here. This probe spawns one task per
    `Msg` variant -- including the tag-union layouts that used to come back with
    the wrong tag -- and exits non-zero unless each message arrives with the
    right tag *and* the right payload. Exit 3 means a mismatch, exit 4 means
    something never arrived.
    """
    fixture = root / "tests" / "task_delivery" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning task delivery probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "task_delivery")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build task delivery probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build task delivery probe"]

    ok = run_cmd(
        [
            str(executable_for(staged)),
            "--host-headless",
            "--host-headless-frames=200",
        ],
        "run task delivery probe",
        verbose,
        cwd=root,
    )
    print("ok" if ok else "FAILED")
    return [] if ok else ["run task delivery probe"]


def run_observatory_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Record a headless run and verify the public Stage-1 database contract."""
    fixture = root / "tests" / "observatory" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning Observatory capture probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "observatory")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build Observatory probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build Observatory probe"]

    capture = staged.parent / "probe.rrstats"
    recorded_run = subprocess.run(
        [
            str(executable_for(staged)),
            "--host-headless",
            "--host-headless-frames=8",
            f"--host-stats-output={capture}",
            "--host-stats-detail=standard",
            "--host-stats-buffer-mib=1",
            "--host-stats-max-mib=16",
        ],
        cwd=staged.parent,
        stdout=None if verbose else subprocess.PIPE,
        stderr=None if verbose else subprocess.PIPE,
        text=True,
        check=False,
        timeout=COMMAND_TIMEOUT_SECONDS,
    )
    if recorded_run.returncode != 0:
        if not verbose:
            print(recorded_run.stdout or "")
            print(recorded_run.stderr or "", file=sys.stderr)
        print("FAILED")
        return ["run Observatory probe"]
    if not verbose and "[roc-ray-alloc]" in (recorded_run.stderr or ""):
        print("FAILED")
        return ["Observatory enabled allocation metering printed unsolicited diagnostics"]

    init_sentinel = staged.parent / "observatory-init-ran"
    if not init_sentinel.is_file():
        print("FAILED")
        return ["Observatory probe init sentinel was not created"]
    init_sentinel.unlink()
    unwritable = subprocess.run(
        [
            str(executable_for(staged)),
            "--host-headless",
            "--host-headless-frames=8",
            f"--host-stats-output={staged.parent / 'missing-parent' / 'capture.rrstats'}",
        ],
        cwd=staged.parent,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
        timeout=COMMAND_TIMEOUT_SECONDS,
    )
    if unwritable.returncode == 0 or init_sentinel.exists():
        print("FAILED")
        return ["Observatory unwritable output did not fail before init"]

    # Recorder startup owns the destination exclusively and happens before the
    # application's init callback. A second launch must refuse the existing
    # path and leave even its SQLite bytes unchanged.
    capture_before_refusal = capture.read_bytes()
    refusal = subprocess.run(
        [
            str(executable_for(staged)),
            "--host-headless",
            "--host-headless-frames=8",
            f"--host-stats-output={capture}",
            "--host-stats-detail=standard",
        ],
        cwd=staged.parent,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
        timeout=COMMAND_TIMEOUT_SECONDS,
    )
    if refusal.returncode == 0 or capture.read_bytes() != capture_before_refusal:
        print("FAILED")
        return ["Observatory existing output was not refused before init"]

    # Exercise the exclusive-create race itself, not only the preliminary
    # existence check: of two simultaneous starts exactly one owns the file.
    race_capture = staged.parent / "race.rrstats"
    race_command = [
        str(executable_for(staged)),
        "--host-headless",
        "--host-headless-frames=8",
        f"--host-stats-output={race_capture}",
        "--host-stats-detail=summary",
    ]
    racers = [
        subprocess.Popen(race_command, cwd=staged.parent, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        for _ in range(2)
    ]
    race_codes = [process.communicate()[0] is not None and process.returncode for process in racers]
    if sorted(race_codes) != [0, 1]:
        print("FAILED")
        return [f"Observatory exclusive-create race returned {race_codes!r}"]

    failures: list[str] = []
    try:
        db = sqlite3.connect(f"file:{capture}?mode=ro", uri=True)
        try:
            metadata = dict(db.execute("SELECT key, value FROM metadata"))
            required_metadata = {
                "schema_version": "1",
                "requested_detail": "standard",
                "effective_detail": "standard",
                "clean_shutdown": "1",
                "final_state": "complete",
                "target_profile": "native-headless",
                "backend": "headless_stub",
                "app_name": "observatory",
            }
            for key, expected in required_metadata.items():
                if metadata.get(key) != expected:
                    failures.append(
                        f"Observatory metadata {key}: expected {expected!r}, got {metadata.get(key)!r}"
                    )

            measurement_status = dict(
                db.execute("SELECT name,status FROM measurement_status")
            )
            for measurement in (
                "cycle_summary", "annotations", "hosted_effects", "task_lifecycle",
                "resource_lifecycle", "queue_pressure", "draw_observations",
                "structural_latency", "backend_facts", "callback_summaries",
            ):
                if measurement_status.get(measurement) != "complete":
                    failures.append(
                        f"Observatory measurement {measurement} is not complete: "
                        f"{measurement_status.get(measurement)!r}"
                    )
            if measurement_status.get("allocation_lifecycle") != "not_recorded":
                failures.append(
                    "Observatory standard capture did not identify allocation lifecycle as not recorded"
                )
            if measurement_status.get("gpu_timing") != "unavailable":
                failures.append("Observatory did not identify GPU timing as unavailable")

            for key in (
                "host_os", "host_arch", "rocray_version", "roc_compiler_built_with",
                "executable_name", "app_name", "unavailable_sources",
                "chunk_bytes", "chunk_count", "summary_reserve",
                "transaction_chunks", "max_output_bytes", "clock_source",
                "clock_resolution_ns", "utc_origin_unix_ns",
            ):
                if not metadata.get(key):
                    failures.append(f"Observatory metadata {key} is missing or empty")
            unavailable = set(metadata.get("unavailable_sources", "").split(","))
            expected_unavailable = {
                "gpu_timing", "zio_worker_queue_timing", "writer_thread_cpu_time"
            }
            if not expected_unavailable <= unavailable:
                failures.append(
                    f"Observatory unavailable_sources is incomplete: {sorted(unavailable)!r}"
                )

            cycles = db.execute(
                "SELECT count(*), min(cycle), max(cycle), min(duration_ns) FROM cycles"
            ).fetchone()
            if cycles is None or cycles[0] < 2 or cycles[1] != 0 or cycles[3] < 0:
                failures.append(f"Observatory cycle summaries are incomplete: {cycles!r}")

            presented = db.execute(
                "SELECT count(*) FROM gpu_facts WHERE name='presentation_completed'"
            ).fetchone()[0]
            nonzero_presentation = db.execute(
                "SELECT count(*) FROM draw_summaries WHERE value_b<>0"
            ).fetchone()[0]
            if presented != 0 or nonzero_presentation != 0:
                failures.append(
                    "headless Observatory capture claimed presentation: "
                    f"facts={presented}, draw_rows={nonzero_presentation}"
                )

            measured_wait = db.execute(
                "SELECT count(*) FROM hosted_effects "
                "WHERE name='Task.sleep!' AND external_ns IS NOT NULL AND external_ns>0"
            ).fetchone()[0]
            if measured_wait == 0:
                failures.append("Observatory did not persist a measured waiting-effect interval")

            callback_phases = {
                row[0] for row in db.execute("SELECT DISTINCT phase FROM callback_summaries")
            }
            # Task executor polling is host work, not an application callback.
            # Task-body activity is represented by task lifecycle events and
            # task-owned effects/zones rather than a fabricated callback row.
            if callback_phases != {0, 1, 2}:
                failures.append(
                    f"Observatory callback phase coverage is incomplete: {sorted(callback_phases)!r}"
                )

            labels = {
                row[0] for row in db.execute("SELECT DISTINCT name FROM annotations")
            }
            expected_labels = {
                "probe init",
                "probe startup wait",
                "probe update",
                "probe items",
                "load ratio",
                "probe render",
                "probe task wait",
                "probe task annotation",
                "cancel outer",
                "cancel inner",
            }
            missing = expected_labels - labels
            if missing:
                failures.append(f"Observatory annotations missing labels: {sorted(missing)!r}")

            integer_sample = db.execute(
                "SELECT integer_value, real_value FROM annotations WHERE name='probe items'"
            ).fetchone()
            real_sample = db.execute(
                "SELECT integer_value, real_value FROM annotations WHERE name='load ratio'"
            ).fetchone()
            task_zone = db.execute(
                "SELECT wall_ns,active_ns,parked_ns FROM annotations "
                "WHERE name='probe task wait' AND kind=2"
            ).fetchone()
            startup_zone = db.execute(
                "SELECT wall_ns,active_ns,parked_ns FROM annotations "
                "WHERE name='probe startup wait' AND kind=2"
            ).fetchone()
            if integer_sample != (7, None) or real_sample != (None, 0.5):
                failures.append(
                    f"Observatory scalar NULL semantics are invalid: {integer_sample!r}, {real_sample!r}"
                )
            if task_zone is None or task_zone[0] != task_zone[1] + task_zone[2] or task_zone[2] <= 0:
                failures.append(f"Observatory task wait zone timing is invalid: {task_zone!r}")
            unnamed_zone_ids = db.execute(
                "SELECT count(*) FROM annotations WHERE kind IN (1,2,5) AND integer_value IS NULL"
            ).fetchone()[0]
            if unnamed_zone_ids != 0:
                failures.append(
                    f"Observatory omitted {unnamed_zone_ids} Trace zone correlation ID(s)"
                )
            sleep_effect = db.execute(
                "SELECT duration_ns,external_ns,validation_ns,conversion_ns,worker_ns "
                "FROM hosted_effects WHERE name='Task.sleep!' ORDER BY id LIMIT 1"
            ).fetchone()
            if sleep_effect is None or sleep_effect[1] is None or sleep_effect[1] <= 0 or sleep_effect[1] > sleep_effect[0]:
                failures.append(f"Observatory sleep external interval is invalid: {sleep_effect!r}")
            elif sleep_effect[2:] != (None, None, None):
                failures.append(f"Observatory sleep invented unavailable sub-intervals: {sleep_effect!r}")
            if startup_zone is None or startup_zone[0] != startup_zone[1] + startup_zone[2] or startup_zone[2] <= 0:
                failures.append(f"Observatory startup wait zone timing is invalid: {startup_zone!r}")

            aborted = db.execute(
                "SELECT name,timestamp_ns FROM annotations "
                "WHERE kind=5 AND name IN ('cancel inner','cancel outer') ORDER BY id"
            ).fetchall()
            cancellation = db.execute(
                "SELECT timestamp_ns FROM task_events WHERE kind=7 AND name='live' ORDER BY id LIMIT 1"
            ).fetchone()
            if [row[0] for row in aborted] != ["cancel inner", "cancel outer"]:
                failures.append(f"Observatory zone abort order is invalid: {aborted!r}")
            elif cancellation is None or aborted[-1][1] > cancellation[0]:
                failures.append(
                    f"Observatory cancellation did not follow zone aborts: {aborted!r}, {cancellation!r}"
                )

            capture_bytes = capture.read_bytes()
            privacy_sentinels = (
                b"TASK_PAYLOAD_SECRET_178",
                b"INPUT_PAYLOAD_SECRET_178",
                b"FILE_PAYLOAD_SECRET_178",
                b"HTTP_PAYLOAD_SECRET_178",
                b"SQLITE_PAYLOAD_SECRET_178",
                b"CMD_PAYLOAD_SECRET_178",
                b"0x7fffdeadbeef178",
            )
            leaked = [value.decode() for value in privacy_sentinels if value in capture_bytes]
            if leaked:
                failures.append(f"Observatory capture leaked private sentinels: {leaked!r}")

            expected_detail_tables = {
                "task_events",
                "hosted_effects",
                "queue_pressure",
                "resource_lifecycle",
                "structural_latency",
                "draw_summaries",
                "allocation_events",
                "callback_summaries",
            }
            present_detail_tables = {
                row[0]
                for row in db.execute(
                    "SELECT name FROM sqlite_master WHERE type='table'"
                )
            }
            missing_tables = expected_detail_tables - present_detail_tables
            if missing_tables:
                failures.append(
                    f"Observatory schema missing detail tables: {sorted(missing_tables)!r}"
                )

            health = db.execute(
                "SELECT transactions, checkpoints, queue_high_water, output_bytes, "
                "omitted_events, rows_written, writer_failed, output_limited, "
                "writer_active_wall_ns, writer_idle_wall_ns, writer_cpu_ns "
                "FROM recorder_health"
            ).fetchone()
            if health is None or health[0] < 1 or health[1] < 1 or health[3] <= 0 or health[5] < 1:
                failures.append(f"Observatory recorder health is incomplete: {health!r}")
            elif health[6] != 0 or health[7] != 0:
                failures.append(f"Observatory recorder unexpectedly stopped early: {health!r}")
            elif health[8] < 0 or health[9] < 0 or health[10] is not None:
                failures.append(f"Observatory recorder timing disclosure is invalid: {health!r}")

            # The table is required even in a loss-free capture. Its aggregate
            # must agree with the recorder's cumulative omission counter.
            gap_total = db.execute(
                "SELECT coalesce(sum(lost_count), 0) FROM recording_gaps"
            ).fetchone()[0]
            if health is not None and gap_total != health[4]:
                failures.append(
                    f"Observatory gap total {gap_total} disagrees with health omissions {health[4]}"
                )
        finally:
            db.close()
    except (OSError, sqlite3.Error) as err:
        failures.append(f"query Observatory capture: {err}")

    abrupt_fixture = root / "tests" / "observatory_abrupt" / "main.roc"
    abrupt_staged = local_bundles.stage_app(
        abrupt_fixture, packages, packages.scratch_dir / "observatory-abrupt"
    )
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, abrupt_staged.name, *LIMITS],
        "build abrupt Observatory probe",
        verbose,
        cwd=abrupt_staged.parent,
    ):
        failures.append("build abrupt Observatory probe")
    else:
        abrupt_capture = abrupt_staged.parent / "abrupt.rrstats"
        process = subprocess.Popen(
            [
                str(executable_for(abrupt_staged)),
                "--host-headless",
                "--host-headless-frames=1000000000",
                f"--host-stats-output={abrupt_capture}",
                "--host-stats-detail=summary",
            ],
            cwd=abrupt_staged.parent,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        committed = False
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and process.poll() is None:
            try:
                probe_db = sqlite3.connect(f"file:{abrupt_capture}?mode=ro", uri=True)
                try:
                    committed = probe_db.execute("SELECT count(*) FROM cycles").fetchone()[0] > 0
                finally:
                    probe_db.close()
            except sqlite3.Error:
                pass
            if committed:
                break
            time.sleep(0.01)
        process.kill()
        process.wait(timeout=5)
        try:
            killed_db = sqlite3.connect(f"file:{abrupt_capture}?mode=ro", uri=True)
            try:
                killed_metadata = dict(killed_db.execute("SELECT key,value FROM metadata"))
                killed_cycles = killed_db.execute("SELECT count(*) FROM cycles").fetchone()[0]
            finally:
                killed_db.close()
            if not committed or killed_cycles == 0:
                failures.append("abrupt Observatory capture has no recoverable committed prefix")
            if killed_metadata.get("clean_shutdown") != "0" or killed_metadata.get("final_state") != "recording":
                failures.append(
                    "abrupt Observatory capture was not left explicitly unclean: "
                    f"{killed_metadata.get('clean_shutdown')!r}, {killed_metadata.get('final_state')!r}"
                )
        except (OSError, sqlite3.Error) as err:
            failures.append(f"reopen abrupt Observatory capture: {err}")

    print("ok" if not failures else "FAILED")
    return failures


def observatory_privacy_leaks(capture: Path, sentinels: tuple[bytes, ...]) -> list[str]:
    """Return sentinels found in raw capture bytes or any SQLite TEXT cell."""
    leaked: set[str] = set()
    raw = capture.read_bytes()
    leaked.update(value.decode("utf-8", "replace") for value in sentinels if value in raw)
    db = sqlite3.connect(f"file:{capture}?mode=ro", uri=True)
    try:
        for (table,) in db.execute("SELECT name FROM sqlite_master WHERE type='table'"):
            columns = [
                row[1] for row in db.execute(f'SELECT * FROM pragma_table_info("{table}")')
                if "TEXT" in row[2].upper()
            ]
            for column in columns:
                for (value,) in db.execute(f'SELECT "{column}" FROM "{table}" WHERE "{column}" IS NOT NULL'):
                    encoded = value.encode("utf-8")
                    leaked.update(secret.decode("utf-8", "replace") for secret in sentinels if secret in encoded)
    finally:
        db.close()
    return sorted(leaked)


def run_task_cap_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Check that spawning past the host's live-task cap queues rather than drops.

    A hundred tasks in one `update!`, against a cap of 32. The closures past the
    cap have to wait for a slot and still run -- `Task.spawn!` has no error to
    report, so a dropped one would simply never answer -- and the frame's phase
    has to survive the burst, since spawning hands control to the executor.
    Exit 3 means a message was lost, repeated or wrong; exit 4 means the queue
    never drained.
    """
    fixture = root / "tests" / "task_cap" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning task cap probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "task_cap")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build task cap probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build task cap probe"]

    ok = run_cmd(
        [
            str(executable_for(staged)),
            "--host-headless",
            "--host-headless-frames=400",
        ],
        "run task cap probe",
        verbose,
        cwd=root,
    )
    print("ok" if ok else "FAILED")
    return [] if ok else ["run task cap probe"]


def run_close_request_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Check what the window's close button does under each `CloseRequest`.

    `--host-close` stands in for the button. Under the default `Exit` the host
    must end the app before the requested cycle's `update!`, without waiting
    for a task that never answers: the app prints every cycle it saw, and the
    last one must be the cycle before the request. Under `Deliver` the window
    must stay open, each request must reach exactly one input, and a save the
    app starts on a task must answer before the app exits. Exit 3 means a
    wrong report; exit 4 means the save never answered.

    The exit key is not a close request: a scripted Escape must end a
    `Deliver` app before the cycle it lands on, as a hardware one would. The
    same runs check that a headless run honours `--host-keys` and
    `--host-text`, which it has no hardware to fall back on.
    """
    fixture = root / "tests" / "close_request" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning close request probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "close_request")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build close request probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build close request probe"]

    executable = str(executable_for(staged))
    failures = []
    exit_mode = subprocess.run(
        [executable, "--host-headless", "--host-headless-frames=200", "--host-close=3", "--mode=exit"],
        cwd=staged.parent, capture_output=True, text=True, timeout=60,
    )
    cycles = [line for line in exit_mode.stdout.splitlines() if line.startswith("cycle ")]
    if exit_mode.returncode != 0 or cycles != ["cycle 0", "cycle 1", "cycle 2"]:
        failures.append(
            f"close request probe exit: expected cycles 0-2 and exit 0, got exit {exit_mode.returncode}, "
            f"{cycles}: {exit_mode.stderr[-400:]}"
        )

    deliver = subprocess.run(
        [
            executable, "--host-headless", "--host-headless-frames=200", "--host-close=3,5", "--mode=deliver",
            "--host-keys=1:S", "--host-text=2:abc",
        ],
        cwd=staged.parent, capture_output=True, text=True, timeout=60,
    )
    if deliver.returncode != 0:
        failures.append(f"close request probe deliver: exit {deliver.returncode}: {deliver.stderr[-400:]}")
    lines = deliver.stdout.splitlines()
    if "key S" not in lines or "text 3" not in lines:
        failures.append(f"close request probe: a headless run ignored --host-keys or --host-text: {lines[:12]}")

    escape = subprocess.run(
        [executable, "--host-headless", "--host-headless-frames=200", "--mode=deliver", "--host-keys=2:ESCAPE~"],
        cwd=staged.parent, capture_output=True, text=True, timeout=60,
    )
    escape_cycles = [line for line in escape.stdout.splitlines() if line.startswith("cycle ")]
    if escape.returncode != 0 or escape_cycles != ["cycle 0", "cycle 1"]:
        failures.append(
            f"close request probe escape: expected the exit key to end a Deliver app before cycle 2, got exit "
            f"{escape.returncode}, {escape_cycles[-3:]}: {escape.stderr[-400:]}"
        )

    malformed = subprocess.run(
        [executable, "--host-headless", "--host-close=soon"],
        cwd=staged.parent, capture_output=True, text=True, timeout=60,
    )
    if malformed.returncode != 2 or "--host-close" not in malformed.stderr:
        failures.append(f"close request probe: a malformed --host-close was not refused: {malformed.returncode}")

    print("ok" if not failures else "FAILED")
    return failures


def run_designation_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Check that a dropped file and a file named on the command line can be
    read with no permission declared, and that nothing else can.

    A `--host-drops` script drops a file through the same path a real drop
    takes, so `accept_drop!` is exercised exactly as a user's drag would. The
    probe also offers a made-up path, a stale drop, and a string that is not an
    argument, each of which must be refused. Exit 3 means a check failed; exit
    4 means the reads never answered.
    """
    fixture = root / "tests" / "designation" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning designation probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "designation")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build designation probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build designation probe"]

    dropped = staged.parent / "dropped.txt"
    dropped.write_text("dropped contents")
    (staged.parent / "named.txt").write_text("named contents")
    ok = run_cmd(
        [
            str(executable_for(staged)),
            "--host-headless",
            "--host-headless-frames=200",
            f"--host-drops=2:{dropped.resolve()}",
            "named.txt",
        ],
        "run designation probe",
        verbose,
        cwd=staged.parent,
    )
    print("ok" if ok else "FAILED")
    return [] if ok else ["designation probe"]


def run_file_write_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Check that a file written by `Files.write_*` reads back byte for byte.

    A write that wrote nothing, wrote somewhere else, appended instead of
    replacing, or left the tail of longer previous contents behind would pass
    every other stage here: nothing else in the suite reads a file the app
    wrote. The probe writes text and bytes, reads the same paths back, compares
    them, and also checks that missing parent directories are created and that
    a path whose parent is a file is refused by name.
    The directory cursor checks the files were created beneath the handle.

    It runs from the staged scratch directory and only touches `probe_out/`
    beneath it, so it never writes into the tree. Exit 3 means a property did
    not hold; exit 4 means the task never answered.
    """
    fixture = root / "tests" / "file_write" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning file write probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "file_write")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build file write probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build file write probe"]

    ok = run_cmd(
        [
            str(executable_for(staged)),
            "--host-headless",
            "--host-headless-frames=200",
            f"--host-stats-output={staged.parent / 'file-privacy.rrstats'}",
            "--host-stats-detail=full",
        ],
        "run file write probe",
        verbose,
        cwd=staged.parent,
    )
    leaks = observatory_privacy_leaks(staged.parent / "file-privacy.rrstats", ("roc-ray file write probe\nsecond line\né✓\n".encode(),)) if ok else []
    print("ok" if ok and not leaks else "FAILED")
    return [] if ok and not leaks else [f"file privacy leak: {leaks!r}" if leaks else "run file write probe"]


def run_cmd_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Check that `Cmd.run!` starts a real program, bounds it, and parks.

    Nothing else in the suite starts a subprocess, so a `run!` that captured
    nothing, ignored its deadline, confused a missing program with a failing
    one, or blocked the frame loop instead of parking its task would pass every
    other stage. The probe runs six commands through the machine's own shell --
    `/bin/sh`, or `cmd.exe` on Windows, chosen by the app itself -- and asserts
    on what came back as well as on how many frames were drawn meanwhile.

    Nothing it runs writes a file or reaches the network. Exit 3 means a
    property did not hold; exit 4 means the task never answered.
    """
    fixture = root / "tests" / "cmd" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning subprocess probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "cmd")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build cmd probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build cmd probe"]

    ok = run_cmd(
        [
            str(executable_for(staged)),
            "--host-headless",
            "--host-headless-frames=400",
            f"--host-stats-output={staged.parent / 'cmd-privacy.rrstats'}",
            "--host-stats-detail=full",
        ],
        "run cmd probe",
        verbose,
        cwd=staged.parent,
    )
    leaks = observatory_privacy_leaks(staged.parent / "cmd-privacy.rrstats", (b"roc-ray-cmd-probe",)) if ok else []
    print("ok" if ok and not leaks else "FAILED")
    return [] if ok and not leaks else [f"cmd privacy leak: {leaks!r}" if leaks else "run cmd probe"]


def run_udp_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Check that datagrams arrive with the right bytes from the right sender.

    Three properties nothing else in the suite covers. First, a datagram sent
    from one socket reaches another and reports the address it actually came
    from -- the probe replies to that reported address rather than to the one
    it already knows, so a receive that named the wrong peer sends the pong
    into the void and the run times out. Second, `receive!` parks its task
    instead of blocking: the timeout half asserts that several frames were
    drawn while a task sat in a 200 ms receive, which a blocking implementation
    could not manage. Third, each hop is delivered within a few cycles of the
    task parking on it: a frame loop that does not poll the event loop every
    frame still completes the round trip, just several frames after the
    datagrams were ready, and only a bound on the delay catches that. The
    bound holds here but bites in a window: headless pacing sleeps the frame
    loop, which polls the event loop whatever the pump does, so a run with a
    real window is what puts the third property under load.

    Loopback only, on ephemeral ports, so it needs no network and cannot
    collide with anything else on the machine. Exit 3 means a property did not
    hold; exit 4 means nothing arrived in time.
    """
    fixture = root / "tests" / "udp" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning UDP socket probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "udp")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build udp probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build udp probe"]

    failures: list[str] = []
    for label, extra in (("round trip", []), ("timeout", ["--udp-expect-timeout"])):
        ok = run_cmd(
            [
                str(executable_for(staged)),
                "--host-headless",
                "--host-headless-frames=300",
                *extra,
            ],
            f"run udp probe ({label})",
            verbose,
            cwd=staged.parent,
        )
        if not ok:
            failures.append(f"run udp probe ({label})")
    print("ok" if not failures else "FAILED")
    return failures


def run_virtual_keys_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Check that a scripted keyboard arrives as ordinary keyboard input.

    A headless run asserts only an exit code, so an app whose scripted keys
    never reached it would still pass every other stage. The probe installs a
    virtual source and queues text on one cycle and asserts what the next cycle
    was handed: exactly one pressed edge for a newly held key, a plain down
    while it stays held, released when the script lets go, and the UTF-8 text
    delivered on one cycle and gone from the next. It also checks both channel
    limits. Exit 3 means a property did not hold. Exit 4 means the script never
    reached its verdict.
    """
    fixture = root / "tests" / "virtual_keys" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning virtual keyboard probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "virtual_keys")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build virtual keys probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build virtual keys probe"]

    ok = run_cmd(
        [str(executable_for(staged)), "--host-headless", "--host-headless-frames=8", f"--host-stats-output={staged.parent / 'input-privacy.rrstats'}", "--host-stats-detail=full"],
        "run virtual keys probe",
        verbose,
        cwd=staged.parent,
    )
    leaks = observatory_privacy_leaks(staged.parent / "input-privacy.rrstats", (b"INPUT_PAYLOAD_SECRET_178",)) if ok else []
    print("ok" if ok and not leaks else "FAILED")
    return [] if ok and not leaks else [f"input privacy leak: {leaks!r}" if leaks else "run virtual keys probe"]


def run_sqlite_probe(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Check that a value written to a database comes back as itself.

    Nothing else in the suite runs a query, so a binding that bound the wrong
    column, a decoder that read the wrong cell, a payload offset off by one, or
    an error that arrived as success would pass every other stage. The probe
    writes one row holding all five `Value` kinds, reads it back, compares each
    one, reuses a prepared statement, and walks the error paths an app is most
    likely to hit.

    It runs from the staged scratch directory and only touches `probe_out/`
    beneath it, so it never writes into the tree. Exit 3 means a property did
    not hold.
    """
    fixture = root / "tests" / "sqlite" / "main.roc"
    if not fixture.is_file():
        return []

    print("\nRunning sqlite probe...", end=" ", flush=True)
    staged = local_bundles.stage_app(fixture, packages, packages.scratch_dir / "sqlite")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build sqlite probe", verbose, cwd=staged.parent
    ):
        print("FAILED")
        return ["build sqlite probe"]

    ok = run_cmd(
        [
            str(executable_for(staged)),
            "--host-headless",
            "--host-headless-frames=200",
            f"--host-stats-output={staged.parent / 'sqlite-privacy.rrstats'}",
            "--host-stats-detail=full",
        ],
        "run sqlite probe",
        verbose,
        cwd=staged.parent,
    )
    leaks = observatory_privacy_leaks(staged.parent / "sqlite-privacy.rrstats", ("row one\nsecond lineé✓".encode(),)) if ok else []
    print("ok" if ok and not leaks else "FAILED")
    return [] if ok and not leaks else [f"sqlite privacy leak: {leaks!r}" if leaks else "run sqlite probe"]


def run_model_allocation_check(
    root: Path, packages: local_bundles.ServedPackages, verbose: bool
) -> list[str]:
    """Measure what one frame costs a large collection held in the app's model.

    Writing one element of a million-element list in the model allocates a whole
    new list, every frame: the model is not uniquely referenced while `update`
    runs, so the write is copy-on-write rather than in place. That is measured
    behaviour, and this keeps it measured -- the check fails if a frame starts
    costing more than one copy, and equally if it starts costing less.

    The probe is a Roc app like any other, so it is built from a staged copy
    against the served platform rather than from its committed relative
    reference. `test_model_allocation.py` looks for the executable beside the
    checked-in `main.roc`, so the build is copied there (gitignored) and the
    script is asked to skip its own build.
    """
    probe = root / "scripts" / "test_model_allocation.py"
    entry = root / "tests" / "model_inplace" / "main.roc"
    if not probe.is_file() or not entry.is_file():
        return []

    print("\nMeasuring model collection allocation per frame...", end=" ", flush=True)
    staged = local_bundles.stage_app(entry, packages, packages.scratch_dir / "model_inplace")
    if not run_cmd(
        ["roc", "build", *ROC_BUILD_ARGS, staged.name, *LIMITS], "build model allocation probe", verbose, cwd=staged.parent
    ):
        print("FAILED (build)")
        return ["model allocation probe build"]

    destination = executable_for(entry)
    shutil.copyfile(executable_for(staged), destination)
    destination.chmod(0o755)

    result = subprocess.run(
        [sys.executable, str(probe), "--skip-build"],
        capture_output=True,
        text=True,
        cwd=root,
        shell=IS_WINDOWS,
        timeout=COMMAND_TIMEOUT_SECONDS,
    )
    ok = result.returncode == 0
    print("ok" if ok else "FAILED")
    # The numbers are the point of this step, so print them either way.
    for line in (result.stdout or "").splitlines():
        print(f"  {line}")
    if not ok or verbose:
        sys.stderr.write(result.stderr or "")
    return [] if ok else ["model allocation check"]


def _read_tar_zst(bundle_path: Path) -> tarfile.TarFile:
    """Read a .tar.zst Roc bundle into a TarFile for content assertions."""
    zstd = shutil.which("zstd")
    if zstd is None:
        raise RuntimeError("zstd executable not found; cannot inspect bundle contents")

    zstd_proc = subprocess.run(
        [zstd, "-dc", str(bundle_path)],
        capture_output=True,
    )
    if zstd_proc.returncode != 0:
        stderr = zstd_proc.stderr.decode(errors="replace")
        raise RuntimeError(f"failed to decompress {bundle_path.name}: {stderr}")

    return tarfile.open(fileobj=io.BytesIO(zstd_proc.stdout), mode="r:")


def _run_wayland_worker(root: Path, *args: str, worker: Path | None = None) -> bool:
    prefix = [str(worker)] if worker else ["roc-stable", str(root / "scripts" / "check_wayland_bundle.roc"), "--"]
    try:
        return local_bundles.run_staged_worker([*prefix, *args], cwd=root).returncode == 0
    except OSError as err:
        print(f"  Wayland bundle worker FAILED: {err}")
        return False


def run_wayland_bundle_test(
    root: Path, example: Path, verbose: bool, *, roc_worker: bool = False,
    bundle_builder: Callable[[Path, Path, str, str], str] | None = None,
    app_stager: local_bundles.AppStager | None = None,
    tooling_env: dict[str, str] | None = None,
) -> list[str]:
    """Build and inspect the Wayland platform package bundle.

    The default package is already exercised by every other stage, which builds
    the examples straight from its served bundle. This checks the *other*
    package: that it carries only the Linux target, drops the X11 stub, and
    still builds an app.
    """
    failed: list[str] = []

    print("\nRunning Wayland bundle package test...", flush=roc_worker)

    fixture_archive = root / "vendor/raylib/linux-x64/libraylib.a"
    wayland_archive = root / "vendor/raylib/linux-x64-wayland/libraylib.a"
    created_archive = False
    created_archive_dirs: list[Path] = []

    if bundle_builder is None and not wayland_archive.is_file():
        if not fixture_archive.is_file():
            print(f"  Missing Linux raylib fixture archive: {fixture_archive}")
            return ["wayland bundle fixture"]

        parent = wayland_archive.parent
        while not parent.exists() and parent != root:
            created_archive_dirs.append(parent)
            parent = parent.parent
        wayland_archive.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(fixture_archive, wayland_archive)
        created_archive = True

    try:
        with local_bundles.serve_packages(
            root, package="wayland", mode="bundle", verbose=verbose, bundle_builder=bundle_builder,
            app_stager=app_stager,
        ) as packages:
            bundle_path = packages.served_dir / Path(packages.platform_url or "").name
            print(f"  Bundled Wayland platform: {bundle_path.name}", flush=roc_worker)

            worker = None
            if roc_worker:
                if tooling_env is not None:
                    worker = packages.scratch_dir / "check_wayland_bundle"
                    source = root / "scripts" / "check_wayland_bundle.roc"
                    if not _build_roc_worker(source, worker, verbose, tooling_env):
                        return ["build Roc Wayland bundle worker"]
                if not _run_wayland_worker(root, "inspect", str(bundle_path), worker=worker):
                    return ["wayland bundle inventory"]
            else:
                failed.extend(_inspect_wayland_bundle(bundle_path))
                if failed:
                    return failed

            name = example_name(example)
            staged = local_bundles.stage_app(
                example, packages, packages.scratch_dir / "wayland-example"
            )
            command = "build" if IS_LINUX else "check"
            if roc_worker:
                ok = _run_wayland_worker(
                    root,
                    "staged",
                    str(staged),
                    name,
                    ROC_BUILD_ARGS[0].removeprefix("--opt="),
                    str(COMMAND_TIMEOUT_SECONDS),
                    "verbose" if verbose else "quiet",
                    worker=worker,
                )
                return [] if ok else [f"wayland bundle {command} {name}"]
            build_args = ROC_BUILD_ARGS if command == "build" else []
            ok = run_cmd(
                ["roc", command, *build_args, staged.name, *LIMITS],
                f"wayland bundle {command} {name}",
                verbose,
                cwd=staged.parent,
            )
            label = f"  {command.capitalize()}ing {name} against Wayland bundle URL..."
            if ok:
                print(f"{label} ok")
            else:
                print(f"{label} FAILED")
                failed.append(f"wayland bundle {command} {name}")
    except local_bundles.LocalBundleError as err:
        print(f"  Wayland bundle FAILED: {err}")
        failed.append("wayland bundle")
    finally:
        if created_archive:
            wayland_archive.unlink(missing_ok=True)
        for created_dir in created_archive_dirs:
            try:
                created_dir.rmdir()
            except OSError:
                pass

    return failed


def _inspect_wayland_bundle(bundle_path: Path) -> list[str]:
    """Assert the Wayland bundle carries the Linux target and nothing else."""
    failed: list[str] = []

    with _read_tar_zst(bundle_path) as bundle:
        names = set(bundle.getnames())
        main_file = bundle.extractfile("main.roc")
        if main_file is None:
            print("  Wayland bundle is missing main.roc")
            failed.append("wayland bundle missing main.roc")
        else:
            main_text = main_file.read().decode()
            forbidden_main_tokens = ["x64mac:", "arm64mac:", "x64win:", "libX11.so"]
            for token in forbidden_main_tokens:
                if token in main_text:
                    print(f"  Wayland main.roc unexpectedly contains {token}")
                    failed.append(f"wayland main.roc contains {token}")

            expected_target = (
                'x64v1glibc: { inputs: ["Scrt1.o", "crti.o", "libhost.a", '
                '"libraylib.a", "libmsf_gif.a", "libvpx.a", "libsqlite3.a", "libm.so", app, '
                '"libc.so", "crtn.o"] }'
            )
            if expected_target not in main_text:
                print("  Wayland main.roc does not contain the expected Linux-only target")
                failed.append("wayland main.roc target section")

        expected_files = {
            "targets/x64v1glibc/Scrt1.o",
            "targets/x64v1glibc/crti.o",
            "targets/x64v1glibc/crtn.o",
            "targets/x64v1glibc/libhost.a",
            "targets/x64v1glibc/libraylib.a",
            "targets/x64v1glibc/libmsf_gif.a",
            "targets/x64v1glibc/libvpx.a",
            "targets/x64v1glibc/libsqlite3.a",
            "targets/x64v1glibc/libm.so",
            "targets/x64v1glibc/libc.so",
        }
        for expected_file in expected_files:
            if expected_file not in names:
                print(f"  Wayland bundle is missing {expected_file}")
                failed.append(f"wayland bundle missing {expected_file}")

        forbidden_prefixes = (
            "targets/x64mac/",
            "targets/arm64mac/",
            "targets/x64win/",
            "targets/macos-sysroot/",
        )
        for name in sorted(names):
            if name == "targets/x64v1glibc/libX11.so":
                print("  Wayland bundle unexpectedly includes libX11.so")
                failed.append("wayland bundle includes libX11.so")
            if name.startswith(forbidden_prefixes):
                print(f"  Wayland bundle unexpectedly includes {name}")
                failed.append(f"wayland bundle includes {name}")
                break

    return failed


def run_platform_value_tests(root: Path, verbose: bool) -> list[str]:
    """Run each platform root and its imported value tests from source."""
    failed = []
    print("\nRunning platform value tests...")
    for source in PLATFORM_ROOTS:
        print(f"  Testing {source}...", flush=True)
        command = ["roc", "test", *compiler_args("roc", "test", source), str(source)]
        if not run_cmd(command, f"platform values {source}", verbose, cwd=root, show_output=True):
            print("FAILED")
            failed.append(f"platform values {source}")
    return failed


def _run_roc_lanes(
    args: argparse.Namespace, root: Path, examples: list[Path], tooling_env: dict[str, str]
) -> int:
    """Stage packages for the held Roc compiler and value-test workers."""
    full = args.roc_driver
    compiler = full or args.roc_compiler_lanes_only
    if not compiler and (args.runtime_only or args.skip_roc_test):
        flag = "--runtime-only" if args.runtime_only else "--skip-roc-test"
        print(f"Skipping Roc value tests ({flag})")
        return 0

    trace = "verbose" if args.verbose else "quiet"
    with tempfile.TemporaryDirectory(prefix="rr-value-tests-") as directory:
        work = Path(directory)
        executable = work / ("test_roc_values.exe" if IS_WINDOWS else "test_roc_values")
        source = root / "scripts" / "test_roc_values.roc"
        settings = [str(COMMAND_TIMEOUT_SECONDS), trace]
        compile_settings = [str(work / "version"), *settings]

        def run_worker(*arguments: str) -> bool:
            return local_bundles.run_staged_worker([str(executable), *arguments]).returncode == 0

        def build_bundle(repository: Path, output: Path, package: str, roc: str) -> str:
            platform_bundler = work / ("bundle.exe" if IS_WINDOWS else "bundle")
            if not _build_roc_worker(repository / "scripts" / "bundle.roc", platform_bundler, args.verbose, tooling_env):
                raise local_bundles.LocalBundleError("could not build the Roc bundler")
            return local_bundles.bundle_platform(repository, output, package, roc, worker=platform_bundler)

        def stage_app(entry: Path, packages: local_bundles.ServedPackages, destination: Path) -> Path:
            import stage_app_roc

            stager = work / ("stage_app.exe" if IS_WINDOWS else "stage_app")
            if not stager.is_file():
                source = root / "scripts" / "stage_app.roc"
                if not _build_roc_worker(source, stager, args.verbose, tooling_env):
                    raise local_bundles.LocalBundleError("could not build the Roc application stager")
            return stage_app_roc.stage_app(entry, packages, destination, worker=stager)

        def write_manifest(path: Path, entries: dict[Path, Path]) -> None:
            path.write_text(
                json.dumps([
                    {"name": example_name(example), "original": str(example),
                     "cwd": str(entry.parent), "filename": entry.name}
                    for example, entry in entries.items()
                ]),
                encoding="utf-8",
            )

        try:
            # Resolve the worker's locked package before entering the test's
            # disposable XDG cache. Its child compiler receives the same
            # scratch-backed storage environment as the legacy test lanes.
            if not _build_roc_worker(source, executable, args.verbose, tooling_env):
                return 1
            ok = True
            if full:
                print(f"Found {len(examples)} example(s): {', '.join(example_name(e) for e in examples)}", flush=True)
            if compiler:
                if args.skip_platform_build:
                    print("\nReusing existing host libraries (--skip-platform-build)", flush=True)
                else:
                    ok = run_worker("native", str(root), *settings) and ok
                if full:
                    print("\nChecking libvpx archives...", flush=True)
                    verifier = root / "scripts" / "check_libvpx_archives.roc"
                    verified = local_bundles.run_staged_worker(
                        ["roc-stable", str(verifier), "--", "--root", str(root)],
                        env=tooling_env, capture_output=not args.verbose, timeout=COMMAND_TIMEOUT_SECONDS,
                    )
                    passed = verified.returncode == 0
                    if not passed and not args.verbose:
                        sys.stdout.write(verified.stdout.decode("utf-8", "replace"))
                        sys.stderr.write(verified.stderr.decode("utf-8", "replace"))
                    print("  ok" if passed else "  FAILED", flush=True)
                    ok = passed and ok
                if not args.runtime_only:
                    checkout = work / "checkout.json"
                    write_manifest(checkout, {example: example for example in examples})
                    ok = run_worker("format", str(root), str(checkout), *settings) and ok
                    if full and not args.skip_roc_test:
                        ok = run_worker("platform", str(root), *compile_settings) and ok
            else:
                ok = run_worker("platform", str(root), *compile_settings)
            with local_bundles.serve_packages(
                root,
                mode=args.platform_mode,
                verbose=args.verbose,
                stable_port=not args.ephemeral_port,
                source_stager=partial(local_bundles.stage_source_with_roc, env=tooling_env) if full else None,
                bundle_builder=build_bundle if full else None,
                app_stager=stage_app if full else None,
            ) as packages:
                print(f"\nServing packages from {packages.base_url}")
                print(f"  platform: {packages.platform_ref}")
                for note in packages.notes:
                    print(f"  note:     {note}")
                apps_dir = packages.scratch_dir / "examples"
                staged = local_bundles.stage_apps(examples, packages, apps_dir)
                print(f"  staged {len(staged)} example(s) in {apps_dir}", flush=True)
                manifest = work / "examples.json"
                write_manifest(manifest, staged)
                if compiler:
                    if not args.runtime_only:
                        ok = run_worker("check", str(manifest), *compile_settings) and ok
                        if full:
                            if args.skip_roc_test:
                                print("\nSkipping roc test (--skip-roc-test)", flush=True)
                            else:
                                ok = run_worker("examples", str(manifest), *compile_settings) and ok
                    elif full:
                        print("\nSkipping roc check/test (--runtime-only)", flush=True)
                    built = []
                    if not args.skip_roc_build:
                        if BUNDLE_TEST_SKIP:
                            selected = {}
                            for example, entry in staged.items():
                                name = example_name(example)
                                if name in BUNDLE_TEST_SKIP:
                                    print(f"  Building {name}... SKIPPED ({BUNDLE_TEST_SKIP[name]})", flush=True)
                                else:
                                    selected[example] = entry
                            write_manifest(manifest, selected)
                        built_examples = work / "built.json"
                        opt = ROC_BUILD_ARGS[0].removeprefix("--opt=")
                        ok = run_worker("build", str(manifest), *compile_settings, opt, str(built_examples)) and ok
                        if built_examples.is_file():
                            built = [
                                (Path(row["original"]), Path(row["cwd"]) / row["filename"])
                                for row in json.loads(built_examples.read_text(encoding="utf-8"))
                            ]
                            if args.copy_executables and not full:
                                _copy_built_executables(built)
                            if IS_LINUX and not args.skip_runtime:
                                ok = run_worker("elf", str(built_examples), *settings) and ok
                    elif full:
                        print("\nSkipping roc build (--skip-roc-build)", flush=True)
                    if full:
                        failures = _run_built_stages(args, root, built, packages)
                        for failure in failures:
                            print(f"  - {failure}", flush=True)
                        ok = not failures and ok
                else:
                    ok = run_worker("examples", str(manifest), *compile_settings) and ok

            if compiler:
                ok = not _run_wayland_lane(
                    args, root, examples, roc_worker=True, bundle_builder=build_bundle if full else None,
                    app_stager=stage_app if full else None,
                ) and ok
        except (OSError, subprocess.TimeoutExpired, local_bundles.LocalBundleError) as err:
            print(f"FAILED: {err}", file=sys.stderr)
            return 1
    if full:
        print("\n" + "=" * 50)
        print("All tests passed!" if ok else "Tests failed (see diagnostics above)")
    return int(not ok)


def main() -> int:
    parser = argparse.ArgumentParser(description="Run all roc-ray tests")
    parser.add_argument(
        "--only",
        action="append",
        default=[],
        metavar="NAME",
        help="Restrict to these examples (repeatable, or comma separated), e.g. --only pong,snake",
    )
    parser.add_argument(
        "--skip-platform-build",
        action="store_true",
        help="Reuse existing host libraries instead of running zig build first",
    )
    parser.add_argument(
        "--skip-roc-build",
        dest="skip_roc_build",
        action="store_true",
        help="Skip roc build",
    )
    parser.add_argument(
        "--skip-roc-test",
        action="store_true",
        help="Skip roc test over examples",
    )
    parser.add_argument(
        "--skip-runtime",
        action="store_true",
        help="Skip running built examples in host headless mode",
    )
    parser.add_argument(
        "--runtime-only",
        action="store_true",
        help="Only build examples and run them in host headless mode",
    )
    parser.add_argument(
        "--headless-frames",
        type=int,
        default=3,
        help="Number of frames to run each example in headless mode",
    )
    parser.add_argument(
        "--windowed",
        dest="windowed",
        action="store_true",
        default=True,
        help="Run the windowed sweep from tests/windowed-spec.json (the default)",
    )
    parser.add_argument(
        "--skip-windowed",
        dest="windowed",
        action="store_false",
        help=(
            "Skip the windowed sweep. It opens a real (hidden) window per case, "
            "so it needs a display server; on Linux use xvfb-run"
        ),
    )
    parser.add_argument(
        "--windowed-dll-dir",
        metavar="DIR",
        default=os.environ.get("ROC_RAY_WINDOWED_DLL_DIR"),
        help=(
            "Copy every *.dll in DIR beside each built example before the "
            "windowed sweep (also settable with ROC_RAY_WINDOWED_DLL_DIR). CI "
            "uses it for the Mesa opengl32.dll a Windows runner needs"
        ),
    )
    parser.add_argument(
        "--skip-bundle-test",
        "--skip-wayland-bundle-test",
        dest="skip_bundle_test",
        action="store_true",
        help=(
            "Skip the Wayland bundle package test. The default package is served "
            "and built against by every other stage, so it has no separate test."
        ),
    )
    parser.add_argument(
        "--skip-integration-probes",
        action="store_true",
        help=(
            "Skip the repository-wide CLI/task/files/network/allocation probes. "
            "Useful with --only for a focused packaged-example check/build/smoke."
        ),
    )
    parser.add_argument(
        "--platform-mode",
        choices=["auto", "bundle", "source"],
        default="auto",
        help=(
            "How apps reach the platform: 'bundle' serves a platform bundle over "
            "localhost, 'source' uses a staged copy "
            "of platform/ that points at it, 'auto' (default) bundles when it can"
        ),
    )
    parser.add_argument(
        "--copy-executables",
        action="store_true",
        help=(
            "Copy each built example executable back beside its main.roc. Off by "
            "default so the working tree is untouched; tools that need the "
            "binaries in place (scripts/profile-example-allocations.py) ask for it"
        ),
    )
    parser.add_argument(
        "--ephemeral-port",
        action="store_true",
        help=(
            "Always let the OS pick the HTTP port. The default prefers a port derived "
            "from this checkout so bundle hashes, and the Roc package cache entries "
            "behind them, stay stable between runs"
        ),
    )
    parser.add_argument(
        "--verbose", "-v", action="store_true", help="Show all command output"
    )
    held_lanes = parser.add_mutually_exclusive_group()
    held_lanes.add_argument(
        "--roc-value-tests-only",
        action="store_true",
        help="Run only the prepared Roc platform value and staged inline tests",
    )
    held_lanes.add_argument(
        "--roc-example-runtime",
        action="store_true",
        help="Use the prepared Roc headless/windowed sweep, separate from dedicated graphics probes",
    )
    held_lanes.add_argument(
        "--roc-compiler-lanes-only",
        action="store_true",
        help="Run the prepared Roc native handoff, fmt, staged check/build and platform gates",
    )
    held_lanes.add_argument(
        "--roc-driver",
        action="store_true",
        help="Run the full suite with the prepared Roc compiler and runtime workers",
    )
    args = parser.parse_args()
    if args.headless_frames < 1:
        parser.error("--headless-frames must be greater than zero")
    if args.runtime_only and args.skip_roc_build:
        parser.error("--runtime-only cannot be combined with --skip-roc-build")

    # Find project root (parent of scripts/)
    root = Path(__file__).resolve().parent.parent
    examples_dir = root / "examples"

    examples = select_examples(find_examples(examples_dir), args.only)
    if not examples:
        print("Error: No examples/*/main.roc entrypoints found")
        return 1

    # SIGTERM/SIGINT become SystemExit so the server and scratch directory are
    # released promptly. Repository safety does not depend on this: no tracked
    # file is ever rewritten, so even SIGKILL leaves the tree clean.
    # Apps keep private storage under the user's data, config and cache
    # directories. Point those at scratch space for the run, so a test never
    # writes into the real home directory; every app launched below inherits
    # it.
    held_workers = args.roc_value_tests_only or args.roc_compiler_lanes_only or args.roc_driver
    tooling_env = dict(os.environ) if held_workers or args.roc_example_runtime else {}
    args.roc_runtime_tooling_env = tooling_env
    with tempfile.TemporaryDirectory(prefix="rr-app-storage-") as storage:
        for variable in ("XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME"):
            os.environ[variable] = str(Path(storage) / variable.lower())
        with local_bundles.terminating_signals():
            if held_workers:
                return _run_roc_lanes(args, root, examples, tooling_env)
            return _run_tests(args, root, examples)


def _run_wayland_lane(
    args: argparse.Namespace, root: Path, examples: list[Path], *, roc_worker: bool = False,
    bundle_builder: Callable[[Path, Path, str, str], str] | None = None,
    app_stager: local_bundles.AppStager | None = None,
) -> list[str]:
    # The default package is covered above; the Wayland package is a separate
    # artifact with a different target list, so it gets its own check.
    if args.runtime_only:
        print("\nSkipping Wayland bundle test (--runtime-only)")
    elif args.skip_bundle_test:
        print("\nSkipping Wayland bundle test (--skip-bundle-test)")
    elif IS_WINDOWS:
        print("\nSkipping Wayland bundle test (requires bash for bundle.sh; not run on Windows)")
    else:
        return run_wayland_bundle_test(
            root, examples[0], args.verbose, roc_worker=roc_worker, bundle_builder=bundle_builder,
            app_stager=app_stager,
            tooling_env=args.roc_runtime_tooling_env if bundle_builder is not None else None,
        )
    return []


def _run_tests(args: argparse.Namespace, root: Path, examples: list[Path]) -> int:
    print(f"Found {len(examples)} example(s): {', '.join(example_name(e) for e in examples)}")

    failed = []

    if args.skip_platform_build:
        print("\nReusing existing host libraries (--skip-platform-build)")
    else:
        # Standalone runs build a fresh host. Orchestrators that already chose
        # an optimization mode must pass --skip-platform-build. The libraries
        # this produces are also what the platform bundle is built from, so it
        # has to happen before anything is served.
        print("\nBuilding platform (zig build)...")
        if not run_cmd(["zig", "build"], "zig build", args.verbose, cwd=root):
            print("  FAILED")
            failed.append("zig build")
        else:
            print("  ok")

    if not args.roc_example_runtime:
        # The vendored libvpx's dispatch headers are pruned to match its
        # per-architecture source lists; this catches the two falling out of step.
        print("\nChecking libvpx archives...")
        if run_cmd(
            [sys.executable, str(root / "scripts" / "check_libvpx_archives.py")],
            "check_libvpx_archives",
            args.verbose,
            cwd=root,
        ):
            print("  ok")
        else:
            print("  FAILED")
            failed.append("libvpx archive check")

    # roc fmt is purely syntactic and needs no package resolution, so check the
    # files as committed rather than the rewritten copies.
    if args.runtime_only:
        print("\nSkipping roc fmt (--runtime-only)")
    else:
        print("\nRunning roc fmt --check...")
        print("  Formatting platform modules...", end=" ", flush=True)
        platform_modules = sorted((root / "platform").rglob("*.roc"))
        if run_cmd(
            ["roc", "fmt", "--check", *map(str, platform_modules)],
            "fmt platform",
            args.verbose,
        ):
            print("ok")
        else:
            print("FAILED")
            failed.append("roc fmt platform")
        for example in examples:
            name = example_name(example)
            print(f"  Formatting {name}...", end=" ", flush=True)
            if run_cmd(["roc", "fmt", "--check", str(example)], f"fmt {name}", args.verbose):
                print("ok")
            else:
                print("FAILED")
                failed.append(f"roc fmt {name}")

    if not args.runtime_only and not args.skip_roc_test:
        failed.extend(run_platform_value_tests(root, args.verbose))

    try:
        with local_bundles.serve_packages(
            root,
            mode=args.platform_mode,
            verbose=args.verbose,
            stable_port=not args.ephemeral_port,
        ) as packages:
            print(f"\nServing packages from {packages.base_url}")
            print(f"  platform: {packages.platform_ref}")
            for note in packages.notes:
                print(f"  note:     {note}")

            apps_dir = packages.scratch_dir / "examples"
            staged = local_bundles.stage_apps(examples, packages, apps_dir)
            print(f"  staged {len(staged)} example(s) in {apps_dir}")

            failed.extend(_run_example_stages(args, root, examples, staged, packages))

    except local_bundles.LocalBundleError as err:
        print(f"\nFAILED to serve the local packages: {err}", file=sys.stderr)
        failed.append("serve local packages")

    failed.extend(_run_wayland_lane(args, root, examples))

    # Summary
    print("\n" + "=" * 50)
    if failed:
        print(f"FAILED: {len(failed)} test(s)")
        for f in failed:
            print(f"  - {f}")
        return 1
    else:
        print("All tests passed!")
        return 0


def _run_examples_with_roc(
    args: argparse.Namespace,
    root: Path,
    built: list[tuple[Path, Path]],
    packages: local_bundles.ServedPackages,
    mode: str,
    spec: dict | None = None,
    dll_dir: Path | None = None,
) -> list[str]:
    """Run the held runtime worker while the existing staging context is alive."""
    work = packages.scratch_dir
    name = "probe_graphical_observatory" if mode == "graphical" else "test_example_runtime"
    worker = work / (f"{name}.exe" if IS_WINDOWS else name)
    if not worker.is_file():
        source = root / "scripts" / f"{name}.roc"
        if not _build_roc_worker(source, worker, args.verbose, args.roc_runtime_tooling_env):
            return [f"build Roc worker {name}"]
    manifest = {
        "examples": [
            {"name": example_name(example), "cwd": str(example.parent),
             "executable": str(executable_for(staged))}
            for example, staged in built
        ],
        "python": sys.executable,
        "glob_helper": str(root / "scripts" / "runtime_glob.py"),
        "verbose": args.verbose,
        "frames": args.headless_frames,
        "timeout_seconds": COMMAND_TIMEOUT_SECONDS,
    }
    if spec is not None:
        manifest["windowed"] = spec
    if dll_dir is not None:
        manifest["dll_dir"] = str(dll_dir)
    request = work / f"runtime-{mode}.json"
    report = work / f"runtime-{mode}-report.json"
    request.write_text(json.dumps(manifest), encoding="utf-8")
    worker_mode = "run" if mode == "graphical" else mode
    if local_bundles.run_staged_worker([str(worker), worker_mode, str(request), str(report)]).returncode != 0:
        return [f"Roc {mode} runtime worker"]
    return json.loads(report.read_text(encoding="utf-8"))


def _build_roc_worker(source: Path, output: Path, verbose: bool, env: dict[str, str]) -> bool:
    build = local_bundles.run_staged_worker(
        ["roc-stable", "build", str(source), f"--output={output}"],
        env=env, capture_output=not verbose, timeout=COMMAND_TIMEOUT_SECONDS,
    )
    if build.returncode != 0 and not verbose:
        sys.stdout.write(build.stdout.decode("utf-8", "replace"))
        sys.stderr.write(build.stderr.decode("utf-8", "replace"))
    return build.returncode == 0


def _run_roc_integration_probes(
    args: argparse.Namespace, root: Path, packages: local_bundles.ServedPackages,
) -> list[str]:
    import check_http_model_probes

    suffix = ".exe" if IS_WINDOWS else ""
    tools = root / "scripts"
    scratch = packages.scratch_dir
    worker = scratch / f"integration_probes{suffix}"
    timeout = COMMAND_TIMEOUT_SECONDS
    trace = "verbose" if args.verbose else "quiet"
    opt = ROC_BUILD_ARGS[0].removeprefix("--opt=")
    options = dict(compiler="roc", opt=opt, timeout=str(timeout), trace=trace)
    failures = []
    worker_ready = check_integration_probes.compile_worker(
        tools, worker, verbose=args.verbose, timeout=timeout, env=args.roc_runtime_tooling_env,
    )
    if worker_ready:
        plan = check_integration_probes.plan_probes(root, worker, [])
        first_names = {"capabilities", "cli_args"}
        initial = [item for item in plan if item["name"] in first_names]
        if check_integration_probes.run_probes(root, packages, worker, initial, **options):
            failures.append("Roc capability and CLI argument integration probes")
    else:
        failures.append("build Roc integration probe worker")

    observatory = root / "tests" / "observatory" / "main.roc"
    if observatory.is_file():
        source = tools / "probe_headless_observatory.roc"
        recorder = scratch / f"headless_observatory{suffix}"
        if _build_roc_worker(source, recorder, args.verbose, args.roc_runtime_tooling_env):
            complete = local_bundles.stage_app(observatory, packages, scratch / "observatory")
            abrupt = local_bundles.stage_app(
                root / "tests" / "observatory_abrupt" / "main.roc", packages, scratch / "observatory-abrupt",
            )
            command = [str(recorder), "--staged", str(complete), str(abrupt)]
            if args.verbose:
                command.append("--verbose")
            print("\nRunning Observatory capture probe...", flush=True)
            if local_bundles.run_staged_worker(command).returncode != 0:
                failures.append("Roc headless Observatory probe")
        else:
            failures.append("build Roc headless Observatory worker")

    if worker_ready:
        remaining = [item for item in plan if item["name"] not in first_names]
        if check_integration_probes.run_probes(root, packages, worker, remaining, **options):
            failures.append("Roc task, device, and hosted effect integration probes")

    source = tools / "test_http_model_probes.roc"
    worker = scratch / f"http_model_probes{suffix}"
    if _build_roc_worker(source, worker, args.verbose, args.roc_runtime_tooling_env):
        settings = argparse.Namespace(
            root=root, roc="roc", optimize=opt, timeout=timeout, verbose=args.verbose,
            model_mode="check", frames=120, warmup=10,
        )
        failures.extend(check_http_model_probes.run_probes(packages, settings, worker, ["model_inplace", "http_fetch"]))
    else:
        failures.append("build Roc HTTP and model allocation worker")
    return failures


def _copy_built_executables(built: list[tuple[Path, Path]]) -> None:
    if not built:
        return
    # Executables are built in the scratch directory; some tools expect them
    # beside the checked-in main.roc. `examples/*/main` is in .gitignore, so
    # this still leaves `git status` clean.
    for example, staged_entry in built:
        destination = executable_for(example)
        shutil.copyfile(executable_for(staged_entry), destination)
        destination.chmod(0o755)
    print(f"\nCopied {len(built)} executable(s) beside their examples")


def _run_example_stages(
    args: argparse.Namespace,
    root: Path,
    examples: list[Path],
    staged: dict[Path, Path],
    packages: local_bundles.ServedPackages,
) -> list[str]:
    """Check, test, build and run the staged examples against the served packages."""
    failed: list[str] = []

    if args.runtime_only:
        print("\nSkipping roc check/test (--runtime-only)")
    else:
        print("\nRunning roc check...")
        for example in examples:
            name = example_name(example)
            print(f"  Checking {name}...", end=" ", flush=True)
            if run_cmd(
                ["roc", "check", *compiler_args("roc", "check", example), staged[example].name, *LIMITS],
                f"check {name}",
                args.verbose,
                cwd=staged[example].parent,
            ):
                print("ok")
            else:
                print("FAILED")
                failed.append(f"roc check {name}")

        if args.skip_roc_test:
            print("\nSkipping roc test (--skip-roc-test)")
        else:
            print("\nRunning roc test...")
            for example in examples:
                name = example_name(example)
                print(f"  Testing {name}...", end=" ", flush=True)
                if run_cmd(
                    ["roc", "test", *compiler_args("roc", "test", example), staged[example].name, *LIMITS],
                    f"test {name}",
                    args.verbose,
                    cwd=staged[example].parent,
                ):
                    print("ok")
                else:
                    print("FAILED")
                    failed.append(f"roc test {name}")

    built: list[tuple[Path, Path]] = []
    if args.skip_roc_build:
        print("\nSkipping roc build (--skip-roc-build)")
    else:
        print("\nRunning roc build...")
        for example in examples:
            name = example_name(example)
            skip_reason = BUNDLE_TEST_SKIP.get(name)
            if skip_reason:
                print(f"  Building {name}... SKIPPED ({skip_reason})")
                continue

            print(f"  Building {name}...", end=" ", flush=True)
            if run_cmd(
                ["roc", "build", *ROC_BUILD_ARGS, *compiler_args("roc", "build", example), staged[example].name, *LIMITS],
                f"build {name}",
                args.verbose,
                cwd=staged[example].parent,
            ):
                print("ok")
                built.append((example, staged[example]))
            else:
                print("FAILED")
                failed.append(f"roc build {name}")

    return failed + _run_built_stages(args, root, built, packages)


def _run_built_stages(
    args: argparse.Namespace,
    root: Path,
    built: list[tuple[Path, Path]],
    packages: local_bundles.ServedPackages,
) -> list[str]:
    failed: list[str] = []
    if args.copy_executables:
        _copy_built_executables(built)

    if args.skip_runtime:
        print("\nSkipping headless runtime (--skip-runtime)")
    elif args.skip_roc_build:
        print("\nSkipping headless runtime (--skip-roc-build)")
    else:
        if not args.roc_driver:
            failed.extend(check_linux_pie(built))
            failed.extend(check_glibc_baseline(built))
        if args.roc_example_runtime or args.roc_driver:
            failed.extend(_run_examples_with_roc(args, root, built, packages, "headless"))
        else:
            failed.extend(run_headless_examples(root, built, args.headless_frames, args.verbose))

    # The windowed sweep is its own stage rather than part of the headless
    # block: CI runs the headless stage on every runner and then the windowed
    # one under a virtual display, and each has to be selectable alone.
    if not args.windowed:
        print("\nSkipping windowed runtime (--skip-windowed)")
    elif args.skip_roc_build:
        print("\nSkipping windowed runtime (--skip-roc-build)")
    else:
        dll_dir = Path(args.windowed_dll_dir).resolve() if args.windowed_dll_dir else None
        spec = load_test_spec(root)
        if args.roc_example_runtime or args.roc_driver:
            failed.extend(_run_examples_with_roc(args, root, built, packages, "windowed", spec, dll_dir))
        else:
            failed.extend(run_windowed_examples(root, built, spec, args.verbose, dll_dir))
        if args.roc_driver:
            failed.extend(_run_examples_with_roc(args, root, built, packages, "graphical"))
        elif not args.roc_example_runtime:
            failed.extend(run_graphical_observatory_probe(root, built, args.verbose))
        if not args.roc_example_runtime:
            failed.extend(run_msaa_capture_probe(
                root, packages, args.verbose, dll_dir, roc_verifier=args.roc_driver,
                tooling_env=args.roc_runtime_tooling_env,
            ))

    if args.skip_integration_probes:
        print("\nSkipping repository integration probes (--skip-integration-probes)")
    elif not (args.skip_runtime or args.skip_roc_build):
        if args.roc_driver:
            return failed + _run_roc_integration_probes(args, root, packages)
        failed.extend(run_capability_probe(root, packages, args.verbose))
        failed.extend(run_cli_args_integration(root, packages, args.verbose))
        failed.extend(run_observatory_probe(root, packages, args.verbose))
        failed.extend(run_task_delivery_probe(root, packages, args.verbose))
        failed.extend(run_task_cap_probe(root, packages, args.verbose))
        failed.extend(run_file_write_probe(root, packages, args.verbose))
        failed.extend(run_designation_probe(root, packages, args.verbose))
        failed.extend(run_close_request_probe(root, packages, args.verbose))
        failed.extend(run_udp_probe(root, packages, args.verbose))
        failed.extend(run_virtual_keys_probe(root, packages, args.verbose))
        failed.extend(run_cmd_probe(root, packages, args.verbose))
        failed.extend(run_sqlite_probe(root, packages, args.verbose))
        failed.extend(run_model_allocation_check(root, packages, args.verbose))
        failed.extend(test_http_client.run_http_client_test(packages, args.verbose))

    return failed


if __name__ == "__main__":
    sys.exit(main())
