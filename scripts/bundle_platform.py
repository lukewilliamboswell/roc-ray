#!/usr/bin/env python3
"""Own the Roc bundler's staging directory and its cancellation lifecycle."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from local_bundles import IS_WINDOWS, run_staged_worker, terminating_signals


def run_bundle(
    root: Path, command: list[str], *, cwd=None, env=None, capture_output=False,
) -> subprocess.CompletedProcess:
    with terminating_signals():
        stage = Path(tempfile.mkdtemp(dir=root, prefix=".bundle-stage-supervisor."))
        worker_env = (os.environ if env is None else env) | {"ROC_RAY_BUNDLE_STAGE_PARENT": str(stage)}
        try:
            return run_staged_worker(command, cwd=cwd, env=worker_env, capture_output=capture_output, text=True)
        finally:
            if not worker_env.get("ROC_RAY_KEEP_BUNDLE_STAGE") or not any(stage.iterdir()):
                shutil.rmtree(stage)


def main(arguments) -> int:
    root = Path(__file__).resolve().parent.parent
    source = Path("scripts") / "bundle.roc"
    args = ["--root", str(root), *arguments]
    try:
        if IS_WINDOWS:
            # Compile a relative source from the checkout, then leave the
            # worker in the caller's directory for its path options and env.
            with terminating_signals(), tempfile.TemporaryDirectory(dir=root, prefix=".bundle-stage-worker.") as stage:
                worker = Path(stage) / "bundle.exe"
                result = run_staged_worker(["roc-stable", "build", str(source), f"--output={worker}"], cwd=root)
                if result.returncode == 0:
                    result = run_bundle(root, [str(worker), *args])
        else:
            result = run_bundle(root, ["roc-stable", str(root / source), *args])
        return result.returncode if result.returncode >= 0 else 128 - result.returncode
    except OSError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
