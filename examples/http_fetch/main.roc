## Fetch a web page while the window remains responsive.
##
## Press R to fetch again and Escape to quit. Pass `--url URL` to replace the
## default address. This example shows a `Task`: work that may wait, such as an
## HTTP request. A finished Task returns one `Message`, which a later `Input`
## delivers to `update!`.
##
## It also shows a declared permission. The startup config declares the one
## origin this run fetches from, and the host refuses every other: a redirect
## to a different origin arrives as `PermissionDenied`.
app [Model, program] {
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	rr: platform "../../platform/main.roc",
}

import rr.App
import rr.Task
import rr.Http
import rr.Url
import rr.Math
import rr.Color
import rr.Draw
import rr.Devices
import rr.Stdout
import rr.Text
import http.Request
import http.Response

## State kept between updates: the selected URL, the latest request result and
## timing, and prepared labels. The request number identifies the result that
## belongs to the most recent fetch when several Tasks finish in a different
## order from the one in which they started.
Model : {
	target : Target,
	state : State,
	mode : Mode,

	## Which fetch the panel is showing.
	##
	## R can start a second fetch while the first is still in flight, and
	## independent tasks finish in whatever order they finish in -- the newer
	## one may well answer first. So each reply carries the id of the fetch it
	## belongs to, and a straggler from an abandoned one is dropped rather than
	## overwriting a fresher answer. An app whose work cannot overlap needs none
	## of this: the `Msg` variant is identity enough.
	fetch : U64,
	elapsed : F32,
	started_waiting : F32,
	title : Text.Prepared,
	subtitle : Text.Prepared,
	hint : Text.Prepared,
}

Mode : [Interactive, VerifyFixture]

Target : [Address(Str), MissingFixtureUrl]

Problem : [BodyNotUtf8, MissingUrl, RequestFailed(Http.SendError)]

## Where the current request has got to.
State : [
	Waiting,
	Loaded({ status : U16, lines : List(Str), bytes : U64, waited_ms : U64 }),
	Failed(Problem),
]

Msg : [Arrived({ fetch : U64, status : U16, body : Str }), Broke({ fetch : U64, problem : Problem })]

SmokeVerdict : [KeepWaiting, FixtureReceived, UnexpectedResponse, FixtureFailed(Problem), TimedOut]

smoke_passed_status : I64
smoke_passed_status = 42

smoke_cycle_limit : U64
smoke_cycle_limit = 180

default_url : Str
default_url = "https://www.roc-lang.org/"

smoke_body = "RocRay HTTP smoke response"

## Lines of the body to show. More than this and the panel stops being a
## preview and starts being a bad text viewer.
preview_lines = 12.U64

## Bytes of each preview line to show, so a minified payload does not draw one
## row off the right edge of the window.
preview_columns = 96.U64

program = { init!, update!, render! }

init! : App.Init(Model, [FontUnavailable, ResourceLimit])
init! = App.init_for_args(
	startup_config,
	|io| {
		font = Draw.read_builtin_font!()
		args = io.read_args!()
		Ok({
			target: chosen_url(args),
			state: Waiting,
			mode: mode_for(args),
			fetch: 0,
			elapsed: 0,
			started_waiting: 0,
			title: Text.Run.{ content: "Fetching while the frame keeps moving", font, size: 26 }.prepare!()?,
			subtitle: Text.Run.{ content: "Http.send! waits inside a task, so the window keeps drawing while it does", font, size: 15 }.prepare!()?,
			hint: Text.Run.{ content: "R  fetch again        ESC  quit", font, size: 14, spacing: 2.0 }.prepare!()?,
		})
	},
)

mode_for : List(Str) -> Mode
mode_for = |args| if args.contains("--smoke") {
	VerifyFixture
} else {
	Interactive
}

## The last supplied URL wins. A smoke test requires an explicit fixture.
chosen_url : List(Str) -> Target
chosen_url = |args| {
	initial = match mode_for(args) {
		Interactive => Address(default_url)
		VerifyFixture => MissingFixtureUrl
	}
	last_url(args, initial)
}

last_url : List(Str), Target -> Target
last_url = |args, selected|
	match args {
		["--url", value, .. as rest] if !value.starts_with("--") => last_url(rest, Address(value))
		[_, .. as rest] => last_url(rest, selected)
		[] => selected
	}

target_label : Target -> Str
target_label = |target|
	match target {
		Address(url) => url
		MissingFixtureUrl => "No fixture URL"
	}

