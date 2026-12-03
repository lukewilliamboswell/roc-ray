## Release metadata, platform references, and spec coverage for the examples ZIP.
import ApiDocsRepr

ExamplesPackage := [].{

	## Replace every recognized quoted Default platform reference, counting matches.
	rewrite : Str, Str -> { text : Str, count : U64 }
	rewrite = |source, url| {
		var $parts = []
		var $rest = source
		var $count = 0
		while !$rest.is_empty() {
			match $rest.split_first("\"") {
				Ok({ before, after }) => {
					match after.split_first("\"") {
						Ok(candidate) if is_platform_ref(candidate.before) => {
							$parts = $parts.append(before).append("\"${url}\"")
							$rest = candidate.after
							$count = $count + 1
						}
						_ => {
							$parts = $parts.append(before).append("\"")
							$rest = after
						}
					}
				}
				Err(NotFound) => {
					$parts = $parts.append($rest)
					$rest = ""
				}
			}
		}
		{ text: Str.join_with($parts, ""), count: $count }
	}

	## Match the recorded paths exactly to the set of rewritten app entrypoints.
	check_spec : Str, Str, Set(Str) -> Try({}, Str)
	check_spec = |source, path, apps| {
		recorded : Try({ apps : List({ path : Str }) }, _)
		recorded = Json.parse(source)
		spec = recorded ? |_| "invalid examples spec: ${path}"
		var $listed = Set.empty()
		for item in spec.apps {
			if $listed.contains(item.path) {
				return Err("${path} lists an app more than once")
			}
			$listed = $listed.insert(item.path)
		}
		if $listed == apps {
			Ok({})
		} else {
			unrecorded = List.from_iter(apps.iter()).keep_if(|item| !$listed.contains(item)).sort_with(by_name)
			stale = List.from_iter($listed.iter()).keep_if(|item| !apps.contains(item)).sort_with(by_name)
			ranges = ApiDocsRepr.nonprinting({})
			Err("${path} must list every packaged app exactly: unrecorded ${show_list(unrecorded, ranges)}, not packaged ${show_list(stale, ranges)}")
		}
	}

	## Select the first valid Default filename from the decoded release rows.
	default_bundle : Str -> Try(Str, Str)
	default_bundle = |json| {
		parsed : Try(List({ name : Str, artifact_file : Str }), _)
		parsed = Json.parse(json)
		entries = parsed ? |_| "release bundle metadata must be a list"
		match entries.find_first(|entry|
			entry.name == "default" and entry.artifact_file.ends_with(".tar.zst") and !entry.artifact_file.contains("/")) {
			Ok(entry) => Ok(entry.artifact_file)
			Err(NotFound) => Err("release bundle metadata is missing 'default' bundle")
		}
	}

	explicit_bundle : Str -> Try(Str, Str)
	explicit_bundle = |url| {
		if url.starts_with("https://") and url.ends_with(".tar.zst") and !url.contains("\n") and !url.contains("\r") {
			Ok(url)
		} else {
			Err("invalid previous release URL: ${quote(url)}")
		}
	}

	validate_tag : Str -> Try(Str, Str)
	validate_tag = |tag| {
		if tag.is_empty() {
			Err("release tag is required")
		} else if tag.contains("/") or tag.contains("\\") or tag.trim().is_empty() {
			Err("invalid release tag: ${quote(tag)}")
		} else {
			Ok(tag)
		}
	}

	## Emit the published instructions alongside the recorded app suite.
	readme : Str, Str, U64 -> Str
	readme = |tag, url, count| Str.join_with(
		[
			"# RocRay ${tag} examples",
			"",
			"The ${count.to_str()} examples from the RocRay ${tag} release. Each one names the",
			"release's platform bundle:",
			"",
			"    ${url}",
			"",
			"Run each example from its own directory with the latest Roc nightly:",
			"",
			"    cd examples/hello_world",
			"    roc main.roc",
			"",
			"Some examples read an `assets/` directory beside their app; running from that",
			"app directory keeps its declared filesystem permissions and paths aligned. `spec.json` records what each example prints when it",
			"runs headlessly, for example",
			"",
			"    cd ../pong",
			"    roc build main.roc --output=pong",
			"    ./pong --host-headless --host-headless-frames=60",
			"",
			"For `top_down` with Roc nightly `nightly-2026-11-18-a520eed`, use",
			"`roc build main.roc --specialize=yes`: its unspecialized native lowering can",
			"crash even with a fresh compilation. This keeps the development backend and",
			"compilation cache. `spec.json` carries the same option for the compatibility",
			"runner.",
			"",
			"The manual is at https://lukewilliamboswell.github.io/roc-ray/.",
			"",
		],
		"\n",
	)

	## Python's lexicographic path order is also the order of valid UTF-8 bytes.
	by_name : Str, Str -> [Before, Same, After]
	by_name = |left, right| by_bytes(left.to_utf8(), right.to_utf8())
}

bundle_prefix = "https://github.com/lukewilliamboswell/roc-ray/releases/download/"

is_platform_ref : Str -> Bool
is_platform_ref = |name|
	name == "../../platform/main.roc"
		or (name.starts_with(bundle_prefix) and name.ends_with(".tar.zst")
			and name.to_utf8().len() > bundle_prefix.to_utf8().len() + 8)

show_list : List(Str), ApiDocsRepr.Nonprinting -> Str
show_list = |names, ranges| "[${Str.join_with(names.map(|text| ApiDocsRepr.prefix(ranges, { text, limit: text.to_utf8().len() })), ", ")}]"

quote : Str -> Str
quote = |text| ApiDocsRepr.prefix(ApiDocsRepr.nonprinting({}), { text, limit: text.to_utf8().len() })

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([a, .. as rest_left], [b, .. as rest_right]) => if (a < b) Before else if (a > b) After else by_bytes(rest_left, rest_right)
	}

## Both checkout and historical release references change, and other strings survive.
expect ExamplesPackage.rewrite(
	"\"../../platform/main.roc\" \"https://github.com/lukewilliamboswell/roc-ray/releases/download/0.10.0/old.tar.zst\" \"https://elsewhere.test/old.tar.zst\"",
	"https://example.test/new.tar.zst",
) == {
	text: "\"https://example.test/new.tar.zst\" \"https://example.test/new.tar.zst\" \"https://elsewhere.test/old.tar.zst\"",
	count: 2,
}

## An unmatched quote in a comment does not hide a following recognized reference.
expect ExamplesPackage.rewrite("# \"comment\napp { rr: platform \"../../platform/main.roc\" }", "release") == {
	text: "# \"comment\napp { rr: platform \"release\" }",
	count: 1,
}

## Ignore unrelated metadata entries and refuse a pathname in place of a bundle filename.
expect ExamplesPackage.default_bundle("[{\"name\":\"default\",\"artifact_file\":\"../bad.tar.zst\"},{\"name\":\"default\",\"artifact_file\":\"default.tar.zst\"}]")
	== Ok("default.tar.zst")

## Every rewritten app must have a recorded spec path.
expect ExamplesPackage.check_spec("{\"apps\":[{\"path\":\"examples/other/main.roc\"}]}", "spec.json", Set.empty().insert("examples/new/main.roc"))
	== Err("spec.json must list every packaged app exactly: unrecorded ['examples/new/main.roc'], not packaged ['examples/other/main.roc']")
