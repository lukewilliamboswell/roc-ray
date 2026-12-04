## Run an external program with explicit arguments and capture its output.
##
## ```roc
## encode! = |commands, input| {
##     match commands.run!({
##         program: "ffmpeg",
##         args: ["-y", "-i", input, "out.mp4"],
##         timeout_ms: 120_000,
##     }) {
##         Ok(output) if output.status == Exited(0) => Encoded("out.mp4")
##         Ok(output) => EncodeRefused(output.stderr)
##         Err(error) => EncodeFailed(error)
##     }
## }
## ```
##
## Call `run!` from a task to keep the frame loop drawing while the child
## runs. The program must be declared with `Command` exactly as the app names
## it. Arguments pass verbatim, with no shell interpretation. Standard input
## is closed.
##
## Orderly app shutdown terminates managed children. Detached descendants
## and forced app termination are outside this guarantee.
import Host
import Resource

Cmd := {
	## The executable, looked up on the app's PATH when it has no separator.
	program : Str,

	## Arguments after `argv[0]`.
	args : List(Str) ?? [],

	## Variables applied to the child's environment.
	envs : List(Host.CmdEnvPair) ?? [],

	## Inherit the app's environment or start with only `envs`.
	environment : Host.CmdEnvironment ?? Inherit,

	## Inherit the app's working directory or set a directory for the child.
	working_dir : Host.CmdWorkingDir ?? Inherit,

	## Deadline in milliseconds. Zero expires before the child starts.
	timeout_ms : U64 ?? Cmd.default_timeout_ms,

	## Limit on standard output in bytes.
	stdout_limit_bytes : U64 ?? Cmd.default_output_limit_bytes,

	## Limit on standard error in bytes.
	stderr_limit_bytes : U64 ?? Cmd.default_output_limit_bytes,
}.{

	## A completed command. `Exited(code)` carries an exit code, and
	## `Signaled(signal)` carries a positive operating-system signal number.
	Output : Host.CmdOutput

	## A completed command with both streams decoded as UTF-8.
	Utf8Output : { status : Host.CmdStatus, stdout : Str, stderr : Str }

	## Why a command did not produce usable output.
	##
	## `CommandNotFound` names a missing program. `AccessRefused` is an
	## operating-system refusal to start it. `PermissionDenied` means the app
	## did not declare the program. `SpawnFailed` covers other failures to
	## start or wait for the child, including an invalid working directory.
	##
	## `InvalidEnvName` keeps the supplied name if it is empty or contains
	## an equals sign or a NUL. `LimitExceedsMax` keeps the requested capture
	## limit and the 64 MiB maximum for one stream.
	##
	## `Timeout` carries the bytes captured before the deadline. Output
	## above a configured limit returns `StdoutLimitExceeded` or
	## `StderrLimitExceeded`. `OutputNotUtf8` applies to `run_utf8!`.
	##
	## `Busy` means all eight slots are taken. `Unavailable` means the app
	## is shutting down.
	RunError : [
		AccessRefused,
		Busy,
		CommandNotFound,
		InvalidEnvName(Str),
		LimitExceedsMax({ requested : U64, max : U64 }),
		OutputNotUtf8,
		PermissionDenied,
		SpawnFailed,
		StderrLimitExceeded,
		StdoutLimitExceeded,
		Timeout(Host.CmdCaptured),
		Unavailable,
	]

	## The default deadline is thirty seconds.
	default_timeout_ms : U64
	default_timeout_ms = 30_000

	## The default capture limit is 8 MiB for each stream.
	default_output_limit_bytes : U64
	default_output_limit_bytes = 8 * 1024 * 1024

	## Opaque process authority scoped by the app's `Command` declarations.
	Runner :: Resource.Authority.{

		## Private platform construction; applications never supply authority.
		for_host : Resource.Authority -> Runner
		for_host = |authority| Runner.(authority)

		## Run a command and capture both streams as bytes.
		##
		## A child slot is reserved before launch and released after reaping.
		## An exit with a nonzero code or a signal still returns `Ok(output)`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		run! : Runner, Cmd => Try(Output, RunError)
		run! = |Runner.(authority), cmd| perform_run!(authority, cmd)

		## Run a command and decode both streams as UTF-8. If either stream is
		## invalid, return `OutputNotUtf8`. A timeout still carries byte streams.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		run_utf8! : Runner, Cmd => Try(Utf8Output, RunError)
		run_utf8! = |Runner.(authority), cmd| decode_utf8(perform_run!(authority, cmd)?)
	}
}

## Copy all command options into the private host record.
to_host_args : Cmd -> Host.CmdRunArgs
to_host_args = |cmd| {
	program: cmd.program,
	args: cmd.args,
	envs: cmd.envs,
	environment: cmd.environment,
	working_dir: cmd.working_dir,
	timeout_ms: cmd.timeout_ms,
	stdout_limit_bytes: cmd.stdout_limit_bytes,
	stderr_limit_bytes: cmd.stderr_limit_bytes,
}

