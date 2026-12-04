#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.Env
import cli.File
import cli.OsStr
import cli.Path
import src/DependencyCache
import src/DependencyTar
import src/LinkInputManifest
import src/LinkInputSource
import src/Run

Options : { tree : Try(Path, [Default]), output : Try(Path, [Missing]) }

ProfileInput : { root : Path, tree : Path, output : Path, fingerprint : Str }

## Compose the complete candidate for the trusted linker-input publisher.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	usage = "usage: scripts/link_input_release.roc [--tree DIRECTORY] --output DIRECTORY"
	match parse(args.map(OsStr.display), { tree: Err(Default), output: Err(Missing) }) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(message)) => Run.fail!({ message: "${usage}\n${message}", code: 2 })
		Ok(options) =>
			match compose!(options) {
				Ok(lines) => Run.say!(Str.join_with(lines, "\n")).map_err(|_| Exit(1))
				Err(message) => Run.fail!({ message, code: 1 })
			}
	}
}

parse : List(Str), Options -> Try(Options, [Help, Invalid(Str)])
parse = |args, options|
	match args {
		[] => options.output.map_ok(|_| options).map_err(|_| Invalid("--output is required"))
		["--help", ..] | ["-h", ..] => Err(Help)
		[arg, .. as rest] =>
			match arg.split_first("=") {
				Ok({ before, after }) => parse(rest, set(options, before, after)?)
				Err(_) =>
					match rest {
						[value, .. as remaining] if !value.starts_with("-") => parse(remaining, set(options, arg, value)?)
						_ => Err(Invalid("${arg} needs a path"))
					}
			}
	}

set : Options, Str, Str -> Try(Options, [Invalid(Str)])
set = |options, option, value|
	match option {
		"--tree" => Ok({ ..options, tree: Ok(Path.utf8(value)) })
		"--output" => Ok({ ..options, output: Ok(Path.utf8(value)) })
		_ => Err(Invalid("unrecognized argument: ${option}"))
	}

compose! : Options => Try(List(Str), Str)
compose! = |options| {
	root = root!()?
	tree_path = options.tree ?? root.join("zig-out/link-inputs")
	tree = tree_path.canonicalize!() ? path_error
	output_arg = options.output ? |_| "--output is required"
	output = output_arg.absolute!() ? path_error
	new_output!(output)?
	parent = output.parent() ? |_| "linker-input release output needs a parent directory"
	parent.create_all!() ? path_error
	resolved = parent.canonicalize!() ? path_error
	if List.from_iter(resolved.ancestors()).contains(tree) {
		return Err("linker-input release output overlaps its source tree: ${output.display()}")
	}
	fingerprint = LinkInputSource.fingerprint!(root)?
	scratch = Env.create_temp_dir_in!(resolved, ".link-input-release-") ? |TempDirErr(cause)| cause.to_str()
	pending = scratch.join("release")
	result = pack_and_publish!({ root, tree, output: pending, fingerprint }, output)
	match (result, scratch.delete_all!()) {
		(Ok(lines), Ok({})) => Ok(lines)
		(Err(message), Ok({})) => Err(message)
		(Ok(_), Err(error)) => Err(path_error(error))
		(Err(message), Err(error)) => Err("${message}\n${path_error(error)}")
	}
}

pack_and_publish! : ProfileInput, Path => Try(List(Str), Str)
pack_and_publish! = |input, destination| {
	input.output.create_dir!() ? path_error
	var $assets = Dict.empty()
	var $lines = []
	for profile in LinkInputSource.profiles {
		name = LinkInputSource.profile_name(profile)
		asset = pack_profile!(input, profile)?
		$assets = $assets.insert(name, asset)
		$lines = $lines.append("${name}: ${asset.asset} ${asset.sha256} ${asset.size.to_str()}")
	}
	source = source!(input.root, input.fingerprint)?
	data = Json.to_str({ schema_version: 1.U64, kind: LinkInputManifest.kind, source, assets: $assets })
	manifest = json_layout!(data, ["-acS", "."])?
	input.output.join(LinkInputManifest.release_manifest_name).write_utf8!(manifest) ? path_error
	new_output!(destination)?
	Path.rename!(input.output, destination) ? path_error
	Ok($lines)
}

