#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import src/ApiDocsPolish
import src/ApiDocsReport
import src/ReleaseDocs
import src/Run

usage = "usage: scripts/build_api_docs.roc [--roc COMPILER] [--docs-root DIR] (--check | --version VERSION)"

display_name = "roc-ray"

entry_path = "platform/main.roc"

Options : { compiler : Str, docs_root : Path, mode : [Preview, Version(Str)] }

Error : [Failed(Str), Findings(Str, List(Str)), BackupKept(Str)]

## Generate, polish and validate the API reference from the repository root.
##
##     blueprint run build-api-docs -- --check
##     blueprint run build-api-docs -- --version VERSION
##
## A preview leaves versioned docs alone. A versioned build replaces only a
## previous RocRay API site, after the newly generated site passes its checks.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args|
	match parse(args.map(OsStr.display)) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(reason)) => Run.fail!({ message: "${usage}\nerror: ${reason}", code: 2 })
		Ok(options) =>
			match build!(options) {
				Ok(label) => Run.say!(ApiDocsReport.success(label)).map_err(|_| Exit(1))
				Err(Findings(label, problems)) => Run.fail!({ message: ApiDocsReport.failure(label, problems), code: 1 })
				Err(Failed(reason)) | Err(BackupKept(reason)) => Run.fail!({ message: "ERROR: ${reason}", code: 1 })
			}
	}

parse : List(Str) -> Try(Options, ReleaseDocs.OptionError)
parse = |args| {
	values = ReleaseDocs.options(args.keep_if(|arg| arg != "--check"), ["--roc", "--docs-root", "--version"])?
	tag = values.get("--version") ?? ""
	mode =
		if args.contains("--check") {
			Preview
		} else {
			Version(tag)
		}
	Ok({
		compiler: values.get("--roc") ?? "roc",
		docs_root: Path.utf8(ReleaseDocs.display_path(values.get("--docs-root") ?? ".docs-api")),
		mode,
	})
}

build! : Options => Try(Str, Error)
build! = |{ compiler, docs_root, mode }| {
	cwd = Path.canonicalize!(".") ? path_error
	entry = cwd.join(entry_path)
	entry_source = read_text!(entry)?
	match mode {
		Preview => {
			label = "preview build"
			scratch = Env.create_temp_dir_with_prefix!("rr-api-docs-") ? |TempDirErr(cause)| Failed("could not stage API reference: ${cause.to_str()}")
			result = generate_validated!({ compiler, entry, entry_source, root: scratch.join("preview"), label })
			finish!(scratch, result.map_ok(|{}| label))
		}
		Version(tag) => {
			if tag.is_empty() {
				return Err(Failed("--version is required unless --check is given"))
			}
			if tag == "." or tag == ".." or tag.contains("/") or tag.contains("\\") {
				return Err(Failed("--version must name one directory"))
			}
			target = ReleaseDocs.output!(docs_root.join(tag), "API reference") ? Failed
			platform_dir = cwd.join("platform").canonicalize!() ? path_error
			if ReleaseDocs.within(cwd, target) or ReleaseDocs.within(target, platform_dir) {
				return Err(Failed("API reference output overlaps the platform source or contains the working directory: ${target.display()}"))
			}
			display = target.display()
			prefix = cwd.display().concat("/")
			label = display.drop_prefix(prefix)
			parent = target.parent() ? |_| Failed("API reference output has no parent directory")
			parent.create_all!() ? path_error
			_ = check_existing_site!(target)?
			scratch = Env.create_temp_dir_in!(parent, ".rr-api-docs-") ? |TempDirErr(cause)| Failed("could not stage API reference in ${parent.display()}: ${cause.to_str()}")
			root = scratch.join("site")
			match generate_validated!({ compiler, entry, entry_source, root, label }) {
				Err(error) => finish!(scratch, Err(error))
				Ok({}) =>
					match install!({ root, target, backup: scratch.join("previous") }) {
						Err(BackupKept(reason)) => Err(BackupKept(reason))
						result => finish!(scratch, result.map_ok(|{}| label))
					}
			}
		}
	}
}

generate_validated! : { compiler : Str, entry : Path, entry_source : Str, root : Path, label : Str } => Try({}, Error)
generate_validated! = |{ compiler, entry, entry_source, root, label }| {
	invoke_compiler!(compiler, entry, root)?
	polish!(root, entry_source)?
	report = ApiDocsReport.report!(root) ? |Failed(reason)| Failed(reason)
	problems = ApiDocsReport.problems(report)
	if (problems.is_empty()) Ok({}) else Err(Findings(label, problems))
}

