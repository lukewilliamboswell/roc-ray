## Shared subprocess and reporting operations for the maintenance scripts.
## The module declares the same platform as its callers so it can also be
## tested on its own.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	}

import cli.Cmd
import cli.IOErr
import cli.OsStr
import cli.Stderr
import cli.Stdout

Run := [].{
	Command : { program : Str, args : List(Str) }

	Error : [
		CouldNotRun(Command, Cmd.Err),
		CommandInterrupted(Command),
		CommandFailed({ command : Command, code : I32, stderr : List(U8) }),
		CommandSignaled({ command : Command, signal : I32, stderr : List(U8) }),
		OutputNotUtf8(Str),
		OutputFailed(IOErr),
		OutputInterrupted,
	]

	## Capture the successful program's standard output as UTF-8.
	capture! : Command => Try(Str, Error)
	capture! = |command| capture_streams!(command).map_ok(|output| output.stdout)

	## Capture an exact successful binary stream without UTF-8 decoding.
	capture_bytes! : Command => Try(List(U8), Error)
	capture_bytes! = |command| checked_output!(command, Captured).map_ok(|output| output.stdout_bytes)

	## Capture both streams when a reader can write a warning on exit zero.
	capture_streams! : Command => Try({ stdout : Str, stderr : List(U8) }, Error)
	capture_streams! = |command| successful_capture!(command, Captured)

	## Send exactly these bytes to a command and capture its UTF-8 stdout.
	capture_input! : Command, List(U8) => Try(Str, Error)
	capture_input! = |command, input| successful_capture!(command, CapturedInput(input)).map_ok(|output| output.stdout)

	## Keep child output on the terminal and preserve its exit code.
	exit_code! : Command => Try(I32, Error)
	exit_code! = |command| {
		output = execute!(command, Inherited)?
		status(command, output)
	}

	## Keep child output on the terminal and require exit zero.
	succeed! : Command => Try({}, Error)
	succeed! = |command| {
		code = exit_code!(command)?
		require_success({ command, code, stderr: [] })
	}

	say! : Str => Try({}, Error)
	say! = |message| {
		match Stdout.line!(message) {
			Ok({}) => Ok({})
			Err(StdoutErr(cause)) => Err(OutputFailed(cause))
			Err(Interrupted) => Err(OutputInterrupted)
		}
	}

	## Report a rendered error or usage message at the application boundary.
	fail! : { message : Str, code : I32 } => Try(result, [Exit(I32)])
	fail! = |{ message, code }| {
		_ = Stderr.line!(message)
		Err(Exit(code))
	}

	## A display only. Commands are executed with an argument list.
	show : Command -> Str
	show = |{ program, args }|
		if (args.is_empty()) program else "${program} ${Str.join_with(args, " ")}"

	describe : Error -> Str
	describe = |error|
		match error {
			CouldNotRun(command, cause) => "could not run ${show(command)}. ${cause.to_str()}"
			CommandInterrupted(command) => "${show(command)} was interrupted"
			CommandFailed({ command, code, stderr }) => "${show(command)} exited with code ${code.to_str()}${diagnostic(stderr)}"
			CommandSignaled({ command, signal, stderr }) => "${show(command)} was terminated by signal ${signal.to_str()}${diagnostic(stderr)}"
			OutputNotUtf8(program) => "${program} wrote invalid UTF-8 to stdout"
			OutputFailed(cause) => "could not write the report. ${cause.to_str()}"
			OutputInterrupted => "writing the report was interrupted"
		}
}

OutputMode : [Captured, CapturedInput(List(U8)), Inherited]

execute! : Run.Command, OutputMode => Try(Cmd.Output, Run.Error)
execute! = |command, mode| {
	child = Cmd.new(OsStr.from_str(command.program)).args(command.args.map(OsStr.from_str))
	result = match mode {
		Captured => child.run!()
		CapturedInput(input) => child.stdin(Bytes(input)).run!()
		Inherited => child.stdout(Inherit).stderr(Inherit).run!()
	}
	match result {
		Ok(output) => Ok(output)
		Err(CmdErr(cause)) => Err(CouldNotRun(command, cause))
		Err(Interrupted) => Err(CommandInterrupted(command))
	}
}

successful_capture! : Run.Command, OutputMode => Try({ stdout : Str, stderr : List(U8) }, Run.Error)
successful_capture! = |command, mode| {
	output = checked_output!(command, mode)?
	stdout = decode_stdout(command.program, output.stdout_bytes)?
	Ok({ stdout, stderr: output.stderr_bytes })
}

checked_output! : Run.Command, OutputMode => Try(Cmd.Output, Run.Error)
checked_output! = |command, mode| {
	output = execute!(command, mode)?
	code = status(command, output)?
	require_success({ command, code, stderr: output.stderr_bytes })?
	Ok(output)
}

status : Run.Command, Cmd.Output -> Try(I32, Run.Error)
status = |command, output|
	match output.status {
		Exited(code) => Ok(code)
		Signaled(signal) => Err(CommandSignaled({ command, signal, stderr: output.stderr_bytes }))
	}

require_success : { command : Run.Command, code : I32, stderr : List(U8) } -> Try({}, Run.Error)
require_success = |result| if (result.code == 0) Ok({}) else Err(CommandFailed(result))

decode_stdout : Str, List(U8) -> Try(Str, Run.Error)
decode_stdout = |program, bytes| Str.from_utf8(bytes).map_err(|_| OutputNotUtf8(program))

diagnostic : List(U8) -> Str
diagnostic = |bytes| {
	text = Str.from_utf8_lossy(bytes).trim()
	if (text.is_empty()) "" else "\n${text}"
}

## NUL-separated Git output retains its non-ASCII path and separator.
expect decode_stdout("git", "café.roc\u(0)".to_utf8()) == Ok("café.roc\u(0)")

## Invalid release metadata is rejected before parsing.
expect decode_stdout("gh", [0xFF]) == Err(OutputNotUtf8("gh"))

## Invalid checksum output retains the failing program.
expect decode_stdout("sha256sum", [0xC3]) == Err(OutputNotUtf8("sha256sum"))

## A failed command includes the typed status and the captured diagnostic.
expect Run.describe(CommandFailed({ command: { program: "git", args: ["diff"] }, code: 1, stderr: "details\n".to_utf8() }))
	== "git diff exited with code 1\ndetails"

## A signalled command keeps its numeric signal.
expect Run.describe(CommandSignaled({ command: { program: "git", args: [] }, signal: 15, stderr: [] }))
	== "git was terminated by signal 15"

## An interrupted foreground command retains its command line.
expect Run.describe(CommandInterrupted({ program: "git", args: ["diff"] })) == "git diff was interrupted"

## A process start error retains the underlying operating-system cause.
expect Run.describe(CouldNotRun({ program: "git", args: [] }, Cmd.Err.IOErr(PermissionDenied)))
	== "could not run git. permission denied"

## A bad output stream and its interruption have distinct reports.
expect [OutputFailed(PermissionDenied), OutputInterrupted].map(Run.describe)
	== ["could not write the report. permission denied", "writing the report was interrupted"]

## An invalid standard-output stream identifies the writer.
expect Run.describe(OutputNotUtf8("gh")) == "gh wrote invalid UTF-8 to stdout"