pack_profile! : ProfileInput, LinkInputSource.Profile => Try(LinkInputManifest.Asset, Str)
pack_profile! = |input, profile| {
	name = LinkInputSource.profile_name(profile)
	expected = LinkInputSource.inventory!(input.root, profile)?
	built = input.tree.join(name)
	present = actual_files!(built, "")?
	if present != expected {
		missing = List.from_iter(expected.iter()).keep_if(|item| !present.contains(item))
		extra = List.from_iter(present.iter()).keep_if(|item| !expected.contains(item))
		return Err("${name} build differs from its declared inputs: missing ${Json.to_str(missing)}, extra ${Json.to_str(extra)}")
	}
	var $total = 0
	var $members = []
	var $records = Dict.empty()
	for file in List.from_iter(expected.iter()) {
		bytes = read_member!(built.join(file), LinkInputManifest.max_archive_bytes - $total)?
		sha256 = DependencyCache.sha256!(bytes)?
		size = bytes.len()
		$total = $total + size
		$members = $members.append({ name: file, bytes })
		$records = $records.insert(file, { sha256, size })
	}
	data = Json.to_str({ schema_version: 1.U64, kind: LinkInputManifest.kind, profile: name, target: LinkInputSource.target(profile), input_fingerprint: input.fingerprint, files: $records })
	manifest = json_layout!(data, ["-aS", "--indent", "2", "."])?
	archive = DependencyTar.pack($members.append({ name: LinkInputManifest.profile_manifest_name, bytes: manifest.to_utf8() })) ? |_| "could not encode the ${name} archive"
	if archive.len() > LinkInputManifest.max_archive_bytes {
		return Err("${name} linker-input archive exceeds its size limit")
	}
	digest = DependencyCache.sha256!(archive)?
	asset = "link-inputs-${name}.tar"
	input.output.join(asset).write_bytes!(archive) ? path_error
	Ok({ asset, sha256: digest, size: archive.len() })
}

actual_files! : Path, Str => Try(Set(Str), Str)
actual_files! = |root, relative| {
	directory = if (relative.is_empty()) root else root.join(relative)
	if directory.type!() != Ok(IsDir) {
		return Err("linker-input build directory is missing or is not a directory: ${directory.display()}")
	}
	children = directory.list!() ? path_error
	var $files = Set.empty()
	for child in children {
		filename = child.filename() ? |_| "linker-input build entry needs a name"
		name = filename.to_str() ? |_| "linker-input build names must be UTF-8"
		path = if (relative.is_empty()) name else "${relative}/${name}"
		match child.type!() ? path_error {
			IsDir => {
				nested = actual_files!(root, path)?
				$files = nested.fold($files, |files, item| files.insert(item))
			}
			IsFile => {
				$files = $files.insert(path)
			}
			_ => return Err("linker input is not a regular file or directory: ${child.display()}")
		}
	}
	Ok($files)
}

read_member! : Path, U64 => Try(List(U8), Str)
read_member! = |path, remaining| {
	invalid = "linker input changed or is not a regular file: ${path.display()}"
	if path.type!() != Ok(IsFile) {
		return Err(invalid)
	}
	size = path.size_in_bytes!() ? path_error
	if size > remaining {
		return Err("linker-input profile exceeds its size limit: ${path.display()}")
	}
	reader = File.open_reader!(path) ? |_| invalid
	bytes = reader.read_exactly!(size) ? |_| invalid
	match reader.read_up_to!(1) {
		Err(EndOfInput) => Ok(bytes)
		_ => Err(invalid)
	}
}

source! : Path, Str => Try(LinkInputManifest.Source, Str)
source! = |root, input_fingerprint| {
	owner = env_or!("GITHUB_REPOSITORY", LinkInputManifest.repository)?
	ref = env_or!("GITHUB_REF", "refs/heads/local")?
	explicit = env_or!("GITHUB_SHA", "")?
	sha = if explicit.is_empty() {
		text = Run.capture!({ program: "git", args: ["-C", root.display(), "rev-parse", "HEAD"] }) ? Run.describe
		text.trim()
	} else {
		explicit
	}
	Ok({ repository: owner, sha, ref, workflow: LinkInputManifest.workflow, input_fingerprint })
}

env_or! : Str, Str => Try(Str, Str)
env_or! = |key, fallback|
	match Env.var_str!(OsStr.from_str(key)) {
		Ok(value) => Ok(value)
		Err(VarNotFound(_)) => Ok(fallback)
		Err(_) => Err("${key} must contain UTF-8 text")
	}

root! : () => Try(Path, Str)
root! = || {
	program = Env.program_name!() ? |_| "could not locate the linker-input composer"
	file = Path.from_os_str(program).canonicalize!() ? path_error
	scripts = file.parent() ? |_| "could not locate the scripts directory"
	directory = scripts.filename() ? |_| "could not locate the scripts directory"
	# Roc can run a generated executable with the source filename on Linux.
	# Blueprint runs this task from the checkout root.
	if directory.display() != "scripts" {
		return Env.cwd!().map_err(|_| "could not locate the checkout")
	}
	scripts.parent().map_err(|_| "could not locate the checkout")
}

json_layout! : Str, List(Str) => Try(Str, Str)
json_layout! = |text, args|
	Run.capture_input!({ program: "jq", args }, text.to_utf8()).map_err(Run.describe)

new_output! : Path => Try({}, Str)
new_output! = |path|
	match path.type!() {
		Err(PathErr(NotFound, _)) => Ok({})
		Ok(_) => Err("linker-input release output already exists: ${path.display()}")
		Err(error) => Err(path_error(error))
	}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## Composition needs a new output that the caller names explicitly.
expect parse(["--tree", "zig-out/link-inputs"], { tree: Err(Default), output: Err(Missing) })
	== Err(Invalid("--output is required"))