invoke_compiler! : Str, Path, Path => Try({}, Error)
invoke_compiler! = |compiler, entry, root| {
	command = Cmd.new(OsStr.from_str(compiler)).args(["docs", entry.display(), "--output=${root.display()}"].map(OsStr.from_str))
	output = command.run!() ? |error|
		match error {
			CmdErr(cause) => Failed("could not run ${compiler} docs for ${entry_path}: ${cause.to_str()}")
			Interrupted => Failed("${compiler} docs for ${entry_path} was interrupted")
		}
	match output.status {
		Exited(0) => Ok({})
		_ => {
			stdout = Str.from_utf8_lossy(output.stdout_bytes)
			stderr = Str.from_utf8_lossy(output.stderr_bytes)
			Err(Failed("roc docs failed for ${entry_path}:\n${stdout}${stderr}"))
		}
	}
}

polish! : Path, Str => Try({}, Error)
polish! = |root, entry_source| {
	index = root.join("index.html")
	source = read_text!(index)?
	body = ApiDocsPolish.index_with_header(source, entry_source) ? |error|
		match error {
			MissingHeader => Failed("${entry_path} has no `##` module header, so the docs index would render empty")
			MissingIndexBody => Failed("${index.display()}: no index body to fill in")
		}
	current_name = ApiDocsPolish.site_name(body) ? |_| Failed("${index.display()}: no site name to replace")
	replaced = ApiDocsPolish.page({ page: Index, source: body, current_name, display_name })
	index.write_utf8!(replaced) ? path_error
	polish_children!(root, { current_name, direct: True })
}

polish_children! : Path, { current_name : Str, direct : Bool } => Try({}, Error)
polish_children! = |dir, { current_name, direct }| {
	for item in dir.list!() ? path_error {
		if item.is_dir!() ? path_error {
			index = item.join("index.html")
			if index.is_file!() ? path_error {
				module_name = item.filename() ? |_| Failed("could not read module directory name: ${item.display()}")
				page = if (direct) Module(module_name.display()) else Nested
				source = read_text!(index)?
				replaced = ApiDocsPolish.page({ page, source, current_name, display_name })
				if replaced != source {
					index.write_utf8!(replaced) ? path_error
				}
			}
			polish_children!(item, { current_name, direct: False })?
		}
	}
	Ok({})
}

check_existing_site! : Path => Try(Bool, Error)
check_existing_site! = |target| {
	match target.type!() {
		Err(PathErr(NotFound, _)) => Ok(False)
		Err(error) => Err(path_error(error))
		Ok(IsDir) => {
			index = target.join("index.html")
			if index.is_file!() ? path_error {
				source = read_text!(index)?
				if ApiDocsPolish.site_name(source) == Ok(display_name) and (target.join("App/index.html").is_file!() ? path_error) {
					return Ok(True)
				}
			}
			Err(Failed("refusing to replace a directory without a RocRay API site: ${target.display()}"))
		}
		Ok(_) => Err(Failed("API reference output must be a directory: ${target.display()}"))
	}
}

install! : { root : Path, target : Path, backup : Path } => Try({}, Error)
install! = |{ root, target, backup }| {
	had_previous = check_existing_site!(target)?
	if had_previous {
		Path.rename!(target, backup) ? path_error
	}
	match Path.rename!(root, target) {
		Ok({}) => Ok({})
		Err(error) if had_previous =>
			match Path.rename!(backup, target) {
				Ok({}) => Err(path_error(error))
				Err(restore) => Err(BackupKept("${path_message(error)}\ncould not restore ${target.display()}: ${path_message(restore)}\nprevious site remains at ${backup.display()}"))
			}
		Err(error) => Err(path_error(error))
	}
}

finish! : Path, Try(Str, Error) => Try(Str, Error)
finish! = |scratch, result| {
	cleanup = scratch.delete_all!()
	match (result, cleanup) {
		(Ok(_), Err(error)) => Err(path_error(error))
		_ => result
	}
}

read_text! : Path => Try(Str, Error)
read_text! = |path| {
	text = path.read_utf8!() ? path_error
	Ok(text.replace_each("\r\n", "\n").replace_each("\r", "\n"))
}

path_message = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

path_error = |error| Failed(path_message(error))
