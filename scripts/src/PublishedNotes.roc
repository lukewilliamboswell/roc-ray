## Assemble the Markdown for both platform profiles and the shared release assets.
PublishedNotes := [].{
	Bundles : { default : Str, wayland : Str }
	BundleError : [InvalidBundleList, MissingBundle(Str)]

	## Select the same first usable platform artifact the publication job uses.
	read_bundles : Str -> Try(Bundles, BundleError)
	read_bundles = |json| {
		decoded : Try(List(BundleEntry), _)
		decoded = Json.parse(json)
		bundles = decoded ? |_| InvalidBundleList
		Ok({
			default: artifact(bundles, "default")?,
			wayland: artifact(bundles, "wayland")?,
		})
	}

	## Render the release-specific links and all three compiler identities.
	render : {
		editorial : Str,
		repo : Str,
		version : Str,
		bundles : Bundles,
		docs_url : Str,
		compilers : { nightly : Str, released : Str, scripts : Str },
	} -> Str
	render = |{ editorial, repo, version, bundles, docs_url, compilers }| {
		base = "https://github.com/${repo}/releases/download/${version}"
		default_url = "${base}/${bundles.default}"
		wayland_url = "${base}/${bundles.wayland}"
		examples_url = "${base}/roc-ray-examples-${version}.zip"
		manual_pdf = "${base}/roc-ray-${version}.pdf"
		docs_zip = "${base}/roc-ray-docs-${version}.zip"
		online = if (docs_url.is_empty()) [] else ["- [The documentation online](${docs_url}), for the current release"]
		lines = [
			editorial,
			"",
			"Built with Roc `${compilers.nightly}`. The packaged bundles and examples were verified with Roc `${compilers.nightly}` and Roc `${compilers.released}`. The release scripts ran on `roc-stable` `${compilers.scripts}`.",
			"",
			"## Bundles",
			"",
			"### Default bundle",
			"",
			"Use this bundle for macOS Intel, macOS Apple Silicon, Windows x64, and Linux x64 systems that can use the X11 raylib build.",
			"",
			"```roc",
			"platform \"${default_url}\"",
			"```",
			"",
			"### Wayland bundle",
			"",
			"Use this bundle on Linux x64 Wayland systems when you want the Wayland raylib build instead of the default X11/XWayland path.",
			"",
			"```roc",
			"platform \"${wayland_url}\"",
			"```",
			"",
			"## Examples",
			"",
			"A [zip of the examples](${examples_url}) that use this release is attached to every",
			"release; unzip it, then from its `roc-ray-examples-${version}` folder run",
			"`roc examples/<name>/main.roc`.",
			"",
			"## Docs",
			"",
		]
		closing = [
			"- This release's own copy: [the manual as a PDF](${manual_pdf}), and [the manual and the API",
			"  reference as a static site](${docs_zip}); unzip and open `index.html`",
			"",
		]
		Str.join_with(lines.concat(online).concat(closing), "\n")
	}
}

BundleRecord : { name : Str, artifact_file : Str }

BundleEntry := [Candidate(BundleRecord), Ignored].{
	parser_for : _
	parser_for = |encoding| |input| {
		parse_record = BundleRecord.parser_for(encoding)
		match parse_record(input) {
			Ok({ value, rest }) => Ok({ value: Candidate(value), rest })
			Err(_) => Json.skip_json_value(encoding, input).map_ok(|rest| { value: Ignored, rest })
		}
	}
}

artifact : List(BundleEntry), Str -> Try(Str, PublishedNotes.BundleError)
artifact = |bundles, name|
	match bundles.find_first(
		|bundle|
			match bundle {
				Candidate(record) => record.name == name and record.artifact_file.ends_with(".tar.zst") and !record.artifact_file.contains("/")
				Ignored => False
			},
	) {
		Ok(Candidate({ artifact_file, name: _ })) => Ok(artifact_file)
		_ => Err(MissingBundle(name))
	}

## The first usable file wins, and structured extra metadata is harmless.
expect PublishedNotes.read_bundles("[false,{\"name\":\"default\",\"artifact_file\":\"nested/no.tar.zst\"},{\"name\":\"default\",\"artifact_file\":\"one.tar.zst\",\"url\":\"https://example.test\"},{\"name\":\"default\",\"artifact_file\":\"two.tar.zst\"},{\"name\":\"wayland\",\"artifact_file\":\"wl.tar.zst\"}]")
	== Ok({ default: "one.tar.zst", wayland: "wl.tar.zst" })

## Missing variants and invalid top-level metadata get distinct errors.
expect [PublishedNotes.read_bundles("[]"), PublishedNotes.read_bundles("{}")] == [Err(MissingBundle("default")), Err(InvalidBundleList)]
