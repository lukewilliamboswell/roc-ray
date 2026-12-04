#!/usr/bin/env python3
"""Serve isolated test packages and run the prepared Roc integration probes."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

import local_bundles


def compile_worker(tools: Path, output: Path, *, verbose: bool, timeout: float, env=None) -> bool:
    build = local_bundles.run_staged_worker(
        ["roc-stable", "build", str(tools / "test_integration_probes.roc"), f"--output={output}"],
        capture_output=not verbose, timeout=timeout, env=env,
    )
    if build.returncode != 0 and not verbose:
        sys.stdout.write(build.stdout.decode("utf-8", "replace"))
        sys.stderr.write(build.stderr.decode("utf-8", "replace"))
    return build.returncode == 0


def plan_probes(root: Path, executable: Path, names: list[str]) -> list[dict[str, str]]:
    result = local_bundles.run_staged_worker(
        [str(executable), "plan", str(root), *names], text=True, capture_output=True,
    )
    if result.returncode != 0:
        raise local_bundles.LocalBundleError(result.stderr.strip() or "could not plan integration probes")
    return json.loads(result.stdout)


def run_probes(
    root: Path, packages: local_bundles.ServedPackages, executable: Path, plan: list[dict[str, str]],
    *, compiler: str, opt: str, timeout: str, trace: str,
) -> int:
    staged = []
    for item in plan:
        name = item["name"]
        entry = local_bundles.stage_app(Path(item["source"]), packages, packages.scratch_dir / name)
        staged.append({"name": name, "directory": str(entry.parent), "filename": entry.name})
    manifest = packages.scratch_dir / "integration-probes.json"
    manifest.write_text(json.dumps(staged), encoding="utf-8")
    worker = local_bundles.run_staged_worker(
        [str(executable), "run", str(root), str(manifest), compiler, opt, timeout, trace],
    )
    return int(worker.returncode != 0)


def main() -> int:
    tools = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=tools.parent)
    parser.add_argument("--roc", default="roc", help="compiler used by the probes")
    parser.add_argument("--platform-mode", choices=("source", "bundle", "auto"), default="auto")
    parser.add_argument("--only", action="append", default=[], metavar="PROBE")
    parser.add_argument("--ephemeral-port", action="store_true")
    parser.add_argument("--verbose", "-v", action="store_true")
    args = parser.parse_args()

    root = args.root.resolve()
    compiler = str(Path(args.roc).absolute()) if os.path.dirname(args.roc) else args.roc
    trace = "verbose" if args.verbose else "quiet"
    opt = os.environ.get("ROC_BUILD_OPT", "dev")
    timeout = os.environ.get("ROC_RAY_TEST_TIMEOUT", "1200")
    try:
        limit = float(timeout)
        if limit < 0 or limit == float("inf") or limit != limit:
            raise ValueError(timeout)
    except ValueError:
        parser.error(f"invalid ROC_RAY_TEST_TIMEOUT: {timeout}")

    try:
        with local_bundles.terminating_signals(), tempfile.TemporaryDirectory(prefix="rr-integration-") as path:
            work = Path(path)
            executable = work / ("check_probes.exe" if local_bundles.IS_WINDOWS else "check_probes")
            if not compile_worker(tools, executable, verbose=args.verbose, timeout=limit):
                return 1
            plan = plan_probes(root, executable, args.only)
            variables = ("XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME")
            previous = {name: os.environ.get(name) for name in variables}
            os.environ.update({name: str(work / name.lower()) for name in variables})
            try:
                with local_bundles.serve_packages(
                    root, mode=args.platform_mode, verbose=args.verbose,
                    roc=compiler, stable_port=not args.ephemeral_port,
                ) as packages:
                    return run_probes(
                        root, packages, executable, plan, compiler=compiler,
                        opt=opt, timeout=timeout, trace=trace,
                    )
            finally:
                for name, value in previous.items():
                    if value is None:
                        os.environ.pop(name, None)
                    else:
                        os.environ[name] = value
    except (OSError, subprocess.TimeoutExpired, local_bundles.LocalBundleError) as error:
        print(f"FAILED: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
