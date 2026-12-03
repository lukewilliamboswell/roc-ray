#!/usr/bin/env python3
"""Profile metadata for the Python linker-input consumer and the v1 fingerprint."""

from __future__ import annotations

import hashlib
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
REPOSITORY = "lukewilliamboswell/roc-ray"
WORKFLOW = f"{REPOSITORY}/.github/workflows/link-inputs.yml"
KIND = "roc-ray-link-inputs"
MANIFEST = "link-inputs.json"

# Profile -> Roc target directory. X11 and Wayland share Roc's `x64v1glibc`
# target but not their bytes, so they are separate profiles with separate
# archives, and each archive's manifest names its profile.
PROFILES = {
    "x64mac": "x64mac",
    "arm64mac": "arm64mac",
    "x64v1glibc-x11": "x64v1glibc",
    "x64v1glibc-wayland": "x64v1glibc",
    "x64win": "x64win",
}

# Which platform header each profile serves. The inventory a profile must
# contain is derived from that header's `targets` block, so a linker input
# added there without a matching release fails rather than going unnoticed.
PLATFORM_HEADERS = {
    "x64mac": "platform/main.roc",
    "arm64mac": "platform/main.roc",
    "x64v1glibc-x11": "platform/main.roc",
    "x64v1glibc-wayland": "platform/main-wayland.roc",
    "x64win": "platform/main.roc",
}

# Host outputs are built from the checkout on every build, never released here.
HOST_OUTPUTS = {"libhost.a", "host.lib"}

LICENSES = ("LICENSE.libvpx", "PATENTS.libvpx", "AUTHORS.libvpx")

# Every committed path that can change a profile's bytes. Their git tree
# records form the producer-input fingerprint, which a consumer recomputes to
# tell whether the locked release still matches the checkout. The Zig version
# is pinned by the producer workflow, which is itself listed.
SOURCE_PATHS = (
    "link_inputs.zig",
    "vendor/raylib",
    "vendor/msf_gif",
    "vendor/libvpx",
    "vendor/sqlite",
    "platform/targets/x64v1glibc/Scrt1.o",
    "platform/targets/x64v1glibc/crti.o",
    "platform/targets/x64v1glibc/crtn.o",
    "platform/targets/x64v1glibc/libc_stub.s",
    "platform/targets/x64v1glibc/libm_stub.s",
    "platform/targets/windows-def",
    "scripts/build_raylib_wayland.py",
    "scripts/link_input_release.py",
    ".github/workflows/link-inputs.yml",
)


def input_fingerprint(root: Path = ROOT) -> str:
    """Hash the committed tree records of every producer input.

    Uncommitted edits to those paths are refused: the fingerprint names a
    commit's inputs, and a working-tree change is not one.
    """
    changed = subprocess.run(["git", "diff", "--quiet", "HEAD", "--", *SOURCE_PATHS], cwd=root).returncode
    untracked = subprocess.check_output(
        ["git", "ls-files", "--others", "--exclude-standard", "-z", "--", *SOURCE_PATHS], cwd=root)
    if changed or untracked:
        raise ValueError(
            "linker-input producer inputs have uncommitted changes; commit them, then run "
            "the linker-input producer (see dependencies/link-inputs/README.md)")
    tree = subprocess.check_output(
        ["git", "ls-tree", "-r", "-z", "--full-tree", "HEAD", "--", *SOURCE_PATHS], cwd=root)
    if not tree:
        raise ValueError("linker-input source inventory is empty")
    return hashlib.sha256(tree).hexdigest()


def declared_inputs(profile: str, root: Path = ROOT) -> list[str]:
    """The linker inputs the platform header names for this profile's target."""
    header = (root / PLATFORM_HEADERS[profile]).read_text()
    target = PROFILES[profile]
    match = re.search(rf"^\s*{target}:\s*\{{\s*inputs:\s*\[(.*?)\]", header, re.MULTILINE)
    if match is None:
        raise ValueError(f"{PLATFORM_HEADERS[profile]} declares no {target} inputs")
    names = re.findall(r'"([^"]+)"', match.group(1))
    return sorted(name for name in names if name not in HOST_OUTPUTS)


def inventory(profile: str, root: Path = ROOT) -> set[str]:
    """Every file a profile archive must contain, besides its manifest."""
    target = PROFILES[profile]
    return ({f"targets/{target}/{name}" for name in declared_inputs(profile, root)}
            | {f"licenses/{name}" for name in LICENSES})
