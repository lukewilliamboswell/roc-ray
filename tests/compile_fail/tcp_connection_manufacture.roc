app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Draw
import rr.Tcp

Model : {
	connection : Tcp.Connection,
}

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init(
	{},
	|_io| Ok({
		connection: Tcp.Connection.({
			handle: Box.box(0),
			local: { ip: "0.0.0.0", port: 0 },
			peer: { ip: "0.0.0.0", port: 0 },
		}),
	}),
)

Msg : []

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, _input, _io| Ok(model)

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
