#!/usr/bin/env python3
"""Build examples against a downloaded platform bundle artifact."""

from __future__ import annotations

import argparse
import functools
import http.server
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import local_bundles  # noqa: E402  (needs the sys.path entry above)


IS_WINDOWS = platform.system() == "Windows"


def serve_dir(directory: Path, port: int = 0) -> tuple[http.server.ThreadingHTTPServer, int]:
    class Handler(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *args):  # keep workflow logs focused
            pass

    handler = functools.partial(Handler, directory=str(directory))
    httpd = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
    port = httpd.server_address[1]
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    return httpd, port


def check_bundle_url(url: str) -> None:
    last_error: Exception | None = None
    request = urllib.request.Request(url, method="HEAD")
    for _ in range(10):
        try:
            with urllib.request.urlopen(request, timeout=10) as response:
                if response.status == 200:
                    return
                raise RuntimeError(f"Bundle URL returned HTTP {response.status}: {url}")
        except Exception as err:
            last_error = err
            time.sleep(0.5)

    raise RuntimeError(f"Bundle URL was not accessible: {url}") from last_error


def roc_version(roc: str) -> str | None:
    try:
        result = subprocess.run([roc, "version"], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError):
        return None
    return result.stdout.strip() if result.returncode == 0 else None


def find_roc(root: Path) -> str | None:
    """Resolve the compiler: a local `roc-src` build if there is one, else `roc` on PATH.

    The platform names no compiler; it is tested with the latest nightly.
    """
    exe_name = "roc.exe" if IS_WINDOWS else "roc"
    path_roc = shutil.which("roc")
    if os.environ.get("ROC_SKIP_BUILD") == "1":
        return path_roc

    built_roc = root / "roc-src" / "zig-out" / "bin" / exe_name
    if built_roc.is_file():
        return str(built_roc)
    return path_roc


def run_roc_worker(
    root: Path, bundle: Path, port: int, roc: str, examples: list[Path]
) -> int:
    """Keep the verified localhost URL and scratch checkout alive for Roc."""
    driver = Path(__file__).resolve().with_suffix(".roc")
    try:
        # The Python process owns the server and scratch cleanup, including
        # SIGHUP, which the locked Roc CLI platform cannot catch.
        with local_bundles.terminating_signals(), tempfile.TemporaryDirectory(
            prefix="rr-bundle-artifact-"
        ) as scratch:
            httpd, bound_port = serve_dir(bundle.parent, port)
            try:
                url = f"http://127.0.0.1:{bound_port}/{bundle.name}"
                print(f"Bundle URL: {url}", flush=True)
                check_bundle_url(url)
                result = local_bundles.run_staged_roc_script(
                    driver, "staged", str(root), scratch,
                    roc, url, os.environ.get("ROC_BUILD_OPT", "dev"),
                    *(example.parent.name for example in examples),
                    cwd=driver.parent.parent,
                )
                return result.returncode if result.returncode >= 0 else 128 - result.returncode
            finally:
                httpd.shutdown()
                httpd.server_close()
    except (OSError, RuntimeError) as err:
        print(str(err), file=sys.stderr)
        return 1


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("bundle_file", help="Downloaded bundle artifact filename")
    parser.add_argument(
        "--port",
        type=int,
        default=0,
        help="HTTP port embedded in PR dependency URLs; default: choose a free port",
    )
    args = parser.parse_args()

    root = Path(__file__).resolve().parent.parent
    bundle_path = root / args.bundle_file
    examples_dir = root / "examples"

    if not bundle_path.is_file():
        print(f"Missing bundle artifact: {bundle_path}", file=sys.stderr)
        return 1

    examples = sorted(examples_dir.glob("*/main.roc"))
    if not examples:
        print("No .roc examples found", file=sys.stderr)
        return 1

    roc = find_roc(root)
    if roc is None:
        expected = root / "roc-src" / "zig-out" / "bin" / ("roc.exe" if IS_WINDOWS else "roc")
        print(f"Could not find Roc executable at {expected} or on PATH", file=sys.stderr)
        return 1
    print(f"Using Roc executable: {roc} ({roc_version(roc) or 'unknown version'})", flush=True)
    return run_roc_worker(root, bundle_path, args.port, roc, examples)


if __name__ == "__main__":
    raise SystemExit(main())
