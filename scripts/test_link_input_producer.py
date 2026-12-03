"""Run the real linker-input composer against a small synthetic producer tree."""

import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from test_link_inputs import producer_tree, release


def compose(tree: Path, output: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["roc-stable", "scripts/link_input_release.roc", "--tree", str(tree), "--output", str(output)],
        cwd=release.ROOT,
        capture_output=True,
        text=True,
        check=False,
    )


class LinkInputComposerTests(unittest.TestCase):
    def test_candidate_is_byte_reproducible(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tree = producer_tree(root)
            first, second = root / "first", root / "second"
            for output in (first, second):
                result = compose(tree, output)
                self.assertEqual(result.returncode, 0, result.stderr)

            name = "build-input-release.json"
            manifest = (first / name).read_bytes()
            self.assertEqual(manifest, (second / name).read_bytes())
            assets = json.loads(manifest)["assets"]
            self.assertEqual(set(assets), set(release.PROFILES))
            self.assertEqual({path.name for path in first.iterdir()},
                             {name, *(record["asset"] for record in assets.values())})
            for record in assets.values():
                content = (first / record["asset"]).read_bytes()
                self.assertEqual(content, (second / record["asset"]).read_bytes())
                self.assertEqual(len(content), record["size"])
                self.assertEqual(hashlib.sha256(content).hexdigest(), record["sha256"])

    def test_producer_rejects_a_build_that_misses_a_declared_input(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            tree = producer_tree(root)
            (tree / "x64win/targets/x64win/ws2_32.lib").unlink()
            candidate = root / "candidate"
            result = compose(tree, candidate)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("ws2_32.lib", result.stderr)
            self.assertFalse(candidate.exists())


if __name__ == "__main__":
    unittest.main()
