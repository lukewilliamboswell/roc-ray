## Source rewrites and compiler policy for the published bundle artifact check.
import RocOptions

BundleArtifact := [].{
	RewriteError : [MissingReference, UnsupportedReference, AmbiguousReference, InvalidHeader, InvalidArtifactReference]

	## Replace only the quoted value in the leading app's platform dependency.
	rewrite : { source : Str, url : Str } -> Try(Str, RewriteError)
	rewrite = |{ source, url }| {
		bytes = source.to_utf8()
		{ start, end } = platform_span(bytes)?
		reference = text_between(bytes, start, end)
		if reference != local_reference and !is_release_reference(reference) {
			return Err(UnsupportedReference)
		}
		if ["\"", "\\", "\r", "\n", "$".concat("{")].any(|token| url.contains(token)) {
			return Err(InvalidArtifactReference)
		}
		prefix = text_between(bytes, 0, start)
		suffix = text_between(bytes, end, bytes.len())
		Ok("${prefix}${url}${suffix}")
	}

	describe_rewrite : RewriteError -> Str
	describe_rewrite = |error| match error {
		MissingReference => "app header has no platform dependency"
		UnsupportedReference => "app header uses an unsupported platform reference"
		AmbiguousReference => "app header has more than one platform dependency"
		InvalidHeader => "could not read the leading app header"
		InvalidArtifactReference => "artifact URL cannot be written as a quoted platform reference"
	}

	## Build from the staged app directory and keep workarounds scoped to the
	## original example selected by the ordinary release compiler.
	build_args : { optimize : Str, plan : RocOptions.Plan, version : Str } -> List(Str)
	build_args = |{ optimize, plan, version }|
		["build", "--opt=${optimize}"]
			.concat(RocOptions.args(plan, version))
			.concat(["main.roc", "--max-transitive-mb=512"])
}

Span : { start : U64, end : U64 }

platform_span : List(U8) -> Try(Span, BundleArtifact.RewriteError)
platform_span = |bytes| {
	start = skip_trivia(bytes, 0)
	end = word_end(bytes, start)
	if text_between(bytes, start, end) != "app" {
		return Err(InvalidHeader)
	}
	exports = skip_trivia(bytes, end)
	if byte_at(bytes, exports) != '[' {
		return Err(InvalidHeader)
	}
	fields = skip_trivia(bytes, exports_end(bytes, exports + 1)?)
	if byte_at(bytes, fields) != '{' {
		return Err(InvalidHeader)
	}
	find_platform(bytes, fields + 1, Err(MissingReference))
}

exports_end : List(U8), U64 -> Try(U64, BundleArtifact.RewriteError)
exports_end = |bytes, position| {
	start = skip_trivia(bytes, position)
	match byte_at(bytes, start) {
		']' => Ok(start + 1)
		',' => exports_end(bytes, start + 1)
		_ => {
			end = word_end(bytes, start)
			if end == start {
				Err(InvalidHeader)
			} else {
				exports_end(bytes, end)
			}
		}
	}
}

find_platform : List(U8), U64, Try(Span, BundleArtifact.RewriteError) -> Try(Span, BundleArtifact.RewriteError)
find_platform = |bytes, position, found| {
	start = skip_trivia(bytes, position)
	if byte_at(bytes, start) == '}' {
		return found
	}
	alias_end = word_end(bytes, start)
	colon = skip_trivia(bytes, alias_end)
	if alias_end == start or byte_at(bytes, colon) != ':' {
		return Err(InvalidHeader)
	}
	value = skip_trivia(bytes, colon + 1)
	kind_end = word_end(bytes, value)
	is_platform = text_between(bytes, value, kind_end) == "platform"
	quote = if (is_platform) skip_trivia(bytes, kind_end) else value
	if byte_at(bytes, quote) != '"' {
		return Err(InvalidHeader)
	}
	end = quote_end(bytes, quote + 1)?
	reference =
		if is_platform {
			if found.is_ok() {
				return Err(AmbiguousReference)
			}
			Ok({ start: quote + 1, end })
		} else {
			found
		}
	next = skip_trivia(bytes, end + 1)
	match byte_at(bytes, next) {
		',' => find_platform(bytes, next + 1, reference)
		'}' => reference
		_ => Err(InvalidHeader)
	}
}

quote_end : List(U8), U64 -> Try(U64, BundleArtifact.RewriteError)
quote_end = |bytes, start| {
	var $position = start
	while $position < bytes.len() {
		match byte_at(bytes, $position) {
			'"' => return Ok($position)
			'\r' | '\n' => return Err(InvalidHeader)
			'\\' => {
				$position = $position + 2
			}
			_ => {
				$position = $position + 1
			}
		}
	}
	Err(InvalidHeader)
}

