"""Read source assets and encode PNGs with the pinned Pillow codec."""

import hashlib
import io
import json
from pathlib import Path
import sys
import tarfile

import PIL
from PIL import Image


def inspect(root, destination, selection):
    images = {item["source"] for item in selection["images"]}
    paths = dict.fromkeys(
        item["source"] for group in ("images", "audio", "notices") for item in selection[group]
    )
    receipt = {"files": [], "images": []}
    with tarfile.open(fileobj=io.BytesIO(sys.stdin.buffer.read()), mode="r:gz") as archive:
        for relative in paths:
            try:
                member = archive.getmember(f"{root}/{relative}")
            except KeyError:
                raise ValueError(f"upstream member is missing: {relative}") from None
            if not member.isfile():
                raise ValueError(f"upstream member is not a regular file: {relative}")
            with archive.extractfile(member) as stream:
                raw = stream.read()
            item = {"source": relative, "sha256": hashlib.sha256(raw).hexdigest()}
            receipt["files"].append(item)
            if relative in images:
                with Image.open(io.BytesIO(raw)) as opened:
                    receipt["images"].append({**item, "width": opened.width, "height": opened.height})
            path = destination / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(raw)
    print(json.dumps(receipt))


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
    if phase == "inspect":
        root, destination, declared = args
        inspect(root, Path(destination), json.loads(declared))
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
    except (OSError, ValueError, tarfile.TarError) as error:
        raise SystemExit(str(error))
