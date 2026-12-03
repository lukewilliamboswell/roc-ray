#!/usr/bin/env python3
"""Own the staged example's server, temporary files and signal cleanup."""

from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

import local_bundles
import stage_app_roc


def main(args: list[str]) -> int:
    root = Path(__file__).resolve().parents[1]
    source_script = Path("scripts/run-example.roc")
    worker_cwd = root if local_bundles.IS_WINDOWS else None
    worker_source = source_script if worker_cwd is not None else root / source_script
    worker = ["roc-stable", str(worker_source), "--"]
    try:
        # Basic CLI's interrupted foreground commands forcibly terminate their
        # children, and its signal API has no SIGHUP. Keep cleanup in this
        # process so the server shuts down and temporary directories are removed.
        with local_bundles.terminating_signals():
            with tempfile.TemporaryDirectory(prefix="rr-example-plan-") as scratch:
                plan = Path(scratch) / "plan"
                result = subprocess.run([*worker, "--prepare", str(root), str(plan), *args], cwd=worker_cwd, check=False)
                if result.returncode != 0 or not plan.is_file():
                    return result.returncode
                mode, consumed, encoding, path = plan.read_bytes().split(b"\n", 3)
                if encoding == b"native":
                    source = os.fsdecode(path)
                elif encoding == b"utf16":
                    source = path.decode("utf-16-le", "surrogatepass")
                else:
                    source = path.decode("utf-8")
            example = Path(source)
            compiler = os.environ.get("ROC", "roc")
            if local_bundles.IS_WINDOWS:
                selected = shutil.which(compiler)
                if selected is not None or os.path.dirname(compiler):
                    compiler = os.path.abspath(selected or compiler)
            with local_bundles.serve_packages(
                root,
                mode=mode.decode("ascii"),
                roc=compiler,
                source_stager=local_bundles.stage_source_with_roc,
                app_stager=None if local_bundles.IS_WINDOWS else stage_app_roc.stage_app,
            ) as packages:
                for note in packages.notes:
                    print(f"note: {note}", file=sys.stderr)
                staged = local_bundles.stage_app(
                    example, packages, packages.scratch_dir / example.parent.name
                )
                command = [*worker, "--staged", compiler, source, str(staged), *args[int(consumed):]]
                return subprocess.run(command, cwd=worker_cwd, check=False).returncode
    except local_bundles.LocalBundleError as err:
        print(f"error: {err}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
