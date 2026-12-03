## Source rewrites and compiler policy for the published Default artifact check.
import RocOptions

BundleArtifact := [].{
	Rewrite : [Rewritten(Str), MissingReference]

	## Preserve the release gate's exact local-reference precedence.
	rewrite : { source : Str, url : Str } -> Rewrite
	rewrite = |{ source, url }| {
		text = source.replace_each("\r\n", "\n").replace_each("\r", "\n")
		quoted_url = "\"${url}\""
		if text.contains(local_reference) {
			return Rewritten(text.replace_each(local_reference, quoted_url))
		}
		rewrite_release(text.split_on("\""), url)
	}

	## Build from the staged app directory and keep workarounds scoped to the
	## original example selected by the ordinary release compiler.
	build_args : { optimize : Str, plan : RocOptions.Plan, version : Str } -> List(Str)
	build_args = |{ optimize, plan, version }|
		["build", "--opt=${optimize}"]
			.concat(RocOptions.args(plan, version))
			.concat(["main.roc", "--max-transitive-mb=512"])
}

local_reference = "\"../../platform/main.roc\""

release_reference_prefix = "https://github.com/lukewilliamboswell/roc-ray/releases/download/"

rewrite_release : List(Str), Str -> BundleArtifact.Rewrite
rewrite_release = |parts, url| {
	var $segments = []
	var $replaced = Bool.False
	var $remaining = parts
	# The first and last segments lack a quote on one side. After a match the
	# closing quote cannot also open a second match.
	while !$remaining.is_empty() {
		match $remaining {
			[before, candidate, after, .. as rest] if is_release_reference(candidate) => {
				$segments = $segments.append(before).append(url)
				$remaining = [after].concat(rest)
				$replaced = Bool.True
			}
			[first, .. as rest] => {
				$segments = $segments.append(first)
				$remaining = rest
			}
			[] => {}
		}
	}
	if ($replaced) Rewritten(Str.join_with($segments, "\"")) else MissingReference
}

is_release_reference : Str -> Bool
is_release_reference = |text|
	text.starts_with(release_reference_prefix)
		and text.ends_with(".tar.zst")
		and text != "${release_reference_prefix}.tar.zst"

## The exact local reference wins over released URLs and all occurrences match.
expect {
	source = "platform \"../../platform/main.roc\"\r\n\"../../platform/main.roc\"\r\"${release_reference_prefix}0.14/a.tar.zst\""
	BundleArtifact.rewrite({ source, url: "http://127.0.0.1:8765/default.tar.zst" })
		== Rewritten("platform \"http://127.0.0.1:8765/default.tar.zst\"\n\"http://127.0.0.1:8765/default.tar.zst\"\n\"${release_reference_prefix}0.14/a.tar.zst\"")
}

## Quoted released URLs are replaced globally and neighboring dependencies remain.
expect {
	source = "\"${release_reference_prefix}0.14/a.tar.zst\" \"${release_reference_prefix}0.13/b.tar.zst\" \"https://example.test/x.tar.zst\""
	BundleArtifact.rewrite({ source, url: "http://localhost/bundle.tar.zst" })
		== Rewritten("\"http://localhost/bundle.tar.zst\" \"http://localhost/bundle.tar.zst\" \"https://example.test/x.tar.zst\"")
}

## Foreign and unquoted URLs never qualify as a release reference.
expect {
	sources = [
		"platform \"https://example.test/x.tar.zst\"",
		"platform \"${release_reference_prefix}.tar.zst\"",
		"${release_reference_prefix}0.14/a.tar.zst\"",
		"\"${release_reference_prefix}0.14/a.tar.zst",
	]
	sources.map(|source| BundleArtifact.rewrite({ source, url: "http://localhost/bundle.tar.zst" }))
		== List.repeat(MissingReference, sources.len())
}

## Top Down specializes only for the policy's compiler and keeps argv order.
expect {
	settings = { optimize: "speed", plan: CheckVersion(TopDownBuild), version: "Roc compiler version 0.1.0" }
	BundleArtifact.build_args(settings) == ["build", "--opt=speed", "--specialize=yes", "main.roc", "--max-transitive-mb=512"]
}

## Other examples do not add a special compiler flag.
expect BundleArtifact.build_args({ optimize: "dev", plan: UseDefaults, version: "" })
	== ["build", "--opt=dev", "main.roc", "--max-transitive-mb=512"]
