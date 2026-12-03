#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import src/AllocationProfile
import src/ReleaseDocs
import src/Run

usage = "usage: scripts/profile-example-allocations.roc [EXAMPLE ...] [--frames N] [--build] [--json] [--sizes]"

Options : { names : List(Str), frames : U64, build : Bool, json : Bool, sizes : Bool }

BadArgs : [Help, Invalid(Str)]

## Profile existing Linux example executables using GDB with Python support.
##
##     blueprint run profile-example-allocations -- cave_climb top_down --frames 1000 --sizes
##
## --build uses the shared example driver and copies the executables beside their sources.
## The report subtracts one observed frame from the long run, including
## each allocation size and hosted-symbol count. JSON keeps the same
## counters and rates. GDB runs the breakpoint callbacks from the template.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	defaults = { names: [], frames: 120, build: False, json: False, sizes: False }
	match parse(args.map(OsStr.display), defaults, True) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(reason)) => Run.fail!({ message: "${usage}\nerror: ${reason}", code: 2 })
		Ok(options) => {
			if options.frames < 2 {
				return Run.fail!({ message: "${usage}\nerror: --frames must be at least 2", code: 2 })
			}
			system = Run.capture!({ program: "uname", args: ["-s"] }) ? |error| {
				_ = Run.fail!({ message: "error: ${Run.describe(error)}", code: 1 })
				Exit(1)
			}
			if system.trim() != "Linux" {
				return Run.fail!({ message: "${usage}\nerror: allocation profiling currently requires Linux", code: 2 })
			}
			if !Cmd.check_available!("gdb") {
				return Run.fail!({ message: "${usage}\nerror: allocation profiling requires gdb on PATH", code: 2 })
			}
			if !Cmd.check_available!("nm") {
				return Run.fail!({ message: "${usage}\nerror: hosted-call profiling requires nm on PATH", code: 2 })
			}
			match profile!(options) {
				Ok(output) => Run.say!(output).map_err(|_| Exit(1))
				Err(reason) => Run.fail!({ message: "error: ${reason}", code: 1 })
			}
		}
	}
}

parse : List(Str), Options, Bool -> Try(Options, BadArgs)
parse = |args, options, flags|
	match args {
		[] => Ok(options)
		["--", .. as rest] if flags => parse(rest, options, False)
		["-h", ..] | ["--help", ..] if flags => Err(Help)
		["--build", .. as rest] if flags => parse(rest, { ..options, build: True }, True)
		["--json", .. as rest] if flags => parse(rest, { ..options, json: True }, True)
		["--sizes", .. as rest] if flags => parse(rest, { ..options, sizes: True }, True)
		["--frames", value, .. as rest] if flags and !value.starts_with("--") => parse_frames(value, rest, options)
		[argument, .. as rest] if flags and argument.starts_with("--frames=") => parse_frames(argument.drop_prefix("--frames="), rest, options)
		[argument, ..] if flags and argument.starts_with("-") and argument != "-" => Err(Invalid("unrecognized argument or missing value: ${argument}"))
		[name, .. as rest] => parse(rest, { ..options, names: options.names.append(name) }, flags)
	}

parse_frames : Str, List(Str), Options -> Try(Options, BadArgs)
parse_frames = |value, rest, options| {
	count = I128.from_str(value.trim()) ? |_| Invalid("--frames must be an integer")
	# Delay range validation until options have been parsed, like argparse.
	frames = if (count < 0) 0 else (count.to_u64_try() ? |_| Invalid("--frames is outside the supported range"))
	parse(rest, { ..options, frames }, True)
}

profile! : Options => Try(Str, Str)
profile! = |{ names, frames, build, json, sizes }| {
	root = find_root!()?
	examples = find_examples!(root, names)?
	if build {
		build_examples!(root)?
	}
	var $rows = []
	for example in examples {
		binary = example.join("main")
		if !file_present!(binary)? {
			return Err("missing ${binary.display()}; rerun with --build")
		}
		one_frame = sample!(binary, example, 1)?
		many_frames = sample!(binary, example, frames)?
		steady_state = AllocationProfile.subtract_startup(one_frame, many_frames) ? |Failed(reason)| reason
		name = example.filename() ? |_| "could not determine the example name: ${example.display()}"
		$rows = $rows.append({ example: name.display(), one_frame, many_frames, steady_state })
	}
	if json {
		Json.to_str_try({ frames, examples: $rows }).map_err(|_| "could not encode allocation stats")
	} else {
		Ok(AllocationProfile.table($rows, sizes))
	}
}

