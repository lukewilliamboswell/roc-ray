app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Files
import rr.Task
import rr.Permission

## Does a file written by `Files.write_*` come back byte for byte?
##
## A headless run only asserts an exit code, so a write that silently wrote
## nothing -- or wrote to somewhere else, or appended instead of replacing --
## would still pass every other stage of the suite. This probe writes, reads
## the same path back, and compares, and it exits non-zero unless every one of
## the properties below holds.
##
## It runs from a scratch directory and only ever touches paths under
## `probe_out/`, so it leaves nothing behind in the tree.
Model : { checked : Bool }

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
init! = App.init({ title: "file write", permissions: [Directory({ path: "probe_out", mode: ReadWrite })] }, |_io| Ok({ checked: Bool.False }))

## A correct run scores every bit. Any property that does not hold subtracts
## its own bit, so the exit code says which half of the probe went wrong.
expected_score : U64
expected_score = 1023

## The text written, read back, and compared. Multi-line and non-ASCII on
## purpose: a write that went through a C string would truncate at the NUL a
## `Str` does not have, and a length-confused one would drop the tail.
probe_text : Str
probe_text = "roc-ray file write probe\nsecond line\n\u(e9)\u(2713)\n"

## Long enough not to fit in a small-string optimization, and replaced later by
## something shorter -- a whole-file write has to shrink the file, not leave
## the tail of the previous contents behind.
probe_bytes : List(U8)
probe_bytes = List.repeat(0xa5, 5000)

score : Bool, U64 -> U64
score = |held, bit| if (held) bit else 0

## A successful check contributes its assigned bit.
expect score(Bool.True, 4) == 4

## A failed check contributes no bit.
expect score(Bool.False, 4) == 0

## Every required check contributes to the passing score.
expect 1 + 2 + 4 + 8 + 16 + 32 + 64 + 128 + 256 + 512 == expected_score

## Read an opened directory in a task. The alias must advance the same
## enumeration, and the cursor stays at the end reached by either reference.
check_cursor! : Files.Dir => Try(Bool, _)
check_cursor! = |out| {
	read_dir = out.read_only()
	listed = read_dir.list!(ThisDirectory)?
	stat = read_dir.stat!(ThisDirectory)?
	cursor = read_dir.open_cursor!(ThisDirectory)?
	alias = cursor
	first = alias.next!()?
	second = cursor.next!()?
	third = alias.next!()?
	batch_ok = match first {
		End => False
		Entries(entries) => has_probe_entries(entries)
	}
	actual = { batch_ok, listed_ok: has_probe_entries(listed), kind: stat.kind, second, third }
	Ok(actual == { batch_ok: True, listed_ok: True, kind: Dir, second: End, third: End })
}

has_probe_entries : List(Files.Entry) -> Bool
has_probe_entries = |entries| {
	actual = {
		count: List.len(entries),
		text: List.any(entries, |entry| entry == { name: "text.txt", kind: File }),
		blob: List.any(entries, |entry| entry == { name: "blob.bin", kind: File }),
		nested: List.any(entries, |entry| entry == { name: "nested", kind: Dir }),
	}
	actual == { count: 3, text: True, blob: True, nested: True }
}

## Directory enumeration distinguishes directories from files.
expect has_probe_entries([
	{ name: "nested", kind: Dir },
	{ name: "text.txt", kind: File },
	{ name: "blob.bin", kind: File },
])

## Write, read back, compare. Runs on a task, where every call parks.
check! : App.Io => Msg
check! = |io| {
	out =
		match io.files().open_dir!("probe_out") {
			Ok(dir) => dir
			Err(_) => return Checked(0)
		}
	wrote_text = out.write_text!({ path: "text.txt", contents: probe_text }) == Ok({})
	read_text_back = out.read_text!("text.txt") == Ok(probe_text)

	wrote_bytes = out.write_bytes!({ path: "blob.bin", contents: probe_bytes }) == Ok({})
	read_bytes_back = out.read_bytes!("blob.bin") == Ok(probe_bytes)

	# A second write replaces the file rather than appending to it or leaving
	# the tail of the longer contents in place.
	replaced =
		out.write_bytes!({ path: "blob.bin", contents: [1, 2, 3] }) == Ok({})
			and out.read_bytes!("blob.bin") == Ok([1, 2, 3])

	# The named ceiling is inclusive, and the omitted field uses the default.
	bounded =
		out.read_bytes_with!({ path: "blob.bin" }) == Ok([1, 2, 3])
			and out.read_only().read_bytes_with!({ path: "blob.bin", max_bytes: 3 }) == Ok([1, 2, 3])
			and out.read_bytes_with!({ path: "blob.bin", max_bytes: 2 }) == Err(TooLarge)
			and out.read_bytes_with!({ path: "blob.bin", max_bytes: 65 * 1024 * 1024 }) == Err(LimitExceedsMax({ requested: 65 * 1024 * 1024, max: 64 * 1024 * 1024 }))

	# Missing parent directories are created, so a first save does not need a
	# separate step to make its directory.
	made_parents =
		out.write_text!({ path: "nested/deep/save.json", contents: "{}" }) == Ok({})
			and out.read_text!("nested/deep/save.json") == Ok("{}")

	# A path whose parent is a file cannot be created, and says so with the
	# named error rather than by pretending to succeed.
	refused = out.write_text!({ path: "text.txt/nope.txt", contents: "x" }) == Err(NotFound)

	# A path that would leave the handle is refused before anything is
	# written. Its shape is the problem, not a missing grant, so the answer
	# is `PathInvalid` rather than `PermissionDenied`.
	escaped = Files.RelativePath.from_str("../escaped.txt") == Err(PathInvalid)
	listed = check_cursor!(out) == Ok(Bool.True)

	Checked(
		score(wrote_text, 1)
			+ score(read_text_back, 2)
			+ score(wrote_bytes, 4)
			+ score(read_bytes_back, 8)
			+ score(replaced, 16)
			+ score(made_parents, 32)
			+ score(refused, 64)
			+ score(escaped, 128)
			+ score(bounded, 256)
			+ score(listed, 512),
	)
}

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, io| {
	if input.time.cycle_count == 0 {
		Task.spawn!(input, || check!(io))
	}

	match verdict({ messages: input.messages, cycle: input.time.cycle_count }) {
		Ok(result) => Err(Exit(exit_code(result)))
		Err(Pending) => Ok(model)
	}
}

## Judges the task's reply and the deadline for receiving it.
verdict : { messages : List(Msg), cycle : U64 } -> Try(Verdict, [Pending])
verdict = |{ messages, cycle }|
	match messages.first() {
		Ok(Checked(total)) => Ok(if (total == expected_score) Passed else WrongResult)
		Err(_) => if (cycle > 120) Ok(TimedOut) else Err(Pending)
	}

## The task's complete result passes.
expect verdict({ messages: [Checked(expected_score)], cycle: 1 }) == Ok(Passed)

## An incorrect task result fails.
expect verdict({ messages: [Checked(0)], cycle: 1 }) == Ok(WrongResult)

## Reaching the deadline without a reply times out.
expect verdict({ messages: [], cycle: 120 + 1 }) == Ok(TimedOut)

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
