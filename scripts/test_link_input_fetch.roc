#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.OsStr
import cli.Path
import src/DependencyCache
import src/LinkInputManifest
import src/Run

## Exercise cache transport against the test supervisor's loopback server.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = match arguments {
		[separator, .. as rest] if separator == OsStr.from_str("--") => rest
		_ => arguments
	}
	match args {
		[url, cache, filename, digest, bound] => {
			length = if bound.display() == "manifest" {
				AtMost(LinkInputManifest.max_manifest_bytes)
			} else {
				size = U64.from_str(bound.display()) ? |_| Exit(2)
				Exact(size)
			}
			asset = { filename: filename.display(), sha256: digest.display(), length }
			result = DependencyCache.fetch_named!(Path.from_os_str(cache), asset, { url: url.display(), timeout_ms: 5000 })
			match result {
				Ok(verified) => Run.say!(verified.path.display()).map_err(|_| Exit(1))
				Err(message) => Run.fail!({ message, code: 1 })
			}
		}
		_ => Run.fail!({ message: "usage: test_link_input_fetch.roc URL CACHE FILENAME SHA256 SIZE|manifest", code: 2 })
	}
}
