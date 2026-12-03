"""Run the MSAA readback probe with the window server and local host."""

import os
from pathlib import Path

from all_tests import has_display, run_msaa_capture_probe
from local_bundles import serve_packages


def main() -> int:
    if not has_display():
        raise SystemExit("The MSAA capture probe requires a window server.")
    root = Path(__file__).resolve().parents[1]
    dll_dir = os.environ.get("ROC_RAY_WINDOWED_DLL_DIR")
    with serve_packages(root, mode="source") as packages:
        failures = run_msaa_capture_probe(root, packages, False, Path(dll_dir).resolve() if dll_dir else None)
    for failure in failures:
        print(f"FAILED: {failure}")
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
