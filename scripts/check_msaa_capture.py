"""Run the MSAA readback probe against the selected local platform."""

import argparse
from contextlib import nullcontext
import os
from pathlib import Path
import sys

from all_tests import has_display, run_msaa_capture_probe
from local_bundles import LocalBundleError, serve_packages, terminating_signals


def check_wayland_pixels(captures: Path) -> list[str]:
    """Check the fixture's gradient and compare Half pixels with the screenshot."""
    try:
        from PIL import Image
    except ImportError:
        return ["Wayland MSAA pixel verification requires Pillow."]

    def read_pixels(path: Path):
        with Image.open(path) as image:
            return image.convert("RGBA")

    def has_upright_gradient(image) -> bool:
        width, height = image.size
        upper = image.getpixel((width // 2, height * 18 // 100))
        lower = image.getpixel((width // 2, height * 82 // 100))
        return (
            image.getpixel((0, 0)) == (0, 0, 0, 255)
            and upper[0] - upper[2] >= 100
            and lower[2] - lower[0] >= 100
        )

    try:
        full = read_pixels(captures / "screenshot.png")
        if not has_upright_gradient(full):
            return ["MSAA screenshot does not show the expected upright gradient."]
        for name in ("half_00000.png", "half_00001.png"):
            half = read_pixels(captures / name)
            if not has_upright_gradient(half):
                return [f"MSAA {name} does not show the expected upright gradient."]
            # Sample the interior of the gradient away from antialiased edges.
            for column, row in ((25, 33), (50, 27), (50, 46), (50, 71), (75, 54)):
                x, y = half.width * column // 100, half.height * row // 100
                source = [full.getpixel((2 * x + dx, 2 * y + dy)) for dy in (0, 1) for dx in (0, 1)]
                expected = [sum(channel) / 4 for channel in zip(*source)]
                if any(abs(actual - average) > 2 for actual, average in zip(half.getpixel((x, y)), expected)):
                    return [f"MSAA {name} pixel at {x},{y} does not match its 2×2 screenshot average."]
    except OSError as error:
        return [f"read MSAA capture pixels: {error}"]
    print("    screenshot and Half PNG pixels match the expected gradient")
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
                failures = check_wayland_pixels(packages.scratch_dir / "msaa_capture" / "captures")
    except LocalBundleError as error:
        failures = [str(error)]
    for failure in failures:
        print(f"FAILED: {failure}")
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
