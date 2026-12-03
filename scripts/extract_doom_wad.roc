#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import src/DependencyCache
import src/DoomWad
import src/DoomWadAtlas
import src/DoomWadAudio
import src/DoomWadBsp
import src/DoomWadInput
import src/DoomWadManifest
import src/DoomWadMap
import src/DoomWadMapOutput
import src/DoomWadThings
import src/Run
import "src/doom_asset_codec.py" as codec : Str

usage = "usage: extract_doom_wad.roc --archive ZIP [--check] DIRECTORY\n       extract_doom_wad.roc --fetch CACHE [--check] DIRECTORY\nRun from the checkout root with Pillow 10.2.0 available to python3."

Source : [Archive(Path), Cache(Path)]

Options : { source : Source, destination : Path, check : Bool }

## Generate the pinned E1M1 assets in a fresh directory or check an existing tree.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = if (arguments.first() == Ok("--")) arguments.drop_first(1) else arguments
	match parse(args) {
		Help => Run.say!(usage).map_err(|_| Exit(1))
		Extract(options) => match extract!(options) {
			Ok({}) => Ok({})
			Err(message) => Run.fail!({ message: "error: ${message}", code: 1 })
		}
		Invalid => Run.fail!({ message: usage, code: 2 })
	}
}

parse : List(OsStr) -> [Help, Invalid, Extract(Options)]
parse = |args| match args {
	[help] if help == "--help" or help == "-h" => Help
	[mode, input, destination] if mode == "--archive" or mode == "--fetch" =>
		Extract({ source: source(mode, input), destination: Path.from_os_str(destination), check: False })
	[mode, input, check, destination] if (mode == "--archive" or mode == "--fetch") and check == "--check" =>
		Extract({ source: source(mode, input), destination: Path.from_os_str(destination), check: True })
	_ => Invalid
}

source : OsStr, OsStr -> Source
source = |mode, input| {
	path = Path.from_os_str(input)
	if (mode == "--archive") Archive(path) else Cache(path)
}

extract! : Options => Try({}, Str)
extract! = |options| {
	destination = options.destination.absolute!() ? path_error
	parent = destination.parent() ? |_| "E1M1 output directory has no parent"
	if !options.check {
		require_missing!(destination)?
	}
	wad = match options.source {
		Archive(path) => DoomWadInput.offline!(path)?
		Cache(path) => DoomWadInput.fetch!(path)?
	}
	if !options.check {
		parent.create_all!() ? path_error
	}
	stage = Env.create_temp_dir_in!(parent, ".doom-wad-") ? |TempDirErr(cause)| "could not stage E1M1 extraction: ${cause.to_str()}"
	result = staged!(wad, stage.join("e1m1"), destination, options.check)
	match (result, stage.delete_all!()) {
		(Ok({}), Ok({})) => Ok({})
		(Err(reason), Ok({})) => Err(reason)
		(Ok({}), Err(error)) => Err(path_error(error))
		(Err(reason), Err(error)) => Err("${reason}\n${path_error(error)}")
	}
}

staged! : DoomWad.Archive, Path, Path, Bool => Try({}, Str)
staged! = |wad, output, destination, check| {
	output.create_dir!() ? path_error
	generate!(wad, output)?
	if check {
		if !(same_files!(output, destination)?) {
			return Err("E1M1 WAD extraction output differs")
		}
	} else {
		require_missing!(destination)?
		output.rename!(destination) ? path_error
	}
	Ok({})
}

require_missing! : Path => Try({}, Str)
require_missing! = |path| match path.type!() {
	Err(PathErr(NotFound, _)) => Ok({})
	Ok(_) => Err("E1M1 output already exists: ${path.display()}")
	Err(error) => Err(path_error(error))
}

