#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import cli.Stdout
import src/DoomVisual
import src/Run

usage = "usage: test_doom_visual.roc [--build] [--frames COUNT] [--long] [--keep]\n       test_doom_visual.roc --verify DIRECTORY LOG [--long]"

Options : { frames : U64, build : Bool, long_route : Bool, keep : Bool }

main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	user_args = if (args.first() == Ok("--")) args.drop_first(1) else args
	match parse(user_args, { frames: 1200, build: False, long_route: False, keep: False }) {
		Ok(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Ok(options) => match run!(options) {
			Ok(0) => Ok({})
			Ok(code) => Err(Exit(code))
			Err(message) => Run.fail!({ message: "error: ${message}", code: 1 })
		}
		Err(message) => Run.fail!({ message: "${usage}\nerror: ${message}", code: 2 })
	}
}

Invocation : [Help, Capture(Options), Verify(Path, Path, Bool)]

parse : List(OsStr), Options -> Try(Invocation, Str)
parse = |args, options| match args {
	[] => Ok(Capture(options))
	[arg, ..] if arg == "-h" or arg == "--help" => Ok(Help)
	[arg, out, log] if arg == "--verify" => Ok(Verify(Path.from_os_str(out), Path.from_os_str(log), False))
	[arg, out, log, tail] if arg == "--verify" and tail == "--long" => Ok(Verify(Path.from_os_str(out), Path.from_os_str(log), True))
	[arg, .. as rest] if arg == "--build" => parse(rest, { ..options, build: True })
	[arg, .. as rest] if arg == "--long" => parse(rest, { ..options, long_route: True })
	[arg, .. as rest] if arg == "--keep" => parse(rest, { ..options, keep: True })
	[arg, value, .. as rest] if arg == "--frames" => frames(value.display(), rest, options)
	[arg, .. as rest] if arg.display().starts_with("--frames=") => frames(arg.display().drop_prefix("--frames="), rest, options)
	[arg, ..] => Err("invalid argument ${arg.display()}")
}

frames : Str, List(OsStr), Options -> Try(Invocation, Str)
frames = |text, rest, options| {
	count = U64.from_str(text) ? |_| "--frames must be a positive integer"
	if count == 0 {
		return Err("--frames must be a positive integer")
	}
	parse(rest, { ..options, frames: count })
}

run! : Invocation => Try(I32, Str)
run! = |invocation| match invocation {
	Help => Ok(0)
	Verify(output, log, long_route) => {
		transcript = log.read_utf8!() ? path_error
		verify!(output, transcript, long_route, True)?
		Ok(0)
	}
	Capture(options) => {
		program = Env.program_name!() ? |_| "could not locate the visual evidence script"
		script = Path.from_os_str(program).canonicalize!() ? path_error
		scripts = script.parent() ? |_| "could not locate the scripts directory"
		root = scripts.parent() ? |_| "could not locate the repository root"
		app_dir = root.join("examples").join("roc-doom-e1m1")
		output = app_dir.join("evidence")
		output.create_all!() ? path_error
		remove_if_present!(output.join(video_name(options.long_route)))?
		for checkpoint in DoomVisual.checkpoints(options.long_route) {
			remove_if_present!(output.join("${checkpoint}.png"))?
		}
		args = capture_args(app_dir.join("visual_evidence.roc").to_os_str(), options)
		result = Cmd.new("python3").args([scripts.join("run-example.py").to_os_str()].concat(args)).cwd(root)
			.stdout(Capture).stderr(MergeWithStdout).output_limit(NoLimit).run!() ? command_error
		transcript = Str.from_utf8_lossy(result.stdout_bytes)
		Stdout.write!(transcript) ? |_| "could not write capture output"
		match result.status {
			Exited(0) => {}
			Exited(code) => return Ok(code)
			Signaled(signal) => return Ok(128 + signal)
		}
		verify!(output, transcript, options.long_route, options.keep)?
		Ok(0)
	}
}

capture_args : OsStr, Options -> List(OsStr)
capture_args = |entry, options| {
	base = ["--platform-mode=source"]
	build_args = if (options.build) base else base.append("--skip-platform-build")
	route_args = if (options.long_route) ["--long-evidence"] else []
	host_args = ["--host-hidden", OsStr.from_str("--host-frames=${options.frames.to_str()}")]
	build_args.append(entry).concat(["--", "--capture-evidence"]).concat(route_args).concat(host_args)
}

