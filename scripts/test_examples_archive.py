#!/usr/bin/env python3
"""Run a release's examples archive before it is published.

The archive is what roc-automation's nightly compatibility workflow runs
against each new nightly once it is published, so it is tested here the same
way first: extracted unchanged into a fresh directory with an empty package
cache, every app in its `spec.json` checked and built, and every case run from
its own directory with stdout, stderr and the exit code compared exactly. The
only difference is where the bundle comes from: the release URL in each header
is replaced, for each command, by the same bundle served on loopback.

    scripts/test_examples_archive.py --archive roc-ray-examples-0.11.0.zip \\
        --bundle dist/default-<hash>.tar.zst
"""

from __future__ import annotations

import argparse
import os
import platform
import shutil
import stat
import sys
import tempfile
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from test_bundle_artifact import check_bundle_url, serve_dir  # noqa: E402
from local_bundles import run_staged_roc_script, terminating_signals

IS_WINDOWS = platform.system() == "Windows"


def run_roc_worker(archive: Path, bundle: Path, roc: str, port: int) -> int:
    """Keep archive extraction, the localhost server and signal cleanup in Python."""
    worker = Path(__file__).resolve().with_suffix(".roc")
    cwd = Path.cwd()
    if IS_WINDOWS:
        # Resolve the caller's compiler before changing to the worker checkout.
        compiler = shutil.which(roc)
        if compiler is not None or os.path.dirname(roc):
            roc = os.path.abspath(compiler or roc)
        cwd = worker.parent.parent
    try:
        with terminating_signals(), tempfile.TemporaryDirectory(prefix="rr_examples_") as temporary:
            work = Path(temporary)
            root = extract(archive, work / "suite")
            admission = run_staged_roc_script(worker, "admit", str(root), bundle.name, cwd=cwd)
            if admission.returncode != 0:
                return admission.returncode
            served = work / "served"
            served.mkdir()
            with bundle.open("rb") as source, (served / bundle.name).open("wb") as destination:
                shutil.copyfileobj(source, destination)
            httpd, local_port = serve_dir(served, port)
            try:
                local_url = f"http://127.0.0.1:{local_port}/{bundle.name}"
                check_bundle_url(local_url)
                result = run_staged_roc_script(
                    worker, "staged", str(root), bundle.name, local_url,
                    str(work / "bin"), str(work / "roc-cache"), roc, cwd=cwd,
                )
                return result.returncode if result.returncode >= 0 else 128 - result.returncode
            finally:
                httpd.shutdown()
                httpd.server_close()
    except (OSError, RuntimeError, zipfile.BadZipFile) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--archive", required=True, help="roc-ray-examples-<tag>.zip")
    parser.add_argument("--bundle", required=True, help="the default bundle the archive names")
    parser.add_argument("--roc", default="roc")
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()

    archive = Path(args.archive).resolve()
    bundle = Path(args.bundle).resolve()
    return run_roc_worker(archive, bundle, args.roc, args.port)


def extract(archive: Path, destination: Path) -> Path:
    """Unpack the archive and return its single root folder."""
    with zipfile.ZipFile(archive) as zipped:
        roots = {name.split("/", 1)[0] for name in zipped.namelist()}
        if roots != {archive.stem}:
            raise SystemExit(f"error: {archive.name} must hold one folder named {archive.stem}, found {sorted(roots)}")
        # roc-automation's runner admits only regular files and directories,
        # and reads an entry's type from its Unix mode.
        for entry in zipped.infolist():
            kind = stat.S_IFMT(entry.external_attr >> 16)
            if entry.create_system == 3 and kind != (stat.S_IFDIR if entry.is_dir() else stat.S_IFREG):
                raise SystemExit(f"error: {entry.filename} is not a regular file or directory in {archive.name}")
        zipped.extractall(destination)
    return destination / archive.stem


if __name__ == "__main__":
    sys.exit(main())
