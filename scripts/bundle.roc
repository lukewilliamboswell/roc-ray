#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import cli.Signal
import cli.System
import src/ArchivePath
import src/LinkInputInstall
import src/PlatformSource
import src/Run
import src/ScriptLocation

Package : [Default, Wayland]

Host : [Windows, Unix]

Options : { profile : Str, root : Try(Path, [Unset]), output : Try(Path, [Unset]), interfaces : Try(Path, [Unset]), compiler : Try(OsStr, [Unset]), forward : List(OsStr) }

Flag : [PlatformPackage, RepositoryRoot, OutputDirectory, InterfacesDirectory, Compiler]

Build : { root : Path, stage : Path, output : Path, interfaces : Path, profile : Package, keep : Bool, compiler : OsStr, forward : List(OsStr) }

defaults : Options
defaults = { profile: "default", root: Err(Unset), output: Err(Unset), interfaces: Err(Unset), compiler: Err(Unset), forward: [] }

## Stage one platform profile and create its archive using the selected Roc.
## The Blueprint task runs a supervisor to clean up even on SIGHUP.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	usage = "Usage: scripts/bundle.roc [--platform default|wayland] [--root DIR] [--output-dir DIR]\n                         [--roc COMPILER] [--macos-interfaces-dir DIR] [roc bundle args...]"
	match parse(args, defaults) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(reason)) => Run.fail!({ message: "error: ${reason}", code: 1 })
		Ok(options) =>
			match bundle!(options) {
				Ok(0) => Ok({})
				Ok(code) => Err(Exit(code))
				Err(reason) => Run.fail!({ message: "error: ${reason}", code: 1 })
			}
	}
}

parse : List(OsStr), Options -> Try(Options, [Help, Invalid(Str)])
parse = |args, options|
	match args {
		[] => Ok(options)
		[first, .. as rest] => {
			text = first.display()
			if text == "--" {
				return Ok({ ..options, forward: options.forward.concat(rest) })
			}
			if text == "--help" or text == "-h" {
				return Err(Help)
			}
			match text.split_first("=") {
				Ok({ before, after }) =>
					match flag(before) {
						Ok(selected) => parse(rest, configure(options, selected, OsStr.from_str(after)))
						Err(Forward) => parse(rest, { ..options, forward: options.forward.append(first) })
					}
				Err(_) =>
					match flag(text) {
						Err(Forward) => parse(rest, { ..options, forward: options.forward.append(first) })
						Ok(selected) =>
							match rest {
								[value, .. as remaining] => parse(remaining, configure(options, selected, value))
								[] => Err(Invalid("${text} requires ${flag_description(selected)}"))
							}
					}
			}
		}
	}

flag : Str -> Try(Flag, [Forward])
flag = |text|
	match text {
		"--platform" | "--package" | "--host" => Ok(PlatformPackage)
		"--root" => Ok(RepositoryRoot)
		"--output-dir" => Ok(OutputDirectory)
		"--macos-interfaces-dir" => Ok(InterfacesDirectory)
		"--roc" => Ok(Compiler)
		_ => Err(Forward)
	}

flag_description : Flag -> Str
flag_description = |selected| match selected {
	PlatformPackage => "a package name"
	Compiler => "a compiler"
	RepositoryRoot | OutputDirectory | InterfacesDirectory => "a directory"
}

configure : Options, Flag, OsStr -> Options
configure = |options, selected, value|
	match selected {
		PlatformPackage => { ..options, profile: value.display() }
		RepositoryRoot => { ..options, root: Ok(Path.from_os_str(value)) }
		OutputDirectory => { ..options, output: Ok(Path.from_os_str(value)) }
		InterfacesDirectory => { ..options, interfaces: Ok(Path.from_os_str(value)) }
		Compiler => { ..options, compiler: Ok(value) }
	}

selected_package : Str -> Try(Package, Str)
selected_package = |value|
	match value {
		"default" | "x11" => Ok(Default)
		"wayland" => Ok(Wayland)
		_ => Err("unknown platform package '${value}' (expected default or wayland)")
	}

