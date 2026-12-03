"""Decode the requested RGBA samples from a capture PNG using Pillow."""

import json
import sys


def main() -> int:
    path, coordinates = sys.argv[1:]
    try:
        from PIL import Image
    except ImportError:
        print("Wayland MSAA pixel verification requires Pillow.", file=sys.stderr)
        return 1

    try:
        with Image.open(path) as image:
            rgba = image.convert("RGBA")
        samples = [rgba.getpixel((point["x"], point["y"])) for point in json.loads(coordinates)]
    except (OSError, IndexError) as error:
        print(f"read MSAA capture pixels: {error}", file=sys.stderr)
        return 1

    print(json.dumps({"width": rgba.width, "height": rgba.height, "samples": samples}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