## Declare the one origin this run fetches from, and nothing else.
##
## The config sees the same arguments `init!` will, so it can name the origin
## of the URL that will be fetched. A `--url` that does not parse declares
## nothing: `send!` reports it as `InvalidUrl` before any request is made, so
## the missing declaration is never reached.
startup_config : List(Str) -> App.Config
startup_config = |args| {
	base : App.Config
	base = {
		title: "RocRay HTTP Fetch",
		size: { width: 900, height: 640 },
		frame_pacing: Capped(60),
	}
	match chosen_url(args) {
		Address(text) =>
			match Url.parse(text) {
				Ok(url) => { ..base, permissions: [HttpOrigin(url)] }
				Err(_) => base
			}
		MissingFixtureUrl => base
	}
}

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64), OutputFailed(Stdout.WriteError)])
update! = |model, input, io| {
	elapsed = model.elapsed + input.time.elapsed_seconds

	# Cycle 0 starts the first fetch; R starts another one. Both are the same
	# call, and both return immediately -- the task runs after `update!` does.
	refetch = is_fetch_requested(input.devices, input.time.cycle_count)
	fetch = if (refetch) model.fetch + 1 else model.fetch

	# Folded against the id being waited for, so whatever an abandoned fetch
	# delivers on this cycle goes the same way the fetch itself did.
	state = List.fold(input.messages, model.state, |current, message| apply(current, { message, fetch, waited: elapsed - model.started_waiting }))

	if model.mode == VerifyFixture {
		verdict = smoke_verdict(state, input.time.cycle_count)
		match smoke_report(verdict) {
			KeepRunning => {}
			Report({ line, status }) => {
				io.stdout().line!("http_fetch: ${line}") ? OutputFailed
				return Err(Exit(status))
			}
		}
	}

	if refetch {
		target = model.target
		http = io.http()
		Task.spawn!(input, || fetch!(http, { fetch, target }))
	}

	Ok({
		..model,
		fetch,
		elapsed,
		state: if (refetch) Waiting else state,
		started_waiting: if (refetch) elapsed else model.started_waiting,
	})
}

is_fetch_requested : Devices.Snapshot, U64 -> Bool
is_fetch_requested = |devices, cycle| cycle == 0 or devices.is_key_pressed(KeyR)

smoke_verdict : State, U64 -> SmokeVerdict
smoke_verdict = |state, cycle|
	match state {
		Loaded({ status, lines, bytes, waited_ms: _ }) =>
			if { status, lines, bytes } == { status: 200, lines: [smoke_body], bytes: smoke_body.count_utf8_bytes() } {
				FixtureReceived
			} else {
				UnexpectedResponse
			}
		Failed(problem) => FixtureFailed(problem)
		Waiting if cycle >= smoke_cycle_limit => TimedOut
		Waiting => KeepWaiting
	}

smoke_report : SmokeVerdict -> [KeepRunning, Report({ line : Str, status : I64 })]
smoke_report = |verdict|
	match verdict {
		KeepWaiting => KeepRunning
		FixtureReceived => Report({ line: "received the fixture response", status: smoke_passed_status })
		UnexpectedResponse => Report({ line: "unexpected fixture response", status: 1 })
		FixtureFailed(problem) => Report({ line: describe_problem(problem), status: 1 })
		TimedOut => Report({ line: "fixture response did not arrive", status: 1 })
	}

## Wait for one response on the task, then return the body or its failure.
fetch! : Http.Client, { fetch : U64, target : Target } => Msg
fetch! = |http, { fetch, target }|
	match target {
		MissingFixtureUrl => Broke({ fetch, problem: MissingUrl })
		Address(url) =>
			match http.send!(Request.from_method(GET).with_uri(url)) {
				Ok(response) =>
					match Str.from_utf8(Response.body(response)) {
						Ok(body) => Arrived({ fetch, status: Response.status(response), body })
						Err(_) => Broke({ fetch, problem: BodyNotUtf8 })
					}
				Err(error) => Broke({ fetch, problem: RequestFailed(error) })
			}
	}

