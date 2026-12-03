#!/usr/bin/env python3
"""Stage and serve the RocRay platform for local checks and example runs.

Bundle mode exercises the release dependency shape over localhost. Source mode
copies platform modules and links native inputs into a scratch directory.
Applications are always copied before their platform reference is rewritten;
no checked-in file is modified, including on interrupted runs.
"""

from __future__ import annotations

import atexit
import functools
import hashlib
import http.server
import os
import platform as platform_module
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from collections.abc import Callable
from contextlib import contextmanager
from dataclasses import dataclass, field
from pathlib import Path

IS_WINDOWS = platform_module.system() == "Windows"

# Scratch directories are created outside the repository so no exit path can
# dirty the working tree. The shared prefix lets a later run tidy up after one
# that was SIGKILLed.
#
# The prefix must NOT begin with "roc-": `cleanupLegacyTempDirs` in the
# compiler's src/compile/cache_cleanup.zig deletes every `roc-*` directory
# sitting in the system temp root, with no age check, on every `roc` invocation.
# A staging directory named that way is removed the moment the first `roc check`
# runs, and the symptom is a baffling "FileNotFound" for a file that was written
# a second earlier.
SCRATCH_PREFIX = "rr-local-bundles-"
STALE_SCRATCH_SECONDS = 24 * 60 * 60

# `roc` refuses a direct dependency whose transitive packages decompress to more
# than 100 MB, and a roc-ray platform bundle built by a plain `zig build` is over
# that: a Debug host archive carries the whole of `std.crypto` for the HTTP
# client's TLS, four times over, which is about 90 MB of the 125 MB bundle. The
# `-Doptimize=ReleaseFast` archives a release actually ships are around 10 MB, so
# this is a property of a locally built platform rather than of a published one.
#
# Every roc invocation that resolves a locally bundled platform therefore raises
# the limit. It is raised, not removed, so a genuine runaway dependency is still
# caught. Undocumented in `roc build --help` and `roc test --help`, but accepted
# by both.
PACKAGE_LIMIT_ARGS = ["--max-transitive-mb=512"]

# The platform reference in an app header: `app [..] { rr: platform "<ref>" }`.
# This accepts more than the release package's two supported header forms so that
# an already-rewritten header (a localhost URL from an outer CI step, say) is
# still recognized and re-pointed rather than silently left alone.
PLATFORM_REF_RE = re.compile(r'platform\s+"[^"]*"')

# Kept for callers that only ever deal with the two checked-in forms.
LOCAL_PLATFORM_REF = '"../../platform/main.roc"'
RELEASE_PLATFORM_REF_RE = re.compile(
    r'"https://github\.com/lukewilliamboswell/roc-ray/releases/download/[^"]+\.tar\.zst"'
)


class LocalBundleError(RuntimeError):
    """Something went wrong bundling or serving the local packages."""


# --------------------------------------------------------------------------
# Header rewriting
# --------------------------------------------------------------------------


def rewrite_platform_ref(source: str, replacement: str) -> tuple[str, bool]:
    """Point an app header at `replacement` (a quoted ref, e.g. '"http://..."').

    Returns the rewritten text and whether anything changed.
    """
    rewritten, count = PLATFORM_REF_RE.subn(f"platform {replacement}", source, count=1)
    return rewritten, count > 0


def quote_ref(ref: str) -> str:
    """Quote a URL or path for use in a Roc header (forward slashes throughout)."""
    return '"' + str(ref).replace("\\", "/") + '"'


# --------------------------------------------------------------------------
# Serving
# --------------------------------------------------------------------------


def _prune_stale_scratch(extra_root: Path | None = None) -> None:
    """Remove scratch directories left behind by a SIGKILLed run."""
    cutoff = time.time() - STALE_SCRATCH_SECONDS
    candidates: list[Path] = []
    roots = [Path(tempfile.gettempdir())]
    if extra_root is not None and extra_root not in roots:
        roots.append(extra_root)
    for scratch_root in roots:
        try:
            candidates.extend(scratch_root.glob(f"{SCRATCH_PREFIX}*"))
        except OSError:
            pass
    for candidate in candidates:
        try:
            if candidate.is_dir() and candidate.stat().st_mtime < cutoff:
                shutil.rmtree(candidate, ignore_errors=True)
        except OSError:
            pass


