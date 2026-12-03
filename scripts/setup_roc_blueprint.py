#!/usr/bin/env python3
"""Provision CI's compilers and script packages through Blueprint."""

import argparse
import os
from pathlib import Path
import re
import subprocess

SYSTEMS = ["x86_64-linux", "aarch64-darwin", "x86_64-darwin", "x86_64-windows"]
ROOT = Path(__file__).resolve().parents[1]
NIGHTLY = r"nightly-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9a-f]+"
NUMBERED = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"


def manifest(nightly: str, project: str) -> str:
    if not re.fullmatch(NIGHTLY, nightly):
        raise ValueError("expected the nightly tag resolved by this workflow")
    platform = re.search(r'platform "(https://github.com/lukewilliamboswell/roc-blueprint/releases/download/[^"\s]+)"', project)
    if not platform:
        raise ValueError("Blueprint.roc does not select a Blueprint platform release")
    declarations = "\n".join(line for line in project.splitlines() if not line.lstrip().startswith("#"))
    bindings = declarations.split('Fetch("roc-stable", ')
    recipe = re.match(
        rf'(Recipes\.roc_nightly\("{NIGHTLY}"\)|Recipes\.roc_release\("{NUMBERED}"\))\)',
        bindings[1],
    ) if len(bindings) == 2 else None
    if recipe is None:
        raise ValueError("Blueprint.roc must select one verified roc-stable recipe")

    runtime = re.search(
        r'\bEnvironment\s*\(\s*"script-runtime"\s*,(.*?)(?=\bEnvironment\s*\(|\Z)',
        declarations,
        re.S,
    )
    package_declarations = re.split(r"\bRocPackages\s*\(", runtime[1]) if runtime else []
    bundle = r'"https://[A-Za-z0-9._/%+-]+\.tar\.zst"'
    packages = re.match(
        rf"\s*\[\s*({bundle}(?:\s*,\s*{bundle})*\s*,?)\s*\]\s*\)",
        package_declarations[1],
    ) if len(package_declarations) == 2 else None
    if packages is None:
        raise ValueError("Blueprint.roc must declare one literal list of script Roc packages")
    package_lines = "\n".join(f"            {url}," for url in re.findall(bundle, packages[1]))

    # Blueprint verifies and prefills these bundles before a CI script starts.
    # The compiler-only manifest also has a Windows system, which the root
    # Blueprint cannot include because its development environment uses Nix.
    systems = ", ".join(f'"{system}"' for system in SYSTEMS)
    return f'''app [config] {{ bp: platform "{platform[1]}" }}
import bp.Recipes
config = [
    Name("roc-ray-ci-compiler"),
    Systems([{systems}]),
    Environment("compiler", [
        Programs([
            Fetch("roc", Recipes.roc_nightly("{nightly}")),
            Fetch("roc-stable", {recipe[1]}),
        ]),
        RocPackages([
{package_lines}
        ]),
    ]),
    Shell("default", [Use("compiler")]),
]
'''


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--nightly", required=True)
    parser.add_argument("--directory", type=Path, required=True)
    parser.add_argument("--github-path", type=Path)
    parser.add_argument("--prepare", action="store_true")
    args = parser.parse_args()
    source = manifest(args.nightly, (ROOT / "Blueprint.roc").read_text())
    env = {**os.environ, "BLUEPRINT_ROOT": str(args.directory.resolve())}
    if args.prepare:
        args.directory.mkdir(parents=True, exist_ok=True)
        (args.directory / "Blueprint.roc").write_text(source, encoding="utf-8")
        subprocess.run(["blueprint", "update"], env=env, check=True)
        return
    if not args.github_path:
        parser.error("--github-path is required when activating the toolchain")
    if (args.directory / "Blueprint.roc").read_text(encoding="utf-8") != source:
        raise ValueError("compiler manifest differs from the resolved nightly or script compiler pin")
    paths = subprocess.check_output(["blueprint", "env", "default", "--github-path"], env=env)
    with args.github_path.open("ab") as output:
        output.write(paths)


if __name__ == "__main__":
    main()
