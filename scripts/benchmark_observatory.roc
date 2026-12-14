#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.Monotonic
import cli.OsStr
import cli.Path
import cli.Stdout
import src/BenchmarkOrder
import src/ObservatoryBenchmark
import src/ObservatoryBenchmarkCapture
import src/PlatformSource
import src/ReleaseDocs
import src/Run

usage = "usage: scripts/benchmark_observatory.roc [--frames N] [--warmups N] [--repeats N] [--seed N] [--json-out FILE] [--markdown-out FILE] [--skip-platform-build | --executable FILE]"

Options : {
	frames : U64,
	warmups : U64,
	repeats : U64,
	seed : I128,
	json_out : [Skip, Write(Path)],
	markdown_out : [Skip, Write(Path)],
	executable : [Build, Prebuilt(Path)],
	skip_platform_build : Bool,
}

Methodology : {
	frames : U64,
	warmups : U64,
	repeats : U64,
	seed : I128,
	randomized_within_repetition : Bool,
	timing_is_report_only : Bool,
}

## Benchmark the deterministic headless app in five recording modes. The
## reports describe timings without pass thresholds.
##
##     blueprint run benchmark-observatory -- --json-out zig-out/observatory-benchmark.json
##
## With a previously built RocRay host, use --skip-platform-build to compile
## only the workload. --executable runs a matching workload built separately.
## Use enough frames for the deliberately slow writer to exercise loss.
##
## The JSON preserves the benchmark fields and reports the active Roc
## tooling compiler in the machine description. Captures live in scratch
## and are discarded after their facts have been checked.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args|
	match parse(args.map(OsStr.display)) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(reason)) => Run.fail!({ message: "${usage}\nerror: ${reason}", code: 2 })
		Ok(options) =>
			match benchmark!(options) {
				Ok({}) => Ok({})
				Err(reason) => Run.fail!({ message: "error: ${reason}", code: 1 })
			}
	}

parse : List(Str) -> Try(Options, ReleaseDocs.OptionError)
parse = |args| {
	values = ReleaseDocs.options(
		normalize_numbers(args.keep_if(|arg| arg != "--skip-platform-build")),
		["--frames", "--warmups", "--repeats", "--seed", "--json-out", "--markdown-out", "--executable"],
	)?
	frames = parse_number(values, "--frames", "20000")?
	warmups = parse_number(values, "--warmups", "2")?
	repeats = parse_number(values, "--repeats", "9")?
	seed = parse_number(values, "--seed", "178")?
	frames_u64 = frames.to_u64_try() ? |_| Invalid("frames/repeats must be positive and warmups non-negative")
	warmups_u64 = warmups.to_u64_try() ? |_| Invalid("frames/repeats must be positive and warmups non-negative")
	repeats_u64 = repeats.to_u64_try() ? |_| Invalid("frames/repeats must be positive and warmups non-negative")
	if frames_u64 == 0 or repeats_u64 == 0 {
		return Err(Invalid("frames/repeats must be positive and warmups non-negative"))
	}
	if warmups > I64.highest.to_i128() or repeats > I64.highest.to_i128() {
		return Err(Invalid("warmups and repeats must fit a signed sample index"))
	}
	Ok({
		frames: frames_u64,
		warmups: warmups_u64,
		repeats: repeats_u64,
		seed,
		json_out: values.get("--json-out").map_ok(|value| Write(Path.utf8(value))) ?? Skip,
		markdown_out: values.get("--markdown-out").map_ok(|value| Write(Path.utf8(value))) ?? Skip,
		executable: values.get("--executable").map_ok(|value| Prebuilt(Path.utf8(value))) ?? Build,
		skip_platform_build: args.contains("--skip-platform-build"),
	})
}

# A signed integer can appear either after its option or in --name=value.
normalize_numbers : List(Str) -> List(Str)
normalize_numbers = |args|
	match args {
		[flag, value, .. as rest] if ["--seed", "--frames", "--repeats", "--warmups"].contains(flag) and value.starts_with("-") and !value.starts_with("--") =>
			normalize_numbers(rest).prepend("${flag}=${value}")
		[argument, .. as rest] => normalize_numbers(rest).prepend(argument)
		[] => []
	}

parse_number : Dict(Str, Str), Str, Str -> Try(I128, ReleaseDocs.OptionError)
parse_number = |values, key, fallback|
	I128.from_str((values.get(key) ?? fallback).trim()).map_err(|_| Invalid("${key} must be an integer"))