video_name : Bool -> Str
video_name = |long_route| if (long_route) "doom-scripted-long.webm" else "doom-scripted-fast.webm"

verify! : Path, Str, Bool, Bool => Try({}, Str)
verify! = |output, transcript, long_route, keep| {
	names = DoomVisual.checkpoints(long_route)
	records = DoomVisual.read_checkpoints(transcript, names)?
	name = video_name(long_route)
	video = output.join(name)
	present = video.is_file!() ? path_error
	if !present {
		return Err("recording was not finalized: ${video.display()}")
	}
	size = video.size_in_bytes!() ? path_error
	if size < 1024 {
		return Err("recording was not finalized: ${video.display()}")
	}
	bytes = video.read_bytes!() ? path_error
	if bytes.take_first(4) != [26, 69, 223, 163] {
		return Err("${name} has no WebM/EBML signature")
	}
	probe!(video, name)?
	for record in records {
		image_name = "${record.checkpoint}.png"
		path = output.join(image_name)
		exists = path.is_file!() ? path_error
		if !exists {
			return Err("capture did not produce ${image_name}")
		}
		header = path.read_bytes!() ? path_error
		DoomVisual.header(image_name, header)?
		raw = Cmd.new("magick").args([path.to_os_str(), "-alpha", "on", "-depth", "8", "rgba:-"]).output_limit(NoLimit).run!() ? command_error
		if raw.status != Exited(0) {
			return Err("could not decode ${image_name}: ${Str.from_utf8_lossy(raw.stderr_bytes).trim()}")
		}
		colors = DoomVisual.frame(record, raw.stdout_bytes)?
		Run.say!("${image_name}: 320x200, ${colors.to_str()} colors") ? Run.describe
	}
	DoomVisual.motion(records)?
	if !keep {
		for checkpoint in names {
			remove_if_present!(output.join("${checkpoint}.png"))?
		}
	}
	Run.say!("${name}: ${size.to_str()} bytes, finalized VP8/WebM") ? Run.describe
	Run.say!("Libre Doom native visual evidence passed").map_err(Run.describe)
}

probe! : Path, Str => Try({}, Str)
probe! = |video, name| {
	command = Cmd.new("ffprobe").args([
		"-v",
		"error",
		"-select_streams",
		"v:0",
		"-show_entries",
		"stream=codec_name,width,height",
		"-of",
		"json",
		video.to_os_str(),
	])
	probe = match command.run!() {
		Ok(result) => result
		Err(CmdErr(Cmd.Err.StartFailed(NotFound, _))) => return Ok({})
		Err(error) => return Err(command_error(error))
	}
	if probe.status != Exited(0) {
		return Err("ffprobe rejected ${name}: ${Str.from_utf8_lossy(probe.stderr_bytes).trim()}")
	}
	text = Str.from_utf8_lossy(probe.stdout_bytes)
	info : { streams : List({ codec_name : Str, width : U64, height : U64 }) }
	info = Json.parse(text) ? |_| "unexpected video stream: ${text.trim()}"
	match info.streams {
		[{ codec_name: "vp8", width: 320, height: 200 }, ..] => Ok({})
		_ => Err("unexpected video stream: ${text.trim()}")
	}
}

remove_if_present! : Path => Try({}, Str)
remove_if_present! = |path| match path.delete!() {
	Ok({}) | Err(PathErr(NotFound, _)) => Ok({})
	Err(error) => Err(path_error(error))
}

command_error : [CmdErr(Cmd.Err), Interrupted] -> Str
command_error = |error| Str.inspect(error)

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## The staging runner parses its own flags before the entry and forwards the host arguments.
expect capture_args("visual_evidence.roc", { frames: 1200, build: False, long_route: True, keep: True }) == [
	"--platform-mode=source",
	"--skip-platform-build",
	"visual_evidence.roc",
	"--",
	"--capture-evidence",
	"--long-evidence",
	"--host-hidden",
	"--host-frames=1200",
]
