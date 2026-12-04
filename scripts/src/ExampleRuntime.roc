## Runtime options and assertions shared by the held example runner.
import ApiDocsRepr
import MsaaCapture

ExampleRuntime := [].{
	Example : { name : Str, cwd : Str, executable : Str }
	Png : { glob : Str, width : U64, height : U64 }
	Defaults : { frames : U64, exit_code : I64, timeout_seconds : F64 }
	Platform : { run : Try(Bool, [Missing]) }
	WindowApp : { path : Str, platforms : Try(Dict(Str, Platform), [Missing]), reason : Try(Str, [Missing]), cases : List(WindowCase) }
	WindowSpec : { defaults : Defaults, apps : List(WindowApp) }
	WindowCase : {
		name : Str,
		frames : Try(U64, [Missing]),
		exit_code : Try(I64, [Missing]),
		timeout_seconds : Try(F64, [Missing]),
		keys : Try(Str, [Missing]),
		text : Try(Str, [Missing]),
		args : Try(List(Str), [Missing]),
		contains : Try(List(Str), [Missing]),
		expect_png : Try(Png, [Missing]),
		platforms : Try(Dict(Str, Platform), [Missing]),
		reason : Try(Str, [Missing]),
	}

	headless_args : Str, U64 -> List(Str)
	headless_args = |name, frames| {
		count = if (name == "http_fetch") U64.max(frames, 240) else frames
		["--host-headless", "--host-headless-frames=${count.to_str()}"]
	}

	window_args : WindowCase, Defaults -> List(Str)
	window_args = |details, defaults| {
		frames = details.frames ?? defaults.frames
		base = ["--host-hidden", "--host-frames=${frames.to_str()}"]
		keys = details.keys.map_ok(|value| ["--host-keys=${value}"]) ?? []
		text = details.text.map_ok(|value| ["--host-text=${value}"]) ?? []
		base.concat(keys).concat(text).concat(details.args ?? [])
	}

	## HTTP uses its repository fixture script and inherits the same app arguments.
	command : Example, { interpreter : Str, host : Str }, List(Str) -> { program : Str, args : List(Str) }
	command = |example, { interpreter, host }, args|
		if example.name == "http_fetch" {
			separator = if (host == "windows") "\\" else "/"
			{ program: interpreter, args: ["${example.cwd}${separator}smoke.py", example.executable].concat(args) }
		} else {
			{ program: example.executable, args }
		}

	exclusion : WindowApp, WindowCase, Str -> [Run, Skip(Str)]
	exclusion = |example, details, host| {
		app_guard = (example.platforms ?? Dict.empty()).get(host)
		case_guard = (details.platforms ?? Dict.empty()).get(host)
		guard = case_guard.map_err(|_| MissingGuard) ?? (app_guard ?? { run: Err(Missing) })
		if guard.run ?? Bool.True {
			Run
		} else {
			reason = [details.reason ?? "", example.reason ?? ""].find_first(|text| !text.is_empty()) ?? "excluded by spec"
			Skip(reason)
		}
	}

	has_display : Str, Str, Str -> Bool
	has_display = |host, display, wayland| host != "linux" or !display.is_empty() or !wayland.is_empty()

	diagnostics : { expected : I64, actual : I64, contains : List(Str), output : Str } -> List(Str)
	diagnostics = |result| diagnostics_with_audio(result, Bool.False)

	## The MSAA probe does not use audio and can run without a playback device.
	diagnostics_with_audio : { expected : I64, actual : I64, contains : List(Str), output : Str }, Bool -> List(Str)
	diagnostics_with_audio = |{ expected, actual, contains, output }, allow_missing_audio| {
		status = if (expected == actual) [] else ["exit code ${actual.to_str()}, expected ${expected.to_str()}"]
		crash_marker = if (output.contains("[ROC CRASHED]")) ["output contains [ROC CRASHED]"] else []
		lines = output.split_on("\n").map(Str.trim_start)
		errors = if (lines.any(|line| line.starts_with("ERROR:"))) ["output contains a raylib ERROR line"] else []
		warnings =
			if (
				lines.any(
					|line| {
						lower = Str.from_utf8_lossy(line.to_utf8().map(|byte| if (byte >= 'A' and byte <= 'Z') byte + 32 else byte))
						audio_unavailable = allow_missing_audio and line.trim() == "WARNING: AUDIO: Failed to initialize playback device"
						lower.starts_with("warning:") and lower.contains("failed") and !audio_unavailable
					},
				)
			) ["output contains a raylib WARNING ... failed line"] else []
		missing = contains.keep_if(|needle| !output.contains(needle))
		fragments = if (missing.is_empty()) [] else {
			ranges = ApiDocsRepr.nonprinting({})
			missing.map(|needle| "output does not contain ${ApiDocsRepr.prefix(ranges, { text: needle, limit: needle.to_utf8().len() })}")
		}
		status.concat(crash_marker).concat(errors).concat(warnings).concat(fragments)
	}

	## Accept the same integer scale on both axes, including Retina screenshots.
	png_problem : Png, Str, List(U8) -> List(Str)
	png_problem = |wanted, filename, bytes| {
		dimensions = MsaaCapture.png_size(bytes)
		match dimensions {
			Ok({ width, height }) if has_scale(wanted, width.to_u64(), height.to_u64()) => []
			_ => {
				actual = match dimensions {
					Ok({ width, height }) => "(${width.to_str()}, ${height.to_str()})"
					Err(NotPng) => "None"
				}
				["${filename} is ${actual}, expected (${wanted.width.to_str()}, ${wanted.height.to_str()}) at some integer scale"]
			}
		}
	}
}

