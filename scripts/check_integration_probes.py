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
            build = subprocess.run(
                ["roc-stable", "build", str(tools / "test_integration_probes.roc"), f"--output={executable}"],
                capture_output=not args.verbose, timeout=limit, check=False,
            )
            if build.returncode != 0:
                if not args.verbose:
                    sys.stdout.write(build.stdout.decode("utf-8", "replace"))
                    sys.stderr.write(build.stderr.decode("utf-8", "replace"))
                return 1
            plan = subprocess.run([str(executable), "plan", str(root), *args.only], text=True, capture_output=True)
            if plan.returncode != 0:
                sys.stderr.write(plan.stderr)
                return 1
            tests = json.loads(plan.stdout)
            variables = ("XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME")
            previous = {name: os.environ.get(name) for name in variables}
            os.environ.update({name: str(work / name.lower()) for name in variables})
            try:
                with local_bundles.serve_packages(
                    root, mode=args.platform_mode, verbose=args.verbose,
                    roc=compiler, stable_port=not args.ephemeral_port,
                ) as packages:
                    staged = []
                    for item in tests:
                        name = item["name"]
                        entry = local_bundles.stage_app(Path(item["source"]), packages, packages.scratch_dir / name)
                        staged.append({"name": name, "directory": str(entry.parent), "filename": entry.name})
                    manifest = work / "probes.json"
                    manifest.write_text(json.dumps(staged), encoding="utf-8")
                    worker = subprocess.Popen(
                        [str(executable), "run", str(root), str(manifest), compiler, opt, timeout, trace],
                        start_new_session=os.name == "posix",
                    )
                    try:
                        return int(worker.wait() != 0)
                    finally:
                        local_bundles.terminate_worker(worker)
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
