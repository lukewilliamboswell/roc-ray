app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Task

## Ends a run in the two ways no teardown follows, for
## `scripts/check_traces.py`. With `--ending=crash` it crashes in `update!`.
## With `--ending=error` it calls a waiting effect from `update!`, which the
## host refuses to continue past. Either happens on the fourth cycle, while a
## task is asleep. With neither argument the task sleeps until the run ends.
Model : { ending : [Crash, Error, Neither] }

Msg : [Woke]

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init(
	{ title: "Trace endings probe" },
	|io| {
		args = io.read_args!()
		ending =
			if List.contains(args, "--ending=crash") {
				Crash
			} else if List.contains(args, "--ending=error") {
				Error
			} else {
				Neither
			}
		Ok({ ending: ending })
	},
)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	cycle = input.time.cycle_count
	if cycle == 0 {
		Task.spawn!(
			input,
			|| {
				Task.sleep!(60_000)
				Woke
			},
		)
	}
	if cycle == 3 {
		match model.ending {
			Crash => {
				crash "trace_endings: crashed on purpose"
			}
			Error => {
				Task.sleep!(1)
			}
			Neither => {}
		}
	}
	Ok(model)
}

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