benchmark! : Options => Try({}, Str)
benchmark! = |options| {
	root = Path.canonicalize!(".") ? path_error
	samples = Env.with_temp_dir!(
		|scratch| {
			executable = obtain_executable!(root, scratch, options)?
			directory = scratch.join("samples")
			directory.create_dir!() ? path_error
			collect!({ executable, directory, frames: options.frames, warmups: options.warmups, repeats: options.repeats, seed: options.seed })
		},
	) ? |error|
		match error {
			CallbackErr(reason) => reason
			TempDirErr(cause) => "could not stage benchmark: ${cause.to_str()}"
			CleanupErr(cause, path) => "could not remove ${path.display()}: ${cause.to_str()}"
			CallbackAndCleanupErr(reason, cause, path) => "${reason}\ncould not remove ${path.display()}: ${cause.to_str()}"
		}
	summary = ObservatoryBenchmark.summarize(samples) ? |Failed(reason)| reason
	markdown = ObservatoryBenchmark.markdown(summary)
	match options.json_out {
		Skip => {}
		Write(path) => {
			methodology : Methodology
			methodology = {
				frames: options.frames,
				warmups: options.warmups,
				repeats: options.repeats,
				seed: options.seed,
				randomized_within_repetition: True,
				timing_is_report_only: True,
			}
			system = Run.capture!({ program: "uname", args: ["-srm"] }) ? Run.describe
			processor = Run.capture!({ program: "uname", args: ["-p"] }) ? Run.describe
			version = Run.capture!({ program: "roc-stable", args: ["version"] }) ? Run.describe
			machine = Dict.empty().insert("platform", system.trim()).insert("processor", processor.trim()).insert("roc_stable", version.trim().drop_prefix("Roc compiler version "))
			report = { format_version: 1.U64, methodology, machine, summary, samples }
			encoded = Json.to_str_try(report) ? |_| "could not encode the benchmark report"
			write!(path, encoded.concat("\n"))?
		}
	}
	match options.markdown_out {
		Skip => {}
		Write(path) => write!(path, markdown)?
	}
	Stdout.write!(markdown).map_err(|_| "could not write the benchmark report")
}

obtain_executable! : Path, Path, Options => Try(Path, Str)
obtain_executable! = |root, scratch, options|
	match options.executable {
		Prebuilt(path) => path.canonicalize!().map_err(path_error)
		Build => {
			if !options.skip_platform_build {
				_ = run_setup!("zig", ["build", "-Doptimize=ReleaseFast"], root)?
			}
			interfaces : PlatformSource.Interfaces
			interfaces = match Env.var_str!("ROC_RAY_MACOS_INTERFACES_DIR") {
				Ok("") | Err(VarNotFound(_)) => FromTargets
				Ok(value) => Override(Path.utf8(value))
				Err(_) => return Err("ROC_RAY_MACOS_INTERFACES_DIR is not valid text")
			}
			PlatformSource.stage!({ root, destination: scratch.join("platform"), interfaces }) ? PlatformSource.describe
			app_dir = scratch.join("tests/observatory_perf")
			app_dir.create_all!() ? path_error
			Path.copy!(root.join("tests/observatory_perf/main.roc"), app_dir.join("main.roc")) ? |CopyErr(detail)| detail.error.to_str()
			compiler = match Env.var_str!("ROC") {
				Ok(value) => value
				Err(VarNotFound(_)) => "roc"
				Err(_) => return Err("ROC is not valid text")
			}
			_ = run_setup!(compiler, ["build", "main.roc", "--max-transitive-mb=512"], app_dir)?
			Ok(app_dir.join("main"))
		}
	}

run_setup! : Str, List(Str), Path => Try({}, Str)
run_setup! = |program, args, directory| {
	command = Cmd.new(OsStr.from_str(program)).args(args.map(OsStr.from_str)).cwd(directory).stdout(Inherit).stderr(Inherit).manage_tree(True)
	output = command.run!() ? |error| "could not run ${program}: ${Str.inspect(error)}"
	match output.status {
		Exited(0) => Ok({})
		Exited(code) => Err("${program} ${Str.join_with(args, " ")} exited with code ${code.to_str()}")
		Signaled(signal) => Err("${program} ${Str.join_with(args, " ")} was terminated by signal ${signal.to_str()}")
	}
}

Session : { executable : Path, directory : Path, frames : U64, warmups : U64, repeats : U64, seed : I128 }

