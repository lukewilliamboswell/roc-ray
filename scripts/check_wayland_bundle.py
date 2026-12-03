"""Check the selected Wayland bundle with the starter app.

Pass --roc-worker to use Roc bundling, staging, and compiler checks.
"""

from functools import partial
from pathlib import Path
import sys

from all_tests import run_wayland_bundle_test
from local_bundles import bundle_platform, terminating_signals
from stage_app_roc import stage_app


def main() -> int:
    root = Path(__file__).resolve().parents[1]
    example = root / "examples/hello_world/main.roc"
    if sys.argv[1:] == ["--roc-worker"]:
        with terminating_signals():
            failures = run_wayland_bundle_test(
                root, example, False, roc_worker=True,
                bundle_builder=partial(bundle_platform, use_roc=True),
                app_stager=stage_app,
            )
    else:
        failures = run_wayland_bundle_test(root, example, False)
    for failure in failures:
        print(f"FAILED: {failure}")
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
