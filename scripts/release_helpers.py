#!/usr/bin/env python3
"""Repo-specific helpers for the RocRay release workflow."""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path
from typing import Any

from release_notes_markdown import ConversionError, convert_file


BUNDLE_SUFFIX = ".tar.zst"
DEFAULT_TEST_OS = ["ubuntu-latest", "macos-15-intel", "macos-latest", "windows-latest"]
WAYLAND_TEST_OS = ["ubuntu-latest"]
PLATFORM_REF_RE = re.compile(
    r'"(?:\.\./\.\./platform/main\.roc|'
    r'https://github\.com/lukewilliamboswell/roc-ray/releases/download/[^\"]+\.tar\.zst)"'
)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subcommands = parser.add_subparsers(dest="command", required=True)

    manifest = subcommands.add_parser("write-bundle-manifest")
    manifest.add_argument("--default-bundle", required=True)
    manifest.add_argument("--wayland-bundle", required=True)
    manifest.add_argument("--output", required=True)
    manifest.set_defaults(func=cmd_write_bundle_manifest)

    previous = subcommands.add_parser("resolve-previous-default-url")
    previous.add_argument("--provided-url", default="")
    previous.add_argument("--repo", default="")
    previous.add_argument("--output-file", required=True)
    previous.add_argument("--github-output", default="")
    previous.set_defaults(func=cmd_resolve_previous_default_url)

    notes = subcommands.add_parser("make-release-notes")
    notes.add_argument("--release-version", default="")
    notes.add_argument("--release-bundles", required=True)
    notes.add_argument("--output-file", required=True)
    notes.add_argument("--docs-url", default="")
    notes.add_argument("--notes-dir", default="docs/releases")
    notes.add_argument(
        "--roc-version",
        default="",
        help="the nightly the release was built and tested with; default: `roc version`",
    )
    notes.add_argument(
        "--roc-release-version",
        required=True,
        help="the numbered Roc release that verified the packaged bundles",
    )
    notes.add_argument(
        "--roc-stable-version",
        default="",
        help="the compiler that ran the release scripts; default: the roc-stable tag in Blueprint.roc",
    )
    notes.set_defaults(func=cmd_make_release_notes)

    preview = subcommands.add_parser(
        "preview-release-notes",
        help="print the Markdown a release-notes .adoc file becomes on the GitHub release page",
    )
    preview.add_argument("notes")
    preview.set_defaults(func=cmd_preview_release_notes)

    package = subcommands.add_parser("package-examples")
    package.add_argument("--release-version", default="")
    package.add_argument("--release-bundles", default="")
    package.add_argument("--bundle-url", default="")
    package.add_argument("--tag", default="")
    package.add_argument("--examples-dir", default="examples")
    package.add_argument("--spec", default="test/examples-spec.json")
    package.add_argument("--repo", default="")
    package.add_argument("--output", default="")
    package.add_argument("--output-dir", default=".release")
    package.add_argument("--github-output", default="")
    package.set_defaults(func=cmd_package_examples)

    docs = subcommands.add_parser(
        "package-docs",
        help="package the built manual and API reference as release assets",
    )
    docs.add_argument("--release-version", default="")
    docs.add_argument("--manual", required=True, help="the built manual site (actions/build-docs' site directory)")
    docs.add_argument("--api", required=True, help="one version's API reference (build_docs.py's <root>/<version>/)")
    docs.add_argument("--pdf", required=True, help="the built manual PDF")
    docs.add_argument("--output-dir", default=".release")
    docs.set_defaults(func=cmd_package_docs)

    pages = subcommands.add_parser(
        "assemble-pages",
        help="lay out the Pages site: the manual at the root and the API reference under api/",
    )
    pages.add_argument("--manual", required=True, help="the built manual site (actions/build-docs' site directory)")
    pages.add_argument("--api", required=True, help="one version's API reference (build_docs.py's <root>/<version>/)")
    pages.add_argument("--repo", default="")
    pages.add_argument("--output", required=True)
    pages.set_defaults(func=cmd_assemble_pages)

    args = parser.parse_args()
    try:
        return args.func(args)
    except RuntimeError as err:
        print(f"error: {err}", file=sys.stderr)
        return 1