describe_problem : Problem -> Str
describe_problem = |problem|
	match problem {
		BodyNotUtf8 => "the response body was not valid UTF-8"
		MissingUrl => "pass --url to select the fixture"
		RequestFailed(PermissionDenied) => "the server redirected to an origin this app did not declare"
		RequestFailed(InvalidUrl(_)) => "that is not a URL this platform will fetch"
		RequestFailed(HttpError(Busy)) => "the host has other large responses in flight"
		RequestFailed(HttpError(LimitExceedsMax({ requested, max }))) => "the requested limit ${requested.to_str()} exceeds ${max.to_str()} bytes"
		RequestFailed(HttpError(ResponseTooLarge)) => "the response exceeded the byte limit"
		RequestFailed(HttpError(Unavailable)) => "the HTTP runtime has stopped"
		RequestFailed(HttpError(Timeout)) => "the request timed out"
		RequestFailed(HttpError(NetworkError)) => "the request failed at the network layer"
		RequestFailed(HttpError(MalformedResponse)) => "the reply was not a well-formed HTTP response"
		RequestFailed(HttpError(BodyNotAllowed)) => "this method cannot carry a request body"
		RequestFailed(HttpError(InvalidHeader)) => "a request header is invalid"
		RequestFailed(HttpError(OutOfMemory)) => "the host ran out of memory during the request"
		RequestFailed(HttpError(TlsFailure)) => "the host could not initialize TLS"
		RequestFailed(HttpError(UnsupportedUri)) => "the host could not use the URI"
		RequestFailed(HttpError(UnsupportedMethod(name))) => "the host cannot send the ${name} method"
		RequestFailed(HttpError(Other(message))) => message
	}

## Ignore replies for fetches superseded by a retry.
apply : State, { message : Msg, fetch : U64, waited : F32 } -> State
apply = |state, { message, fetch, waited }|
	match message {
		Arrived({ fetch: id, status, body }) if id == fetch =>
			Loaded({
				status,
				lines: body.split_on("\n").take_first(preview_lines).map(clip),
				bytes: body.count_utf8_bytes(),
				waited_ms: F32.floor_to_u64_try(waited * 1000) ?? crash "http_fetch.apply: elapsed request time was outside U64 milliseconds",
			})
		Broke({ fetch: id, problem }) if id == fetch => Failed(problem)
		_ => state
	}

render! : Model, Draw.Frame => Try({}, [Exit(I64), ScopeLimit])
render! = |model, frame| {
	size = frame.read_size!()
	frame.rectangle_gradient_v!({ x: 0, y: 0, width: size.width, height: size.height, color_top: bg_top, color_bottom: bg_bottom })
	frame.circle_gradient!({ center: { x: size.width * 0.5, y: -40 }, radius: size.height, color_inner: Color.from_hex_rgba(0x3a5f9c33), color_outer: Color.from_hex_rgba(0x00000000) })

	model.title.draw!(frame, { position: { x: 44, y: 36 }, color: ink })
	model.subtitle.draw!(frame, { position: { x: 44, y: 72 }, color: muted })

	width = size.width - 88
	accent = state_color(model.state)

	# The request card: what was asked for, and where the answer has got to.
	frame.rounded_rectangle!({ x: 44, y: 112, width: width, height: 88, radius: 0.14, segments: 8, style: Draw.filled_and_outlined({ fill: card, outline: card_edge, thickness: 1 }) })
	frame.rounded_rectangle!({ x: 44, y: 124, width: 4, height: 64, radius: 1, segments: 4, style: Draw.filled(accent) })
	frame.rounded_rectangle!({ x: 68, y: 130, width: 46, height: 22, radius: 0.5, segments: 8, style: Draw.filled(Color.with_alpha(accent_url, 45)) })
	frame.text_at!({ position: { x: 80, y: 133 }, text: "GET", size: 14, color: accent_url })
	frame.text_at!({ position: { x: 128, y: 132 }, text: target_label(model.target), size: 16, color: ink })
	frame.text_at!({ position: { x: 68, y: 164 }, text: headline(model.state), size: 15, color: accent })
	draw_indicator!(frame, { center: { x: width, y: 156 }, state: model.state, elapsed: model.elapsed })

	# The body preview, in a panel of its own so a long line is clipped by the
	# panel rather than running off the window.
	panel_top = 224
	panel_height = size.height - panel_top - 64
	frame.rounded_rectangle!({ x: 44, y: panel_top, width: width, height: panel_height, radius: 0.05, segments: 8, style: Draw.filled_and_outlined({ fill: panel, outline: card_edge, thickness: 1 }) })
	frame.text_at!({ position: { x: 68, y: panel_top + 14 }, text: "first ${U64.to_str(preview_lines)} lines of the body", size: 13, color: faint })
	frame.line!({ start: { x: 44, y: panel_top + 40 }, end: { x: 44 + width, y: panel_top + 40 }, stroke: Stroke({ color: card_edge, thickness: 1 }) })

	frame.with_scissor!(
		Math.rect(44, panel_top + 40, width, panel_height - 40),
		|clipped| {
			draw_body!(clipped, { state: model.state, top: panel_top + 54 })
			Ok({})
		},
	)?

	model.hint.draw!(frame, { position: { x: 44, y: size.height - 40 }, color: faint })
	Ok({})
}

