#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Env
import cli.IOErr
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.System
import src/Run
import src/ScriptLocation

usage = Str.join_with(
	[
		"Usage: scripts/profile_roc_build.roc <roc-file> [seconds]",
		"",
		"Profiles a Roc build with Linux perf and prints the top call stacks.",
		"",
		"Environment:",
		"  ROC             Roc compiler to run (default: roc)",
		"  PERF            perf executable to run (default: perf)",
		"  PERF_OUT        perf data path (default: /tmp/roc-build-<name>.perf.data)",
		"  PERF_EVENT      perf event (default: cycles:u)",
		"  PERF_FREQ       samples per second (default: 99)",
		"  PERCENT_LIMIT   perf report percentage cutoff (default: 5)",
		"",
		"Resolve relative source paths from the checkout and relative paths in",
		"ROC, PERF and PERF_OUT from the invoking directory.",
		"",
		"Example:",
		"  scripts/profile_roc_build.roc examples/cave_climb/main.roc 20",
	],
	"\n",
)

Request : { source : Str, seconds : Str }

Settings : { roc : Str, perf : Str, output : Str, event : Str, frequency : Str, cutoff : Str }

Failure : [
	CommandFailed(Run.Error),
	CouldNotFind({ program : Str, tool : [Perf, Roc] }),
	CouldNotResolve({ name : Str, path : Path, cause : IOErr }),
	ScriptRootUnavailable,
	InvalidSetting(Str),
]

## Record a Linux perf trace and show cumulative and self-time views.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	match request(args.map(OsStr.display)) {
		Err(Usage) => {
			Run.say!(usage).map_err(|_| Exit(1))?
			Err(Exit(2))
		}
		Ok(profile_request) =>
			match System.target!().os() {
				Linux(_) => match run!(profile_request) {
					Ok(0) => Ok({})
					Ok(code) => Err(Exit(code))
					Err(error) => Run.fail!({ message: describe(error), code: 1 })
				}
				_ => Run.fail!({ message: "This script uses Linux perf and only runs on Linux.", code: 1 })
			}
	}
}

request : List(Str) -> Try(Request, [Usage])
request = |args|
	match args {
		["-h", ..] | ["--help", ..] => Err(Usage)
		[source] | [source, ""] => Ok({ source, seconds: "20" })
		[source, seconds] => Ok({ source, seconds })
		_ => Err(Usage)
	}

output_path : Str -> Str
output_path = |source| {
	name = source.split_on("/").keep_if(|part| !part.is_empty()).last() ?? source
	"/tmp/roc-build-${name.drop_suffix(".roc")}.perf.data"
}

setting! : { name : Str, fallback : Str } => Try(Str, Failure)
setting! = |{ name, fallback }|
	match Env.var_str!(OsStr.from_str(name)) {
		Ok(value) if !value.is_empty() => Ok(value)
		Ok(_) | Err(VarNotFound(_)) => Ok(fallback)
		Err(_) => Err(InvalidSetting(name))
	}

settings! : Request => Try(Settings, Failure)
settings! = |profile_request| {
	output = setting!({ name: "PERF_OUT", fallback: output_path(profile_request.source) })?
	Ok({
		roc: executable_setting!({ name: "ROC", fallback: "roc" })?,
		perf: executable_setting!({ name: "PERF", fallback: "perf" })?,
		output: absolute_setting!("PERF_OUT", output)?,
		event: setting!({ name: "PERF_EVENT", fallback: "cycles:u" })?,
		frequency: setting!({ name: "PERF_FREQ", fallback: "99" })?,
		cutoff: setting!({ name: "PERCENT_LIMIT", fallback: "5" })?,
	})
}

executable_setting! : { name : Str, fallback : Str } => Try(Str, Failure)
executable_setting! = |parameter| {
	program = setting!(parameter)?
	if (program.contains("/")) absolute_setting!(parameter.name, program) else Ok(program)
}

absolute_setting! : Str, Str => Try(Str, Failure)
absolute_setting! = |name, value| {
	path = Path.utf8(value).absolute!() ? |PathErr(cause, failed_path)| CouldNotResolve({ name, path: failed_path, cause })
	Ok(path.display())
}

script_root! : () => Try(Path, Failure)
script_root! = || {
	scripts_dir = ScriptLocation.directory!("profile_roc_build.roc").map_err(|_| ScriptRootUnavailable)?
	scripts_dir.parent().map_err(|_| ScriptRootUnavailable)
}

find_executable! : { program : Str, tool : [Perf, Roc] } => Try({}, Failure)
find_executable! = |{ program, tool }| {
	check = match tool {
		Perf => "command -v \"$1\" >/dev/null"
		Roc => "command -v \"$1\" >/dev/null || test -x \"$1\""
	}
	status = Run.exit_code!({ program: "bash", args: ["-c", check, "profile-roc-build", program] }) ? CommandFailed
	if (status == 0) Ok({}) else Err(CouldNotFind({ program, tool }))
}

