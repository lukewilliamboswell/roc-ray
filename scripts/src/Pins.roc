## Pure parts of `scripts/check_no_pins.roc`: which compiler a Roc file names,
## read from its text without running one.
##
## The platform, its examples and its tests name no compiler; they are checked
## with the latest nightly. Only the scripts under `scripts/` are written for
## one compiler, `roc-stable`, which `Blueprint.roc` fetches.
Pins := [].{

	Problem : [
		RetiredPinFile(Str),
		WrongScriptCompiler({ path : Str, actual : Str, expected : Str }),
		MalformedScriptPin(Str),
		MissingStableShebang(Str),
		PinOutsideScripts(Str),
	]

	Source : [Contents(Str), RetiredFile]

	problems : { path : Str, source : Source, stable : Str } -> List(Problem)
	problems = |{ path, source, stable }|
		match source {
			RetiredFile => [RetiredPinFile(path)]
			Contents(text) =>
				if may_pin(path) {
					pin = match roc_pin(text) {
						Ok(tag) if tag != stable => [WrongScriptCompiler({ path, actual: tag, expected: stable })]
						Err(MalformedPin) => [MalformedScriptPin(path)]
						_ => []
					}
					if is_script(path) and !has_stable_shebang(text) {
						pin.append(MissingStableShebang(path))
					} else {
						pin
					}
				} else {
					match roc_pin(text) {
						Err(NoPin) => []
						_ => [PinOutsideScripts(path)]
					}
				}
		}

	describe : Problem -> Str
	describe = |problem|
		match problem {
			RetiredPinFile(path) => "${path} needs to be removed. The platform and its applications use the latest nightly."
			WrongScriptCompiler({ path, actual, expected }) => "${path} names roc \"${actual}\", but Blueprint.roc runs scripts on roc-stable ${expected}"
			MalformedScriptPin(path) => "${path} must use one quoted compiler identifier in its roc header field"
			MissingStableShebang(path) => "${path} must start with #!/usr/bin/env roc-stable"
			PinOutsideScripts(path) => "remove the roc header field from ${path}. Only scripts/ may name a compiler."
		}

	header_kind : Str -> Try([App, Package, Platform], [NoHeader])
	header_kind = |source|
		match source.split_on("\n").map(Str.trim).drop_if(|line| is_comment(line) or line.is_empty()) {
			[line, ..] =>
				if line.starts_with("app ") or line.starts_with("app[") {
					Ok(App)
				} else if line.starts_with("package ") or line.starts_with("package[") {
					Ok(Package)
				} else if line.starts_with("platform ") {
					Ok(Platform)
				} else {
					Err(NoHeader)
				}
			[] => Err(NoHeader)
		}

	## The numbered version or nightly tag fetched as `roc-stable`.
	stable_tag : Str -> Try(Str, [NoStableCompiler])
	stable_tag = |blueprint| {
		active = Str.join_with(blueprint.split_on("\n").drop_if(is_comment), "\n")
		binding = match active.split_on("Fetch(\"roc-stable\", ") {
			[_, argument] => argument
			_ => return Err(NoStableCompiler)
		}
		body = match binding {
			_ if binding.starts_with("Recipes.roc_release(\"") => binding.drop_prefix("Recipes.roc_release(\"")
			_ if binding.starts_with("Recipes.roc_nightly(\"") => binding.drop_prefix("Recipes.roc_nightly(\"")
			_ => return Err(NoStableCompiler)
		}
		match body.split_first("\"))") {
			Ok({ before, .. }) if !before.is_empty() and !before.contains("\"") => Ok(before)
			_ => Err(NoStableCompiler)
		}
	}

	## The release named by the `roc` field of a file's header: the braces of
	## an `app` or `package` header, or the `packages` braces of a `platform`
	## header. A file with no such field, or with no header, names none.
	roc_pin : Str -> Try(Str, [NoPin, MalformedPin])
	roc_pin = |source| {
		fields = header_fields(source) ? |_| NoPin
		match fields.keep_if(|field| field.name == "roc") {
			[] => Err(NoPin)
			[field] =>
				match quoted(field.value) {
					Ok(tag) => Ok(tag)
					Err(NotQuoted) => Err(MalformedPin)
				}
			_ => Err(MalformedPin)
		}
	}

	## Whether a repository path is one the floating-nightly model retires:
	## a `.roc-version` file anywhere, or the old pin updater's settings.
	is_retired_pin_file : Str -> Bool
	is_retired_pin_file = |path|
		path == ".roc-version" or path.ends_with("/.roc-version") or path == ".github/roc-nightly.json"

	## Whether a repository path is a script that `roc-stable` runs: a `.roc`
	## file directly inside `scripts/`. Modules under `scripts/src/` are not.
	is_script : Str -> Bool
	is_script = |path|
		if path.starts_with("scripts/") and path.ends_with(".roc") {
			!Str.drop_prefix(path, "scripts/").contains("/")
		} else {
			Bool.False
		}

	## Whether a repository path may carry a `roc` field at all.
	may_pin : Str -> Bool
	may_pin = |path| path.starts_with("scripts/")

	## Whether a script's first line runs it with `roc-stable`.
	has_stable_shebang : Str -> Bool
	has_stable_shebang = |source|
		match Str.split_first(source, "\n") {
			Ok({ before, .. }) => before.trim() == shebang
			Err(_) => source.trim() == shebang
		}
}