def cmd_write_bundle_manifest(args: argparse.Namespace) -> int:
    default_bundle = require_bundle(args.default_bundle, "default bundle")
    wayland_bundle = require_bundle(args.wayland_bundle, "Wayland bundle")
    if default_bundle == wayland_bundle:
        raise RuntimeError("default and Wayland bundle paths must be different")

    write_json(
        args.output,
        [
            {
                "name": "default",
                "path": default_bundle.as_posix(),
                "test_os": DEFAULT_TEST_OS,
            },
            {
                "name": "wayland",
                "path": wayland_bundle.as_posix(),
                "test_os": WAYLAND_TEST_OS,
            },
        ],
    )
    return 0


def cmd_resolve_previous_default_url(args: argparse.Namespace) -> int:
    provided = args.provided_url.strip()
    if provided:
        previous_url = require_url(provided)
    else:
        repo = args.repo or os.environ.get("GITHUB_REPOSITORY", "")
        if not repo:
            raise RuntimeError("repo is required")

        releases = gh_json(["api", "--paginate", "--slurp", f"repos/{repo}/releases?per_page=100"])
        previous = latest_platform_release([release for page in releases for release in page])
        previous_url = default_url_from_release(previous) if previous else ""

    Path(args.output_file).parent.mkdir(parents=True, exist_ok=True)
    Path(args.output_file).write_text(previous_url + "\n", encoding="utf-8")
    if args.github_output:
        append_github_output(args.github_output, "previous_url", previous_url)
    return 0


def cmd_make_release_notes(args: argparse.Namespace) -> int:
    release_version = args.release_version or os.environ.get("RELEASE_VERSION", "")
    if not release_version:
        raise RuntimeError("release version is required")

    repo = os.environ.get("GITHUB_REPOSITORY", "")
    if not repo:
        raise RuntimeError("GITHUB_REPOSITORY is required")

    bundles = read_json(args.release_bundles)
    default_file = artifact_file_for(bundles, "default")
    wayland_file = artifact_file_for(bundles, "wayland")
    default_url = release_asset_url(repo, release_version, default_file)
    wayland_url = release_asset_url(repo, release_version, wayland_file)

    editorial_notes = read_editorial_notes(Path(args.notes_dir), release_version)
    nightly_compiler = tested_compiler(args.roc_version)

    lines = [
        editorial_notes,
        "",
        f"Built with Roc `{nightly_compiler}`. The packaged bundles and examples were verified with "
        f"Roc `{nightly_compiler}` and Roc `{args.roc_release_version}`. The release scripts ran on "
        f"`roc-stable` `{stable_compiler(args.roc_stable_version)}`.",
        "",
        "## Bundles",
        "",
        "### Default bundle",
        "",
        "Use this bundle for macOS Intel, macOS Apple Silicon, Windows x64, and Linux x64 systems that can use the X11 raylib build.",
        "",
        "```roc",
        f'platform "{default_url}"',
        "```",
        "",
        "### Wayland bundle",
        "",
        "Use this bundle on Linux x64 Wayland systems when you want the Wayland raylib build instead of the default X11/XWayland path.",
        "",
        "```roc",
        f'platform "{wayland_url}"',
        "```",
    ]
    examples_url = release_asset_url(repo, release_version, f"roc-ray-examples-{release_version}.zip")
    lines.extend([
        "",
        "## Examples",
        "",
        f"A [zip of the examples]({examples_url}) that use this release is attached to every",
        f"release; unzip it, then from its `roc-ray-examples-{release_version}` folder run",
        "`roc examples/<name>/main.roc`.",
    ])

    lines.extend(["", "## Docs", ""])
    docs_url = args.docs_url or os.environ.get("DOCS_URL", "")
    if docs_url:
        lines.append(f"- [The documentation online]({docs_url}), for the current release")
    manual_pdf = release_asset_url(repo, release_version, docs_pdf_name(release_version))
    docs_zip = release_asset_url(repo, release_version, docs_zip_name(release_version))
    lines.extend([
        f"- This release's own copy: [the manual as a PDF]({manual_pdf}), and [the manual and the API",
        f"  reference as a static site]({docs_zip}); unzip and open `index.html`",
    ])

    Path(args.output_file).parent.mkdir(parents=True, exist_ok=True)
    Path(args.output_file).write_text("\n".join(lines).rstrip() + "\n", encoding="utf-8")
    return 0


