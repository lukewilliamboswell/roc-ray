"""Produce the Linux x64 Wayland raylib archive from its pinned source."""

import hashlib
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
from urllib.request import urlretrieve


REVISION = "dbc56a87da87d973a9c5baa4e7438a9d20121d28"  # raylib 6.0
SOURCE_URL = f"https://codeload.github.com/raysan5/raylib/tar.gz/{REVISION}"
SOURCE_SHA256 = "81b06ce7c19cf3b634b0271c23c361ba6ad8bf45fb8b036abbfeb4260ec1e126"


def build(output: Path) -> None:
    if sys.platform != "linux" or platform.machine() != "x86_64":
        raise SystemExit("Build the Wayland raylib archive on x86_64 Linux.")
    with tempfile.TemporaryDirectory(prefix="rocray-raylib-") as directory:
        work = Path(directory)
        archive = work / "raylib.tar.gz"
        urlretrieve(SOURCE_URL, archive)
        with archive.open("rb") as source:
            actual = hashlib.file_digest(source, "sha256").hexdigest()
        if actual != SOURCE_SHA256:
            raise SystemExit(f"Raylib source SHA-256 mismatch: expected {SOURCE_SHA256}, got {actual}")
        with tarfile.open(archive) as source:
            source.extractall(work, filter="data")

        source = work / f"raylib-{REVISION}"
        build_dir = work / "build"
        library_dir = work / "library"
        subprocess.run(
            [
                "cmake", "-S", str(source), "-B", str(build_dir),
                "-DCMAKE_BUILD_TYPE=Release",
                f"-DCMAKE_ARCHIVE_OUTPUT_DIRECTORY={library_dir}",
                f"-DCMAKE_C_FLAGS=-ffile-prefix-map={work}=.",
                "-DPLATFORM=Desktop",
                "-DBUILD_EXAMPLES=OFF",
                "-DBUILD_SHARED_LIBS=OFF",
                "-DUSE_EXTERNAL_GLFW=OFF",
                "-DGLFW_BUILD_WAYLAND=ON",
                "-DGLFW_BUILD_X11=OFF",
                "-DWITH_PIC=ON",
            ],
            check=True,
        )
        subprocess.run(["cmake", "--build", str(build_dir), "--config", "Release", "--target", "raylib"], check=True)
        shutil.copyfile(library_dir / "libraylib.a", output)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python3 scripts/build_raylib_wayland.py OUTPUT_ARCHIVE")
    build(Path(sys.argv[1]))