record_command : { root : Str, request : Request, settings : Settings } -> Run.Command
record_command = |{ root, request: profile_request, settings }| {
	# Only the recording uses the checkout as its working directory.
	{
		program: "env",
		args: [
			"-C",
			root,
			"timeout",
			profile_request.seconds,
			settings.perf,
			"record",
			"--quiet",
			"-F",
			settings.frequency,
			"-e",
			settings.event,
			"-g",
			"-o",
			settings.output,
			"--",
			settings.roc,
			"build",
			profile_request.source,
		],
	}
}

report_command : { view : [Cumulative, SelfTime], settings : Settings } -> Run.Command
report_command = |{ view, settings }| {
	{ flag, lines } = match view {
		Cumulative => { flag: "--children", lines: "1,180p" }
		SelfTime => { flag: "--no-children", lines: "1,120p" }
	}
	# Drain perf's stream after the display limit and retain either exit failure.
	{
		program: "bash",
		args: [
			"-o",
			"pipefail",
			"-c",
			"\"$1\" report --stdio \"$2\" --percent-limit \"$3\" -i \"$4\" | sed -n \"$5\"",
			"profile-roc-build",
			settings.perf,
			flag,
			settings.cutoff,
			settings.output,
			lines,
		],
	}
}

record_message : { code : I32, seconds : Str } -> Str
record_message = |{ code, seconds }|
	match code {
		0 => "roc build completed before the timeout."
		124 => "roc build timed out after ${seconds}s; reporting collected samples."
		_ => "roc build/perf exited with status ${code.to_str()}; reporting collected samples if available."
	}

run! : Request => Try(I32, Failure)
run! = |profile_request| {
	root = script_root!()?
	settings = settings!(profile_request)?
	find_executable!({ program: settings.perf, tool: Perf })?
	find_executable!({ program: settings.roc, tool: Roc })?
	Run.say!("Profiling: ${settings.roc} build ${profile_request.source}\nTimeout:   ${profile_request.seconds}s\nEvent:     ${settings.event}\nOutput:    ${settings.output}\n") ? CommandFailed
	status = Run.exit_code!(record_command({ root: root.display(), request: profile_request, settings })) ? CommandFailed
	Run.say!(record_message({ code: status, seconds: profile_request.seconds })) ? CommandFailed
	match Path.size_in_bytes!(Path.utf8(settings.output)) {
		Ok(bytes) if bytes > 0 => {
			Run.say!("\nTop cumulative call stacks:") ? CommandFailed
			first = Run.exit_code!(report_command({ view: Cumulative, settings })) ? CommandFailed
			if first != 0 {
				return Ok(first)
			}
			Run.say!("\nTop self-time symbols:") ? CommandFailed
			second = Run.exit_code!(report_command({ view: SelfTime, settings })) ? CommandFailed
			Ok(if (second == 0) status else second)
		}
		_ => {
			_ = Stderr.line!("No perf data was written to ${settings.output}")
			Ok(status)
		}
	}
}

describe : Failure -> Str
describe = |error|
	match error {
		CommandFailed(cause) => Run.describe(cause)
		CouldNotFind({ program, tool }) =>
			match tool {
				Perf => "Could not find perf executable: ${program}"
				Roc => "Could not find Roc compiler: ${program}"
			}
		CouldNotResolve({ name, path, cause }) => "Could not resolve ${name} path ${path.display()}. ${cause.to_str()}"
		ScriptRootUnavailable => "Could not locate the repository for the Roc build."
		InvalidSetting(name) => "Could not read ${name} as text."
	}

## The default window is twenty seconds.
expect {
	source = "examples/cave_climb/main.roc"
	[request([source]), request([source, ""])] == [Ok({ source, seconds: "20" }), Ok({ source, seconds: "20" })]
}

## Help and excess arguments return the usage outcome.
expect [[], ["--help"], ["file.roc", "1", "extra"]].map(request) == [Err(Usage), Err(Usage), Err(Usage)]

## The default output file uses the target's base name.
expect output_path("examples/cave_climb/main.roc") == "/tmp/roc-build-main.perf.data"

## The timeout report retains the requested window.
expect record_message({ code: 124, seconds: "2.5" }) == "roc build timed out after 2.5s; reporting collected samples."

## Recording arguments preserve data paths and compiler names containing spaces.
expect record_command({
	root: "/work/tree with spaces",
	request: { source: "main.roc", seconds: "1" },
	settings: { roc: "/tools/roc release", perf: "perf", output: "a b.data", event: "cycles:u", frequency: "99", cutoff: "5" },
}) == { program: "env", args: ["-C", "/work/tree with spaces", "timeout", "1", "perf", "record", "--quiet", "-F", "99", "-e", "cycles:u", "-g", "-o", "a b.data", "--", "/tools/roc release", "build", "main.roc"] }
