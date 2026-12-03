#!/usr/bin/env python3
"""Keep the existing staging context alive while the Roc tutorial checker runs."""

from pathlib import Path
import subprocess
import sys

import local_bundles


def main(args: list[str]) -> int:
    if len(args) < 2:
        print("tutorial_platform: expected a compiler and tutorial filenames", file=sys.stderr)
        return 2

    compiler, *names = args
    root = Path(__file__).resolve().parents[1]
    driver = root / "scripts" / "check_tutorial.roc"
    try:
        with local_bundles.terminating_signals(), local_bundles.serve_packages(root, roc=compiler, source_stager=local_bundles.stage_source_with_roc) as packages:
            for note in packages.notes:
                print(f"note: {note}", file=sys.stderr)
            # All tutorial stages are siblings under scratch/tutorial.
            platform_ref = packages.ref_for(packages.scratch_dir / "tutorial" / "app")
            worker = ["roc-stable", str(driver), "--", "--staged", compiler, str(packages.scratch_dir), platform_ref, *names]
            result = subprocess.run(worker, cwd=root, check=False)
            return result.returncode if result.returncode >= 0 else 128 - result.returncode
    except (local_bundles.LocalBundleError, OSError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
