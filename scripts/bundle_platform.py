#!/usr/bin/env python3
"""Own the Roc bundler's staging directory and its cancellation lifecycle."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from local_bundles import terminate_worker, terminating_signals


def main(arguments):
    root = Path(__file__).resolve().parent.parent
    try:
        with terminating_signals():
            stage = Path(tempfile.mkdtemp(dir=root, prefix=".bundle-stage-supervisor."))
            try:
                env = os.environ | {"ROC_RAY_BUNDLE_STAGE_PARENT": str(stage)}
                process = subprocess.Popen(
                    ["roc-stable", str(root / "scripts/bundle.roc"), *arguments],
                    env=env,
                    start_new_session=os.name == "posix",
                )
                try:
                    result = process.wait()
                finally:
                    terminate_worker(process)
                return result if result >= 0 else 128 - result
            finally:
                if not os.environ.get("ROC_RAY_KEEP_BUNDLE_STAGE") or not any(stage.iterdir()):
                    shutil.rmtree(stage)
    except OSError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
