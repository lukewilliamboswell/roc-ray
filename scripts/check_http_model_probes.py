#!/usr/bin/env python3
"""Stage the model allocation and HTTP client probes for the Roc worker."""

import argparse
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import local_bundles
from test_http_client import GZIP_BODY, SERVED_BODY, SLOW_ROUTE_TIMEOUT_MS, _free_port_is_available, serve


def run_worker(
    worker: Path, args: list[str], *, capture: bool = False, timeout: float | None = None
) -> subprocess.CompletedProcess:
    child = subprocess.Popen(
        [str(worker), *args],
        start_new_session=os.name == "posix",
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
        text=True,
    )
    try:
        stdout, stderr = child.communicate(timeout=timeout)
        return subprocess.CompletedProcess(child.args, child.returncode, stdout, stderr)
    finally:
        local_bundles.terminate_worker(child)


def run_probes(
    packages: local_bundles.ServedPackages,
    settings: argparse.Namespace,
    worker: Path,
    names: list[str],
) -> list[str]:
    """Return the legacy failure labels in caller-selected order."""
    trace = "verbose" if settings.verbose else "quiet"
    failures = []
    for name in names:
        fixture = settings.root / "tests" / name / "main.roc"
        if not fixture.is_file():
            continue
        if name == "http_fetch" and not _free_port_is_available():
            print("\nSkipping the HTTP client test: no loopback port available")
            continue

        heading = (
            "Measuring model collection allocation per frame"
            if name == "model_inplace" else "Running HTTP client localhost test"
        )
        print(f"\n{heading}...", end=" ", flush=True)
        stage = local_bundles.stage_app(fixture, packages, packages.scratch_dir / name)
        built = run_worker(
            worker,
            ["build", name, str(stage.parent), stage.name, settings.roc,
             settings.optimize, str(settings.timeout), trace],
        )
        if built.returncode:
            if name == "model_inplace":
                print("FAILED (build)")
                failures.append("model allocation probe build")
            else:
                print("FAILED")
                failures.append("build the HTTP client probe")
            continue

        executable = stage.with_suffix(".exe" if local_bundles.IS_WINDOWS else "")
        if name == "model_inplace":
            result = run_worker(
                worker,
                ["model", str(settings.root), str(executable), settings.model_mode,
                 str(settings.frames), str(settings.warmup)],
                capture=True,
                timeout=settings.timeout,
            )
            print("ok" if result.returncode == 0 else "FAILED")
            for line in result.stdout.splitlines():
                print(f"  {line}")
            if result.returncode or settings.verbose:
                sys.stderr.write(result.stderr)
            if result.returncode:
                failures.append("model allocation check")
        else:
            manifest = stage.parent / "http-fixture.json"
            report = stage.parent / "http-report.json"
            capture = stage.parent / "http-privacy.rrstats"
            with serve() as url:
                manifest.write_text(
                    json.dumps({
                        "url": url,
                        "token": SERVED_BODY.split(b"\n", 1)[0].decode(),
                        "bytes": len(SERVED_BODY),
                        "gzip_bytes": len(GZIP_BODY),
                        "slow_ms": SLOW_ROUTE_TIMEOUT_MS,
                        "capture": str(capture),
                    }),
                    encoding="utf-8",
                )
                result = run_worker(
                    worker, ["http", str(settings.root), str(executable), str(manifest), str(report), trace]
                )
            print("ok" if result.returncode == 0 else "FAILED")
            if report.is_file():
                failures.extend(json.loads(report.read_text(encoding="utf-8")))
            else:
                failures.append("run the HTTP client probe")
        executable.unlink(missing_ok=True)

    return failures


def main() -> int:
    tools = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=tools.parent)
    parser.add_argument("--roc", default="roc")
    parser.add_argument("--platform-mode", choices=("source", "bundle", "auto"), default="auto")
    parser.add_argument("--only", choices=("model_inplace", "http_fetch"), action="append", default=[])
    parser.add_argument("--ephemeral-port", action="store_true")
    parser.add_argument("--verbose", "-v", action="store_true")
    parser.add_argument("--frames", type=int, default=120)
    parser.add_argument("--warmup", type=int, default=10)
    parser.add_argument("--report", action="store_true")
    parser.add_argument("--characterize", action="store_true")
    args = parser.parse_args()
    if args.frames <= args.warmup:
        parser.error("--frames must exceed --warmup")
    args.root = args.root.resolve()
    if os.path.dirname(args.roc):
        args.roc = str(Path(args.roc).absolute())
    args.optimize = os.environ.get("ROC_BUILD_OPT", "dev")
    args.model_mode = "report" if args.report else "characterize" if args.characterize else "check"
    try:
        args.timeout = float(os.environ.get("ROC_RAY_TEST_TIMEOUT", "1200"))
        if not math.isfinite(args.timeout) or args.timeout < 0:
            raise ValueError
    except ValueError:
        parser.error("invalid ROC_RAY_TEST_TIMEOUT")

    names = list(dict.fromkeys(args.only)) or ["model_inplace", "http_fetch"]
    try:
        with local_bundles.terminating_signals(), tempfile.TemporaryDirectory(prefix="rr-http-model-") as directory:
            work = Path(directory)
            worker = work / ("http_model_probes.exe" if local_bundles.IS_WINDOWS else "http_model_probes")
            build = subprocess.run(
                ["roc-stable", "build", str(tools / "test_http_model_probes.roc"), f"--output={worker}"],
                capture_output=not args.verbose, check=False,
            )
            if build.returncode:
                if not args.verbose:
                    sys.stdout.write(build.stdout.decode("utf-8", "replace"))
                    sys.stderr.write(build.stderr.decode("utf-8", "replace"))
                return 1
            variables = ("XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME")
            previous = {name: os.environ.get(name) for name in variables}
            os.environ.update({name: str(work / name.lower()) for name in variables})
            try:
                with local_bundles.serve_packages(
                    args.root, mode=args.platform_mode, roc=args.roc, verbose=args.verbose,
                    stable_port=not args.ephemeral_port,
                ) as packages:
                    failures = run_probes(packages, args, worker, names)
            finally:
                for name, value in previous.items():
                    if value is None:
                        os.environ.pop(name, None)
                    else:
                        os.environ[name] = value
    except (OSError, subprocess.TimeoutExpired, local_bundles.LocalBundleError) as error:
        print(f"FAILED: {error}", file=sys.stderr)
        return 1
    for failure in failures:
        print(f"FAILED: {failure}", file=sys.stderr)
    return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main())