skip_trivia : List(U8), U64 -> U64
skip_trivia = |bytes, start| {
	var $position = start
	var $comment = Bool.False
	while $position < bytes.len() {
		match byte_at(bytes, $position) {
			'\r' | '\n' => {
				$comment = Bool.False
			}
			'#' => {
				$comment = Bool.True
			}
			' ' | '\t' => {}
			_ if $comment => {}
			_ => return $position
		}
		$position = $position + 1
	}
	$position
}

word_end : List(U8), U64 -> U64
word_end = |bytes, start| {
	var $position = start
	while $position < bytes.len() and is_word_byte(byte_at(bytes, $position)) {
		$position = $position + 1
	}
	$position
}

is_word_byte : U8 -> Bool
is_word_byte = |byte|
	(byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or
		(byte >= '0' and byte <= '9') or byte == '_' or byte == '!' or byte >= 128

byte_at : List(U8), U64 -> U8
byte_at = |bytes, position| bytes.get(position) ?? 0

text_between : List(U8), U64, U64 -> Str
text_between = |bytes, start, end| Str.from_utf8_lossy(bytes.drop_first(start).take_first(end - start))

local_reference = "../../platform/main.roc"

release_reference_prefix = "https://github.com/lukewilliamboswell/roc-ray/releases/download/"

is_release_reference : Str -> Bool
is_release_reference = |text|
	text.starts_with(release_reference_prefix)
		and text.ends_with(".tar.zst")
		and text != "${release_reference_prefix}.tar.zst"

## Leading and inline comments, other dependencies, and the body keep their bytes.
expect {
	source = "# pretend { rr: platform \"${local_reference}\" }\r\napp [main!] {\r\n\t# rr: platform \"other\"\r\n\trr: platform \"${local_reference}\", # } decoy\r\n\thttp: \"https://example.test/other.tar.zst\",\r\n}\r\nother = \"${local_reference}\"\n"
	expected = "# pretend { rr: platform \"${local_reference}\" }\r\napp [main!] {\r\n\t# rr: platform \"other\"\r\n\trr: platform \"http://localhost/bundle.tar.zst\", # } decoy\r\n\thttp: \"https://example.test/other.tar.zst\",\r\n}\r\nother = \"${local_reference}\"\n"
	BundleArtifact.rewrite({ source, url: "http://localhost/bundle.tar.zst" }) == Ok(expected)
}

## The official release form in an inline header wins over local-looking decoys.
expect {
	source = "# default \"${local_reference}\"\napp [main!] { rr: platform \"${release_reference_prefix}0.14/a.tar.zst\" }\nbody = \"${local_reference}\""
	expected = "# default \"${local_reference}\"\napp [main!] { rr: platform \"http://localhost/bundle.tar.zst\" }\nbody = \"${local_reference}\""
	BundleArtifact.rewrite({ source, url: "http://localhost/bundle.tar.zst" }) == Ok(expected)
}

## Strings and comments cannot supply or hide an unrecognized platform declaration.
expect {
	sources = [
		"app [] { rr: platform \"https://example.test/x.tar.zst\" }\nbody = \"${local_reference}\"",
		"app [] { rr: platform \"../../platform/main-wayland.roc\" }",
		"app [] { # rr: platform \"${local_reference}\"\n}\nbody = \"${local_reference}\"",
		"app [] { rr: platform \"${local_reference}\", extra: platform \"https://example.test/x.tar.zst\" }",
		"app [] { rr: platform \"${local_reference}",
	]
	sources.map(|source| BundleArtifact.rewrite({ source, url: "http://localhost/bundle.tar.zst" }))
		== [Err(UnsupportedReference), Err(UnsupportedReference), Err(MissingReference), Err(AmbiguousReference), Err(InvalidHeader)]
}

## An artifact filename cannot introduce a second token into the header.
expect BundleArtifact.rewrite({
	source: "app [] { rr: platform \"${local_reference}\" }",
	url: "http://localhost/invalid\".tar.zst",
}) == Err(InvalidArtifactReference)

## Top Down specializes only for the policy's compiler and keeps argv order.
expect {
	settings = { optimize: "speed", plan: CheckVersion(TopDownBuild), version: "Roc compiler version 0.1.0" }
	BundleArtifact.build_args(settings) == ["build", "--opt=speed", "--specialize=yes", "main.roc", "--max-transitive-mb=512"]
}

## Other examples do not add a special compiler flag.
expect BundleArtifact.build_args({ optimize: "dev", plan: UseDefaults, version: "" })
	== ["build", "--opt=dev", "main.roc", "--max-transitive-mb=512"]
