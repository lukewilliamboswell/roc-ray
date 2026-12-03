"""Use the legacy JSON formatting and ZIP_DEFLATED metadata for prepared members."""

import json
import stat
import sys
import zipfile
from pathlib import Path


def main():
    mode, *args = sys.argv[1:]
    if mode == "text-fields":
        rows = json.load(sys.stdin)
        if isinstance(rows, list):
            rows = [
                {key: row.get(key) if isinstance(row.get(key), str) else "" for key in args}
                for row in rows if isinstance(row, dict)
            ]
        print(json.dumps(rows))
    elif mode == "spec":
        tag, url = args
        apps = json.load(sys.stdin)["apps"]
        print(json.dumps({"schema_version": 1, "release": tag, "dependencies": [url], "apps": apps}, indent=2))
    elif mode == "zip":
        source, output, prefix = args
        members = json.load(sys.stdin)
        with zipfile.ZipFile(output, "x", compression=zipfile.ZIP_DEFLATED) as archive:
            for member, slot in members:
                info = zipfile.ZipInfo(f"{prefix}/{member}", date_time=(1980, 1, 1, 0, 0, 0))
                info.compress_type = zipfile.ZIP_DEFLATED
                info.external_attr = (stat.S_IFREG | 0o644) << 16
                archive.writestr(info, (Path(source) / slot).read_bytes())
    else:
        raise ValueError(f"unknown examples codec mode: {mode}")


if __name__ == "__main__":
    main()