ROC_VERSION_PREFIX = "Roc compiler version "
STABLE_TAG_RE = re.compile(r'Fetch\(\s*"roc-stable"\s*,\s*Recipes\.roc_nightly\(\s*"([^"]+)"\s*\)')


def tested_compiler(provided: str, roc: str = "roc") -> str:
    """The Roc nightly a release was built and tested with.

    The release workflow resolves one nightly and passes its tag; a local run
    asks the compiler on PATH.
    """
    if provided.strip():
        return provided.strip()
    try:
        result = subprocess.run([roc, "version"], capture_output=True, text=True, check=True)
    except (OSError, subprocess.CalledProcessError) as error:
        raise RuntimeError("--roc-version is required when `roc version` cannot run") from error
    observed = result.stdout.strip()
    if not observed:
        raise RuntimeError("`roc version` printed nothing")
    return observed.removeprefix(ROC_VERSION_PREFIX)


def stable_compiler(provided: str, root: Path | None = None) -> str:
    """The `roc-stable` tag that Blueprint.roc fetches for the scripts."""
    if provided.strip():
        return provided.strip()
    blueprint = (root or repo_root()) / "Blueprint.roc"
    match = STABLE_TAG_RE.search(blueprint.read_text(encoding="utf-8"))
    if match is None:
        raise RuntimeError(f"{blueprint} does not fetch roc-stable with Recipes.roc_nightly(\"<tag>\")")
    return match.group(1)


def read_editorial_notes(notes_dir: Path, release_version: str) -> str:
    """The hand-written notes for a release, as Markdown.

    Notes are written in AsciiDoc (`<version>.adoc`), the manual's format, and
    converted here. A Markdown file (`<version>.md`) is used as it is. With
    neither, the release gets a one-line generated introduction.
    """
    adoc = notes_dir / f"{release_version}.adoc"
    markdown = notes_dir / f"{release_version}.md"
    if adoc.exists() and markdown.exists():
        raise RuntimeError(f"release notes exist as both {adoc} and {markdown}; keep one")
    notes_path = adoc if adoc.exists() else markdown
    if not notes_path.exists():
        return f"Release {release_version}."
    if not notes_path.is_file():
        raise RuntimeError(f"release notes path is not a file: {notes_path}")
    if not notes_path.read_text(encoding="utf-8").strip():
        raise RuntimeError(f"release notes are empty: {notes_path}")
    if notes_path.suffix == ".adoc":
        try:
            return convert_file(notes_path).strip()
        except ConversionError as err:
            raise RuntimeError(str(err)) from None
    return notes_path.read_text(encoding="utf-8").strip()


def cmd_preview_release_notes(args: argparse.Namespace) -> int:
    try:
        sys.stdout.write(convert_file(Path(args.notes)))
    except ConversionError as err:
        raise RuntimeError(str(err)) from None
    return 0


def resolve_default_bundle_url(
    explicit_url: str, release_version: str, release_bundles: str, repo: str
) -> str:
    """The published default-bundle URL this release's examples must point at."""
    if explicit_url:
        return require_url(explicit_url)

    release_version = release_version or os.environ.get("RELEASE_VERSION", "")
    if not release_version:
        raise RuntimeError("release version is required")
    if not release_bundles:
        raise RuntimeError("release bundle metadata is required")

    repo = repo or os.environ.get("GITHUB_REPOSITORY", "")
    if not repo:
        raise RuntimeError("repo is required")

    bundles = read_json(release_bundles)
    default_file = artifact_file_for(bundles, "default")
    return release_asset_url(repo, release_version, default_file)



