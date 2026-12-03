"""Independent archive verification and extraction for dependency tests."""

import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import shutil
import tarfile
import tempfile

MAX_ARCHIVE_BYTES = 64 * 1024 * 1024
MAX_FILES = 2048
HEX256 = re.compile(r"[0-9a-f]{64}")


def sha256(path: Path) -> str:
    with path.open("rb") as source:
        return stream_sha256(source)


def stream_sha256(source) -> str:
    """Hash a binary stream on every supported Python version (including 3.10)."""
    result = hashlib.sha256()
    while chunk := source.read(1024 * 1024):
        result.update(chunk)
    return result.hexdigest()


def verify_archive(path: Path, entry: dict) -> None:
    if path.is_symlink() or path.stat().st_size != entry["size"] or sha256(path) != entry["sha256"]:
        raise ValueError("dependency archive differs from locked digest or size")


def unpack_verified(archive: Path, entry: dict, destination: Path) -> dict:
    if destination.exists() or destination.is_symlink():
        raise ValueError("dependency extraction destination already exists")
    with tarfile.open(archive, "r:") as packed:
        members = {}
        total = 0
        for member in packed:
            path = PurePosixPath(member.name)
            if (not member.isfile() or path.is_absolute() or ".." in path.parts
                    or str(path) != member.name or "\\" in member.name or member.name in members):
                raise ValueError("unsafe or duplicate dependency archive member")
            members[member.name] = member
            total += member.size
            if len(members) > MAX_FILES or total > MAX_ARCHIVE_BYTES:
                raise ValueError("dependency archive exceeds extraction limits")
        metadata = members.get("dependency.json")
        if metadata is None or metadata.size > 1024 * 1024:
            raise ValueError("missing or oversized dependency manifest")
        manifest = json.load(packed.extractfile(metadata))
        if (manifest.get("schema_version") != 1 or manifest.get("name") != entry["name"]
                or manifest.get("target") != entry["target"]):
            raise ValueError("dependency manifest identity mismatch")
        files = manifest.get("files")
        if not isinstance(files, dict) or set(files) != set(members) - {"dependency.json"}:
            raise ValueError("dependency file inventory differs from archive")
        for name, record in files.items():
            if (not name.startswith(f"targets/{entry['target']}/")
                    or set(record) != {"size", "sha256"}
                    or record["size"] != members[name].size
                    or not HEX256.fullmatch(record["sha256"])):
                raise ValueError("invalid dependency file record")
            with packed.extractfile(members[name]) as source:
                if stream_sha256(source) != record["sha256"]:
                    raise ValueError("dependency file digest mismatch")
        destination.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".dependency-") as temporary:
            stage = Path(temporary) / "contents"
            stage.mkdir()
            for name, member in members.items():
                path = stage / name
                path.parent.mkdir(parents=True, exist_ok=True)
                with packed.extractfile(member) as source, path.open("xb") as output:
                    shutil.copyfileobj(source, output)
            stage.rename(destination)
    return manifest
