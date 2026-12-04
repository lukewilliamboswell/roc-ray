"""Run the MSAA readback probe against the selected local platform."""

import argparse
from contextlib import nullcontext
import os
from pathlib import Path
import sys

from all_tests import has_display, run_msaa_capture_probe
from local_bundles import (
    LocalBundleError,
    run_staged_roc_script,
    run_staged_worker,
    serve_packages,
    terminating_signals,
)


def check_wayland_pixels(captures: Path, worker: Path | None = None) -> list[str]:
    """Run the pixel verdict with the same Python interpreter for Pillow."""
    scripts = Path(__file__).resolve().parent
    args = ["pixels", str(captures.resolve()), sys.executable, str(scripts / "src" / "msaa_png_codec.py")]
    try:
        if worker is None:
            result = run_staged_roc_script(
                scripts / "inspect_msaa_capture.roc", *args, cwd=scripts.parent, capture_output=True,
            )
        else:
            result = run_staged_worker([str(worker), *args], capture_output=True)
    except OSError as error:
        return [f"run Roc MSAA pixel check: {error}"]
    if result.returncode:
        reason = result.stderr.decode("utf-8", "replace").strip()
        return [reason or f"Roc MSAA pixel check exited with code {result.returncode}"]
    sys.stdout.write(result.stdout.decode("utf-8", "replace"))
    return []


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--roc-verifier", action="store_true")
    parser.add_argument("--platform", choices=("default", "wayland"), default="default")
    args = parser.parse_args()
    wayland = args.platform == "wayland"
    if wayland and (sys.platform != "linux" or not os.environ.get("WAYLAND_DISPLAY")):
        parser.error("the Wayland MSAA capture probe requires Linux and WAYLAND_DISPLAY")
    if not has_display():
        raise SystemExit("The MSAA capture probe requires a window server.")
    root = Path(__file__).resolve().parents[1]
    dll_dir = os.environ.get("ROC_RAY_WINDOWED_DLL_DIR")
    signals = terminating_signals() if args.roc_verifier else nullcontext()
    try:
        with signals, serve_packages(root, package=args.platform, mode="bundle" if wayland else "source") as packages:
            failures = run_msaa_capture_probe(
                root,
                packages,
                False,
                Path(dll_dir).resolve() if dll_dir else None,
                roc_verifier=args.roc_verifier,
                reject_framebuffer_warnings=wayland,
            )
            if wayland and not failures:
                worker = packages.scratch_dir / "inspect_msaa_capture" if args.roc_verifier else None
                failures = check_wayland_pixels(packages.scratch_dir / "msaa_capture" / "captures", worker)
    except LocalBundleError as error:
        failures = [str(error)]
    for failure in failures:
        print(f"FAILED: {failure}")
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
