#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Env
import cli.IOErr
import cli.OsStr
import cli.Path
import src/ExamplesPackage
import src/ReleaseDocs
import src/Run
import "src/examples_zip_codec.py" as codec : Str

Options : {
	release_version : Str,
	release_bundles : Str,
	bundle_url : Str,
	tag : Str,
	examples_dir : Str,
	spec : Str,
	repo : Str,
	output : Str,
	output_dir : Str,
	github_output : Str,
}

Package : { root : Path, examples : Str, prefix : Str, output : Path, spec : Path, tag : Str, bundle : Str }

## Package the tracked examples and their recorded release cases as one ZIP.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = match arguments.map(OsStr.display) {
		["--", .. as rest] => rest
		rest => rest
	}
	usage = "usage: scripts/package_examples.roc [--release-version TAG] [--bundle-url URL | --release-bundles FILE --repo OWNER/REPO]\n       [--tag TAG] [--examples-dir DIR] [--spec FILE] [--output FILE] [--output-dir DIR] [--github-output FILE]"
	match parse(args) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(message)) => Run.fail!({ message: "${usage}\nerror: ${message}", code: 2 })
		Ok(options) => {
			match package!(options) {
				Ok(message) => Run.say!(message).map_err(|_| Exit(1))
				Err(message) => Run.fail!({ message: "error: ${message}", code: 1 })
			}
		}
	}
}

parse : List(Str) -> Try(Options, ReleaseDocs.OptionError)
parse = |args| {
	names = ["--release-version", "--release-bundles", "--bundle-url", "--tag", "--examples-dir", "--spec", "--repo", "--output", "--output-dir", "--github-output"]
	values = ReleaseDocs.options(args, names)?
	Ok({
		release_version: values.get("--release-version") ?? "",
		release_bundles: values.get("--release-bundles") ?? "",
		bundle_url: values.get("--bundle-url") ?? "",
		tag: values.get("--tag") ?? "",
		examples_dir: values.get("--examples-dir") ?? "examples",
		spec: values.get("--spec") ?? "tests/spec.json",
		repo: values.get("--repo") ?? "",
		output: values.get("--output") ?? "",
		output_dir: values.get("--output-dir") ?? ".release",
		github_output: values.get("--github-output") ?? "",
	})
}

package! : Options => Try(Str, Str)
package! = |options| {
	tag = release_tag!(options.tag, options.release_version)?
	bundle = bundle_url!(options, tag)?
	root = repo_root!()?
	examples = ReleaseDocs.display_path(options.examples_dir)
	if examples.starts_with("/") or examples == "." or examples.split_on("/").len() != 1 {
		return Err("examples dir must be a single top-level directory: ${examples}")
	}

	git = { program: "git", args: ["-C", root.display(), "--literal-pathspecs", "ls-files", "-z", "--", examples] }
	listing = Run.capture!(git) ? |cause| process_error("git ls-files failed", cause)
	entries = listing.split_on("\u(0)").keep_if(|name| !name.is_empty()).sort_with(ExamplesPackage.by_name)
	if entries.is_empty() {
		return Err("no tracked files found under ${examples}")
	}

	prefix = "roc-ray-examples-${tag}"
	output = if options.output.is_empty() {
		as_path(options.output_dir).join("${prefix}.zip")
	} else {
		as_path(options.output)
	}
	if !options.github_output.is_empty() and (output.display().contains("\n") or output.display().contains("\r")) {
		return Err("examples archive path cannot be recorded on a single GitHub output line")
	}
	spec = as_path(options.spec)
	archive = { root, examples, prefix, output, spec, tag, bundle }
	parent = output.parent() ? |_| "examples archive output needs a parent"
	staging_parent = if (parent.display().is_empty()) Path.utf8(".") else parent
	staging_parent.create_all!() ? path_error
	staging = Env.create_temp_dir_in!(staging_parent, ".examples-") ? |TempDirErr(cause)| "could not create examples staging directory. ${cause.to_str()}"
	prepared = prepare!(archive, staging, entries)
	result = match (prepared, staging.delete_all!()) {
		(Ok(value), Ok(_)) => Ok(value)
		(Err(message), Ok(_)) => Err(message)
		(Ok(_), Err(error)) => Err(path_error(error))
		(Err(message), Err(error)) => Err("${message}\n${path_error(error)}")
	}
	counts = result?
	if !options.github_output.is_empty() {
		as_path(options.github_output).append_utf8!("examples_zip=${output.display()}\n") ? path_error
	}
	Ok("Wrote ${output.display()} with ${counts.entries.to_str()} file(s), ${counts.apps.to_str()} app(s) -> ${bundle}")
}

