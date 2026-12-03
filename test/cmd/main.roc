app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Cmd
import rr.Files
import rr.Task
import rr.Permission

## Does `Cmd.run!` start a real program, read it back, bound it, and park?
##
## A headless run only asserts an exit code, so a `run!` that started nothing,
## captured nothing, ignored its deadline, or blocked the frame loop would pass
## every other stage of the suite. This probe checks capture, typed refusals,
## terminal status, and frame progress.
##
## It picks its shell from the machine it is on: `/bin/sh` where that exists,
## and `cmd.exe` otherwise, which is what makes the same probe meaningful on
## the Windows job. Nothing it runs writes to the filesystem or reaches the
## network, so it leaves nothing behind.
##
## Exit codes: 0 every property held, 3 one did not, 4 the task never answered.
Model : { started_cycle : U64 }

Msg : [Checked(U64)]

Verdict : [Passed, WrongResult, TimedOut]

## Encodes the verdict for the external probe runner.
exit_code : Verdict -> I64
exit_code = |verdict|
	match verdict {
		Passed => 0
		WrongResult => 3
		TimedOut => 4
	}

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init(
	{
		title: "cmd",
		# The shell is stat'd to decide which one this machine has.
		permissions: [
			Directory({ path: "/bin", mode: ReadOnly }),
			Command("/bin/sh"),
			Command("cmd.exe"),
			Command("roc-ray-definitely-not-a-program"),
		],
	},
	|_io| Ok({ started_cycle: 0 }),
)

## A correct run scores every bit. Any property that does not hold subtracts
## its own bit, so the exit code's companion -- the score -- says which one.
expected_score : U64
expected_score = 4095

## The expected score includes all twelve properties.
expect 1 + 2 + 4 + 8 + 16 + 32 + 64 + 128 + 256 + 512 + 1024 + 2048 == expected_score

## What the probe's command prints, and expects to read back.
probe_text : Str
probe_text = "roc-ray-cmd-probe"

## How long the parked command is given before the host must kill it.
##
## Short enough that the whole probe fits inside `deadline_cycles`, long enough
## that several frames must be drawn while the task sits in it.
timeout_ms : U64
timeout_ms = 300

## Frames that must go by while the task is parked. A `run!` that blocked the
## frame loop instead of parking its task could not manage them.
min_parked_cycles : U64
min_parked_cycles = 3

## Cycles the whole probe is given before it is judged to have hung.
deadline_cycles : U64
deadline_cycles = 400

score : Bool, U64 -> U64
score = |held, bit| if (held) bit else 0

## A property that held contributes its bit.
expect score(Bool.True, 4) == 4

## An unmet property contributes nothing.
expect score(Bool.False, 4) == 0

## Run every command and score what came back. Runs on a task, where `run!`
## parks rather than blocking.
check! : App.Io => Msg
check! = |io| {
	# Which shell this machine has. `/bin/sh` is on every POSIX target and on
	# none of the Windows ones, so one stat decides it without the platform
	# having to name the operating system.
	posix =
		match io.files().open_dir_read!("/bin") {
			Ok(bin) => bin.stat!(At("sh")).is_ok()
			Err(_) => Bool.False
		}

	shell = if (posix) "/bin/sh" else "cmd.exe"
	echo_args = if (posix) ["-c", "printf ${probe_text}"] else ["/c", "echo", probe_text]
	exit_args = if (posix) ["-c", "exit 3"] else ["/c", "exit", "3"]
	sleep_args = if (posix) ["-c", "sleep 30"] else ["/c", "ping", "-n", "30", "127.0.0.1"]

	commands = io.commands()
	missing_program = "roc-ray-definitely-not-a-program"
	capture_limit = 64 * 1024 * 1024
	bad_name = "INVALID=ROC_RAY_COMMAND_ENVIRONMENT_NAME"

	echoed = commands.run_utf8!({ program: shell, args: echo_args })
	missing = commands.run!({ program: missing_program })
	undeclared = commands.run!({ program: "roc-ray-undeclared-program" })
	bounded = commands.run!({ program: shell, args: echo_args, stdout_limit_bytes: 2 })
	exited = commands.run!({ program: shell, args: exit_args })
	timeout_args = if (posix) ["-c", "printf started; sleep 30"] else sleep_args
	timed_out = commands.run!({ program: shell, args: timeout_args, timeout_ms })
	bad_dir = commands.run!({ program: shell, args: exit_args, working_dir: Set("roc-ray-no-such-dir") })
	empty_dir = commands.run!({ program: shell, args: exit_args, working_dir: Set("") })
	expired = commands.run!({ program: missing_program, timeout_ms: 0 })
	stdout_over = commands.run!({ program: missing_program, stdout_limit_bytes: capture_limit + 1 })
	stderr_over = commands.run!({ program: missing_program, stderr_limit_bytes: capture_limit + 1 })
	bad_env = commands.run!({ program: missing_program, envs: [{ name: bad_name, value: "value" }] })

	posix_results = if posix {
		CheckedPosix({
			signaled: commands.run!({ program: shell, args: ["-c", "kill -TERM $$"] }),
			bad_text: commands.run_utf8!({ program: shell, args: ["-c", "printf '\\377'"] }),
		})
	} else {
		Skipped
	}

	Checked(
		command_score({
			posix,
			echoed,
			missing,
			undeclared,
			bounded,
			exited,
			timed_out,
			bad_dir,
			empty_dir,
			expired,
			stdout_over,
			stderr_over,
			bad_env,
			posix_results,
		}),
	)
}