find_root! : () => Try(Path, Str)
find_root! = || {
	name = Env.program_name!() ? |_| "could not locate the allocation profiler"
	script = Path.from_os_str(name).canonicalize!() ? path_error
	directory = script.parent() ? |_| "could not locate the allocation profiler's parent directory"
	basename = directory.filename() ? |_| "could not locate the allocation profiler's directory name"
	if basename.display() == "scripts" {
		directory.parent().map_err(|_| "could not locate the repository root")
	} else {
		Path.canonicalize!(".").map_err(path_error)
	}
}

find_examples! : Path, List(Str) => Try(List(Path), Str)
find_examples! = |root, requested| {
	directory = root.join("examples")
	var $examples = []
	if requested.is_empty() {
		children = directory.list!() ? path_error
		for candidate in children {
			if file_present!(candidate.join("main.roc"))? {
				$examples = $examples.append(candidate)
			}
		}
		return Ok($examples.sort_with(|a, b| AllocationProfile.by_name(a.display(), b.display())))
	}
	for name in requested {
		base = ReleaseDocs.display_path(name).split_on("/").last() ?? ""
		parts = base.split_on(".")
		stem =
			if parts.len() <= 1 or (parts.len() == 2 and base.starts_with(".")) {
				base
			} else {
				Str.join_with(parts.take_first(parts.len() - 1), ".")
			}
		candidate = directory.join(stem)
		if !file_present!(candidate.join("main.roc"))? {
			return Err("unknown example: ${name}")
		}
		$examples = $examples.append(candidate)
	}
	Ok($examples)
}

file_present! : Path => Try(Bool, Str)
file_present! = |path|
	match path.canonicalize!() {
		Ok(resolved) => resolved.is_file!().map_err(path_error)
		Err(PathErr(NotFound, _)) | Err(PathErr(NotADirectory, _)) => Ok(False)
		Err(error) => Err(path_error(error))
	}

build_examples! : Path => Try({}, Str)
build_examples! = |root| {
	driver = root.join("scripts/all_tests.py")
	command = Cmd.new(driver.to_os_str()).args(["--roc-driver", "--runtime-only", "--headless-frames=1", "--copy-executables"])
	result = command.cwd(root).stdout(Inherit).stderr(Inherit).run!() ? |_| "failed to build examples"
	if result.status == Exited(0) {
		Ok({})
	} else {
		Err("failed to build examples")
	}
}

sample! : Path, Path, U64 => Try(AllocationProfile.Stats, Str)
sample! = |binary, directory, frames| {
	symbols = Run.capture!({ program: "nm", args: ["-g", "--defined-only", binary.display()] }) ? Run.describe
	machine = Run.capture!({ program: "uname", args: ["-m"] }) ? Run.describe
	register = AllocationProfile.size_register(machine.trim()) ? |Unsupported(arch)| "unsupported allocation-profiler architecture: ${arch}"
	commands = AllocationProfile.gdb_commands({ frames, register, symbols: AllocationProfile.hosted_symbols(symbols) })
	Env.with_temp_dir!(
		|scratch| {
			script = scratch.join("allocation.gdb")
			script.write_utf8!(commands) ? path_error
			debugger = Cmd.new("gdb")
				.args(["-q", "-batch", "-x", script.to_os_str(), "--args", binary.to_os_str()])
				.cwd(directory)
			result = debugger.run!() ? |error| "could not run GDB: ${Str.inspect(error)}"
			# GDB may exit with a different status from the inferior. The final
			# marker carries the inferior status and measurement completeness.
			AllocationProfile.parse_run({
				binary: "main",
				stdout: Str.from_utf8_lossy(result.stdout_bytes),
				stderr: Str.from_utf8_lossy(result.stderr_bytes),
			}).map_err(|Failed(reason)| reason)
		},
	).map_err(
		|error|
			match error {
				CallbackErr(reason) => reason
				TempDirErr(cause) => "could not stage GDB commands: ${cause.to_str()}"
				CleanupErr(cause, path) => "could not remove ${path.display()}: ${cause.to_str()}"
				CallbackAndCleanupErr(reason, cause, path) => "${reason}\ncould not remove ${path.display()}: ${cause.to_str()}"
			},
	)
}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"