package_name : Package -> Str
package_name = |value| if (value == Default) "default" else "wayland"

bundle! : Options => Try(I32, Str)
bundle! = |options| {
	compiler_path = match options.compiler {
		Ok(value) => value
		Err(Unset) => variable!("ROC")?
	}
	host = match System.target!().os() {
		Windows(_) => Windows
		_ => Unix
	}
	compiler_text = compiler_path.display()
	compiler = if compiler_text.is_empty() {
		OsStr.from_str("roc")
	} else if compiler_is_path(compiler_text, host) {
		path = Path.from_os_str(compiler_path).absolute!() ? path_error
		path.to_os_str()
	} else {
		compiler_path
	}
	profile = selected_package(options.profile)?
	root = match options.root {
		Ok(directory) => directory.canonicalize!() ? path_error
		Err(Unset) => root!()?
	}
	output_arg = options.output ?? root
	output_arg.create_all!() ? path_error
	output = output_arg.canonicalize!() ? path_error
	interfaces_env = variable!("ROC_RAY_MACOS_INTERFACES_DIR")?
	default_interfaces = if interfaces_env.display().is_empty() {
		ArchivePath.join(root, "platform/targets/macos-sysroot")
	} else {
		Path.from_os_str(interfaces_env)
	}
	interfaces = options.interfaces ?? default_interfaces
	keep_value = variable!("ROC_RAY_KEEP_BUNDLE_STAGE")?
	keep = !keep_value.display().is_empty()
	workspace = variable!("ROC_RAY_BUNDLE_STAGE_PARENT")?
	stage_parent = if (workspace.display().is_empty()) root else Path.from_os_str(workspace)
	catch_interrupts!()?
	stage = Env.create_temp_dir_in!(stage_parent, ".bundle-stage-${package_name(profile)}.") ? |TempDirErr(cause)| cause.to_str()
	operation = create!({ root, stage, output, interfaces, profile, keep, compiler, forward: options.forward })
	events = Signal.poll!()
	result = if events.contains(Terminate) {
		Ok(143)
	} else if events.contains(Interrupt) {
		Ok(130)
	} else {
		operation
	}
	if keep {
		return result
	}
	match (result, stage.delete_all!()) {
		(Ok(code), Ok({})) => Ok(code)
		(Err(reason), Ok({})) => Err(reason)
		(Ok(_), Err(error)) => Err(path_error(error))
		(Err(reason), Err(error)) => Err("${reason}\n${path_error(error)}")
	}
}

## Resolve explicit executable paths before changing to the bundle stage.
compiler_is_path : Str, Host -> Bool
compiler_is_path = |compiler, host| {
	if compiler.contains("/") {
		True
	} else if host == Unix {
		False
	} else {
		match compiler.to_utf8() {
			[drive, ':', ..] if (drive >= 'A' and drive <= 'Z') or (drive >= 'a' and drive <= 'z') => True
			_ => compiler.contains("\\")
		}
	}
}

catch_interrupts! : () => Try({}, Str)
catch_interrupts! = || {
	requests = match System.target!().os() {
		Linux(os) => [Interrupt, Terminate(os.unix())]
		MacOS(os) => [Interrupt, Terminate(os.unix())]
		Windows(_) => [Interrupt]
	}
	Signal.catch!(requests).map_err(|SignalErr(cause)| cause.to_str())
}

