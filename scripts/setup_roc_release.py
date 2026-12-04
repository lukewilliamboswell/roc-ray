#!/usr/bin/env python3
"""Install a digest-verified compiler from an immutable numbered Roc release."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


REPO = "roc-lang/roc"
TARGETS = {
    ("Linux", "X64"): ("linux_x86_64", ".tar.gz", "roc"),
    ("macOS", "ARM64"): ("macos_apple_silicon", ".tar.gz", "roc"),
    ("macOS", "X64"): ("macos_x86_64", ".tar.gz", "roc"),
    ("Windows", "X64"): ("windows_x86_64", ".zip", "roc.exe"),
}


def install(version: str, directory: Path, github_path: Path, github_env: Path) -> None:
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError(f"expected a numbered Roc release, got {version!r}")
    runner = (os.environ["RUNNER_OS"], os.environ["RUNNER_ARCH"])
    if runner not in TARGETS:
        raise ValueError(f"no numbered Roc compiler asset for {runner[0]} {runner[1]}")
    target, extension, executable = TARGETS[runner]
    directory_name = f"roc-{target}-{version}"
    asset = directory_name + extension

    release = json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/releases/tags/{version}"]))
    if release["tag_name"] != version or not release["immutable"] or release["draft"] or release["prerelease"]:
        raise ValueError(f"{REPO} {version} is not an immutable final release")
    matching_assets = [item for item in release["assets"] if item["name"] == asset]
    if len(matching_assets) != 1:
        raise ValueError(f"{REPO} {version} does not have exactly one {asset} asset")
    digest = matching_assets[0]["digest"]
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest or ""):
        raise ValueError(f"{REPO} {version} does not record a SHA-256 for {asset}")

    work = Path(tempfile.mkdtemp(prefix="roc-release-", dir=directory)).resolve()
    archive = work / asset
    subprocess.run(
        ["gh", "release", "download", version, "--repo", REPO, "--pattern", asset, "--dir", str(work)],
        check=True,
    )
    hasher = hashlib.sha256()
    with archive.open("rb") as file:
        while chunk := file.read(1024 * 1024):
            hasher.update(chunk)
    actual = hasher.hexdigest()
    if f"sha256:{actual}" != digest:
        raise ValueError(f"{asset}: expected {digest}, got sha256:{actual}")

    # Keep the complete toolchain beside the binary, including macOS linker inputs.
    if extension == ".zip":
        shutil.unpack_archive(archive, work)
    else:
        shutil.unpack_archive(archive, work, filter="data")
    compiler = work / directory_name
    if not (compiler / executable).is_file():
        raise ValueError(f"{asset} does not contain {directory_name}/{executable}")

    cache = work / "roc-cache"
    cache.mkdir()
    with github_path.open("a", encoding="utf-8", newline="\n") as output:
        output.write(f"{compiler}\n")
    with github_env.open("a", encoding="utf-8", newline="\n") as output:
        output.write(f"ROC_CACHE_DIR={cache}\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("directory", type=Path)
    parser.add_argument("github_path", type=Path)
    parser.add_argument("github_env", type=Path)
    args = parser.parse_args()
    install(args.version, args.directory, args.github_path, args.github_env)


if __name__ == "__main__":
    main()
