app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Draw
import rr.Files

Model : Files.RelativePath

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init(
	{},
	|_io| {
		path : Files.RelativePath
		path = "../outside"
		Ok(path)
	},
)

Msg : []

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, _input, _io| Ok(model)

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
