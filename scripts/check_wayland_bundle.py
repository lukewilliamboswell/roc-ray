"""Check that the selected Wayland bundle links the checked-in starter app."""

from pathlib import Path

from all_tests import run_wayland_bundle_test


def main() -> int:
    root = Path(__file__).resolve().parents[1]
    failures = run_wayland_bundle_test(root, root / "examples/hello_world/main.roc", False)
    for failure in failures:
        print(f"FAILED: {failure}")
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
