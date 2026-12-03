## Select the prior platform release across the paginated GitHub listing.
ReleaseLookup := [].{
	Error : [InvalidListing, MultipleDefaults, AmbiguousAssets, InvalidUrl(Str)]

	prior_default : Str -> Try(Str, Error)
	prior_default = |json| {
		decoded : Try(List(List(Release)), _)
		decoded = Json.parse(json)
		pages = decoded ? |_| InvalidListing
		latest = pages.fold(Err(NoRelease), |previous, page| page.fold(previous, choose))
		match latest {
			Ok(release) => default_url(release)
			Err(NoRelease) => Ok("")
		}
	}

	## Release inputs and discovered links use the same single-line HTTPS rule.
	require_url : Str -> Try(Str, Error)
	require_url = |url|
		if url.starts_with("https://") and url.ends_with(suffix) and !url.contains("\n") and !url.contains("\r") {
			Ok(url)
		} else {
			Err(InvalidUrl(url))
		}
}

suffix = ".tar.zst"

Asset : { name : Try(OptionalText, [Missing]), browser_download_url : Try(OptionalText, [Missing]) }

Release : {
	tag_name : Try(OptionalText, [Missing]),
	draft : Try(Bool, [Missing]),
	published_at : Try(OptionalText, [Missing]),
	body : Try(OptionalText, [Missing]),
	assets : Try(List(Asset), [Missing]),
}

OptionalText := [Text(Str), Other].{
	parser_for : _
	parser_for = |encoding| |input| {
		parse = Str.parser_for(encoding)
		match parse(input) {
			Ok({ value, rest }) => Ok({ value: Text(value), rest })
			Err(_) => Json.skip_json_value(encoding, input).map_ok(|rest| { value: Other, rest })
		}
	}
}

text : Try(OptionalText, [Missing]) -> Str
text = |value|
	match value {
		Ok(Text(content)) => content
		_ => ""
	}

choose : Try(Release, [NoRelease]), Release -> Try(Release, [NoRelease])
choose = |selected, incoming| {
	if incoming.draft == Ok(True) or !is_platform_tag(text(incoming.tag_name)) {
		return selected
	}
	match selected {
		Err(NoRelease) => Ok(incoming)
		Ok(previous) => {
			before = text(previous.published_at).to_utf8()
			after = text(incoming.published_at).to_utf8()
			if (later(after, before)) Ok(incoming) else selected
		}
	}
}

later : List(U8), List(U8) -> Bool
later = |incoming, previous|
	match (incoming, previous) {
		([], _) => False
		(_, []) => True
		([a, .. as tail_a], [b, .. as tail_b]) => if (a == b) later(tail_a, tail_b) else a > b
	}

is_platform_tag : Str -> Bool
is_platform_tag = |tag| {
	core = match tag.split_first("-") {
		Ok({ before, after }) if !after.is_empty() and after.to_utf8().all(prerelease_character) => before
		Ok(_) => return False
		Err(_) => tag
	}
	parts = core.split_on(".")
	parts.len() == 3 and parts.all(|part| !part.is_empty() and part.to_utf8().all(digit))
}

