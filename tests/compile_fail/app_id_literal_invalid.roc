app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Draw

Model : {}

Msg : []

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init({ app_id: AppId("../invalid") }, |_io| Ok({}))

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, _input, _io| Ok(model)

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