## In flight: a comet of fading dots turning on wall-clock elapsed time, so a
## stalled frame loop would show. Settled: a dot resting in a quiet ring.
draw_indicator! : Draw.Frame, { center : Math.Vec2, state : State, elapsed : F32 } => {}
draw_indicator! = |frame, { center, state, elapsed }| {
	color = state_color(state)
	frame.circle!({ center: Math.Vec2.{ x: center.x, y: center.y }, radius: 20, style: Draw.outlined(Color.with_alpha(color, 55), 1.5) })
	match state {
		Waiting =>
			List.for_each!(
				spinner_dots,
				|dot| {
					angle = elapsed * 3.6 - dot.lag
					frame.circle!({
						center: { x: center.x + 20 * F32.cos(angle), y: center.y + 20 * F32.sin(angle) },
						radius: dot.radius,
						style: Draw.filled(Color.with_alpha(color, dot.alpha)),
					})
				},
			)

		_ => frame.circle!({ center: Math.Vec2.{ x: center.x, y: center.y }, radius: 6, style: Draw.filled(color) })
	}
}

## What the panel holds, clipped to it: the preview, or why there is none.
draw_body! : Draw.Frame, { state : State, top : F32 } => {}
draw_body! = |frame, { state, top }|
	match state {
		Loaded({ lines, status: _, bytes: _, waited_ms: _ }) => draw_lines!(frame, { lines, top })
		Waiting => frame.text_at!({ position: { x: 68, y: top + 6 }, text: "waiting for the server...", size: 15, color: muted })
		Failed(_) => frame.text_at!({ position: { x: 68, y: top + 6 }, text: "nothing to show", size: 15, color: faint })
	}

## Draw the body preview, one line per row, banded so long rows stay readable.
draw_lines! : Draw.Frame, { lines : List(Str), top : F32 } => {}
draw_lines! = |frame, { lines, top }| {
	for (row, line) in lines.iter().with_index() {
		y = top + 22 * U64.to_f32(row)
		if row % 2 == 1 {
			frame.rectangle!({ x: 44, y: y - 3, width: 4000, height: 22, style: Draw.filled(Color.from_hex_rgba(0xffffff06)) })
		}
		frame.text_at!({ position: { x: 68, y: y }, text: line, size: 15, color: body_ink })
	}
}

spinner_dots : List({ lag : F32, radius : F32, alpha : U8 })
spinner_dots = [
	{ lag: 0, radius: 4.0, alpha: 255 },
	{ lag: 0.3, radius: 3.4, alpha: 190 },
	{ lag: 0.6, radius: 2.8, alpha: 135 },
	{ lag: 0.9, radius: 2.2, alpha: 85 },
	{ lag: 1.2, radius: 1.7, alpha: 45 },
]

bg_top = Color.from_hex_rgb(0x0b0e17)

bg_bottom = Color.from_hex_rgb(0x151b2a)

card = Color.from_hex_rgb(0x171d2b)

panel = Color.from_hex_rgb(0x131926)

card_edge = Color.from_hex_rgb(0x2a3348)

ink = Color.from_hex_rgb(0xe8ecf5)

body_ink = Color.from_hex_rgb(0xb9c4d8)

muted = Color.from_hex_rgb(0x8a97b0)

faint = Color.from_hex_rgb(0x5c6880)

accent_url = Color.from_hex_rgb(0x6fb3e0)

## One line describing where the request has got to.
headline : State -> Str
headline = |state|
	match state {
		Waiting => "fetching..."
		Failed(reason) => "failed: ${describe_problem(reason)}"
		Loaded({ status, bytes, waited_ms, lines: _ }) =>
			Str.join_with(
				["HTTP ${U16.to_str(status)}", "${U64.to_str(bytes)} bytes", "${U64.to_str(waited_ms)} ms"],
				"    ",
			)
	}

