#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Duration
import cli.IOErr
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.System
import src/Run
import src/WaylandBundle

## Inspect the Wayland bundle, then compile the staged fixture while the
## packaging supervisor is serving the bundle.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	arguments = match args {
		[separator, .. as rest] if separator == "--" => rest
		_ => args
	}
	outcome = match arguments {
		[phase, archive] if phase == "inspect" => inspect!(Path.from_os_str(archive))
		[phase, entry, name, opt, timeout, trace] if phase == "staged" and (trace == "quiet" or trace == "verbose") => {
			deadline = match timeout_nanos(timeout.display()) {
				Ok(parsed) => parsed
				Err(message) => return Run.fail!({ message, code: 2 })
			}
			compile!({
				entry: Path.from_os_str(entry),
				name: name.display(),
				opt: opt.display(),
				deadline,
				verbose: trace == "verbose",
			})
		}
		_ => return Run.fail!({ message: "usage: check_wayland_bundle.roc inspect BUNDLE | staged ENTRY NAME OPT TIMEOUT_SECS quiet|verbose", code: 2 })
	}
	match outcome {
		Ok(Bool.True) => Ok({})
		Ok(Bool.False) => Err(Exit(1))
		Err(message) => Run.fail!({ message, code: 1 })
	}
}

inspect! : Path => Try(Bool, Str)
inspect! = |bundle| {
	name = bundle.filename().map_ok(Path.display) ?? bundle.display()
	# The tar reader allows 64 MiB of member data and up to 2,048 headers.
	# Leave room for their block padding without buffering arbitrary output.
	archive_limit = 70 * 1024 * 1024
	output = match Cmd.new("zstd").args(["-dc", "--", bundle.to_os_str()]).timeout(Duration.seconds(60)).output_limit(MaxBytes(archive_limit)).run!() {
		Ok(ran) => ran
		Err(CmdErr(Cmd.Err.StartFailed(NotFound, _))) =>
			return Err("zstd executable not found; cannot inspect bundle contents")
		Err(CmdErr(Cmd.Err.OutputLimitExceeded(_))) =>
			return Err("uncompressed Wayland archive exceeds 70 MiB: ${name}")
		Err(CmdErr(cause)) => return Err(cause.to_str())
		Err(Interrupted) => return Err("Wayland bundle inspection was interrupted")
	}
	if output.status != Exited(0) {
		return Err("failed to decompress ${name}: ${Str.from_utf8_lossy(output.stderr_bytes)}")
	}
	findings = WaylandBundle.inspect(output.stdout_bytes) ? |error| match error {
		InvalidArchive(InvalidHeader) => "invalid tar headers in ${name}"
		InvalidArchive(UnsafeMember) => "unexpected or unsafe tar member in ${name}"
		InvalidArchive(ExtractionLimits) => "archive exceeds the tar content limits in ${name}"
		InvalidMainSource => "Wayland main.roc is not UTF-8 in ${name}"
	}
	for finding in findings {
		Run.say!("  ${WaylandBundle.describe(finding)}") ? Run.describe
	}
	Ok(findings.is_empty())
}

CompileSettings : { entry : Path, name : Str, opt : Str, deadline : U64, verbose : Bool }

compile! : CompileSettings => Try(Bool, Str)
compile! = |{ entry, name, opt, deadline, verbose }| {
	compilation = match System.target!().os() {
		Linux(_) => Build(opt)
		_ => Check
	}
	{ verb, progress } = match compilation {
		Build(_) => { verb: "build", progress: "Building" }
		Check => { verb: "check", progress: "Checking" }
	}
	dir = entry.parent() ? |_| "staged example has no parent directory"
	file = entry.filename() ? |_| "staged example has no filename"
	args = WaylandBundle.compile_args(compilation, file.display())
	command = { program: "roc", args }
	child = Cmd.new("roc").args(args.map(OsStr.from_str)).cwd(dir).stdin(Inherit)
		.timeout(Duration.nanos(deadline)).output_limit(NoLimit)
	result = if verbose {
		Run.say!("  Running: ${Run.show(command)} (in ${dir.display()})") ? Run.describe
		child.inherit_stdio().run!()
	} else {
		child.run!()
	}
	ok = match result {
		Ok(output) => {
			if output.status != Exited(0) and !verbose {
				write_output!({ stdout_bytes: output.stdout_bytes, stderr_bytes: output.stderr_bytes })?
			}
			output.status == Exited(0)
		}
		Err(CmdErr(Cmd.Err.TimedOut(partial))) => {
			seconds = (deadline.to_f64() / 1000000000).round_to_u64_try() ?? 0
			Run.say!("\nwayland bundle ${verb} ${name}: timed out after ${seconds.to_str()}s: ${Run.show(command)}") ? Run.describe
			write_output!(partial)?
			Bool.False
		}
		Err(CmdErr(cause)) => return Err(Run.describe(CouldNotRun(command, cause)))
		Err(Interrupted) => return Err(Run.describe(CommandInterrupted(command)))
	}
	status = if (ok) "ok" else "FAILED"
	Run.say!("  ${progress} ${name} against Wayland bundle URL... ${status}") ? Run.describe
	Ok(ok)
}

write_output! : Cmd.PartialOutput => Try({}, Str)
write_output! = |{ stdout_bytes, stderr_bytes }| {
	if !stdout_bytes.is_empty() {
		Run.say!(Str.from_utf8_lossy(stdout_bytes)) ? Run.describe
	}
	if !stderr_bytes.is_empty() {
		Stderr.line!(Str.from_utf8_lossy(stderr_bytes)) ? |error| match error {
			StderrErr(cause) => cause.to_str()
			Interrupted => "stderr write was interrupted"
		}
	}
	Ok({})
}

timeout_nanos : Str -> Try(U64, Str)
timeout_nanos = |text| {
	seconds = F64.from_str(text) ? |_| "invalid ROC_RAY_TEST_TIMEOUT: ${text}"
	(seconds * 1000000000).ceiling_to_u64_try().map_err(|_| "invalid ROC_RAY_TEST_TIMEOUT: ${text}")
}

## The compilation deadline retains fractional seconds.
expect timeout_nanos("0.125") == Ok(125000000)

## A malformed deadline is refused before launching the compiler.
expect timeout_nanos("soon") == Err("invalid ROC_RAY_TEST_TIMEOUT: soon")