def zip_tree(source: Path, output: Path, prefix: str) -> None:
    """Zip every file under `source` beneath one top-level `prefix` directory,
    in a stable order, so an unzipped copy is one folder named for the release."""
    files = sorted(path for path in source.rglob("*") if path.is_file())
    if not files:
        raise RuntimeError(f"nothing to package under {source}")
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for path in files:
            archive.write(path, f"{prefix}/{path.relative_to(source).as_posix()}")


PAGES_NOT_FOUND = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Page not found · RocRay</title>
<style>
body {{ font-family: system-ui, sans-serif; max-width: 40rem; margin: 4rem auto; padding: 0 1rem; line-height: 1.5; color: #1f231e; background: #fafaf7; }}
@media (prefers-color-scheme: dark) {{ body {{ color: #e6e8e3; background: #1b1d1a; }} a {{ color: #8fb8e8; }} }}
</style>
</head>
<body>
<h1>Page not found</h1>
<p>This site shows the documentation for the current RocRay release only:
the <a href="{root}">manual</a> and the <a href="{root}api/">API reference</a>.</p>
<p>The documentation for an earlier release is attached to that release on the
<a href="https://github.com/{repo}/releases">releases page</a>, as a PDF and as
zipped static sites.</p>
</body>
</html>
"""

MANUAL_REDIRECT = """<!doctype html>
<meta charset="utf-8">
<title>RocRay manual</title>
<meta http-equiv="refresh" content="0; url=../">
<link rel="canonical" href="../">
<p>The manual has moved to <a href="../">the site's front page</a>.</p>
"""


def docs_zip_name(tag: str) -> str:
    """The release asset holding the manual and API reference as a static site."""
    return f"roc-ray-docs-{tag}.zip"


def docs_pdf_name(tag: str) -> str:
    """The release asset holding the manual as one PDF."""
    return f"roc-ray-{tag}.pdf"


def docs_tree(manual: Path, api: Path, output: Path) -> None:
    """The manual's site with the API reference beneath it at `api/`.

    The manual links to `api/index.html`, so the two are always laid out
    together: on Pages and in the release's documentation archive alike.
    """
    for source, what in ((manual, "manual"), (api, "API reference")):
        if not (source / "index.html").is_file():
            raise RuntimeError(f"no {what} index.html under {source}")
    if output.exists():
        shutil.rmtree(output)
    shutil.copytree(manual, output)
    if (output / "api").exists():
        raise RuntimeError("the manual already has an api/ directory")
    shutil.copytree(api, output / "api")


def cmd_assemble_pages(args: argparse.Namespace) -> int:
    """Lay out the Pages site for the current release only.

    The manual is the front page and the API reference is under `api/`.
    Earlier releases' documentation lives in the assets attached to each
    release, so the site never accumulates old versions. `manual/` redirects
    to the front page for links made when the manual lived there, and
    `404.html` says where an old version's pages went.
    """
    output = Path(args.output)
    docs_tree(Path(args.manual), Path(args.api), output)
    (output / "manual").mkdir()
    (output / "manual" / "index.html").write_text(MANUAL_REDIRECT, encoding="utf-8")
    repo = args.repo or os.environ.get("GITHUB_REPOSITORY", "lukewilliamboswell/roc-ray")
    owner, _, name = repo.partition("/")
    root = f"https://{owner}.github.io/{name}/"
    (output / "404.html").write_text(PAGES_NOT_FOUND.format(root=root, repo=repo), encoding="utf-8")
    print(output)
    return 0


def cmd_package_docs(args: argparse.Namespace) -> int:
    """Package the release's built documentation beside the bundles.

    Produces two assets, each named for the release:

    - `roc-ray-<tag>.pdf`: the manual as one PDF;
    - `roc-ray-docs-<tag>.zip`: the manual as a static site, opening at
      `index.html`, with the PDF beside it and the `roc docs` API reference
      under `api/`.

    Pages carries the latest of each; these keep every release's copy with the
    release itself. Building is not done here: the docs workflow renders the
    manual with roc-automation's `actions/build-docs` and the API reference
    with `scripts/build_docs.py`. Prints the asset paths, one per line.
    """
    tag = args.release_version or os.environ.get("RELEASE_VERSION", "")
    if not tag or "/" in tag or "\\" in tag or not tag.strip():
        raise RuntimeError(f"a valid release version is required, got {tag!r}")
    pdf_source = Path(args.pdf)
    if not pdf_source.is_file() or not pdf_source.stat().st_size:
        raise RuntimeError(f"no manual PDF at {pdf_source}")
    output_dir = Path(args.output_dir)
    output_dir.mkdir(parents=True, exist_ok=True)

    pdf = output_dir / docs_pdf_name(tag)
    docs_zip = output_dir / docs_zip_name(tag)
    with tempfile.TemporaryDirectory(prefix="rr-release-docs-") as scratch:
        tree = Path(scratch) / "docs"
        docs_tree(Path(args.manual), Path(args.api), tree)
        zip_tree(tree, docs_zip, f"roc-ray-docs-{tag}")
    shutil.copyfile(pdf_source, pdf)

    for asset in (docs_zip, pdf):
        print(asset)
    return 0


def cmd_package_examples(args: argparse.Namespace) -> int:
    """Write `roc-ray-examples-<tag>.zip`: one root folder holding a README, the
    `spec.json` test plan that roc-automation's nightly compatibility runner
    reads, and the tracked examples with every platform reference pointing at
    the published default bundle."""
    tag = args.tag or args.release_version or os.environ.get("RELEASE_VERSION", "")
    if not tag:
        raise RuntimeError("release tag is required")
    if "/" in tag or "\\" in tag or not tag.strip():
        raise RuntimeError(f"invalid release tag: {tag!r}")
    default_url = resolve_default_bundle_url(
        args.bundle_url, tag, args.release_bundles, args.repo
    )

    root = repo_root()
    examples_dir = Path(args.examples_dir)
    if len(examples_dir.parts) != 1:
        raise RuntimeError(f"examples dir must be a single top-level directory: {examples_dir}")
    # README recordings live under examples/gallery but are documentation
    # media, not a runnable app or part of the downloadable examples archive.
    entries = [
        entry
        for entry in tracked_files(root, examples_dir)
        if not entry.startswith(f"{examples_dir.as_posix()}/gallery/")
    ]
    if not entries:
        raise RuntimeError(f"no tracked files found under {examples_dir}")

    archive_root = f"roc-ray-examples-{tag}"
    output = Path(args.output) if args.output else Path(args.output_dir) / f"{archive_root}.zip"
    output.parent.mkdir(parents=True, exist_ok=True)

    replacement = f'"{default_url}"'
    example_dirs: set[str] = set()
    packaged_apps: set[str] = set()
    files: dict[str, bytes] = {}

    for entry in entries:
        source = root / entry
        if not source.is_file():
            raise RuntimeError(f"tracked example file is missing from the tree: {entry}")
        parts = entry.split("/")
        if len(parts) >= 3:
            example_dirs.add(parts[1])
        data = source.read_bytes()
        if entry.endswith(".roc"):
            original = data.decode("utf-8")
            rewritten, count = PLATFORM_REF_RE.subn(replacement, original)
            if parts[-1] == "main.roc" and len(parts) == 3:
                if count != 1:
                    raise RuntimeError(
                        f"expected one recognized platform reference in {entry}, found {count}"
                    )
                packaged_apps.add(entry)
            data = rewritten.encode("utf-8")
        files[entry] = data

    missing = sorted(
        name for name in example_dirs
        if f"{examples_dir.as_posix()}/{name}/main.roc" not in packaged_apps
    )
    if missing:
        raise RuntimeError(
            "example directories without a rewritten main.roc header: " + ", ".join(missing)
        )

    spec = examples_spec(Path(args.spec), tag, default_url, packaged_apps)
    files["spec.json"] = (json.dumps(spec, indent=2) + "\n").encode("utf-8")
    files["README.md"] = examples_readme(tag, default_url, len(packaged_apps)).encode("utf-8")

    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name in sorted(files):
            write_zip_entry(archive, f"{archive_root}/{name}", files[name])

    if args.github_output:
        append_github_output(args.github_output, "examples_zip", output.as_posix())

    print(f"Wrote {output} with {len(files)} file(s), {len(packaged_apps)} app(s) -> {default_url}")
    return 0


def examples_spec(path: Path, tag: str, default_url: str, apps: set[str]) -> dict:
    """The archive's `spec.json`: the recorded cases for every packaged app,
    under the release and the bundle URL its headers name."""
    recorded = read_json(path.as_posix())
    listed = [app["path"] for app in recorded["apps"]]
    if len(listed) != len(set(listed)):
        raise RuntimeError(f"{path} lists an app more than once")
    if set(listed) != apps:
        unrecorded = sorted(apps - set(listed))
        stale = sorted(set(listed) - apps)
        raise RuntimeError(
            f"{path} must list every packaged app exactly: "
            f"unrecorded {unrecorded}, not packaged {stale}"
        )
    return {
        "schema_version": 1,
        "release": tag,
        "dependencies": [default_url],
        "apps": recorded["apps"],
    }


def examples_readme(tag: str, default_url: str, app_count: int) -> str:
    return f"""# RocRay {tag} examples

The {app_count} examples from the RocRay {tag} release. Each one names the
release's platform bundle:

    {default_url}

Run each example from its own directory with the latest Roc nightly:

    cd examples/hello_world
    roc main.roc

Some examples read an `assets/` directory beside their app; running from that
app directory keeps its declared filesystem permissions and paths aligned. `spec.json` records what each example prints when it
runs headlessly, for example

    cd ../pong
    roc build main.roc --output=pong
    ./pong --host-headless --host-headless-frames=60

For `top_down` with Roc nightly `nightly-2026-11-18-a520eed`, use
`roc build main.roc --specialize=yes`: its unspecialized native lowering can
crash even with a fresh compilation. This keeps the development backend and
compilation cache. `spec.json` carries the same option for the compatibility
runner.

The manual is at https://lukewilliamboswell.github.io/roc-ray/.
"""


def repo_root() -> Path:
    """The working tree the examples are read from, so `git ls-files` agrees with it."""
    result = subprocess.run(
        ["git", "rev-parse", "--show-toplevel"],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        raise RuntimeError((result.stdout + result.stderr).strip() or "not inside a git work tree")
    return Path(result.stdout.strip())


def tracked_files(root: Path, examples_dir: Path) -> list[str]:
    """Tracked paths under `examples_dir`, so build outputs and captures stay out."""
    result = subprocess.run(
        ["git", "ls-files", "-z", "--", examples_dir.as_posix()],
        cwd=root,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        raise RuntimeError((result.stdout + result.stderr).strip() or "git ls-files failed")
    return sorted(entry for entry in result.stdout.split("\0") if entry)


def write_zip_entry(archive: zipfile.ZipFile, name: str, data: bytes) -> None:
    """Add one file with a fixed timestamp so the archive is reproducible."""
    info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
    info.compress_type = zipfile.ZIP_DEFLATED
    # A regular file, rw-r--r--: archive checkers such as roc-automation's
    # reject an entry whose type bits are not S_IFREG.
    info.external_attr = (stat.S_IFREG | 0o644) << 16
    archive.writestr(info, data)


def require_bundle(path_text: str, description: str) -> Path:
    path = Path(path_text)
    if not path.is_file():
        raise RuntimeError(f"{description} is missing: {path}")
    if path.name != path.name.replace("/", "") or not path.name.endswith(BUNDLE_SUFFIX):
        raise RuntimeError(f"{description} must be a {BUNDLE_SUFFIX} file: {path}")
    return path


def require_url(url: str) -> str:
    if "\n" in url or "\r" in url or not url.startswith("https://") or not url.endswith(BUNDLE_SUFFIX):
        raise RuntimeError(f"invalid previous release URL: {url!r}")
    return url


# A platform release's tag is its version; the repository also publishes
# linker-input, macOS-interface and types releases under prefixed tags.
PLATFORM_TAG = re.compile(r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?$")


def latest_platform_release(releases: list[dict[str, Any]]) -> dict[str, Any] | None:
    """The most recently published platform release, prereleases included.

    GitHub's "latest release" skips prereleases and can name a dependency
    release, so a bump check against it compares with the wrong API.
    """
    platform = [
        release for release in releases
        if not release.get("draft") and PLATFORM_TAG.match(str(release.get("tag_name", "")))
    ]
    return max(platform, key=lambda release: str(release.get("published_at") or ""), default=None)


def default_url_from_release(release: dict[str, Any]) -> str:
    assets = release.get("assets", [])
    defaults = [
        str(asset.get("browser_download_url", ""))
        for asset in assets
        if str(asset.get("name", "")).startswith("default-")
        and str(asset.get("name", "")).endswith(BUNDLE_SUFFIX)
    ]
    if len(defaults) == 1:
        return require_url(defaults[0])
    if len(defaults) > 1:
        raise RuntimeError("latest release has multiple default bundle assets")

    body = str(release.get("body", ""))
    default_section = re.search(
        r"### Default bundle(?P<section>.*?)(?:\n### |\Z)",
        body,
        flags=re.S,
    )
    if default_section:
        match = re.search(r'platform\s+"(?P<url>https://[^"]+\.tar\.zst)"', default_section.group("section"))
        if match:
            return require_url(match.group("url"))

    matches = [
        str(asset.get("browser_download_url", ""))
        for asset in assets
        if str(asset.get("name", "")).endswith(BUNDLE_SUFFIX)
    ]
    matches = [url for url in matches if url]
    if len(matches) == 1:
        return require_url(matches[0])
    if not matches:
        return ""
    raise RuntimeError("latest release has multiple bundle assets but no default bundle URL in release notes")


def artifact_file_for(bundles: Any, name: str) -> str:
    if not isinstance(bundles, list):
        raise RuntimeError("release bundle metadata must be a list")
    for bundle in bundles:
        if isinstance(bundle, dict) and bundle.get("name") == name:
            artifact_file = str(bundle.get("artifact_file", ""))
            if artifact_file.endswith(BUNDLE_SUFFIX) and "/" not in artifact_file:
                return artifact_file
    raise RuntimeError(f"release bundle metadata is missing {name!r} bundle")


def release_asset_url(repo: str, release_version: str, artifact_file: str) -> str:
    return f"https://github.com/{repo}/releases/download/{release_version}/{artifact_file}"


def gh_json(args: list[str]) -> dict[str, Any]:
    result = subprocess.run(["gh", *args], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode != 0:
        if "HTTP 404" in result.stderr:
            return {}
        raise RuntimeError((result.stdout + result.stderr).strip())
    return json.loads(result.stdout)


def read_json(path_text: str) -> Any:
    return json.loads(Path(path_text).read_text(encoding="utf-8"))


def write_json(path_text: str, data: Any) -> None:
    path = Path(path_text)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def append_github_output(path_text: str, name: str, value: str) -> None:
    with open(path_text, "a", encoding="utf-8") as handle:
        handle.write(f"{name}={value}\n")


if __name__ == "__main__":
    raise SystemExit(main())