shebang : Str
shebang = "#!/usr/bin/env roc-stable"

Field : { name : Str, value : Str }

# Read only the header braces and never consult a Roc value.
header_fields : Str -> Try(List(Field), [NoHeader])
header_fields = |source| {
	kind = Pins.header_kind(source)?
	marker = match kind {
		App | Package => "{"
		Platform => "packages {"
	}
	body = Str.join_with(source.split_on("\n").drop_if(is_comment), "\n")
	{ after, .. } = Str.split_first(body, marker) ? |_| NoHeader
	{ before, .. } = Str.split_first(after, "}") ? |_| NoHeader
	Ok(
		before.split_on(",")
			.keep_oks(|field| Str.split_first(field, ":"))
			.map(|{ before: name, after: value }| { name: name.trim(), value: value.trim() }),
	)
}

is_comment : Str -> Bool
is_comment = |line| line.trim().starts_with("#")

# The text between a value's only pair of double quotes.
quoted : Str -> Try(Str, [NotQuoted])
quoted = |value|
	match Str.split_on(value.trim(), "\"") {
		["", text, ""] => Ok(text)
		_ => Err(NotQuoted)
	}

script : Str
script =
	\\#!/usr/bin/env roc-stable
	\\app [main!] {
	\\	cli: platform "https://example.com/cli.tar.zst",
	\\	roc: "nightly-2026-10-23-18478ff",
	\\}
	\\
	\\main! = |_| { roc: "not a header" }

example : Str
example =
	\\app [Model, program] { rr: platform "../../platform/main.roc" }
	\\
	\\program = { roc: "not a header" }

platform_header : Str
platform_header =
	\\## The platform.
	\\## app [Model, program] { roc: "nightly-2026-01-01-0000000" }
	\\platform ""
	\\	requires {
	\\		[Model : model] for program : App.Program(model)
	\\	}
	\\	exposes [App]
	\\	packages {
	\\		http: "https://example.com/http.tar.zst",
	\\		roc: "nightly-2026-10-23-18478ff",
	\\	}
	\\	provides { init!: "init" }

## The Blueprint tools list supplies the nightly tag.
expect Pins.stable_tag("\t\tPrograms([Fetch(\"roc-stable\", Recipes.roc_nightly(\"nightly-2026-10-23-18478ff\"))]),\n") == Ok("nightly-2026-10-23-18478ff")

## A comment about roc-stable supplies no recipe.
expect Pins.stable_tag("# `roc-stable` is fetched below\n") == Err(NoStableCompiler)

## An empty recipe tag is missing.
expect Pins.stable_tag("Fetch(\"roc-stable\", Recipes.roc_nightly(\"\"))") == Err(NoStableCompiler)

## A numbered release supplies the version expected in script headers.
expect Pins.stable_tag("Programs([Fetch(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))])") == Ok("0.1.0")

## A commented recipe cannot supply a pin or override the active one.
expect {
	comment = " # Fetch(\"roc-stable\", Recipes.roc_nightly(\"old\"))\n"
	numbered = "Fetch(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))"
	[Pins.stable_tag(comment), Pins.stable_tag(comment.concat(numbered))] == [Err(NoStableCompiler), Ok("0.1.0")]
}

## Each repo has one script compiler binding, with a complete literal recipe.
expect {
	numbered = "Fetch(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))"
	nightly = "Fetch(\"roc-stable\", Recipes.roc_nightly(\"nightly-2026-11-24-ff5e544\"))"
	[Pins.stable_tag(numbered.concat("\n").concat(nightly)), Pins.stable_tag("Fetch(\"roc-stable\", Recipes.roc_release(\"0.1.0\"")] == [Err(NoStableCompiler), Err(NoStableCompiler)]
}

## The script header names its nightly compiler.
expect Pins.roc_pin(script) == Ok("nightly-2026-10-23-18478ff")

## A roc field in an app body does not count as a pin.
expect Pins.roc_pin(example) == Err(NoPin)

## A roc field can be the first header field.
expect Pins.roc_pin("app [Model, program] { roc: \"nightly-1\", rr: platform \"../../platform/main.roc\" }\n") == Ok("nightly-1")

## A similarly named field does not match roc.
expect Pins.roc_pin("app [main!] { heroc: \"nightly-1\" }\n") == Err(NoPin)

## Duplicate roc fields are malformed.
expect Pins.roc_pin("app [main!] { roc: \"a\", roc: \"b\" }\n") == Err(MalformedPin)

## An unquoted roc field is malformed.
expect Pins.roc_pin("app [main!] { roc: nightly }\n") == Err(MalformedPin)

## Only the platform packages braces can supply a pin.
expect Pins.roc_pin(platform_header) == Ok("nightly-2026-10-23-18478ff")

