app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Files
import rr.Task

## Designation: the user choosing a file is the grant.
##
## Run headless with a `--host-drops` script dropping `dropped.txt` on cycle
## 2, and with `named.txt` as the last argument. The app declares no
## permission at all, and must be able to read both -- and nothing else:
##
## - a path it makes up is refused;
## - the drop, held and offered again on a later cycle, is refused;
## - a string that is not one of its arguments is refused.
##
## Exits 0 when every check passes, 3 when one fails, 4 on timeout.
Model : { named_arg : Str, held : Str, dropped : ReadStatus, named : ReadStatus, refusals : Bool }

ReadStatus : [Waiting, Read(Str), ReadFailed(Files.ReadTextError)]

Msg : [DroppedRead(Try(Str, Files.ReadTextError)), NamedRead(Try(Str, Files.ReadTextError))]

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

init! : App.Init(Model, [NoArgument])
init! = App.init(
	{},
	# `args!` is a startup fact, legal only in `init!`, so the argument is
	# read here and designated from `update!`.
	|io| Ok({ named_arg: List.last(io.read_args!()) ?? "", held: "", dropped: Waiting, named: Waiting, refusals: Bool.True }),
)

is_refused : Try(a, [PermissionDenied]) -> Bool
is_refused = |result|
	match result {
		Err(PermissionDenied) => Bool.True
		Ok(_) => Bool.False
	}

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, io| {
	files = io.files()
	var $held = model.held
	var $refusals = model.refusals
	for drop in input.dropped {
		match files.accept_drop!(drop.path) {
			Ok(item) => {
				Task.spawn!(input, || DroppedRead(item.read_text!()))
				$held = drop.path
			}
			Err(PermissionDenied) => {
				$refusals = Bool.False
			}
		}
	}
	if input.time.cycle_count == 0 {
		match files.accept_arg!(model.named_arg) {
			Ok(item) => Task.spawn!(input, || NamedRead(item.read_text!()))
			Err(PermissionDenied) => {
				$refusals = Bool.False
			}
		}
		$refusals = $refusals and is_refused(files.accept_arg!("not-one-of-the-arguments.txt")) and is_refused(files.accept_drop!("/etc/passwd"))
	}
	# A drop is only acceptable in the update that received it.
	if input.time.cycle_count == 4 and $held != "" {
		$refusals = $refusals and is_refused(files.accept_drop!($held))
	}

	next = List.fold(
		input.messages,
		{ ..model, held: $held, refusals: $refusals },
		|state, message|
			match message {
				DroppedRead(Ok(text)) => { ..state, dropped: Read(text) }
				NamedRead(Ok(text)) => { ..state, named: Read(text) }
				DroppedRead(Err(reason)) => { ..state, dropped: ReadFailed(reason) }
				NamedRead(Err(reason)) => { ..state, named: ReadFailed(reason) }
			},
	)
	match verdict({ dropped: next.dropped, named: next.named, refusals: next.refusals, cycle: input.time.cycle_count }) {
		Ok(result) => Err(Exit(exit_code(result)))
		Err(Pending) => Ok(next)
	}
}

## Checks both designated reads and the out-of-scope refusals after the replay attempt.
verdict : { dropped : ReadStatus, named : ReadStatus, refusals : Bool, cycle : U64 } -> Try(Verdict, [Pending])
verdict = |{ dropped, named, refusals, cycle }|
	match (dropped, named) {
		(Waiting, _) | (_, Waiting) => if (cycle > 120) Ok(TimedOut) else Err(Pending)
		_ if cycle <= 4 => Err(Pending)
		(Read("dropped contents"), Read("named contents")) => Ok(if (refusals) Passed else WrongResult)
		_ => Ok(WrongResult)
	}

## Both file reads and the refusal checks must complete before the probe passes.
expect verdict({ dropped: Read("dropped contents"), named: Read("named contents"), refusals: Bool.True, cycle: 5 }) == Ok(Passed)

## Correct file contents cannot mask a missing refusal.
expect verdict({ dropped: Read("dropped contents"), named: Read("named contents"), refusals: Bool.False, cycle: 5 }) == Ok(WrongResult)

## The probe has to wait until it has tested replaying the drop.
expect verdict({ dropped: Read("dropped contents"), named: Read("named contents"), refusals: Bool.True, cycle: 4 }) == Err(Pending)

## A missing read reply times out.
expect verdict({ dropped: Waiting, named: Read("named contents"), refusals: Bool.True, cycle: 121 }) == Ok(TimedOut)

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