create! : Build => Try(I32, Str)
create! = |build| {
	stage = build.stage
	host = match System.target!().os() {
		Windows(_) => Windows
		_ => Unix
	}
	platform_dir = build.root.join("platform")
	stage.join("targets").create_dir!() ? path_error
	PlatformSource.copy_shared_modules!({ source: platform_dir, destination: stage }) ? PlatformSource.describe
	entry = if (build.profile == Default) "main.roc" else "main-wayland.roc"
	platform_dir.join(entry).copy!(stage.join("main.roc")) ? copy_error
	installer!(build)?
	for member in host_files(build.profile) {
		source = ArchivePath.join(platform_dir, member)
		present = source.canonicalize!() ? |_| missing_host(source)
		if present.type!() != Ok(IsFile) {
			return Err(missing_host(source))
		}
		pending = ArchivePath.join(stage, member)
		parent = pending.parent() ? |_| "bundle host needs a parent directory"
		parent.create_all!() ? path_error
		present.copy!(pending) ? copy_error
	}
	if build.profile == Default {
		interfaces = build.interfaces.canonicalize!() ? |_| "missing macOS interface tree: ${build.interfaces.display()}"
		if interfaces.type!() != Ok(IsDir) {
			return Err("missing macOS interface tree: ${build.interfaces.display()}")
		}
		staged_interfaces = ArchivePath.join(stage, "targets/macos-sysroot")
		match host {
			Windows => PlatformSource.copy_tree!(interfaces, staged_interfaces) ? PlatformSource.describe
			Unix => interfaces.copy_dir!(staged_interfaces) ? copy_error
		}
	}
	paths = file_names!(stage, "")?
	selected = archive_plan(paths)
	name = package_name(build.profile)
	summary = ["Bundling:", "  - platform package: ${name}", "  - ${selected.modules.len().to_str()} .roc files", "  - ${selected.libraries.len().to_str()} library files", "  - ${selected.stubs.len().to_str()} sysroot TBD files", "  - ${selected.provenance.len().to_str()} sysroot provenance files"]
	report = if (build.keep) summary.append("  - staged at: ${stage.display()}") else summary
	Run.say!(Str.join_with(report, "\n")) ? Run.describe
	staged_output = stage.join(".bundle-output")
	staged_output.create_dir!() ? path_error
	members = selected.modules.concat(selected.notices).concat(selected.libraries).concat(selected.stubs).concat(selected.provenance)
	args = [OsStr.from_str("bundle")].concat(members.map(OsStr.from_str)).append("--output-dir").append(staged_output.to_os_str()).concat(build.forward)
	child = Cmd.new(build.compiler).args(args).cwd(stage).stderr(Inherit).run!() ? describe_command_error
	stdout = Str.from_utf8(child.stdout_bytes) ? |_| "Roc bundle output is not UTF-8"
	lines = trim_newlines(stdout.replace_each("\r\n", "\n")).split_on("\n")
	code = match child.status {
		Exited(status) => status
		Signaled(signal) => 128 + signal
	}
	if code != 0 {
		for line in lines {
			Run.say!(line) ? Run.describe
		}
		return Ok(code)
	}
	created = archive_name(lines, host)?
	final = build.output.join("${name}-${created}")
	publish!(staged_output.join(created), final, build.output, host)?
	for line in lines {
		if line.starts_with("Created:") {
			Run.say!("Created: ${final.display()}") ? Run.describe
		} else {
			Run.say!(line) ? Run.describe
		}
	}
	Ok(0)
}

archive_name : List(Str), Host -> Try(Str, Str)
archive_name = |lines, host| {
	created = match lines.keep_if(|line| line.starts_with("Created:")) {
		[line] => line.drop_prefix("Created:").trim()
		[] => return Err("Roc bundle succeeded without reporting an archive")
		_ => return Err("Roc bundle reported more than one archive for the profile")
	}
	path = if (host == Windows) Path.windows(created) else Path.utf8(created)
	name = path.filename().map_ok(Path.display) ? |_| "Roc bundle produced an invalid archive name"
	if (name.is_empty() or name == "." or name == "..") Err("Roc bundle produced an invalid archive name") else Ok(name)
}

trim_newlines : Str -> Str
trim_newlines = |text| if (text.ends_with("\n")) trim_newlines(text.drop_suffix("\n")) else text

## Windows and Unix compiler receipts yield only the staged archive basename.
expect {
	windows: archive_name(["Created: \\\\?\\C:\\bundle stage\\hash.tar.zst\r"], Windows),
	unix: archive_name(["Created: /tmp/bundle stage/hash.tar.zst"], Unix),
} == { windows: Ok("hash.tar.zst"), unix: Ok("hash.tar.zst") }

