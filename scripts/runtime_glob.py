"""Return matches with the runtime spec's pathlib glob and ordering semantics."""

import json
from pathlib import Path
import sys


if __name__ == "__main__":
    root, pattern = sys.argv[1:]
    print(json.dumps([str(path) for path in sorted(Path(root).glob(pattern))]))