collect! : Session => Try(List(ObservatoryBenchmark.Sample), Str)
collect! = |session| {
	var $rng = BenchmarkOrder.seeded(session.seed)
	var $samples = []
	var $warmup = 0.U64
	while $warmup < session.warmups {
		($rng, order) = BenchmarkOrder.shuffle($rng, ObservatoryBenchmark.modes)
		_ = run_order!(session, order, -($warmup + 1).to_i64_wrap())?
		$warmup = $warmup + 1
	}
	var $repeat = 0.U64
	while $repeat < session.repeats {
		($rng, order) = BenchmarkOrder.shuffle($rng, ObservatoryBenchmark.modes)
		$samples = $samples.concat(run_order!(session, order, $repeat.to_i64_wrap())?)
		$repeat = $repeat + 1
	}
	Ok($samples)
}

run_order! : Session, List(Str), I64 => Try(List(ObservatoryBenchmark.Sample), Str)
run_order! = |session, order, repetition| {
	var $samples = []
	var $position = 0.U64
	for mode in order {
		sample = sample!({ executable: session.executable, directory: session.directory, frames: session.frames, mode, repetition, order: $position })?
		$samples = $samples.append(sample)
		$position = $position + 1
	}
	Ok($samples)
}

RunSample : { executable : Path, directory : Path, frames : U64, mode : Str, repetition : I64, order : U64 }

sample! : RunSample => Try(ObservatoryBenchmark.Sample, Str)
sample! = |{ executable, directory, frames, mode, repetition, order }| {
	rep = if (repetition >= 0 and repetition < 10) "0${repetition.to_str()}" else repetition.to_str()
	capture = directory.join("${rep}-${order.to_str()}-${mode}.rrstats")
	slow = mode == "full_slow_writer"
	detail = if (slow) "full" else mode
	buffer = if (slow) "1" else "512"
	args = ["--host-headless", "--host-headless-frames=${frames.to_str()}"]
	run_args = if mode == "disabled" {
		args
	} else {
		args.concat([
			"--host-stats-output=${capture.display()}",
			"--host-stats-detail=${detail}",
			"--host-stats-max-mib=128",
			"--host-stats-buffer-mib=${buffer}",
			# The cost measured is that of a user's own recording, which a
			# headless run no longer has by default.
			"--host-stats-payloads=none",
			"--host-stats-full-buffer=drop",
		])
	}
	child = Cmd.new(executable.to_os_str()).args(run_args.map(OsStr.from_str)).cwd(directory).manage_tree(True)
	command = if (slow) child.env("ROC_RAY_OBSERVATORY_BENCH_WRITER_DELAY_MS", OsStr.from_str(ObservatoryBenchmarkCapture.slow_writer_delay_ms)) else child
	start = Monotonic.now!()
	output = command.run!() ? |error| "${mode} run failed: ${Str.inspect(error)}"
	elapsed = start.elapsed!().to_nanos()
	stderr = Str.from_utf8_lossy(output.stderr_bytes)
	match output.status {
		Exited(0) => {}
		Exited(code) => return Err("${mode} run failed (${code.to_str()}): ${stderr}")
		Signaled(signal) => return Err("${mode} run failed (-${signal.to_str()}): ${stderr}")
	}
	if elapsed == 0 {
		return Err("${mode} run did not measure a positive wall duration")
	}
	(facts, bytes) = if mode == "disabled" {
		({ rows_written: 0, omitted_events: 0, drain_duration_ns: 0 }, 0)
	} else {
		captured = ObservatoryBenchmarkCapture.facts!(capture, { frames, detail, slow }) ? |Failed(reason)| {
			diagnostic = stderr.trim()
			if !diagnostic.is_empty() and (reason.starts_with("invalid capture schema") or reason.starts_with("cannot open capture")) {
				"${mode}: ${reason}\n${diagnostic}"
			} else {
				reason
			}
		}
		size = capture.size_in_bytes!() ? path_error
		capture.delete!() ? path_error
		(captured, size)
	}
	Ok({
		rows_written: facts.rows_written,
		omitted_events: facts.omitted_events,
		drain_duration_ns: facts.drain_duration_ns,
		repetition,
		order,
		mode,
		elapsed_ns: elapsed,
		frames,
		cycles_per_second: (frames.to_u128() * 1_000_000_000).to_f64() / elapsed.to_f64(),
		capture_bytes: bytes,
	})
}

write! : Path, Str => Try({}, Str)
write! = |path, data| {
	absolute = path.absolute!() ? path_error
	parent = absolute.parent() ? |_| "could not resolve output directory for ${path.display()}"
	parent.create_all!() ? path_error
	absolute.write_utf8!(data).map_err(path_error)
}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"