## A successful compiler must report exactly one archive for the selected profile.
expect {
	missing: archive_name(["Compressed size: 1024 bytes"], Windows),
	duplicate: archive_name(["Created: one.tar.zst", "Created: two.tar.zst"], Unix),
} == {
	missing: Err("Roc bundle succeeded without reporting an archive"),
	duplicate: Err("Roc bundle reported more than one archive for the profile"),
}

host_files : Package -> List(Str)
host_files = |profile| {
	linux = "targets/x64v1glibc/libhost.a"
	match profile {
		Default => ["targets/x64mac/libhost.a", "targets/arm64mac/libhost.a", linux, "targets/x64win/host.lib"]
		Wayland => [linux]
	}
}

installer! : Build => Try({}, Str)
installer! = |build| {
	profiles = match build.profile {
		Default => LinkInputInstall.default_profiles
		Wayland => [Wayland]
	}
	candidate = variable!("ROC_RAY_LINK_INPUT_CANDIDATE")?
	source = if candidate.display().is_empty() {
		Locked({ lock: build.root.join("link-inputs.lock.json"), cache: LinkInputInstall.cache!()? })
	} else {
		Candidate(Path.from_os_str(candidate))
	}
	LinkInputInstall.install!({ root: build.root, destination: build.stage, profiles, targets_only: False }, source)
}

publish! : Path, Path, Path, Host => Try({}, Str)
publish! = |archive, final, output, host| {
	if archive.type!() != Ok(IsFile) {
		return Err("missing Roc bundle output: ${archive.display()}")
	}
	# Stage complete bytes on the output volume before renaming them into place.
	scratch = Env.create_temp_dir_in!(output, ".bundle-stage-publish.") ? |TempDirErr(cause)| cause.to_str()
	staged = scratch.join("archive")
	result = publish_archive!(archive, staged, final, host)
	match (result, scratch.delete_all!()) {
		(Ok({}), Ok({})) => Ok({})
		(Err(reason), Ok({})) => Err(reason)
		(Ok({}), Err(error)) => Err(path_error(error))
		(Err(reason), Err(error)) => Err("${reason}\n${path_error(error)}")
	}
}

publish_archive! : Path, Path, Path, Host => Try({}, Str)
publish_archive! = |archive, staged, final, host| {
	match host {
		Windows => PlatformSource.copy_tree!(archive, staged) ? PlatformSource.describe
		Unix => {
			child = Cmd.new("mv").args(["-f", archive.to_os_str(), staged.to_os_str()]).stdout(Inherit).stderr(Inherit).run!() ? describe_command_error
			require_success(child.status, "archive move")?
		}
	}
	Path.rename!(staged, final).map_err(path_error)
}

require_success : [Exited(I32), Signaled(I32)], Str -> Try({}, Str)
require_success = |status, command|
	match status {
		Exited(0) => Ok({})
		Exited(code) => Err("${command} exited with code ${code.to_str()}")
		Signaled(signal) => Err("${command} was terminated by signal ${signal.to_str()}")
	}

archive_plan : List(Str) -> { modules : List(Str), notices : List(Str), libraries : List(Str), stubs : List(Str), provenance : List(Str) }
archive_plan = |paths| {
	modules = ["main.roc"].concat(paths.keep_if(|name| name != "main.roc" and name.ends_with(".roc")))
	notices = paths.keep_if(|name| name.starts_with("licenses/") and name.split_on("/").len() == 2).sort_with(by_name)
	native = paths.keep_if(|name| name.starts_with("targets/") and name.split_on("/").len() == 3).sort_with(by_name)
	libraries = [".a", ".o", ".lib", ".so"].fold([], |files, suffix| files.concat(native.keep_if(|name| name.ends_with(suffix))))
	stubs = paths.keep_if(|name| name.starts_with("targets/macos-sysroot/") and name.ends_with(".tbd"))
	provenance = ["interfaces.json", "manifest.json", "PROVENANCE.md"]
		.map(|name| "targets/macos-sysroot/${name}")
		.keep_if(|name| paths.contains(name))
	{ modules, notices, libraries, stubs, provenance }
}

