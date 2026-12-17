#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Env
import cli.IOErr
import cli.OsStr
import cli.Path
import src/Pins
import src/PublishedNotes
import src/Run
import src/ScriptLocation

usage = "usage: scripts/make_release_notes.roc --release-bundles FILE --output-file FILE --roc-release-version VERSION [--release-version TAG] [--notes-dir DIR] [--docs-url URL] [--roc-version TAG] [--roc-stable-version TAG]"

Options : {
	bundles : Str,
	output : Str,
	released : Str,
	version : Str,
	notes_dir : Str,
	docs_url : Str,
	nightly : Str,
	stable : Str,
}

ParseError : [Usage, UnknownOption(Str), MissingValue(Str), MissingOption(Str)]

Failure : [
	MissingVersion,
	MissingRepository,
	UnreadableEnv(Str),
	InvalidBundles(PublishedNotes.BundleError),
	PathFailure({ path : Path, cause : IOErr }),
	CompetingNotes({ adoc : Path, markdown : Path }),
	NotesNotFile(Path),
	EmptyNotes(Path),
	ConverterLocationUnavailable,
	ConverterFailed(Run.Error),
	CompilerVersionUnavailable,
	EmptyCompilerVersion,
	StableVersionUnavailable,
]

## Assemble one release body from the two built profile names and authored notes.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments|
	match parse(arguments.map(OsStr.display)) {
		Err(Usage) => Run.say!(usage).map_err(|_| Exit(1))
		Err(error) => Run.fail!({ message: "${usage}\nerror: ${describe_parse(error)}", code: 2 })
		Ok(options) =>
			match make!(options) {
				Ok({}) => Ok({})
				Err(error) => Run.fail!({ message: "error: ${describe(error)}", code: 1 })
			}
	}

parse : List(Str) -> Try(Options, ParseError)
parse = |arguments| {
	values = read_options(arguments, Dict.empty())?
	Ok({
		bundles: values.get("--release-bundles").map_err(|_| MissingOption("--release-bundles"))?,
		output: values.get("--output-file").map_err(|_| MissingOption("--output-file"))?,
		released: values.get("--roc-release-version").map_err(|_| MissingOption("--roc-release-version"))?,
		version: values.get("--release-version") ?? "",
		notes_dir: values.get("--notes-dir") ?? "docs/releases",
		docs_url: values.get("--docs-url") ?? "",
		nightly: values.get("--roc-version") ?? "",
		stable: values.get("--roc-stable-version") ?? "",
	})
}

read_options : List(Str), Dict(Str, Str) -> Try(Dict(Str, Str), ParseError)
read_options = |arguments, values|
	match arguments {
		[] => Ok(values)
		["-h", ..] | ["--help", ..] => Err(Usage)
		[argument, .. as rest] =>
			match argument.split_first("=") {
				Ok({ before, after }) if is_option(before) => read_options(rest, values.insert(before, after))
				_ =>
					if !is_option(argument) {
						Err(UnknownOption(argument))
					} else {
						match rest {
							[value, .. as remaining] if !value.starts_with("--") => read_options(remaining, values.insert(argument, value))
							_ => Err(MissingValue(argument))
						}
					}
			}
	}

is_option : Str -> Bool
is_option = |name|
	["--release-bundles", "--output-file", "--roc-release-version", "--release-version", "--notes-dir", "--docs-url", "--roc-version", "--roc-stable-version"].contains(name)

make! : Options => Try({}, Failure)
make! = |options| {
	version = selected!({ provided: options.version, env: "RELEASE_VERSION" })?
	if version.is_empty() {
		return Err(MissingVersion)
	}
	repo = selected!({ provided: "", env: "GITHUB_REPOSITORY" })?
	if repo.is_empty() {
		return Err(MissingRepository)
	}
	manifest = Path.read_utf8!(Path.utf8(options.bundles)) ? path_failure
	bundles = PublishedNotes.read_bundles(manifest).map_err(|cause| InvalidBundles(cause))?
	editorial = read_editorial!({ directory: Path.utf8(options.notes_dir), version })?
	nightly = nightly_version!(options.nightly.trim())?
	stable = stable_version!(options.stable.trim())?
	docs_url = selected!({ provided: options.docs_url, env: "DOCS_URL" })?
	output = Path.utf8(options.output)
	parent = output.parent() ?? Path.utf8(".")
	parent.create_all!() ? path_failure
	output.write_utf8!(
		PublishedNotes.render({
			editorial,
			repo,
			version,
			bundles,
			docs_url,
			compilers: { nightly, released: options.released, scripts: stable },
		}),
	) ? path_failure
	Ok({})
}