generate! : DoomWad.Archive, Path => Try({}, Str)
generate! = |wad, output| {
	map = DoomWadMap.decode(wad)?
	cells = DoomWadBsp.build(map)?
	coverage = DoomWadThings.coverage(map.things.map(|thing| thing.editor_type))?
	names = DoomWadMap.names(map)
	prefix_set = DoomWadAtlas.presentation.fold(names.sprites, |set, name| set.insert(name))
	prefixes = List.from_iter(prefix_set.iter()).sort_with(DoomWadAtlas.compare_name)
	output.join("map.json").write_utf8!(DoomWadMapOutput.map_json(map, cells)) ? path_error
	output.join("thing_coverage.json").write_utf8!(DoomWadMapOutput.coverage_json(coverage)) ? path_error
	output.join("THING_COVERAGE.md").write_utf8!(DoomWadMapOutput.coverage_markdown(coverage)) ? path_error
	world = DoomWadAtlas.world(wad, names)?
	write_atlas!(output, "world_atlas", world)?
	sprites = DoomWadAtlas.sprites(wad, prefixes)?
	write_atlas!(output, "sprite_atlas", sprites)?
	{ sounds, music } = write_audio!(wad, output)?
	manifest = DoomWadManifest.render({ map, cells, names, coverage, prefixes, sprites: sprites.entries, sounds, music })
	output.join("manifest.json").write_utf8!(manifest).map_err(path_error)
}

write_atlas! : Path, Str, DoomWadAtlas.Atlas => Try({}, Str)
write_atlas! = |output, name, atlas| {
	png = output.join("${name}.png")
	bytes = DoomWadAtlas.rgba(atlas.image)
	result = Cmd.new("python3").args([
		"-c",
		OsStr.from_str(codec),
		"rgba",
		OsStr.from_str(atlas.image.width.to_str()),
		OsStr.from_str(atlas.image.height.to_str()),
		png.to_os_str(),
	]).stdin(Bytes(bytes)).run!() ? |error| "could not encode ${name}.png: ${Str.inspect(error)}"
	if result.status != Exited(0) {
		return Err("could not encode ${name}.png: ${Str.from_utf8_lossy(result.stderr_bytes).trim()}")
	}
	output.join("${name}.json").write_utf8!(DoomWadAtlas.json(atlas)).map_err(path_error)
}

write_audio! : DoomWad.Archive, Path => Try({ sounds : List(DoomWadManifest.Sound), music : DoomWadManifest.Music }, Str)
write_audio! = |wad, output| {
	sounds = DoomWadAudio.sounds(wad)?
	{ midi, rendered } = DoomWadAudio.music(wad)?
	output.join("sounds").create_dir!() ? path_error
	music_dir = output.join("music")
	music_dir.create_dir!() ? path_error
	var $records = []
	for { name, lump, path, source: raw_sound, wav } in sounds {
		source_sha256 = DependencyCache.sha256!(raw_sound)?
		wav_sha256 = DependencyCache.sha256!(wav.bytes)?
		output.join(path).write_bytes!(wav.bytes) ? path_error
		$records = $records.append({ name, lump, path, sample_rate: wav.sample_rate, sample_count: wav.sample_count, source_sha256, wav_sha256 })
	}
	midi_sha256 = DependencyCache.sha256!(midi)?
	wav_sha256 = DependencyCache.sha256!(rendered.wav)?
	music_dir.join("e1m1.mid").write_bytes!(midi) ? path_error
	music_dir.join("e1m1.wav").write_bytes!(rendered.wav) ? path_error
	Ok({ sounds: $records, music: { midi_sha256, wav_sha256, requirements: rendered.requirements } })
}

same_files! : Path, Path => Try(Bool, Str)
same_files! = |candidate, expected| {
	letters = relative_files!(candidate, candidate, "")?
	reference = relative_files!(expected, expected, "")?
	sorted = letters.sort_with(DoomWadAtlas.compare_name)
	if sorted != reference.sort_with(DoomWadAtlas.compare_name) {
		return Ok(False)
	}
	for name in sorted {
		actual = candidate.join(name).read_bytes!() ? path_error
		wanted = expected.join(name).read_bytes!() ? path_error
		if actual != wanted {
			return Ok(False)
		}
	}
	Ok(True)
}

relative_files! : Path, Path, Str => Try(List(Str), Str)
relative_files! = |root, path, prefix| {
	var $files = []
	entries = path.list!() ? path_error
	for entry in entries {
		filename = entry.filename() ? |_| "could not name E1M1 output under ${root.display()}"
		name = "${prefix}${filename.display()}"
		match entry.type!() ? path_error {
			IsDir => {
				$files = $files.concat(relative_files!(root, entry, "${name}/")?)
			}
			IsFile => {
				$files = $files.append(name)
			}
			_ => return Err("unexpected E1M1 output entry: ${entry.display()}")
		}
	}
	Ok($files)
}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"
