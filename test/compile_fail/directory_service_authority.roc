app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Draw
import rr.Files
import rr.Http

Model : Http.Client

Msg : []

program = { init!, update!, render! }

## A directory's internal bridge cannot supply another service's authority.
init! : App.Init(Model, [])
init! = App.init(App.default, |_io| Ok(Http.Client.for_host(Files.ReadDir.stub.for_host())))

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, _input, _io| Ok(model)

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
