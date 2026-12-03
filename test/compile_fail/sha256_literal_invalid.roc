app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Assets
import rr.Draw

Model : Assets.Sha256

Msg : []

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init(
	{},
	|_io| {
		digest : Assets.Sha256
		digest = "not-a-digest"
		Ok(digest)
	},
)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, _input, _io| Ok(model)

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