def preferred_ports(root: Path, count: int = 8) -> list[int]:
    """Loopback ports to try before falling back to an OS-assigned one.

    Derived from the checkout's path so repeated runs in the same working tree
    reuse the same URL -- and therefore the same platform bundle hash, and
    therefore the Roc package cache entry the previous run already populated.
    Different checkouts get different candidates, and a taken port simply moves
    to the next one.
    """
    digest = hashlib.sha256(str(root).encode("utf-8")).digest()
    base = 40000 + int.from_bytes(digest[:2], "big") % 20000
    return [base + offset for offset in range(count)]


@contextmanager
def serve_directory(directory: Path, verbose: bool = False, ports: list[int] | None = None):
    """Serve `directory` over HTTP on localhost; yield the base URL.

    Each port in `ports` is tried in turn, then port 0, which lets the OS pick a
    free ephemeral port so concurrent runs and CI jobs cannot collide. Binding
    to 127.0.0.1 keeps the server off the network entirely.
    """

    class Handler(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *args):  # silence per-request logging
            if verbose:
                super().log_message(*args)

    handler = functools.partial(Handler, directory=str(directory))
    httpd: http.server.ThreadingHTTPServer | None = None
    for candidate in [*(ports or []), 0]:
        try:
            httpd = http.server.ThreadingHTTPServer(("127.0.0.1", candidate), handler)
            break
        except OSError:
            continue
    if httpd is None:  # pragma: no cover - port 0 does not realistically fail
        raise LocalBundleError("could not bind an HTTP server on 127.0.0.1")

    port = httpd.server_address[1]
    thread = threading.Thread(target=httpd.serve_forever, daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{port}"
    finally:
        httpd.shutdown()
        httpd.server_close()


def wait_for_url(url: str, attempts: int = 10) -> bool:
    """Return True once a served URL answers, False after `attempts` tries."""
    request = urllib.request.Request(url, method="HEAD")
    last_error: Exception | None = None
    for _ in range(attempts):
        try:
            with urllib.request.urlopen(request, timeout=5) as response:
                if response.status == 200:
                    return True
                last_error = RuntimeError(f"HTTP {response.status}")
        except Exception as err:  # noqa: BLE001 - report whatever went wrong
            last_error = err
        time.sleep(0.2)
    print(f"  Local bundle URL was not reachable: {url}")
    if last_error is not None:
        print(f"  Last error: {last_error}")
    return False


# --------------------------------------------------------------------------
# Bundling
# --------------------------------------------------------------------------


def _created_paths(output: str) -> list[str]:
    """Every `Created: <path>` line `roc bundle` printed."""
    created = []
    for line in output.splitlines():
        if line.startswith("Created:"):
            # Git Bash reports backslash separators; take the basename either way.
            created.append(re.split(r"[\\/]", line.split(":", 1)[1].strip())[-1])
    return created


def _bundle_env(output_dir: Path) -> dict[str, str]:
    """Environment that keeps Roc's temporary archive on the output volume."""
    env = os.environ.copy()
    if IS_WINDOWS:
        # Different Windows runtimes consult different members of this family.
        # Set all three because Roc creates the archive through a temporary file
        # before atomically renaming it into --output-dir; a rename across the
        # runner's C: and D: volumes fails with CrossDevice.
        bundle_temp = str(output_dir.resolve())
        env["TEMP"] = bundle_temp
        env["TMP"] = bundle_temp
        env["TMPDIR"] = bundle_temp
    return env


def find_bash() -> str | None:
    """Locate bash, including the Git Bash that Windows runners ship.

    `bundle.sh` is the only thing here that needs a shell, and on Windows it is
    reachable through Git's bash even when PATH lookup misses it.
    """
    found = shutil.which("bash")
    if found:
        return found
    if not IS_WINDOWS:
        return None
    for candidate in (
        Path(os.environ.get("PROGRAMFILES", r"C:\Program Files")) / "Git" / "bin" / "bash.exe",
        Path(os.environ.get("PROGRAMFILES(X86)", r"C:\Program Files (x86)"))
        / "Git"
        / "bin"
        / "bash.exe",
    ):
        if candidate.is_file():
            return str(candidate)
    return None


def bundle_platform(
    root: Path,
    output_dir: Path,
    package: str = "default",
    roc: str = "roc",
    *,
    worker: Path | None = None,
    use_roc: bool = False,
) -> str:
    """Bundle the platform into `output_dir` and return its archive filename."""
    if IS_WINDOWS and worker is None and not use_roc:
        return _bundle_with_shell(root, output_dir, package, roc)

    from bundle_platform import run_bundle

    output_dir.mkdir(parents=True, exist_ok=True)
    source = Path("scripts") / "bundle.roc"
    if not IS_WINDOWS:
        source = root / source
    program = [str(worker)] if worker is not None else ["roc-stable", str(source)]
    command = [*program, "--root", str(root), "--platform", package, "--output-dir", str(output_dir), "--roc", roc]
    try:
        result = run_bundle(root, command, cwd=root, env=_bundle_env(output_dir), capture_output=True)
    except OSError as err:
        raise LocalBundleError(f"could not run the Roc bundler: {err}") from err
    return _created_bundle(result, "Roc bundler")


def _bundle_with_shell(root: Path, output_dir: Path, package: str, roc: str) -> str:
    output_dir.mkdir(parents=True, exist_ok=True)
    env = {**_bundle_env(output_dir), "ROC": roc}
    bash = find_bash()
    if bash is None:
        raise LocalBundleError("bash was not found, and scripts/bundle.sh needs it")
    try:
        result = subprocess.run(
            [
                bash,
                str(root / "scripts" / "bundle.sh"),
                "--platform",
                package,
                "--output-dir",
                str(output_dir),
            ],
            cwd=root,
            capture_output=True,
            text=True,
            env=env,
        )
    except OSError as err:
        raise LocalBundleError(f"could not run scripts/bundle.sh: {err}") from err

    return _created_bundle(result, "scripts/bundle.sh")


def _created_bundle(result: subprocess.CompletedProcess, program: str) -> str:
    if result.returncode != 0:
        raise LocalBundleError(
            f"{program} failed:\n"
            + (result.stdout.strip() + "\n" + result.stderr.strip()).strip()
        )

    created = _created_paths(result.stdout)
    if not created:
        raise LocalBundleError(
            "could not determine the platform bundle filename from:\n" + result.stdout
        )

    return created[-1]


def stage_platform_source(root: Path, dest: Path) -> Path:
    """Copy the platform's `.roc` files to `dest`, preserving module paths.

    Stage `targets/` as physical files on Windows and prefer links on Unix.
    This preserves the header's `inputs_dir: "targets/"` lookup.
    """
    dest.mkdir(parents=True, exist_ok=True)
    for module in sorted((root / "platform").rglob("*.roc")):
        relative = module.relative_to(root / "platform")
        if relative.parts[0] == "targets":
            continue
        target = dest / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(module, target)
    staged_main = dest / "main.roc"

    targets_src = root / "platform" / "targets"
    targets_dest = dest / "targets"
    macos_interfaces = os.environ.get("ROC_RAY_MACOS_INTERFACES_DIR")
    if macos_interfaces:
        candidate = Path(macos_interfaces).resolve()
        if not (candidate / "usr/lib/libSystem.tbd").is_file():
            raise LocalBundleError(f"invalid macOS interface tree: {candidate}")
        targets_dest.mkdir()
        for entry in targets_src.iterdir():
            source = candidate if entry.name == "macos-sysroot" else entry
            _stage_platform_target(source, targets_dest / entry.name, directory=source.is_dir())
    elif not targets_dest.exists():
        _stage_platform_target(targets_src, targets_dest, directory=True)
    return staged_main


def _stage_platform_target(source: Path, destination: Path, *, directory: bool) -> None:
    if not IS_WINDOWS:
        try:
            destination.symlink_to(source, target_is_directory=directory)
        except (OSError, NotImplementedError):
            pass
        else:
            return
    if directory:
        copy = shutil.copyfile if IS_WINDOWS else shutil.copy2
        shutil.copytree(source, destination, copy_function=copy)
    else:
        shutil.copyfile(source, destination)


# --------------------------------------------------------------------------
# The whole flow
# --------------------------------------------------------------------------


AppStager = Callable[[Path, "ServedPackages", Path], Path]


@dataclass
class ServedPackages:
    """Where an example should look for the platform."""

    mode: str  # "bundle" or "source"
    base_url: str
    platform_url: str | None  # set in "bundle" mode
    platform_source: Path | None  # staged main.roc, set in "source" mode
    served_dir: Path
    scratch_dir: Path
    notes: list[str] = field(default_factory=list)
    app_stager: AppStager | None = None

    @property
    def platform_ref(self) -> str:
        """A human-readable description of what the platform resolves to."""
        return self.platform_url or str(self.platform_source)

    def ref_for(self, staged_dir: Path) -> str:
        """The `platform "..."` value for an app staged in `staged_dir`.

        In source mode this has to be *relative*: `roc check` and `roc build`
        accept an absolute platform path, but `roc run` rejects it outright with
        "Absolute paths are not allowed for platform specifications", so an
        absolute ref works right up until someone runs the example.
        """
        if self.platform_url is not None:
            return self.platform_url
        if self.platform_source is None:  # pragma: no cover - constructor invariant
            raise LocalBundleError("no platform reference is available")
        return os.path.relpath(self.platform_source, staged_dir).replace("\\", "/")


@contextmanager
def serve_packages(
    root: Path,
    package: str = "default",
    mode: str = "auto",
    verbose: bool = False,
    roc: str = "roc",
    stable_port: bool = True,
    source_stager: Callable[[Path, Path], Path] | None = None,
    bundle_builder: Callable[[Path, Path, str, str], str] | None = None,
    app_stager: AppStager | None = None,
):
    """Bundle and serve roc-ray's packages; yield a `ServedPackages`.

    `mode` is "auto" (bundle the platform if possible, else stage its source),
    "bundle" (fail if the platform cannot be bundled) or "source".
    `stable_port` prefers this checkout's derived port so the bundle hashes --
    and the Roc package cache entries behind them -- stay put between runs.

    `source_stager` may prepare the fallback source tree instead of the Python
    implementation. It receives the repository and its caller-owned output path.
    `bundle_builder` may build the archive with the held Roc worker.
    `app_stager` may prepare the staged apps using the resulting package references.

    Everything lives in a scratch directory outside the repository, so no exit
    path -- including SIGKILL -- can dirty the working tree.
    """
    if mode not in ("auto", "bundle", "source"):
        raise LocalBundleError(f"unknown platform mode: {mode!r}")

    windows_scratch_root = root.parent if IS_WINDOWS else None
    _prune_stale_scratch(windows_scratch_root)
    # Roc's Windows bundler currently creates its internal temporary archive on
    # the source volume even when TEMP/TMP/TMPDIR point elsewhere. Put our
    # scratch output beside (but outside) the checkout so its final atomic
    # rename cannot cross from the runner's D: workspace to its C: system temp.
    scratch = Path(tempfile.mkdtemp(prefix=SCRATCH_PREFIX, dir=windows_scratch_root))

    # A last-ditch cleanup for exits that skip the finally block below. Register
    # a closure so unregistering removes this one rather than every rmtree any
    # caller happens to have registered.
    def _cleanup_scratch() -> None:
        shutil.rmtree(scratch, ignore_errors=True)

    atexit.register(_cleanup_scratch)
    served = scratch / "served"
    served.mkdir(parents=True, exist_ok=True)
    notes: list[str] = []
    ports = preferred_ports(root) if stable_port else None

    try:
        with serve_directory(served, verbose, ports) as base_url:
            platform_url: str | None = None
            resolved_mode = mode
            if mode in ("auto", "bundle"):
                try:
                    build_bundle = bundle_builder or bundle_platform
                    platform_name = build_bundle(root, served, package, roc)
                    platform_url = f"{base_url}/{platform_name}"
                    if not wait_for_url(platform_url):
                        raise LocalBundleError(
                            f"platform bundle not reachable at {platform_url}"
                        )
                    resolved_mode = "bundle"
                except LocalBundleError as err:
                    if mode == "bundle":
                        raise
                    notes.append(f"platform bundling unavailable, using source: {err}")
                    resolved_mode = "source"

            platform_source: Path | None = None
            if resolved_mode != "bundle":
                stage_source = source_stager or stage_platform_source
                platform_source = stage_source(root, scratch / "platform-src")
                platform_url = None
                resolved_mode = "source"

            yield ServedPackages(
                mode=resolved_mode,
                base_url=base_url,
                platform_url=platform_url,
                platform_source=platform_source,
                served_dir=served,
                scratch_dir=scratch,
                notes=notes,
                app_stager=app_stager,
            )
    finally:
        _cleanup_scratch()
        atexit.unregister(_cleanup_scratch)


def stage_source_with_roc(root: Path, destination: Path, *, env: dict[str, str] | None = None) -> Path:
    driver = root / "scripts" / "stage_platform_source.roc"
    result = run_staged_roc_script(
        driver, str(root), str(destination), cwd=root, env=env, capture_output=True, text=True,
    )
    if result.returncode != 0:
        detail = (result.stdout.strip() + "\n" + result.stderr.strip()).strip()
        raise LocalBundleError(detail or f"{driver.name} exited with code {result.returncode}")
    return destination / "main.roc"


def stage_app(entry: Path, packages: "ServedPackages", dest: Path) -> Path:
    """Copy the app rooted at `entry.parent` to `dest`, pointed at the served packages.

    Every `.roc` file under the app directory comes along, because an app is a
    directory here: `cave_climb` has a sibling `Cave.roc`, and
    local application modules may sit in nested directories.

    Assets are otherwise left where they are: they are opened at runtime through
    an `Assets.Store`, and the built executable is run from the original app
    directory so its `assets/...` paths resolve. The exception is a file
    embedded at *compile* time -- `import "assets/fonts/X.ttf" as bytes` -- which
    the compiler resolves relative to the source file, and so has to exist beside
    the staged copy. Those are found by `embedded_paths` and copied too.

    The entrypoint's `platform "..."` is pointed at the served platform. Other
    package dependencies are preserved. Checked-in headers are never touched,
    so a killed run leaves nothing to restore.

    Returns the staged entrypoint.
    """
    if packages.app_stager is not None:
        return packages.app_stager(entry, packages, dest)

    source_dir = entry.parent
    dest.mkdir(parents=True, exist_ok=True)
    for module in sorted(source_dir.rglob("*.roc")):
        target = dest / module.relative_to(source_dir)
        target.parent.mkdir(parents=True, exist_ok=True)
        source_text = module.read_text(encoding="utf-8")
        target.write_text(source_text, encoding="utf-8")
        stage_embedded(module, source_text, source_dir, dest)

    staged_entry = dest / entry.name
    quoted = quote_ref(packages.ref_for(dest))
    rewritten, did_rewrite = rewrite_platform_ref(
        staged_entry.read_text(encoding="utf-8"), quoted
    )
    if not did_rewrite:
        raise LocalBundleError(f"no platform reference to rewrite in {entry}")
    staged_entry.write_text(rewritten, encoding="utf-8")
    return staged_entry


EMBEDDED_IMPORT = re.compile(r'^\s*import\s+"([^"]+)"', re.MULTILINE)


def embedded_paths(text: str) -> list[str]:
    """The file paths a module embeds at compile time, in source order.

    `import "assets/fonts/X.ttf" as bytes : List(U8)` reads the file while the
    module is being compiled, so unlike an `Assets.Store` path it is resolved
    relative to the source file rather than the working directory.
    """
    return EMBEDDED_IMPORT.findall(text)


def stage_embedded(module: Path, text: str, source_dir: Path, dest: Path) -> None:
    """Copy whatever `module` embeds at compile time next to its staged copy.

    Paths are resolved relative to the importing module, and refused if they
    reach outside the app directory: staging is a copy of one directory, and a
    module that reaches past it would compile here and not from a bundle.
    """
    for relative in embedded_paths(text):
        embedded = (module.parent / relative).resolve()
        try:
            within = embedded.relative_to(source_dir.resolve())
        except ValueError:
            raise LocalBundleError(
                f"{module} embeds {relative}, which is outside {source_dir}"
            ) from None
        if not embedded.is_file():
            raise LocalBundleError(f"{module} embeds {relative}, which does not exist")
        target = dest / within
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(embedded, target)


def stage_apps(
    entries: list[Path], packages: "ServedPackages", dest_root: Path
) -> dict[Path, Path]:
    """Stage several apps under `dest_root`, one directory each.

    Returns {original entrypoint: staged entrypoint}.
    """
    staged: dict[Path, Path] = {}
    for entry in entries:
        staged[entry] = stage_app(entry, packages, dest_root / entry.parent.name)
    return staged


@contextmanager
def terminating_signals():
    """Turn SIGTERM/SIGINT into SystemExit so `finally` cleanup still runs.

    Nothing tracked is ever mutated, so this is about releasing the port and the
    scratch directory promptly rather than about repository safety. SIGKILL
    cannot be caught -- which is exactly why the tree is never mutated.
    """
    previous: dict[int, object] = {}

    def handler(signum, _frame):
        raise SystemExit(128 + signum)

    for signame in ("SIGTERM", "SIGINT", "SIGHUP"):
        signum = getattr(signal, signame, None)
        if signum is None:
            continue
        try:
            previous[signum] = signal.signal(signum, handler)
        except (OSError, ValueError):
            pass
    try:
        yield
    finally:
        for signum, old in previous.items():
            try:
                signal.signal(signum, old)  # type: ignore[arg-type]
            except (OSError, ValueError):
                pass


def terminate_worker(process: subprocess.Popen) -> None:
    """Stop the worker's process group before deleting its input files."""
    if process.poll() is not None:
        return
    if os.name == "posix":
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    else:
        process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        if os.name == "posix":
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        else:
            process.kill()
        process.wait()


def run_staged_worker(
    command: list[str], *, capture_output: bool = False, timeout: float | None = None, **options,
) -> subprocess.CompletedProcess:
    """Run a worker whose process group must stop before staging is removed."""
    sys.stdout.flush()
    stream = subprocess.PIPE if capture_output else None
    with subprocess.Popen(
        command, start_new_session=os.name == "posix", stdout=stream, stderr=stream, **options,
    ) as worker:
        try:
            stdout, stderr = worker.communicate(timeout=timeout)
            return subprocess.CompletedProcess(command, worker.returncode, stdout, stderr)
        finally:
            terminate_worker(worker)


def run_staged_roc_script(script: Path, *args: str, cwd: Path, **options) -> subprocess.CompletedProcess:
    # A relative source keeps the pinned Windows watcher from trying to stat
    # the bare `\\?\` prefix of an absolute verbatim script path.
    source = script.relative_to(cwd) if IS_WINDOWS else script
    return run_staged_worker(["roc-stable", str(source), "--", *args], cwd=cwd, **options)


def _main(argv: list[str]) -> int:
    """Serve the packages and print their URLs; useful for manual debugging."""
    import argparse

    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--package", default="default", choices=["default", "wayland"])
    parser.add_argument("--mode", default="auto", choices=["auto", "bundle", "source"])
    parser.add_argument("--verbose", "-v", action="store_true")
    parser.add_argument(
        "--ephemeral-port",
        action="store_true",
        help="Always let the OS pick the port instead of this checkout's stable one",
    )
    parser.add_argument(
        "--serve",
        action="store_true",
        help="Keep serving until interrupted instead of exiting immediately",
    )
    args = parser.parse_args(argv)

    root = Path(__file__).resolve().parent.parent

    with terminating_signals(), serve_packages(
        root,
        package=args.package,
        mode=args.mode,
        verbose=args.verbose,
        stable_port=not args.ephemeral_port,
    ) as packages:
        print(f"mode:     {packages.mode}")
        print(f"platform: {packages.platform_ref}")
        for note in packages.notes:
            print(f"note:     {note}")
        if args.serve:
            print("Serving; press Ctrl-C to stop.")
            try:
                while True:
                    time.sleep(3600)
            except (KeyboardInterrupt, SystemExit):
                pass
    return 0


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv[1:]))
