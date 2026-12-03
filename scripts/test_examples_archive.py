#!/usr/bin/env python3
"""Run a release's examples archive before it is published.

The archive is what roc-automation's nightly compatibility workflow runs
against each new nightly once it is published, so it is tested here the same
way first: extracted unchanged into a fresh directory with an empty package
cache, every app in its `spec.json` checked and built, and every case run from
its own directory with stdout, stderr and the exit code compared exactly. The
only difference is where the bundle comes from: the release URL in each header
is replaced, for each command, by the same bundle served on loopback.

    scripts/test_examples_archive.py --archive roc-ray-examples-0.11.0.zip \\
        --bundle dist/default-<hash>.tar.zst
"""

from __future__ import annotations

import argparse
import binascii
import os
import platform
import shutil
import stat
import struct
import sys
import tempfile
import unicodedata
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from test_bundle_artifact import check_bundle_url, serve_dir  # noqa: E402
from local_bundles import run_staged_roc_script, terminating_signals

IS_WINDOWS = platform.system() == "Windows"
WINDOWS_DEVICE_NAMES = {
    "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$",
    *(f"{device}{number}" for device in ("COM", "LPT") for number in "123456789¹²³"),
}


def run_roc_worker(archive: Path, bundle: Path, roc: str, port: int) -> int:
    """Keep archive extraction, the localhost server and signal cleanup in Python."""
    worker = Path(__file__).resolve().with_suffix(".roc")
    cwd = Path.cwd()
    if IS_WINDOWS:
        # Resolve the caller's compiler before changing to the worker checkout.
        compiler = shutil.which(roc)
        if compiler is not None or os.path.dirname(roc):
            roc = os.path.abspath(compiler or roc)
        cwd = worker.parent.parent
    try:
        with terminating_signals(), tempfile.TemporaryDirectory(prefix="rr_examples_") as temporary:
            work = Path(temporary)
            root = extract(archive, work / "suite")
            admission = run_staged_roc_script(worker, "admit", str(root), bundle.name, cwd=cwd)
            if admission.returncode != 0:
                return admission.returncode
            served = work / "served"
            served.mkdir()
            with bundle.open("rb") as source, (served / bundle.name).open("wb") as destination:
                shutil.copyfileobj(source, destination)
            httpd, local_port = serve_dir(served, port)
            try:
                local_url = f"http://127.0.0.1:{local_port}/{bundle.name}"
                check_bundle_url(local_url)
                result = run_staged_roc_script(
                    worker, "staged", str(root), bundle.name, local_url,
                    str(work / "bin"), str(work / "roc-cache"), roc, cwd=cwd,
                )
                return result.returncode if result.returncode >= 0 else 128 - result.returncode
            finally:
                httpd.shutdown()
                httpd.server_close()
    except (OSError, RuntimeError, zipfile.BadZipFile) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--archive", required=True, help="roc-ray-examples-<tag>.zip")
    parser.add_argument("--bundle", required=True, help="the default bundle the archive names")
    parser.add_argument("--roc", default="roc")
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()

    archive = Path(args.archive).resolve()
    bundle = Path(args.bundle).resolve()
    return run_roc_worker(archive, bundle, args.roc, args.port)


def extract(archive: Path, destination: Path) -> Path:
    """Unpack the archive and return its single root folder."""
    with zipfile.ZipFile(archive) as zipped:
        entries = zipped.infolist()
        roots = {entry.filename.split("/", 1)[0] for entry in entries}
        if roots != {archive.stem}:
            raise SystemExit(f"error: {archive.name} must hold one folder named {archive.stem}, found {sorted(roots)}")
        admit_members(archive, entries)
        zipped.extractall(destination, entries)
    return destination / archive.stem


def admit_members(archive: Path, entries: list[zipfile.ZipInfo]) -> None:
    """Require one meaning for every explicit member and implicit parent."""
    seen: set[int] = set()
    paths: dict[tuple[int, str], tuple[int, str, bool]] = {}
    for entry in entries:
        name = entry.filename
        directory = entry.is_dir()
        parts = tuple(name.removesuffix("/").split("/"))
        if not unchanged_member_name(entry) or not all(valid_component(part) for part in parts):
            raise SystemExit(f"error: noncanonical ZIP path {entry.orig_filename!r} in {archive.name}")
        if len(parts) == 1 and not directory:
            raise SystemExit(f"error: ZIP root {name!r} is not a directory in {archive.name}")

        # Match the nightly compatibility runner's Unix type check.
        kind = stat.S_IFMT(entry.external_attr >> 16)
        if entry.create_system == 3 and kind != (stat.S_IFDIR if directory else stat.S_IFREG):
            raise SystemExit(f"error: {name} is not a regular file or directory in {archive.name}")

        # Identify each parent once, even when it has no explicit entry.
        parent = 0
        for depth, part in enumerate(parts, 1):
            is_member = depth == len(parts)
            is_directory = not is_member or directory
            key = (parent, filesystem_key(part))
            parent, spelling, previous_directory = paths.setdefault(key, (len(paths) + 1, part, is_directory))
            if is_member and parent in seen:
                raise SystemExit(f"error: duplicate or aliased ZIP member {name!r} in {archive.name}")
            if spelling != part or previous_directory != is_directory:
                raise SystemExit(f"error: conflicting ZIP path {name!r} in {archive.name}")
        seen.add(parent)


def unchanged_member_name(entry: zipfile.ZipInfo) -> bool:
    # ZipInfo can truncate NULs, translate separators, or use a Unicode path.
    if entry.filename != entry.orig_filename:
        return False
    # Older Python versions ignore the Unicode Path extra field (0x7075).
    # Refuse an alternate spelling even on those versions.
    extra = entry.extra
    offset = 0
    while offset + 4 <= len(extra):
        kind, size = struct.unpack_from("<HH", extra, offset)
        start = offset + 4
        offset = start + size
        if kind == 0x7075 and size > 5 and extra[start] == 1:
            checksum = struct.unpack_from("<I", extra, start + 1)[0]
            encoding = "utf-8" if entry.flag_bits & 0x800 else "cp437"
            if (checksum == binascii.crc32(entry.orig_filename.encode(encoding))
                    and extra[start + 5:offset] != entry.filename.encode("utf-8")):
                return False
    return True


def valid_component(part: str) -> bool:
    if not part or part.endswith((".", " ")):
        return False
    if any(character in '\\:<>|"?*' or ord(character) < 32 for character in part):
        return False
    return part.partition(".")[0].rstrip(" ").upper() not in WINDOWS_DEVICE_NAMES


def filesystem_key(part: str) -> str:
    """Compare aliases without changing the stored spelling of any member."""
    return unicodedata.normalize("NFD", unicodedata.normalize("NFD", part).casefold())


if __name__ == "__main__":
    sys.exit(main())
