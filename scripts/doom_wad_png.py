#!/usr/bin/env python3
"""Encode the Roc WAD producer's raw RGBA sheet with the pinned PNG codec."""

from pathlib import Path
import sys

from PIL import Image, __version__


def main() -> None:
    if __version__ != "10.2.0":
        raise SystemExit(f"Pillow 10.2.0 required; found {__version__}")
    if len(sys.argv) != 4:
        raise SystemExit("usage: doom_wad_png.py WIDTH HEIGHT NEW_OUTPUT.png")
    width, height = map(int, sys.argv[1:3])
    if width <= 0 or height <= 0:
        raise SystemExit("invalid RGBA sheet dimensions")
    expected = width * height * 4
    data = sys.stdin.buffer.read(expected + 1)
    if len(data) != expected:
        raise SystemExit("invalid RGBA sheet byte count")
    image = Image.frombytes("RGBA", (width, height), data)
    with Path(sys.argv[3]).open("xb") as output:
        image.save(output, format="PNG", compress_level=9, optimize=False)


if __name__ == "__main__":
    main()
