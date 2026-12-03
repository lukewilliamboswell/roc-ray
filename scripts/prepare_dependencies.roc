#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.Env
import cli.OsStr
import cli.Path
import cli.System
import src/ArchivePath
import src/DependencyArchive
import src/DependencyCache
import src/DependencyManifest
import src/DependencyTree
import src/Run
import src/ScriptLocation

Options : { lock : Try(Path, [Default]), cache : Try(Path, [Default]), output : Try(Path, [Default]) }

Flag : [Lock, Cache, Output]

PublishError : [Failed(Str), BackupKept(Str)]

identity = "macos-interfaces-macos-sysroot"

prefix = "targets/macos-sysroot/"

## Install only the exact macOS interface tree admitted by the dependency lock.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	usage = "usage: scripts/prepare_dependencies.roc [--lock FILE] [--cache DIRECTORY] [--output DIRECTORY]"
	match parse(args, { lock: Err(Default), cache: Err(Default), output: Err(Default) }) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(message)) => Run.fail!({ message: "${usage}\n${message}", code: 2 })
		Ok(options) =>
			match prepare!(options) {
				Ok({}) => Ok({})
				Err(message) => Run.fail!({ message, code: 1 })
			}
	}
}

parse : List(OsStr), Options -> Try(Options, [Help, Invalid(Str)])
parse = |args, options|
	match args {
		[] => Ok(options)
		[raw, .. as rest] => {
			arg = raw.display()
			if arg == "--help" or arg == "-h" {
				return Err(Help)
			}
			match arg.split_first("=") {
				Ok({ before, after }) => parse(rest, set(options, flag(before)?, Path.utf8(after)))
				Err(_) => {
					selected = flag(arg)?
					match rest {
						[value, .. as remaining] if !value.display().starts_with("-") =>
							parse(remaining, set(options, selected, Path.from_os_str(value)))
						_ => Err(Invalid("${arg} needs a path"))
					}
				}
			}
		}
	}

flag : Str -> Try(Flag, [Invalid(Str)])
flag = |arg|
	match arg {
		"--lock" => Ok(Lock)
		"--cache" => Ok(Cache)
		"--output" => Ok(Output)
		_ => Err(Invalid("unrecognized argument: ${arg}"))
	}

set : Options, Flag, Path -> Options
set = |options, selected, path|
	match selected {
		Lock => { ..options, lock: Ok(path) }
		Cache => { ..options, cache: Ok(path) }
		Output => { ..options, output: Ok(path) }
	}

prepare! : Options => Try({}, Str)
prepare! = |options| {
	program = Env.program_name!() ? |_| "could not locate the dependency installer"
	script = Path.from_os_str(program).canonicalize!() ? path_error
	script_parent = ScriptLocation.directory!("prepare_dependencies.roc") ? |_| "could not locate the scripts directory"
	root = script_parent.parent() ? |_| "could not locate the repository"
	lock = options.lock ?? root.join("dependencies.lock.json")
	cache = match options.cache {
		Ok(path) => path
		Err(Default) => cache!()?
	}
	output = options.output ?? default_output(root)
	text = lock.read_utf8!() ? path_error
	entry = DependencyManifest.read_release(text, identity)?
	if entry.locked.name != "macos-interfaces" or entry.locked.target != "macos-sysroot" {
		return Err("macOS interface release identity differs from its lock record")
	}
	verified = DependencyCache.fetch!(cache, entry)?
	archive = DependencyArchive.verify_contents!(verified.bytes, entry.locked)?
	files = interface_files!(archive)?
	cwd = Path.canonicalize!(".") ? path_error
	protected = [script, lock.canonicalize!() ? path_error, cache.canonicalize!() ? path_error, cwd]
	install!(output, files, protected)
}

cache! : () => Try(Path, Str)
cache! = ||
	match Env.var!("ROC_RAY_DEPENDENCY_CACHE") {
		Ok(value) => Ok(Path.from_os_str(value))
		Err(VarNotFound(_)) => {
			home_var = match System.target!().os() {
				Windows(_) => "USERPROFILE"
				_ => "HOME"
			}
			home_path = Env.var!(home_var) ? |_| "could not locate the dependency cache. Set ROC_RAY_DEPENDENCY_CACHE or pass --cache"
			Ok(default_cache(Path.from_os_str(home_path)))
		}
		Err(EnvErr(cause)) => Err(cause.to_str())
	}

default_output : Path -> Path
default_output = |root| ArchivePath.join(root, "platform/targets/macos-sysroot")

default_cache : Path -> Path
default_cache = |home| ArchivePath.join(home, ".cache/roc-ray/dependencies")

interface_files! : DependencyArchive.Checked => Try(List((Str, List(U8))), Str)
interface_files! = |archive| {
	invalid = "macOS interface release differs from its catalog or inventory"
	decoded : Try({ catalog_sha256 : Str }, _)
	decoded = Json.parse(DependencyArchive.manifest(archive))
	manifest = decoded ? |_| invalid
	var $files = []
	for (name, body) in DependencyArchive.files(archive) {
		if name != "dependency.json" {
			if !name.starts_with(prefix) {
				return Err(invalid)
			}
			$files = $files.append((name.drop_prefix(prefix), body))
		}
	}
	(_, bytes) = $files.find_first(|(name, _)| name == "interfaces.json") ? |_| invalid
	actual = DependencyCache.sha256!(bytes)?
	if actual != manifest.catalog_sha256 {
		return Err(invalid)
	}
	Ok($files)
}

