## Obtain reviewed linker-input archives and release manifests in their locked cache.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	}

import cli.Path
import DependencyCache
import LinkInputManifest

LinkInputFetch := [].{
	archive! : Path, LinkInputManifest.Lock, LinkInputManifest.Asset => Try(Path, Str)
	archive! = |cache, lock, archive| {
		if archive.size == 0 or archive.size > LinkInputManifest.max_archive_bytes {
			return Err("invalid linker-input archive size")
		}
		fetch!(cache, lock, archive.asset, archive.sha256, Exact(archive.size))
	}

	manifest! : Path, LinkInputManifest.Lock => Try(Path, Str)
	manifest! = |cache, lock|
		fetch!(cache, lock, LinkInputManifest.release_manifest_name, lock.manifest_sha256, AtMost(LinkInputManifest.max_manifest_bytes))
}

fetch! : Path, LinkInputManifest.Lock, Str, Str, DependencyCache.Length => Try(Path, Str)
fetch! = |cache, lock, asset, sha256, length| {
	filename = "${sha256}-${asset}"
	path = cache.join(filename)
	cached = match path.type!() {
		Ok(IsFile) | Ok(IsSymLink) => True
		_ => False
	}
	url = "https://github.com/${lock.source.repository}/releases/download/${lock.release}/${asset}"
	transfer = { url, timeout_ms: 60000 }
	result = DependencyCache.fetch_named!(cache, { filename, sha256, length }, transfer)
	match result {
		Ok(verified) => Ok(verified.path)
		Err("dependency archive differs from locked digest or size") if cached =>
		# Clear a bad cache entry for the next invocation. This run still
		# fails without using its bytes or attempting a fallback download.
			match path.delete!() {
				Ok({}) | Err(PathErr(NotFound, _)) =>
					Err("cached ${asset} failed verification and was removed; rerun to download it")
				Err(PathErr(cause, _)) =>
					Err("cached ${asset} failed verification and could not be removed: ${cause.to_str()}")
			}
		Err("dependency archive differs from locked digest or size") => Err("${asset} differs from its locked size or SHA-256")
		Err(message) => Err(message)
	}
}