prepare! : Package, Path, List(Str) => Try({ entries : U64, apps : U64 }, Str)
prepare! = |archive, staging, entries| {
	payload = staging.join("files")
	payload.create_dir!() ? path_error
	var $dirs = Set.empty()
	var $apps = Set.empty()
	var $members = Dict.empty()
	for entry in entries {
		if !$members.contains(entry) {
			source = archive.root.join(entry)
			path = source.canonicalize!() ? |_| "tracked example file is missing from the tree: ${entry}"
			if path.is_file!() != Ok(True) {
				return Err("tracked example file is missing from the tree: ${entry}")
			}
			data = path.read_bytes!() ? path_error
			parts = entry.split_on("/")
			match parts {
				[_, example, _, ..] => {
					$dirs = $dirs.insert(example)
				}
				_ => {}
			}
			bytes = if entry.ends_with(".roc") {
				text = Str.from_utf8(data) ? |_| "tracked example source is not UTF-8: ${entry}"
				rewritten = ExamplesPackage.rewrite(text, archive.bundle)
				if parts.len() == 3 and parts.last() == Ok("main.roc") {
					if rewritten.count != 1 {
						return Err("expected one recognized platform reference in ${entry}, found ${rewritten.count.to_str()}")
					}
					$apps = $apps.insert(entry)
				}
				rewritten.text.to_utf8()
			} else {
				data
			}
			slot = $members.len().to_str()
			payload.join(slot).write_bytes!(bytes) ? path_error
			$members = $members.insert(entry, slot)
		}
	}

	missing = List.from_iter($dirs.iter()).keep_if(|name| !$apps.contains("${archive.examples}/${name}/main.roc"))
	if !missing.is_empty() {
		sorted = missing.sort_with(ExamplesPackage.by_name)
		return Err("example directories without a rewritten main.roc header: ${Str.join_with(sorted, ", ")}")
	}

	spec = archive.spec.read_utf8!() ? path_error
	encoded = codec!(["spec", archive.tag, archive.bundle], spec) ? |message| "${archive.spec.display()}: ${message}"
	# Validate the exact published spec, after its JSON codec has resolved
	# duplicate keys and emitted the recorded apps without discarding fields.
	ExamplesPackage.check_spec(encoded, archive.spec.display(), $apps)?
	payload.join("spec").write_utf8!(encoded) ? path_error
	payload.join("readme").write_utf8!(ExamplesPackage.readme(archive.tag, archive.bundle, $apps.len())) ? path_error
	files = $members.insert("README.md", "readme").insert("spec.json", "spec").to_list()
		.sort_with(|(left, _), (right, _)| ExamplesPackage.by_name(left, right))
	pending = staging.join("examples.zip")
	_ = codec!(["zip", payload.display(), pending.display(), archive.prefix], Json.to_str(files))?
	pending.rename!(archive.output) ? path_error
	Ok({ entries: files.len(), apps: $apps.len() })
}

release_tag! : Str, Str => Try(Str, Str)
release_tag! = |tag, version| {
	selected = if (!tag.is_empty()) tag else if (!version.is_empty()) version else (Env.var_str!("RELEASE_VERSION") ?? "")
	ExamplesPackage.validate_tag(selected)
}

bundle_url! : Options, Str => Try(Str, Str)
bundle_url! = |options, tag| {
	if !options.bundle_url.is_empty() {
		return ExamplesPackage.explicit_bundle(options.bundle_url)
	}
	if options.release_bundles.is_empty() {
		return Err("release bundle metadata is required")
	}
	repo = if (options.repo.is_empty()) (Env.var_str!("GITHUB_REPOSITORY") ?? "") else options.repo
	if repo.is_empty() {
		return Err("repo is required")
	}
	raw = as_path(options.release_bundles).read_utf8!() ? path_error
	normalized = codec!(["text-fields", "name", "artifact_file"], raw)?
	artifact = ExamplesPackage.default_bundle(normalized)?
	Ok("https://github.com/${repo}/releases/download/${tag}/${artifact}")
}

repo_root! : () => Try(Path, Str)
repo_root! = || {
	git = { program: "git", args: ["rev-parse", "--show-toplevel"] }
	root = Run.capture!(git) ? |cause| process_error("not inside a git work tree", cause)
	Ok(Path.utf8(root.trim()))
}

codec! : List(Str), Str => Try(Str, Str)
codec! = |args, input| {
	command = { program: "python3", args: ["-c", codec].concat(args) }
	Run.capture_input!(command, input.to_utf8()).map_err(|error| process_error("examples ZIP codec failed", error))
}

process_error : Str, Run.Error -> Str
process_error = |fallback, error|
	match error {
		CommandFailed({ stderr, .. }) => {
			text = Str.from_utf8_lossy(stderr).trim()
			if (text.is_empty()) fallback else text
		}
		_ => Run.describe(error)
	}

as_path : Str -> Path
as_path = |text| Path.utf8(ReleaseDocs.display_path(text))

path_error : [PathErr(IOErr, Path)] -> Str
path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"