## A platform can omit the compiler in its packages.
expect Pins.roc_pin(Str.replace_each(platform_header, "\t\troc: \"nightly-2026-10-23-18478ff\",\n", "")) == Err(NoPin)

## A package header can also contain a pin.
expect Pins.roc_pin("package [Pins] {\n\troc: \"nightly-1\",\n}\n") == Ok("nightly-1")

## A module body cannot supply a compiler pin.
expect Pins.roc_pin("## A module.\nPins := [].{\n\tx = { roc: \"nightly-1\" }\n}\n") == Err(NoPin)

## Both root and nested version files are retired.
expect [".roc-version", "examples/x/.roc-version"].map(Pins.is_retired_pin_file) == [Bool.True, Bool.True]

## The old nightly configuration is retired.
expect Pins.is_retired_pin_file(".github/roc-nightly.json")

## A document about Roc versions is permitted.
expect !Pins.is_retired_pin_file("docs/roc-version.adoc")

## A directly runnable script is a script.
expect Pins.is_script("scripts/check_no_pins.roc")

## Modules, platform sources and Python helpers are not scripts.
expect ["scripts/src/Pins.roc", "platform/main.roc", "scripts/all_tests.py"].map(Pins.is_script) == [Bool.False, Bool.False, Bool.False]

## Only Roc sources within scripts may name a compiler.
expect ["scripts/check_glue.roc", "tests/asset_store_compile.roc"].map(Pins.may_pin) == [Bool.True, Bool.False]

## The script fixture begins with the stable shebang.
expect Pins.has_stable_shebang(script)

## The nightly executable name cannot be used as a script shebang.
expect !Pins.has_stable_shebang("#!/usr/bin/env roc\napp [main!] {}\n")

## An application without a shebang is not a maintenance script.
expect !Pins.has_stable_shebang(example)

## The first significant line identifies the three supported header kinds.
expect [example, "package [Pins] {}", platform_header].map(Pins.header_kind) == [Ok(App), Ok(Package), Ok(Platform)]

## An ordinary module is not an app, package, or platform.
expect Pins.header_kind("Pins := [].{}") == Err(NoHeader)

## A retired pin file is rejected without reading its content.
expect Pins.problems({ path: ".roc-version", source: RetiredFile, stable: "stable" }) == [RetiredPinFile(".roc-version")]

## A script with the expected tag and shebang passes.
expect Pins.problems({ path: "scripts/check.roc", source: Contents(script), stable: "nightly-2026-10-23-18478ff" }) == []

## A conflicting script compiler retains both the actual and expected tags.
expect Pins.problems({ path: "scripts/check.roc", source: Contents(script), stable: "different" })
	== [WrongScriptCompiler({ path: "scripts/check.roc", actual: "nightly-2026-10-23-18478ff", expected: "different" })]

## A malformed script pin and missing shebang are both reported.
expect Pins.problems({ path: "scripts/check.roc", source: Contents("app [main!] { roc: nightly }"), stable: "stable" })
	== [MalformedScriptPin("scripts/check.roc"), MissingStableShebang("scripts/check.roc")]

## Helper modules require no shebang.
expect Pins.problems({ path: "scripts/src/Pins.roc", source: Contents("Pins := [].{}"), stable: "stable" }) == []

## An unpinned example passes.
expect Pins.problems({ path: "examples/main.roc", source: Contents(example), stable: "stable" }) == []

## A pin and a malformed pin are both forbidden in an example header.
expect [script, "app [main!] { roc: nightly }"].map(|text| Pins.problems({ path: "examples/main.roc", source: Contents(text), stable: "stable" }))
	== [[PinOutsideScripts("examples/main.roc")], [PinOutsideScripts("examples/main.roc")]]

## A script with the correct shebang does not need a roc header field.
expect Pins.problems({ path: "scripts/check.roc", source: Contents("#!/usr/bin/env roc-stable\napp [main!] {}"), stable: "stable" }) == []

## A script can supply the expected compiler and still fail its shebang check.
expect Pins.problems({
	path: "scripts/check.roc",
	source: Contents("app [main!] { roc: \"stable\" }"),
	stable: "stable",
}) == [MissingStableShebang("scripts/check.roc")]

## Every kind of pin failure renders with the affected path.
expect [
	RetiredPinFile(".roc-version"),
	WrongScriptCompiler({ path: "scripts/a.roc", actual: "old", expected: "current" }),
	MalformedScriptPin("scripts/b.roc"),
	MissingStableShebang("scripts/c.roc"),
	PinOutsideScripts("examples/d.roc"),
].map(Pins.describe) == [
	".roc-version needs to be removed. The platform and its applications use the latest nightly.",
	"scripts/a.roc names roc \"old\", but Blueprint.roc runs scripts on roc-stable current",
	"scripts/b.roc must use one quoted compiler identifier in its roc header field",
	"scripts/c.roc must start with #!/usr/bin/env roc-stable",
	"remove the roc header field from examples/d.roc. Only scripts/ may name a compiler.",
]
