"""Read source assets and encode PNGs with the pinned Pillow codec."""

import json
from pathlib import Path
import sys

import PIL
from PIL import Image


def sizes(sources, names):
    images = []
    for relative in names:
        with Image.open(sources / relative) as opened:
            images.append({"source": relative, "width": opened.width, "height": opened.height})
    print(json.dumps(images))


def paint(sources, output, plan):
    atlas = Image.new("RGBA", (plan["width"], plan["height"]), (0, 0, 0, 0))
    for item in plan["placements"]:
        with Image.open(sources / item["source"]) as opened:
            atlas.alpha_composite(opened.convert("RGBA"), (item["x"], item["y"]))
    atlas.save(output, format="PNG", compress_level=9, optimize=False)


def encode_rgba(output, width, height):
    if width <= 0 or height <= 0:
        raise ValueError("invalid RGBA sheet dimensions")
    expected = width * height * 4
    data = sys.stdin.buffer.read(expected + 1)
    if len(data) != expected:
        raise ValueError("invalid RGBA sheet byte count")
    image = Image.frombytes("RGBA", (width, height), data)
    with output.open("xb") as stream:
        image.save(stream, format="PNG", compress_level=9, optimize=False)


def main():
    phase, *args = sys.argv[1:]
    if PIL.__version__ != "10.2.0":
        raise ValueError(f"Pillow 10.2.0 is required for byte-reproducible output; found {PIL.__version__}")
    if phase == "version":
        return
    if phase == "sizes":
        sources, names = args
        sizes(Path(sources), json.loads(names))
    elif phase == "paint":
        sources, output = args
        paint(Path(sources), Path(output), json.load(sys.stdin))
    elif phase == "rgba":
        width, height, output = args
        encode_rgba(Path(output), int(width), int(height))
    else:
        raise ValueError("unknown Doom asset codec phase")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        raise SystemExit(str(error))
