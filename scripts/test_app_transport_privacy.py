#!/usr/bin/env python3
"""Prove that app code cannot reach capabilities the platform withholds.

Each case must fail to compile, must fail with the expected diagnostic, and
must produce exactly one error. That last check is what stops a fixture from
passing for the wrong reason: without it, a fixture left stale by an unrelated
API change still fails, still contains the expected text somewhere, and quietly
stops testing what it was written for.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent

# These checks match raw substrings, and roc colours its diagnostics, so an
# escape sequence landing inside an expected phrase makes every case fail.
# Whether that happens is the caller's terminal's decision, not this test's, so
# ask for plain text explicitly rather than inheriting it.
ROC_ENV = {**os.environ, "NO_COLOR": "1"}
CASES = (
    (ROOT / "test/compile_fail/io_manufacture.roc", ("cannot use opaque nominal type", "instance of App.Io")),
    (
        ROOT / "test/compile_fail/io_window_size_removed.roc",
        ("missing method", "suggest_window_size!", "App.Io"),
    ),
    (ROOT / "test/compile_fail/http_client_manufacture.roc", ("cannot use opaque nominal type", "instance of Http.Client")),
    (ROOT / "test/compile_fail/service_kind_confusion.roc", ("type mismatch", "Http.Client", "Files.Access")),
    (ROOT / "test/compile_fail/files_dir_manufacture.roc", ("cannot use opaque nominal type", "instance of Files.Dir")),
    (ROOT / "test/compile_fail/designated_manufacture.roc", ("cannot use opaque nominal type", "instance of Files.Designated")),
    (ROOT / "test/compile_fail/read_dir_write.roc", ("missing method", "write_text!")),
    (
        ROOT / "test/compile_fail/directory_service_authority.roc",
        ("type mismatch", "Resource.Dir", "Resource.Authority"),
    ),
    (
        ROOT / "test" / "compile_fail" / "host_module.roc",
        ("package module is private", "`rr.Host`"),
    ),
    (
        ROOT / "test" / "compile_fail" / "sound_handle_manufacture.roc",
        ("cannot use opaque nominal type", "instance of Audio.Sound"),
    ),
    (
        ROOT / "test" / "compile_fail" / "audio_resource_kind_confusion.roc",
        ("type mismatch", "Audio.Sound", "Audio.Music"),
    ),
    (
        ROOT / "test" / "compile_fail" / "device_transport_private.roc",
        ("package module is private", "`rr.AppTransport`"),
    ),
    (
        ROOT / "test" / "compile_fail" / "key_code_manufacture.roc",
        ("cannot use opaque nominal type", "instance of Keys.KeyCode"),
    ),
    (
        ROOT / "test" / "compile_fail" / "resource_module_private.roc",
        ("package module is private", "`rr.Resource`"),
    ),
    (
        ROOT / "test/compile_fail/sha256_literal_invalid.roc",
        ("invalid string", "from_quote", "not-a-digest"),
    ),
    (
        ROOT / "test/compile_fail/relative_path_literal_invalid.roc",
        ("invalid string", "from_quote", "../outside"),
    ),
    (
        ROOT / "test/compile_fail/app_id_literal_invalid.roc",
        ("invalid string", "from_quote", "../invalid"),
    ),
    (
        ROOT / "test" / "compile_fail" / "app_config_to_host.roc",
        ("missing method", "to_host method"),
    ),
    (
        ROOT / "test" / "compile_fail" / "app_host_config.roc",
        ("type not exposed", "The type HostConfig"),
    ),
    (
        ROOT / "test" / "compile_fail" / "app_config_module.roc",
        ("package module is private", "`rr.AppConfig`"),
    ),
    (
        ROOT / "test" / "compile_fail" / "file_module_removed.roc",
        ("package module is private", "`rr.File`"),
    ),
    (
        ROOT / "test" / "compile_fail" / "sqlite_db_manufacture.roc",
        ("cannot use opaque nominal type", "instance of Sqlite.Database"),
    ),
    (
        ROOT / "test" / "compile_fail" / "udp_socket_manufacture.roc",
        ("cannot use opaque nominal type", "instance of Udp.Socket"),
    ),
    (
        ROOT / "test" / "compile_fail" / "program_module_removed.roc",
        ("package module is private", "`rr.Program`"),
    ),
    (
        ROOT / "test" / "compile_fail" / "input_module_removed.roc",
        ("package module is private", "`rr.Input`"),
    ),
    (
        ROOT / "test" / "compile_fail" / "texture_handle_manufacture.roc",
        ("type mismatch", "Texture.TextureHandle", "Box(U64)"),
    ),
    (
        ROOT / "test" / "compile_fail" / "transition_removed.roc",
        ("does not exist", "rr.App.next does not exist"),
    ),
    (
        ROOT / "test" / "compile_fail" / "input_spawn_receiver.roc",
        ("missing method", "does not have a method named spawn!"),
    ),
    (
        ROOT / "test" / "compile_fail" / "font_handle_manufacture.roc",
        ("type mismatch", "Font.FontHandle", "Box(U64)"),
    ),
    (
        ROOT / "test" / "compile_fail" / "shader_handle_manufacture.roc",
        ("cannot use opaque nominal type", "instance of Shader"),
    ),
    (
        ROOT / "test" / "compile_fail" / "shader_uniform_unsupported.roc",
        ("missing method", "encode_str", "UniformFormat"),
    ),
    (
        ROOT / "test" / "compile_fail" / "shader_uniform_shape.roc",
        ("type mismatch", "enabled: Bool", "with_uniforms"),
    ),
    (
        ROOT / "test" / "compile_fail" / "shader_uniform_type.roc",
        ("type mismatch", "amount: I32", "amount: F32"),
    ),
    (
        ROOT / "test" / "compile_fail" / "resource_handle_kind_confusion.roc",
        ("type mismatch", "Texture.TextureHandle", "Font.FontHandle"),
    ),
)

ONE_ERROR = re.compile(r"\b1 error and \d+ warnings?\b")


def main() -> int:
    roc = shutil.which("roc")
    if roc is None:
        print("ERROR: required executable not found: roc", file=sys.stderr)
        return 1

    failed = False
    for source, expected_diagnostics in CASES:
        # Check each deliberately invalid root from source with one worker.
        # A compiler crash during error recovery cannot establish capability
        # privacy; keep requiring the exact, single rejection below.
        result = subprocess.run(
            [str(roc), "check", "--jobs=1", "--no-cache", str(source)],
            cwd=ROOT,
            capture_output=True,
            text=True,
            env=ROC_ENV,
        )
        diagnostics = result.stdout + result.stderr
        if result.returncode == 0:
            print(f"ERROR: privacy experiment unexpectedly compiled: {source}")
            failed = True
            continue

        missing = [text for text in expected_diagnostics if text not in diagnostics]
        if missing:
            print(
                f"ERROR: {source} failed without expected diagnostic(s): "
                f"{', '.join(missing)}\n{diagnostics}",
                file=sys.stderr,
            )
            failed = True
            continue

        if not ONE_ERROR.search(diagnostics):
            print(
                f"ERROR: {source} did not fail with exactly one error, so the "
                f"expected diagnostic may not be the reason it failed\n{diagnostics}",
                file=sys.stderr,
            )
            failed = True
            continue

        print(f"Verified withheld capability: {source.relative_to(ROOT)}")

    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
