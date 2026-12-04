"""Independent test oracle for fingerprints from committed linker-input recipes."""

import hashlib
from pathlib import Path
import re
import subprocess

import link_input_release as legacy


MARKER = "dependencies/link-inputs/fingerprint-v2"
INVENTORY = "dependencies/link-inputs/producer-sources-v2.txt"
DOMAIN = b"roc-ray-link-inputs-v2"
DIRTY = (
    "linker-input producer inputs have uncommitted changes; commit them, then run "
    "the linker-input producer (see dependencies/link-inputs/README.md)"
)


def git(root: Path, *args: str) -> bytes:
    try:
        return subprocess.check_output(["git", *args], cwd=root)
    except subprocess.CalledProcessError as error:
        raise ValueError(f"could not read the linker-input producer tree: git {args[0]}") from error


def check_clean(root: Path, paths: list[str]) -> None:
    changed = subprocess.run(["git", "diff", "--quiet", "HEAD", "--", *paths], cwd=root, check=False)
    if changed.returncode not in (0, 1):
        raise ValueError("could not check the linker-input producer working tree")
    if changed.returncode == 1 or git(root, "ls-files", "--others", "-z", "--", *paths):
        raise ValueError(DIRTY)


def committed_tree(root: Path, paths: list[str]) -> bytes:
    return git(root, "ls-tree", "-r", "-z", "--full-tree", "HEAD", "--", *paths)


def source_paths(raw: bytes) -> list[str]:
    try:
        paths = raw.decode("ascii").replace("\r\n", "\n").removesuffix("\n").split("\n")
    except UnicodeDecodeError:
        paths = []
    if (not paths or paths != sorted(set(paths)) or MARKER not in paths or INVENTORY not in paths
            or any(not re.fullmatch(r"[A-Za-z0-9._/-]+", path)
                   or any(part in ("", ".", "..") for part in path.split("/")) for path in paths)):
        raise ValueError("invalid linker-input producer source inventory")
    return paths


def input_fingerprint(root: Path = legacy.ROOT) -> str:
    """Admit exactly one fingerprint scheme without falling back on mismatch."""
    check_clean(root, [MARKER])
    if not committed_tree(root, [MARKER]):
        return legacy.input_fingerprint(root)

    check_clean(root, [INVENTORY])
    if git(root, "show", f"HEAD:{MARKER}") != DOMAIN + b"\n":
        raise ValueError("invalid linker-input producer fingerprint marker")
    paths = source_paths(git(root, "show", f"HEAD:{INVENTORY}"))
    check_clean(root, paths)
    tree = committed_tree(root, paths)
    names = []
    for row in tree.split(b"\0")[:-1]:
        metadata, _, name = row.partition(b"\t")
        if not metadata.startswith((b"100644 blob ", b"100755 blob ")):
            raise ValueError("linker-input producer inventory must contain regular Git blobs")
        names.append(name)
    for path in paths:
        encoded = path.encode("ascii")
        if not any(name == encoded or name.startswith(encoded + b"/") for name in names):
            raise ValueError(f"linker-input producer path is not tracked: {path}")
    return hashlib.sha256(DOMAIN + b"\0" + tree).hexdigest()
