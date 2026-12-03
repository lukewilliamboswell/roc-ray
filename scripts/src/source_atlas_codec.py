"""Decode a verified tar stream and encode a planned atlas with pinned Pillow."""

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
    entries = {}
    for item in plan["placements"]:
        with Image.open(sources / item["source"]) as opened:
            atlas.alpha_composite(opened.convert("RGBA"), (item["x"], item["y"]))
        entries[item["name"]] = {
            key: item[key] for key in ("x", "y", "width", "height", "source", "source_sha256")
        }

    generated = output / "generated"
    source = output / "source"
    generated.mkdir(parents=True, exist_ok=True)
    source.mkdir(parents=True, exist_ok=True)
    atlas.save(generated / "atlas.png", format="PNG", compress_level=9, optimize=False)
    write_json(generated / "atlas.json", {"width": plan["width"], "height": plan["height"], "sprites": entries})
    metadata = plan["manifest"]
    write_json(
        source / "manifest.json",
        {**{key: metadata[key] for key in ("project", "version", "release", "source_url", "archive_sha256")},
         "files": dict(sorted(metadata["files"].items()))},
    )


def write_json(path, data):
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def main():
    pinned, phase, *args = sys.argv[1:]
    if PIL.__version__ != pinned:
        raise ValueError(f"Pillow {pinned} is required for byte-reproducible output; found {PIL.__version__}")
    if phase == "version":
        return
    if phase == "inspect":
        root, destination, declared = args
        inspect(root, Path(destination), json.loads(declared))
    elif phase == "paint":
        sources, output = args
        paint(Path(sources), Path(output), json.load(sys.stdin))
    else:
        raise ValueError("unknown source atlas codec phase")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, tarfile.TarError) as error:
        raise SystemExit(str(error))
