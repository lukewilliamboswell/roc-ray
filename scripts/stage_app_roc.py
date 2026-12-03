"""Held adapter for staging an application with the Roc worker."""

from pathlib import Path

from local_bundles import LocalBundleError, ServedPackages, run_staged_worker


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
    if packages.platform_url is not None:
        profile, reference = "bundle", packages.platform_url
    elif packages.platform_source is not None:
        profile, reference = "source", str(packages.platform_source)
    else:
        raise LocalBundleError("no platform reference is available")

    command = [str(worker.resolve())] if worker is not None else ["roc-stable", str(_DRIVER), "--"]
    result = run_staged_worker(
        [*command, str(entry), str(dest), profile, reference],
        env=env,
        capture_output=True,
    )
    if result.returncode:
        detail = b"\n".join((result.stdout, result.stderr)).strip().decode(errors="replace")
        raise LocalBundleError(detail or f"{_DRIVER.name} exited with code {result.returncode}")
    staged = dest / entry.name
    if not staged.is_file():
        raise LocalBundleError(f"{_DRIVER.name} did not produce {staged}")
    return staged