selected! : { provided : Str, env : Str } => Try(Str, Failure)
selected! = |{ provided, env }| {
	if !provided.is_empty() {
		return Ok(provided)
	}
	match Env.var_str!(OsStr.from_str(env)) {
		Ok(value) => Ok(value)
		Err(VarNotFound(_)) => Ok("")
		Err(_) => Err(UnreadableEnv(env))
	}
}

exists! : Path => Try(Bool, Failure)
exists! = |path|
	match path.canonicalize!() {
		Ok(_) => Ok(True)
		Err(PathErr(NotFound, _)) => Ok(False)
		Err(error) => Err(path_failure(error))
	}

read_editorial! : { directory : Path, version : Str } => Try(Str, Failure)
read_editorial! = |{ directory, version }| {
	adoc = directory.join("${version}.adoc")
	markdown = directory.join("${version}.md")
	uses_adoc = exists!(adoc)?
	uses_markdown = exists!(markdown)?
	if uses_adoc and uses_markdown {
		return Err(CompetingNotes({ adoc, markdown }))
	}
	if !uses_adoc and !uses_markdown {
		return Ok("Release ${version}.")
	}
	chosen = if (uses_adoc) adoc else markdown
	resolved = chosen.canonicalize!() ? path_failure
	if !(resolved.is_file!() ? path_failure) {
		return Err(NotesNotFile(chosen))
	}
	source = (chosen.read_utf8!() ? path_failure).trim()
	if source.is_empty() {
		return Err(EmptyNotes(chosen))
	}
	if uses_adoc {
		script_dir = ScriptLocation.directory!("make_release_notes.roc") ? |_| ConverterLocationUnavailable
		converter = script_dir.join("release_notes_markdown.roc")
		output = Run.capture!({ program: "roc-stable", args: [converter.display(), chosen.display()] }) ? ConverterFailed
		Ok(output.trim())
	} else {
		Ok(source)
	}
}

nightly_version! : Str => Try(Str, Failure)
nightly_version! = |provided| {
	if !provided.is_empty() {
		return Ok(provided)
	}
	output = Run.capture!({ program: "roc", args: ["version"] }) ? |_| CompilerVersionUnavailable
	observed = output.trim()
	if observed.is_empty() {
		Err(EmptyCompilerVersion)
	} else {
		Ok(observed.drop_prefix("Roc compiler version "))
	}
}

stable_version! : Str => Try(Str, Failure)
stable_version! = |provided| {
	if !provided.is_empty() {
		return Ok(provided)
	}
	# This script runs on roc-stable, so the compiler on PATH under that name
	# is the one Blueprint.lock supplies to every script.
	output = Run.capture!({ program: "roc-stable", args: ["version"] }) ? |_| StableVersionUnavailable
	observed = output.trim()
	if observed.is_empty() {
		Err(StableVersionUnavailable)
	} else {
		Ok(observed.drop_prefix("Roc compiler version "))
	}
}

path_failure : [PathErr(IOErr, Path)] -> Failure
path_failure = |PathErr(cause, path)| PathFailure({ path, cause })

describe_parse : ParseError -> Str
describe_parse = |error|
	match error {
		Usage => usage
		UnknownOption(name) => "unrecognized argument: ${name}"
		MissingValue(name) => "${name} needs a value"
		MissingOption(name) => "${name} is required"
	}

describe : Failure -> Str
describe = |error|
	match error {
		MissingVersion => "release version is required"
		MissingRepository => "GITHUB_REPOSITORY is required"
		UnreadableEnv(name) => "${name} must contain UTF-8 text"
		InvalidBundles(InvalidBundleList) => "release bundle metadata must be a list"
		InvalidBundles(MissingBundle(name)) => "release bundle metadata is missing '${name}' bundle"
		PathFailure({ path, cause }) => "${path.display()}: ${cause.to_str()}"
		CompetingNotes({ adoc, markdown }) => "release notes exist as both ${adoc.display()} and ${markdown.display()}; keep one"
		NotesNotFile(path) => "release notes path is not a file: ${path.display()}"
		EmptyNotes(path) => "release notes are empty: ${path.display()}"
		ConverterLocationUnavailable => "could not locate the release-notes converter"
		ConverterFailed(cause) => Run.describe(cause)
		CompilerVersionUnavailable => "--roc-version is required when `roc version` cannot run"
		EmptyCompilerVersion => "`roc version` printed nothing"
		StableVersionUnavailable => "roc-stable version did not report a version; run this script in a Blueprint environment that fetches roc-stable"
	}

## Release format defaults come from the former publication command.
expect parse(["--release-bundles=meta.json", "--output-file", "notes.md", "--roc-release-version", "0.1.0"])
	== Ok({ bundles: "meta.json", output: "notes.md", released: "0.1.0", version: "", notes_dir: "docs/releases", docs_url: "", nightly: "", stable: "" })

## The output destination is required.
expect parse(["--release-bundles", "meta.json"]) == Err(MissingOption("--output-file"))
