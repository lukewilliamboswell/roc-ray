app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Draw
import rr.Tcp

Model : { host : Tcp.Host }

Msg : []

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init({}, |_io| Ok({ host: "bad host" }))

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, _input, _io| Ok(model)

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
