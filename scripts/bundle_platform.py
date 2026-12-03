#!/usr/bin/env python3
"""Own the Roc bundler's staging directory and its cancellation lifecycle."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from local_bundles import run_staged_worker, terminating_signals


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
    try:
        worker = ["roc-stable", str(root / "scripts/bundle.roc"), "--root", str(root)]
        result = run_bundle(root, [*worker, *arguments]).returncode
        return result if result >= 0 else 128 - result
    except OSError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