file_names! : Path, Str => Try(List(Str), Str)
file_names! = |directory, prefix| {
	var $names = []
	for child in directory.list!() ? path_error {
		filename = child.filename() ? |_| "bundle entry needs a filename"
		name = filename.to_str() ? |_| "bundle filenames must be UTF-8"
		path = if (prefix.is_empty()) name else "${prefix}/${name}"
		match child.type!() ? path_error {
			IsDir => {
				$names = $names.concat(file_names!(child, path)?)
			}
			IsFile => {
				$names = $names.append(path)
			}
			_ => {}
		}
	}
	Ok($names)
}

by_name : Str, Str -> [Before, Same, After]
by_name = |left, right| by_bytes(left.to_utf8(), right.to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as xs], [y, .. as ys]) => if (x < y) Before else if (x > y) After else by_bytes(xs, ys)
	}

root! : () => Try(Path, Str)
root! = || {
	directory = ScriptLocation.directory!("bundle.roc") ? |_| "could not locate the scripts directory"
	directory.parent().map_err(|_| "could not locate the repository")
}

variable! : Str => Try(OsStr, Str)
variable! = |key|
	match Env.var!(OsStr.from_str(key)) {
		Ok(value) => Ok(value)
		Err(VarNotFound(_)) => Ok(OsStr.from_str(""))
		Err(EnvErr(cause)) => Err(cause.to_str())
	}

describe_command_error = |error|
	match error {
		CmdErr(cause) => cause.to_str()
		Interrupted => "bundle command was interrupted"
	}

missing_host = |path| "missing required bundle input: ${path.display()}\nhint: run zig build before bundling"

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

copy_error = |CopyErr(detail)| "could not copy ${detail.source.display()} to ${detail.destination.display()} (${detail.operation}): ${detail.error.to_str()}"

## The old x11 name keeps resolving to the default package.
expect ["default", "x11", "wayland", "other"].map(selected_package) == [Ok(Default), Ok(Default), Ok(Wayland), Err("unknown platform package 'other' (expected default or wayland)")]

## Windows recognizes native separators and drive-relative paths without rebasing bare compiler names.
expect {
	inputs = ["roc", "roc.exe", "./roc", ".\\tools with spaces\\roc.exe", "C:roc.exe", "d:roc.exe", "1:roc.exe", "\\\\?\\D:\\Roc\\roc.exe"]
	{
		windows: inputs.map(|path| compiler_is_path(path, Windows)),
		unix: inputs.map(|path| compiler_is_path(path, Unix)),
	} == { windows: [False, False, True, True, True, True, False, True], unix: [False, False, True, False, False, False, False, False] }
}

## The separator leaves any subsequent platform-looking arguments for Roc.
expect {
	args = ["--host=wayland", "--limit=5", "--", "--platform", "other"].map(OsStr.from_str)
	result = parse(args, defaults)
	result.map_ok(|value| { profile: value.profile, forward: value.forward.map(OsStr.display) })
		== Ok({ profile: "wayland", forward: ["--limit=5", "--platform", "other"] })
}

## A compiled worker can select a checkout without moving its executable.
expect {
	located = parse(["--root", "fixture repository"].map(OsStr.from_str), defaults)
	missing = parse(["--root"], defaults).map_ok(|options| options.profile)
	{ located: located.map_ok(|options| options.root.map_ok(Path.display)), missing }
		== { located: Ok(Ok("fixture repository")), missing: Err(Invalid("--root requires a directory")) }
}

## Main comes first and library groups preserve the bundle input ordering.
expect {
	plan = archive_plan(["Graph.roc", "targets/t/libm.so", "targets/t/crt.o", "targets/t/libhost.a", "main.roc", "targets/t/with spaces.lib", "targets/t/nested/ignored.a"])
	{ modules: plan.modules, libraries: plan.libraries } == { modules: ["main.roc", "Graph.roc"], libraries: ["targets/t/libhost.a", "targets/t/crt.o", "targets/t/with spaces.lib", "targets/t/libm.so"] }
}
