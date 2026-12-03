app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Draw
import rr.Keys

Model : Keys.Key

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init({}, |_io| Ok(Unnamed(Keys.KeyCode.(256))))

Msg : []

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, _input, _io| Ok(model)

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