install! : Path, List((Str, List(U8))), List(Path) => Try({}, Str)
install! = |path, files, protected| {
	output = path.absolute!() ? path_error
	parent = output.parent() ? |_| "macOS interface output needs a parent directory"
	component = output_name!(output)?
	parent.create_all!() ? path_error
	canonical_parent = parent.canonicalize!() ? path_error
	destination = canonical_parent.join(component)
	guard_path = match destination.type!() {
		Ok(IsDir) => destination.canonicalize!() ? path_error
		_ => destination
	}
	if protected.any(|input| within(input, guard_path)) {
		return Err("macOS interface output contains the checkout, a dependency input or the working directory: ${destination.display()}")
	}
	scratch = Env.create_temp_dir_in!(canonical_parent, ".macos-interfaces-install-") ? |TempDirErr(cause)| cause.to_str()
	staged = scratch.join("contents")
	backup = scratch.join("previous")
	result = match DependencyTree.write!(staged, files) {
		Ok({}) => publish!(staged, destination, backup)
		Err(message) => Err(Failed(message))
	}
	match result {
		Ok({}) => finish!(scratch, Ok({}))
		Err(Failed(message)) => finish!(scratch, Err(message))
		Err(BackupKept(message)) => Err(message)
	}
}

output_name! : Path => Try(Str, Str)
output_name! = |output| {
	filename = match output.filename() {
		Ok(name) => name
		Err(IsDirPath) => {
			is_windows = match System.target!().os() {
				Windows(_) => True
				_ => False
			}
			text = output.to_str() ? |_| "macOS interface output must contain UTF-8 text"
			normalized = trim_separators(text, is_windows)
			path = if (is_windows) Path.windows(normalized) else Path.utf8(normalized)
			path.filename() ? |_| "macOS interface output needs a directory name"
		}
		Err(EndsInDots) => return Err("macOS interface output needs a directory name")
	}
	filename.to_str().map_err(|_| "macOS interface output name must contain UTF-8 text")
}

trim_separators : Str, Bool -> Str
trim_separators = |text, is_windows|
	if text.ends_with("/") {
		trim_separators(text.drop_suffix("/"), is_windows)
	} else if is_windows and text.ends_with("\\") {
		trim_separators(text.drop_suffix("\\"), is_windows)
	} else {
		text
	}

finish! : Path, Try({}, Str) => Try({}, Str)
finish! = |scratch, result|
	match (result, scratch.delete_all!()) {
		(Ok({}), Ok({})) => Ok({})
		(Err(message), Ok({})) => Err(message)
		(Ok({}), Err(error)) => Err(path_error(error))
		(Err(message), Err(error)) => Err("${message}\n${path_error(error)}")
	}

publish! : Path, Path, Path => Try({}, PublishError)
publish! = |staged, destination, backup| {
	previous = match destination.type!() {
		Ok(IsDir) | Ok(IsSymLink) => True
		Err(PathErr(NotFound, _)) => False
		Ok(_) => return Err(Failed("macOS interface output must be a directory or symlink: ${destination.display()}"))
		Err(error) => return Err(Failed(path_error(error)))
	}
	if previous {
		Path.rename!(destination, backup) ? |error| Failed(path_error(error))
	}
	match Path.rename!(staged, destination) {
		Ok({}) => Ok({})
		Err(error) if previous =>
			match Path.rename!(backup, destination) {
				Ok({}) => Err(Failed(path_error(error)))
				Err(restore) => Err(BackupKept("${path_error(error)}\n${path_error(restore)}\nThe previous interface tree remains at ${backup.display()}"))
			}
		Err(error) => Err(Failed(path_error(error)))
	}
}

within : Path, Path -> Bool
within = |path, directory|
	if path == directory {
		True
	} else {
		match path.parent() {
			Ok(parent) => within(parent, directory)
			Err(NoParent) => False
		}
	}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## A missing path is reported before the dependency cache is accessed.
expect parse([OsStr.from_str("--cache")], { lock: Err(Default), cache: Err(Default), output: Err(Default) })
	== Err(Invalid("--cache needs a path"))

## The default paths use native separators even under verbatim Windows roots.
expect {
	root = Path.windows("\\\\?\\C:\\RocRay checkout")
	home = Path.windows("\\\\?\\D:\\Users\\Ada")
	[default_output(root).display(), default_cache(home).display()]
		== ["\\\\?\\C:\\RocRay checkout\\platform\\targets\\macos-sysroot", "\\\\?\\D:\\Users\\Ada\\.cache\\roc-ray\\dependencies"]
}

## Trailing separators are removed without changing a Unix backslash name.
expect {
	{
		unix_dir: trim_separators("/tmp/scratch///", False),
		unix_name: trim_separators("/tmp/name\\", False),
		windows_dir: trim_separators("C:\\scratch\\\\", True),
	} == { unix_dir: "/tmp/scratch", unix_name: "/tmp/name\\", windows_dir: "C:\\scratch" }
}
