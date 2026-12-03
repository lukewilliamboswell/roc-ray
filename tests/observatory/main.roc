app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Files
import rr.Trace
import rr.Task
import rr.Permission

## End-to-end probe for Observatory's primitive annotations and cycle summary.
Model : { cycles : U64 }

Msg : [TaskDone(Str)]

Verdict : [Passed]

## Encodes the verdict for the external probe runner.
exit_code : Verdict -> I64
exit_code = |verdict|
	match verdict {
		Passed => 0
	}

program = { init!, update!, render! }

init! : App.Init(Model, Msg)
init! = App.init(
	{ title: "Observatory probe", permissions: [WorkingDirectory(ReadWrite)] },
	|io| {
		_init_sentinel = match io.files().open_working_directory!() {
			Ok(dir) => dir.write_text!({ path: "observatory-init-ran", contents: "init" })
			Err(_) => Ok({})
		}
		Trace.mark!("probe init")
		startup_zone = Trace.begin!("probe startup wait")
		Task.sleep!(2)
		Trace.end!(startup_zone)
		Ok({ cycles: 0 })
	},
)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	zone = Trace.begin!("probe update")
	Trace.sample_i64!("probe items", { value: 7, unit: Count })
	Trace.sample_f64!("load ratio", { value: 0.5, unit: Ratio })
	Trace.end!(zone)
	if input.time.cycle_count == 0 {
		Task.spawn!(
			input,
			|| {
				task_zone = Trace.begin!("probe task wait")
				Task.sleep!(2)
				Trace.mark!("probe task annotation")
				Trace.end!(task_zone)
				TaskDone("TASK_PAYLOAD_SECRET_178 INPUT_PAYLOAD_SECRET_178 FILE_PAYLOAD_SECRET_178 HTTP_PAYLOAD_SECRET_178 SQLITE_PAYLOAD_SECRET_178 CMD_PAYLOAD_SECRET_178 0x7fffdeadbeef178")
			},
		)
		Task.spawn!(
			input,
			|| {
				outer = Trace.begin!("cancel outer")
				inner = Trace.begin!("cancel inner")
				Task.sleep!(60_000)
				Trace.end!(inner)
				Trace.end!(outer)
				TaskDone("cancelled task must never deliver")
			},
		)
	}
	match verdict({ cycle: input.time.cycle_count, messages: input.messages }) {
		Ok(result) => Err(Exit(exit_code(result)))
		Err(Pending) => Ok({ cycles: model.cycles + 1 })
	}
}

## Completes after a task reply and at least two Observatory cycles.
verdict : { cycle : U64, messages : List(Msg) } -> Try(Verdict, [Pending])
verdict = |{ cycle, messages }|
	if cycle >= 2 and !messages.is_empty() {
		Ok(Passed)
	} else {
		Err(Pending)
	}

## A task reply on the second cycle completes the capture.
expect verdict({ cycle: 2, messages: [TaskDone("probe")] }) == Ok(Passed)

## A task that reports early does not end the capture on the first cycle.
expect verdict({ cycle: 1, messages: [TaskDone("probe")] }) == Err(Pending)

## With no task reply, the probe keeps capturing.
expect verdict({ cycle: 2, messages: [] }) == Err(Pending)

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| {
	Trace.mark!("probe render")
	Ok({})
}
