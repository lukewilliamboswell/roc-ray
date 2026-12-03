#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Env
import cli.OsStr
import cli.Path
import src/PagesSite
import src/ReleaseDocs
import src/Run

usage = "usage: scripts/assemble_pages.roc --manual DIR --api DIR --output DIR [--repo OWNER/REPO]"

default_repo = "lukewilliamboswell/roc-ray"

Options : { manual : Path, api : Path, output : Path, repo : Str }

## Copy the built manual and API reference into one GitHub Pages site.
##
##     blueprint run assemble-pages -- --manual .docs-out/site --api .docs-api/VERSION --output .pages
##
## The manual occupies the site root, the API reference goes under api/, and
## legacy links use manual/index.html and 404.html. A successful run prints
## the output directory and replaces its previous contents.
##
## This command checks for output overlap before staging, and keeps the
## previous site if staging fails. Output symlinks and manual/ collisions
## are errors. The CLI uses concise diagnostics for misuse and I/O failures.
## Copied trees retain file permissions. Their timestamps may change.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments|
	match parse(arguments.map(OsStr.display)) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(reason)) => Run.fail!({ message: "${usage}\nerror: ${reason}", code: 2 })
		Ok(options) =>
			match assemble!(options) {
				Ok({}) => Run.say!(options.output.display()).map_err(|_| Exit(1))
				Err(reason) => Run.fail!({ message: "error: ${reason}", code: 1 })
			}
	}

parse : List(Str) -> Try(Options, [Help, Invalid(Str)])
parse = |arguments| {
	values = ReleaseDocs.options(arguments, ["--manual", "--api", "--output", "--repo"])?
	Ok({
		manual: Path.utf8(ReleaseDocs.display_path(ReleaseDocs.required(values, "--manual")?)),
		api: Path.utf8(ReleaseDocs.display_path(ReleaseDocs.required(values, "--api")?)),
		output: Path.utf8(ReleaseDocs.display_path(ReleaseDocs.required(values, "--output")?)),
		repo: values.get("--repo") ?? "",
	})
}

assemble! : Options => Try({}, Str)
assemble! = |options| {
	inputs = ReleaseDocs.sources!({ manual: options.manual, api: options.api })?
	{ manual, api } = inputs
	output = ReleaseDocs.output!(options.output, "Pages")?
	cwd = Path.canonicalize!(".") ? path_error
	if overlaps(output, manual) or overlaps(output, api) or ReleaseDocs.within(cwd, output) {
		return Err("Pages output overlaps an input or contains the working directory: ${options.output.display()}")
	}
	if manual.join("manual").exists!() ? path_error {
		return Err("the manual already has a manual/ entry for the legacy redirect")
	}
	repo = selected_repo!(options.repo)?
	parent = output.parent() ? |_| "Pages output has no parent directory"
	parent.create_all!() ? path_error
	# Stage on the same filesystem as output so only whole directories move.
	scratch = Env.create_temp_dir_in!(parent, ".rr-pages-") ? |TempDirErr(cause)| "could not stage Pages in ${parent.display()}: ${cause.to_str()}"
	staged = scratch.join("site")
	match build_site!({ manual, api, staged, repo }) {
		Err(reason) => finish!(scratch, Err(reason))
		Ok({}) =>
			match install!({ output, staged, previous: scratch.join("previous") }) {
				Ok({}) => finish!(scratch, Ok({}))
				Err(InstallFailed(reason)) => finish!(scratch, Err(reason))
				Err(RestoreFailed(reason)) => Err(reason)
			}
	}
}

overlaps : Path, Path -> Bool
overlaps = |a, b| ReleaseDocs.within(a, b) or ReleaseDocs.within(b, a)

selected_repo! : Str => Try(Str, Str)
selected_repo! = |repo|
	if !repo.is_empty() {
		Ok(repo)
	} else {
		match Env.var_str!(OsStr.from_str("GITHUB_REPOSITORY")) {
			Ok(value) => Ok(value)
			Err(VarNotFound(_)) => Ok(default_repo)
			Err(_) => Err("GITHUB_REPOSITORY must contain UTF-8 text")
		}
	}

build_site! : { manual : Path, api : Path, staged : Path, repo : Str } => Try({}, Str)
build_site! = |{ manual, api, staged, repo }| {
	ReleaseDocs.copy!({ manual, api }, staged)?
	redirect = staged.join("manual")
	redirect.create_dir!() ? path_error
	redirect.join("index.html").write_utf8!(PagesSite.manual_redirect) ? path_error
	staged.join("404.html").write_utf8!(PagesSite.not_found_page(repo)).map_err(path_error)
}

install! : { output : Path, staged : Path, previous : Path } => Try({}, [InstallFailed(Str), RestoreFailed(Str)])
install! = |{ output, staged, previous }| {
	had_previous = match output.type!() {
		Ok(IsDir) => True
		Ok(_) => return Err(InstallFailed("Pages output must be a directory: ${output.display()}"))
		Err(PathErr(NotFound, _)) => False
		Err(error) => return Err(InstallFailed(path_error(error)))
	}
	if had_previous {
		Path.rename!(output, previous) ? |error| InstallFailed(path_error(error))
	}
	match Path.rename!(staged, output) {
		Ok({}) => Ok({})
		Err(error) if had_previous =>
			match Path.rename!(previous, output) {
				Ok({}) => Err(InstallFailed(path_error(error)))
				Err(restore) => Err(RestoreFailed("${path_error(error)}\ncould not restore ${output.display()}: ${path_error(restore)}\nprevious site remains at ${previous.display()}"))
			}
		Err(error) => Err(InstallFailed(path_error(error)))
	}
}

finish! : Path, Try({}, Str) => Try({}, Str)
finish! = |scratch, result|
	match scratch.delete_all!() {
		Ok({}) => result
		Err(error) =>
			match result {
				Ok({}) => Err(path_error(error))
				Err(reason) => Err("${reason}\n${path_error(error)}")
			}
	}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"