## Open the closed hosted error union for the public result.
run_result : Try(Host.CmdOutput, Host.CmdRunError) -> Try(Cmd.Output, Cmd.RunError)
run_result = |result|
	match result {
		Ok(output) => Ok(output)
		Err(AccessRefused) => Err(AccessRefused)
		Err(Busy) => Err(Busy)
		Err(CommandNotFound) => Err(CommandNotFound)
		Err(InvalidEnvName(name)) => Err(InvalidEnvName(name))
		Err(LimitExceedsMax(limit)) => Err(LimitExceedsMax(limit))
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(SpawnFailed) => Err(SpawnFailed)
		Err(StderrLimitExceeded) => Err(StderrLimitExceeded)
		Err(StdoutLimitExceeded) => Err(StdoutLimitExceeded)
		Err(Timeout(output)) => Err(Timeout(output))
		Err(Unavailable) => Err(Unavailable)
	}

perform_run! : Resource.Authority, Cmd => Try(Cmd.Output, Cmd.RunError)
perform_run! = |authority, cmd| run_result(Host.cmd_run!(authority, to_host_args(cmd)))

decode_utf8 : Cmd.Output -> Try(Cmd.Utf8Output, [OutputNotUtf8])
decode_utf8 = |output| {
	stdout = Str.from_utf8(output.stdout) ? |_| OutputNotUtf8
	stderr = Str.from_utf8(output.stderr) ? |_| OutputNotUtf8
	Ok({ status: output.status, stdout, stderr })
}

## Default command options reach the host unchanged.
expect {
	args = to_host_args({ program: "probe" })
	actual =
		\\program: ${Str.inspect(args.program)}
		\\arguments: ${Str.inspect(args.args)}
		\\variables: ${Str.inspect(args.envs)}
		\\environment: ${Str.inspect(args.environment)}
		\\working directory: ${Str.inspect(args.working_dir)}
		\\timeout: ${Str.inspect(args.timeout_ms)}
		\\stdout limit: ${Str.inspect(args.stdout_limit_bytes)}
		\\stderr limit: ${Str.inspect(args.stderr_limit_bytes)}
	expected =
		\\program: "probe"
		\\arguments: []
		\\variables: []
		\\environment: Inherit
		\\working directory: Inherit
		\\timeout: 30000
		\\stdout limit: 8388608
		\\stderr limit: 8388608
	actual == expected
}

## Explicit tags, a zero deadline, and the requested limits reach the host unchanged.
expect {
	args = to_host_args({
		program: "probe",
		args: ["input"],
		envs: [{ name: "MODE", value: "quiet" }],
		environment: Clear,
		working_dir: Set("work"),
		timeout_ms: 0,
		stdout_limit_bytes: 70000000,
		stderr_limit_bytes: 29,
	})
	expected : Host.CmdRunArgs
	expected = {
		program: "probe",
		args: ["input"],
		envs: [{ name: "MODE", value: "quiet" }],
		environment: Clear,
		working_dir: Set("work"),
		timeout_ms: 0,
		stdout_limit_bytes: 70000000,
		stderr_limit_bytes: 29,
	}
	args == expected
}

## Every hosted refusal and its payload retain their meaning in the public result.
expect {
	errors : List(Host.CmdRunError)
	errors = [
		AccessRefused,
		Busy,
		CommandNotFound,
		InvalidEnvName("A=B"),
		LimitExceedsMax({ requested: 20, max: 10 }),
		PermissionDenied,
		SpawnFailed,
		StderrLimitExceeded,
		StdoutLimitExceeded,
		Timeout({ stdout: "partial".to_utf8(), stderr: [] }),
		Unavailable,
	]
	expected : List(Try(Cmd.Output, Cmd.RunError))
	expected = [
		Err(AccessRefused),
		Err(Busy),
		Err(CommandNotFound),
		Err(InvalidEnvName("A=B")),
		Err(LimitExceedsMax({ requested: 20, max: 10 })),
		Err(PermissionDenied),
		Err(SpawnFailed),
		Err(StderrLimitExceeded),
		Err(StdoutLimitExceeded),
		Err(Timeout({ stdout: "partial".to_utf8(), stderr: [] })),
		Err(Unavailable),
	]
	errors.map(|error| run_result(Err(error))) == expected
}

## A completed command preserves the signal number and both streams.
expect {
	output : Cmd.Output
	output = { status: Signaled(15), stdout: "out".to_utf8(), stderr: "diagnostic".to_utf8() }
	run_result(Ok(output)) == Ok(output)
}

## Text decoding preserves both streams and the exit status.
expect decode_utf8({ status: Exited(3), stdout: "ok".to_utf8(), stderr: "é".to_utf8() })
	== Ok({ status: Exited(3), stdout: "ok", stderr: "é" })

## Invalid standard output refuses the text result.
expect decode_utf8({ status: Exited(0), stdout: [0xff], stderr: [] }) == Err(OutputNotUtf8)

## Invalid standard error also refuses the text result.
expect decode_utf8({ status: Exited(0), stdout: [], stderr: [0xff] }) == Err(OutputNotUtf8)