## Green when a response arrived, red when it did not, amber while waiting.
## One colour drives the card's accent bar, its status line and its indicator,
## so the whole card reads as one state.
state_color : State -> Color.Rgba
state_color = |state|
	match state {
		Waiting => Color.from_hex_rgb(0xf2c777)
		Loaded(_) => Color.from_hex_rgb(0x7fd6a2)
		Failed(_) => Color.from_hex_rgb(0xef7d7d)
	}

## An explicit address replaces the interactive default.
expect chosen_url(["--url", "http://example.test/"]) == Address("http://example.test/")

## Interactive runs use the built-in address when no URL is given.
expect chosen_url([]) == Address(default_url)

## A trailing URL flag without a value keeps the default.
expect chosen_url(["--url"]) == Address(default_url)

## Smoke mode requires an explicit address.
expect chosen_url(["--smoke"]) == MissingFixtureUrl

## The final supplied address wins across repeated flags.
expect chosen_url(["--smoke", "--url", "http://example.test/", "--url", "http://127.0.0.1:8000/fixture"])
	== Address("http://127.0.0.1:8000/fixture")

## A valid request URL grants its origin at startup.
expect startup_config(["--url", "http://example.test:8080/data.json"]).permissions == [HttpOrigin("http://example.test:8080/data.json")]

## Invalid URL text grants no origin.
expect startup_config(["--url", "not a url"]).permissions == []

## Keep a preview line inside the panel. The scissor still clips a line when
## the byte boundary would split a UTF-8 codepoint.
clip : Str -> Str
clip = |line|
	if line.count_utf8_bytes() <= preview_columns {
		line
	} else {
		match Str.from_utf8(line.to_utf8().take_first(preview_columns)) {
			Ok(prefix) => prefix
			Err(_) => line
		}
	}

## The current reply shows the HTTP status, body summary, and elapsed time.
expect match apply(Waiting, { message: Arrived({ fetch: 1, status: 200, body: "one\ntwo\nthree" }), fetch: 1, waited: 0.5 }) {
	Loaded(summary) => summary == { status: 200, lines: ["one", "two", "three"], bytes: 13, waited_ms: 500 }
	_ => Bool.False
}

## A successful reply from a superseded request leaves the panel waiting.
expect match apply(Waiting, { message: Arrived({ fetch: 1, status: 200, body: "stale" }), fetch: 2, waited: 0.5 }) {
	Waiting => Bool.True
	_ => Bool.False
}

## A stale failure cannot replace the shown failure.
expect match apply(Failed(MissingUrl), { message: Broke({ fetch: 1, problem: BodyNotUtf8 }), fetch: 2, waited: 0.5 }) {
	Failed(MissingUrl) => Bool.True
	_ => Bool.False
}

## The first cycle starts a request without a key press.
expect is_fetch_requested(Devices.none, 0)

## R requests another fetch after startup.
expect is_fetch_requested(Devices.none.with_key_pressed(KeyR), 1)

## Idle later cycles do not start requests.
expect !is_fetch_requested(Devices.none, 1)

## A matching fixture lets the runner distinguish success from a frame-cap exit.
expect match smoke_verdict(Loaded({ status: 200, lines: [smoke_body], bytes: smoke_body.count_utf8_bytes(), waited_ms: 20 }), 3) {
	FixtureReceived => Bool.True
	_ => Bool.False
}

## An HTTP status different from the fixture contract fails the smoke test.
expect match smoke_verdict(Loaded({ status: 404, lines: [], bytes: 0, waited_ms: 20 }), 3) {
	UnexpectedResponse => Bool.True
	_ => Bool.False
}

## A request failure keeps the specific problem for the smoke report.
expect match smoke_verdict(Failed(MissingUrl), 3) {
	FixtureFailed(MissingUrl) => Bool.True
	_ => Bool.False
}

## The smoke test waits up to its cycle limit.
expect match smoke_verdict(Waiting, smoke_cycle_limit - 1) {
	KeepWaiting => Bool.True
	_ => Bool.False
}

## A reply missing at the cycle limit is a timeout.
expect match smoke_verdict(Waiting, smoke_cycle_limit) {
	TimedOut => Bool.True
	_ => Bool.False
}

## Short preview lines keep their original text.
expect clip("short") == "short"

## Long ASCII lines are clipped at the byte limit.
expect clip(Str.repeat("x", 200)).count_utf8_bytes() == preview_columns
