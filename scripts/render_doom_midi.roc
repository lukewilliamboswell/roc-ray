#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.File
import cli.OsStr
import cli.Path
import src/DoomMidi
import src/Run

usage = "usage: render_doom_midi.roc INPUT.mid NEW_OUTPUT.wav\nPrints the pinned track's instrument requirements as JSON."

## Write a new WAV file and emit the music requirements used by the WAD manifest.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = if (arguments.first() == Ok("--")) arguments.drop_first(1) else arguments
	match args {
		[help] if help == "--help" or help == "-h" => Run.say!(usage).map_err(|_| Exit(1))
		[input, output] => match render!(Path.from_os_str(input), Path.from_os_str(output)) {
			Ok({}) => Ok({})
			Err(message) => Run.fail!({ message: "error: ${message}", code: 1 })
		}
		_ => Run.fail!({ message: usage, code: 2 })
	}
}

render! : Path, Path => Try({}, Str)
render! = |input, output| {
	bytes = input.read_bytes!() ? |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"
	rendered = DoomMidi.render(bytes)?
	File.with_writer!(output, RequireNew, {}, |writer| writer.write_bytes!(rendered.wav)) ? |error| match error {
		PathErr(cause, path) => "${path.display()}: ${cause.to_str()}"
		FileErr(cause) => "${output.display()}: ${cause.to_str()}"
	}
	Run.say!(Json.to_str(rendered.requirements)).map_err(Run.describe)
}
