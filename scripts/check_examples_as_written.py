"""Check the examples against their checked-in platform references."""

from pathlib import Path
import subprocess

from roc_options import compiler_args


def main() -> None:
    root = Path(__file__).resolve().parents[1]
    for app in sorted((root / "examples").glob("*/main.roc")):
        command = ["roc", "check", *compiler_args("roc", "check", app), str(app.relative_to(root))]
        subprocess.run(command, cwd=root, check=True)


if __name__ == "__main__":
    main()
