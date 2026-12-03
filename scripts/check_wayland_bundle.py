"""Check the selected Wayland bundle with the starter app.

Pass --roc-worker to use the prepared Roc inventory and compiler checks.
"""

from pathlib import Path
import sys

from all_tests import run_wayland_bundle_test
from local_bundles import terminating_signals


def main() -> int:
    root = Path(__file__).resolve().parents[1]
    example = root / "examples/hello_world/main.roc"
    if sys.argv[1:] == ["--roc-worker"]:
        with terminating_signals():
            failures = run_wayland_bundle_test(root, example, False, roc_worker=True)
    else:
        failures = run_wayland_bundle_test(root, example, False)
    for failure in failures:
        print(f"FAILED: {failure}")
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
