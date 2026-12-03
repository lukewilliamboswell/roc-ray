"""Run the MSAA readback probe with the window server and local host."""

import argparse
from contextlib import nullcontext
import os
from pathlib import Path

from all_tests import has_display, run_msaa_capture_probe
from local_bundles import serve_packages, terminating_signals


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--roc-verifier", action="store_true")
    args = parser.parse_args()
    if not has_display():
        raise SystemExit("The MSAA capture probe requires a window server.")
    root = Path(__file__).resolve().parents[1]
    dll_dir = os.environ.get("ROC_RAY_WINDOWED_DLL_DIR")
    signals = terminating_signals() if args.roc_verifier else nullcontext()
    with signals, serve_packages(root, mode="source") as packages:
        failures = run_msaa_capture_probe(
            root, packages, False, Path(dll_dir).resolve() if dll_dir else None,
            roc_verifier=args.roc_verifier,
        )
    for failure in failures:
        print(f"FAILED: {failure}")
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
