app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Draw

Model : {}

transport : App.HostConfig
transport = {
	title: "private",
	width: 800,
	height: 600,
	min_width: 0,
	min_height: 0,
	target_fps: 240,
	resizable: Bool.False,
	fullscreen: Bool.False,
	msaa: Bool.False,
	vsync: Bool.False,
	cursor_mode: 0,
	exit_key_code: 256,
	deliver_close_request: Bool.False,
	visible: Bool.True,
	output_dir: ".",
	default_font_path: "",
	default_font_size: 20,
	app_id: "",
	permissions: [],
}

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init(App.default, |io| Ok({}))

Msg : []

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, _input, _io| Ok(model)

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