prerelease_character : U8 -> Bool
prerelease_character = |byte| digit(byte) or (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or byte == '.'

digit : U8 -> Bool
digit = |byte| byte >= '0' and byte <= '9'

default_url : Release -> Try(Str, ReleaseLookup.Error)
default_url = |release| {
	assets = (release.assets ?? []).keep_if(|asset| text(asset.name).ends_with(suffix))
	defaults = assets.keep_if(|asset| text(asset.name).starts_with("default-"))
	match defaults {
		[asset] => return ReleaseLookup.require_url(text(asset.browser_download_url))
		[] => {}
		_ => return Err(MultipleDefaults)
	}
	match notes_url(text(release.body)) {
		Ok(url) => return ReleaseLookup.require_url(url)
		Err(NoUrl) => {}
	}
	links = assets.map(|asset| text(asset.browser_download_url)).keep_if(|url| !url.is_empty())
	match links {
		[] => Ok("")
		[url] => ReleaseLookup.require_url(url)
		_ => Err(AmbiguousAssets)
	}
}

notes_url : Str -> Try(Str, [NoUrl])
notes_url = |notes| {
	heading = notes.split_first("### Default bundle") ? |_| NoUrl
	section = match heading.after.split_first("\n### ") {
		Ok({ before, .. }) => before
		Err(_) => heading.after
	}
	platform_url(section)
}

platform_url : Str -> Try(Str, [NoUrl])
platform_url = |section| {
	match section.split_first("platform") {
		Ok({ after, .. }) => {
			trimmed = after.trim_start()
			if trimmed != after and trimmed.starts_with("\"https://") {
				match trimmed.drop_prefix("\"").split_first("\"") {
					Ok({ before, .. }) if before.ends_with(suffix) => return Ok(before)
					_ => {}
				}
			}
			platform_url(after)
		}
		Err(_) => Err(NoUrl)
	}
}

## Platform versions admit prereleases and exclude dependency publication tags.
expect ["0.14.0", "0.14.0-RC.1", "deps-macos-interfaces-0.14.0", "0.14", "0.14.0-RC-1", "0.14.0-"].map(is_platform_tag)
	== [True, True, False, False, False, False]

## Preserve the section boundary and repeated words inside a valid URL.
expect notes_url("### Default bundle\nplatform\t\"https://host/platform/example.tar.zst\"\n### Other\nplatform \"https://other.tar.zst\"")
	== Ok("https://host/platform/example.tar.zst")

## A URL embedded under a different heading cannot stand in for the default.
expect notes_url("### Default bundle\nNone\n### Wayland bundle\nplatform \"https://other.tar.zst\"") == Err(NoUrl)

## The release listing keeps publication order across pages and ignores drafts.
expect ReleaseLookup.prior_default("[[{\"tag_name\":\"1.0.0\",\"published_at\":null}],[{\"tag_name\":\"2.0.0\",\"draft\":true,\"published_at\":\"2027\"},{\"tag_name\":\"1.0.1-RC\",\"published_at\":\"2026\",\"assets\":[{\"name\":\"default-a.tar.zst\",\"browser_download_url\":\"https://here/a.tar.zst\"}]}]]")
	== Ok("https://here/a.tar.zst")

## Multiple named default bundles are rejected, regardless of release notes.
expect ReleaseLookup.prior_default("[[{\"tag_name\":\"0.1.0\",\"assets\":[{\"name\":\"default-a.tar.zst\"},{\"name\":\"default-b.tar.zst\"}]}]]")
	== Err(MultipleDefaults)

## Empty and malformed listings have different outcomes.
expect [ReleaseLookup.prior_default("[]"), ReleaseLookup.prior_default("{}"), ReleaseLookup.require_url("https://line\rbreak.tar.zst")]
	== [Ok(""), Err(InvalidListing), Err(InvalidUrl("https://line\rbreak.tar.zst"))]

## Prefixed Default assets take precedence over other profiles.
expect {
	assets = [
		{ name: "wayland-a.tar.zst", browser_download_url: "https://here/wayland-a.tar.zst" },
		{ name: "default-a.tar.zst", browser_download_url: "https://here/default-a.tar.zst" },
	]
	ReleaseLookup.prior_default(Json.to_str([[{ tag_name: "1.0.0", assets }]]).concat("\n")) == Ok("https://here/default-a.tar.zst")
}

## Older releases can declare the default in the dedicated notes section.
expect {
	body = "### Default bundle\napp [main!] { pf: platform \"https://here/first.tar.zst\" }\n### Wayland bundle\n"
	ReleaseLookup.prior_default(Json.to_str([[{ tag_name: "0.9.0", body }]])) == Ok("https://here/first.tar.zst")
}

## When no platform release exists there is no previous Default bundle.
expect {
	listing = [[{ tag_name: "types-0.9.0" }, { tag_name: "deps-macos-interfaces-1-20260923.1" }]]
	ReleaseLookup.prior_default(Json.to_str(listing)) == Ok("")
}