## Score the outcomes without performing an effect.
command_score : {
	posix : Bool,
	echoed : Try(Cmd.Utf8Output, Cmd.RunError),
	missing : Try(Cmd.Output, Cmd.RunError),
	undeclared : Try(Cmd.Output, Cmd.RunError),
	bounded : Try(Cmd.Output, Cmd.RunError),
	exited : Try(Cmd.Output, Cmd.RunError),
	timed_out : Try(Cmd.Output, Cmd.RunError),
	bad_dir : Try(Cmd.Output, Cmd.RunError),
	empty_dir : Try(Cmd.Output, Cmd.RunError),
	expired : Try(Cmd.Output, Cmd.RunError),
	stdout_over : Try(Cmd.Output, Cmd.RunError),
	stderr_over : Try(Cmd.Output, Cmd.RunError),
	bad_env : Try(Cmd.Output, Cmd.RunError),
	posix_results : [CheckedPosix({ signaled : Try(Cmd.Output, Cmd.RunError), bad_text : Try(Cmd.Utf8Output, Cmd.RunError) }), Skipped],
} -> U64
command_score = |observed| {
	echoed = match observed.echoed {
		Ok({ status: Exited(0), stdout, .. }) => stdout.contains(probe_text)
		_ => Bool.False
	}
	exited = match observed.exited {
		Ok({ status: Exited(3), .. }) => Bool.True
		_ => Bool.False
	}
	timed_out = match observed.timed_out {
		Err(Timeout(output)) => if (observed.posix) output.stdout == "started".to_utf8() else Bool.True
		_ => Bool.False
	}
	limit = Err(LimitExceedsMax({ requested: 67108865, max: 67108864 }))
	bad_name = "INVALID=ROC_RAY_COMMAND_ENVIRONMENT_NAME"
	posix_score = match observed.posix_results {
		CheckedPosix({ signaled, bad_text }) => {
			signal_matches = match signaled {
				Ok({ status: Signaled(15), .. }) => Bool.True
				_ => Bool.False
			}
			score(signal_matches, 1024) + score(bad_text == Err(OutputNotUtf8), 2048)
		}
		Skipped => 1024 + 2048
	}
	score(echoed, 1)
		+ score(observed.missing == Err(CommandNotFound) and observed.undeclared == Err(PermissionDenied), 2)
		+ score(observed.bounded == Err(StdoutLimitExceeded), 4)
		+ score(exited, 8)
		+ score(timed_out, 16)
		+ score(observed.bad_dir == Err(SpawnFailed) and observed.empty_dir == Err(SpawnFailed), 32)
		+ score(observed.expired == Err(Timeout({ stdout: [], stderr: [] })), 128)
		+ score(observed.stdout_over == limit and observed.stderr_over == limit, 256)
		+ score(observed.bad_env == Err(InvalidEnvName(bad_name)), 512)
		+ posix_score
}

## A POSIX run that returns only SpawnFailed satisfies the bad-directory check.
expect command_score({
	posix: Bool.True,
	echoed: Err(SpawnFailed),
	missing: Err(SpawnFailed),
	undeclared: Err(SpawnFailed),
	bounded: Err(SpawnFailed),
	exited: Err(SpawnFailed),
	timed_out: Err(SpawnFailed),
	bad_dir: Err(SpawnFailed),
	empty_dir: Err(SpawnFailed),
	expired: Err(SpawnFailed),
	stdout_over: Err(SpawnFailed),
	stderr_over: Err(SpawnFailed),
	bad_env: Err(SpawnFailed),
	posix_results: CheckedPosix({ signaled: Err(SpawnFailed), bad_text: Err(SpawnFailed) }),
}) == 32

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, io| {
	cycle = input.time.cycle_count
	if cycle == 0 {
		Task.spawn!(input, || check!(io))
	}

	match verdict({ messages: input.messages, cycle, started_cycle: model.started_cycle }) {
		Ok(result) => Err(Exit(exit_code(result)))
		Err(Pending) => Ok(model)
	}
}

## Judges the task's reply and the deadline for receiving it.
verdict : { messages : List(Msg), cycle : U64, started_cycle : U64 } -> Try(Verdict, [Pending])
verdict = |{ messages, cycle, started_cycle }|
	match messages.first() {
		Ok(Checked(total)) => Ok(if (total + score(cycle >= started_cycle + min_parked_cycles, 64) == expected_score) Passed else WrongResult)
		Err(_) => if (cycle > deadline_cycles) Ok(TimedOut) else Err(Pending)
	}

## The task's complete result passes.
expect verdict({ messages: [Checked(expected_score - 64)], cycle: min_parked_cycles, started_cycle: 0 }) == Ok(Passed)

## A command that completes without parking fails even when its reply is correct.
expect verdict({ messages: [Checked(expected_score - 64)], cycle: 0, started_cycle: 0 }) == Ok(WrongResult)

## An incorrect task result fails.
expect verdict({ messages: [Checked(0)], cycle: min_parked_cycles, started_cycle: 0 }) == Ok(WrongResult)

## Reaching the deadline without a reply times out.
expect verdict({ messages: [], cycle: deadline_cycles + 1, started_cycle: 0 }) == Ok(TimedOut)

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
