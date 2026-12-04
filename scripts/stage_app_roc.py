"""Held adapter for staging an application with the Roc worker."""

from pathlib import Path

from local_bundles import (
    IS_WINDOWS,
    LocalBundleError,
    ServedPackages,
    run_staged_roc_script,
    run_staged_worker,
)


_DRIVER = Path(__file__).resolve().with_name("stage_app.roc")


def stage_app(
    entry: Path,
    packages: ServedPackages,
    dest: Path,
    *,
    env: dict[str, str] | None = None,
    worker: Path | None = None,
) -> Path:
    """Stage into a fresh destination in the caller's package scratch directory.

    Supply a prebuilt worker to use a test environment with an empty Roc cache.
    The package supervisor owns its scratch directory and signal cleanup.
    """
    windows_script = worker is None and IS_WINDOWS
    if packages.platform_url is not None:
        profile, reference = "bundle", packages.platform_url
    elif packages.platform_source is not None:
        source = packages.platform_source.absolute() if windows_script else packages.platform_source
        profile, reference = "source", str(source)
    else:
        raise LocalBundleError("no platform reference is available")

    source_path = entry.absolute() if windows_script else entry
    target_path = dest.absolute() if windows_script else dest
    arguments = [str(source_path), str(target_path), profile, reference]
    options = {"env": env, "capture_output": True}
    if worker is None:
        cwd = _DRIVER.parent.parent if windows_script else Path.cwd()
        result = run_staged_roc_script(_DRIVER, *arguments, cwd=cwd, **options)
    else:
        result = run_staged_worker([str(worker.resolve()), *arguments], **options)
    if result.returncode:
        detail = b"\n".join((result.stdout, result.stderr)).strip().decode(errors="replace")
        raise LocalBundleError(detail or f"{_DRIVER.name} exited with code {result.returncode}")
    staged = dest / entry.name
    if not staged.is_file():
        raise LocalBundleError(f"{_DRIVER.name} did not produce {staged}")
    return staged
