"""Serve the Wayland bundle while the Roc verifier checks the starter app."""

import argparse
from functools import partial
from pathlib import Path

from all_tests import run_wayland_bundle_test
from local_bundles import bundle_platform, terminating_signals
from stage_app_roc import stage_app


def main() -> int:
    argparse.ArgumentParser(description=__doc__).parse_args()
    root = Path(__file__).resolve().parents[1]
    example = root / "examples/hello_world/main.roc"
    with terminating_signals():
        failures = run_wayland_bundle_test(
            root, example, False,
            bundle_builder=partial(bundle_platform, use_roc=True),
            app_stager=stage_app,
        )
    for failure in failures:
        print(f"FAILED: {failure}")
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