## A verbatim Windows root keeps native separators in the Python launcher argument.
expect ExampleRuntime.command(
	{ name: "http_fetch", cwd: "\\\\?\\C:\\checkout\\examples\\http_fetch", executable: "http.exe" },
	{ interpreter: "python.exe", host: "windows" },
	["--host-headless"],
) == { program: "python.exe", args: ["\\\\?\\C:\\checkout\\examples\\http_fetch\\smoke.py", "http.exe", "--host-headless"] }

has_scale : ExampleRuntime.Png, U64, U64 -> Bool
has_scale = |{ width, height, .. }, actual_width, actual_height|
	width > 0 and height > 0
		and actual_width % width == 0 and actual_height % height == 0
		and actual_width // width == actual_height // height

## The HTTP fixture has a 240-cycle floor and ordinary examples keep their request.
expect [ExampleRuntime.headless_args("http_fetch", 3), ExampleRuntime.headless_args("pong", 7), ExampleRuntime.headless_args("http_fetch", 250)]
	== [["--host-headless", "--host-headless-frames=240"], ["--host-headless", "--host-headless-frames=7"], ["--host-headless", "--host-headless-frames=250"]]

## Only display-less Linux skips the hidden-window sweep.
expect [ExampleRuntime.has_display("linux", "", ""), ExampleRuntime.has_display("linux", ":99", ""), ExampleRuntime.has_display("linux", "", "wayland-0"), ExampleRuntime.has_display("darwin", "", ""), ExampleRuntime.has_display("windows", "", "")]
	== [Bool.False, Bool.True, Bool.True, Bool.True, Bool.True]

## Independently report return code, panic, raylib errors and warnings, and missing text.
expect ExampleRuntime.diagnostics({
	expected: 3,
	actual: -15,
	contains: ["present", "not here"],
	output: "present [ROC CRASHED]\n  ERROR: no GL\n \twarning: image FAILED\n",
}) == [
	"exit code -15, expected 3",
	"output contains [ROC CRASHED]",
	"output contains a raylib ERROR line",
	"output contains a raylib WARNING ... failed line",
	"output does not contain 'not here'",
]

## Informational text and warnings without a failure remain valid.
expect ExampleRuntime.diagnostics({ expected: 0, actual: 0, contains: [], output: "INFO: ERROR: mentioned only\nWARNING: slow\n" }) == []

## Only the MSAA probe allows the exact warning about a missing playback device.
expect {
	playback = { expected: 0, actual: 0, contains: [], output: "  WARNING: AUDIO: Failed to initialize playback device\r\n" }
	other = { ..playback, output: playback.output.concat("WARNING: failed to initialize video") }
	[ExampleRuntime.diagnostics_with_audio(playback, True), ExampleRuntime.diagnostics(playback), ExampleRuntime.diagnostics_with_audio(other, True)]
		== [[], ["output contains a raylib WARNING ... failed line"], ["output contains a raylib WARNING ... failed line"]]
}

## The two dimensions must have the same integral ratio.
expect {
	wanted = { glob: "shots/*.png", width: 720, height: 420 }
	[has_scale(wanted, 720, 420), has_scale(wanted, 1440, 840), has_scale(wanted, 1440, 420), has_scale(wanted, 1441, 840)]
		== [Bool.True, Bool.True, Bool.False, Bool.False]
}

## An invalid PNG header gets the legacy None dimension report.
expect ExampleRuntime.png_problem({ glob: "shots/*.png", width: 720, height: 420 }, "bad.png", []) == ["bad.png is None, expected (720, 420) at some integer scale"]

## A case-level guard overrides its app guard for the same host only.
expect {
	example : ExampleRuntime.WindowApp
	example = Json.parse("{\"path\":\"examples/pong\",\"platforms\":{\"windows\":{\"run\":false}},\"reason\":\"app reason\",\"cases\":[{\"name\":\"inherits\"},{\"name\":\"enabled\",\"platforms\":{\"windows\":{\"run\":true}}},{\"name\":\"excluded\",\"platforms\":{\"darwin\":{\"run\":false}},\"reason\":\"case reason\"}]}")?
	inherited = example.cases.get(0)?
	enabled = example.cases.get(1)?
	excluded = example.cases.get(2)?
	{
		inherited: ExampleRuntime.exclusion(example, inherited, "windows"),
		overridden: ExampleRuntime.exclusion(example, enabled, "windows"),
		unaffected: ExampleRuntime.exclusion(example, inherited, "linux"),
		case_reason: ExampleRuntime.exclusion(example, excluded, "darwin"),
	} == { inherited: Skip("app reason"), overridden: Run, unaffected: Run, case_reason: Skip("case reason") }
}
