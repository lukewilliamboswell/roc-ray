#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.Env
import cli.File
import cli.IOErr
import cli.OsStr
import cli.Path
import src/ApiDocsRepr
import src/DependencyCache
import src/DoomWadJson
import src/Run
import src/SourceAtlas
import "src/doom_asset_codec.py" as codec : Str

Options : { archive : Try(Str, [Download]), output : Str, mode : [Build, Check] }

Invocation : [Help, Run(Options)]

## Regenerate or check the separately published source-asset atlas.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	invocation = parse(args.map(OsStr.display))
	match invocation {
		Err(message) => Run.fail!({ message, code: 2 })
		Ok(Help) => {
			Run.say!("usage: doom_assets.roc [--archive TAR] [--output DIRECTORY] [--check]") ? |_| Exit(1)
			Ok({})
		}
		Ok(Run(options)) => {
			match with_scratch!(options) {
				Ok({}) => Ok({})
				Err(reason) => Run.fail!({ message: reason, code: 1 })
			}
		}
	}
}

parse : List(Str) -> Try(Invocation, Str)
parse = |args| {
	arguments = match args {
		["--", .. as rest] => rest
		_ => args
	}
	parse_options(arguments, { archive: Err(Download), output: "examples/roc-doom-e1m1/assets/freedoom", mode: Build })
}

parse_options : List(Str), Options -> Try(Invocation, Str)
parse_options = |args, options| match args {
	[] => Ok(Run(options))
	["-h", ..] | ["--help", ..] => Ok(Help)
	["--check", .. as rest] => parse_options(rest, { ..options, mode: Check })
	["--archive", value, .. as rest] if !value.starts_with("--") => parse_options(rest, { ..options, archive: Ok(value) })
	["--output", value, .. as rest] if !value.starts_with("--") => parse_options(rest, { ..options, output: value })
	[arg, .. as rest] if arg.starts_with("--archive=") => parse_options(rest, { ..options, archive: Ok(arg.drop_prefix("--archive=")) })
	[arg, .. as rest] if arg.starts_with("--output=") => parse_options(rest, { ..options, output: arg.drop_prefix("--output=") })
	["--archive", ..] => Err("argument --archive: expected one argument")
	["--output", ..] => Err("argument --output: expected one argument")
	[arg, ..] => Err("unrecognized argument: ${arg}")
}

with_scratch! : Options => Try({}, Str)
with_scratch! = |options| {
	scratch = Env.create_temp_dir_with_prefix!("rr-source-atlas-") ? |TempDirErr(cause)| cause.to_str()
	result = prepare!(options, scratch)
	cleanup = scratch.delete_all!().map_err(path_error)
	result?
	cleanup
}

prepare! : Options, Path => Try({}, Str)
prepare! = |options, scratch| {
	_ = invoke_codec!(["version"], [])?
	compressed = load!(options.archive, scratch)?
	sources = scratch.join("sources")
	candidate = scratch.join("candidate")
	declaration = SourceAtlas.selection
	images = distinct_sources(declaration.images)
	assets = distinct_sources(declaration.images.concat(declaration.audio))
	selected = distinct_sources(declaration.images.concat(declaration.audio).concat(declaration.notices))
	extract_sources!(sources, selected, compressed)?
	hashes = hash_sources!(sources, assets)?
	received = invoke_codec!(["sizes", sources.display(), Json.to_str(images)], [])?
	sizes : List({ source : Str, width : U64, height : U64 })
	sizes = Json.parse(received) ? |_| "invalid source atlas image dimensions"
	receipts = sizes.map_try(
		|item| {
			sha256 = hashes.get(item.source) ? |_| "upstream image is missing: ${item.source}"
			Ok({ source: item.source, width: item.width, height: item.height, sha256 })
		},
	)?
	placements = SourceAtlas.place({
		images: declaration.images,
		sources: receipts,
		width: SourceAtlas.width,
		height: SourceAtlas.height,
	}) ? |error| match error {
		MissingImage(name) => "upstream image is missing: ${name}"
		AtlasTooSmall(name) => "atlas is too small while packing ${name}"
	}
	candidate.join("generated").create_all!() ? path_error
	candidate.join("source").create_all!() ? path_error
	atlas = asset_path(candidate, "generated/atlas.png")
	plan = { width: SourceAtlas.width, height: SourceAtlas.height, placements }
	_ = invoke_codec!(["paint", sources.display(), atlas.display()], Json.to_str(plan).to_utf8())?
	asset_path(candidate, "generated/atlas.json").write_utf8!(atlas_json(placements)) ? path_error
	asset_path(candidate, "source/manifest.json").write_utf8!(manifest_json(hashes.to_list())) ? path_error
	copies = declaration.audio.map(|entry| { source: entry.source, name: "generated/audio/${entry.name}" }).concat(declaration.notices)
	for item in copies {
		copy!(asset_path(sources, item.source), asset_path(candidate, item.name))?
	}
	files_to_publish = ["generated/atlas.png", "generated/atlas.json", "source/manifest.json"].concat(copies.map(|entry| entry.name))
	output = Path.utf8(options.output)
	match options.mode {
		Build => {
			for name in files_to_publish {
				copy!(asset_path(candidate, name), asset_path(output, name))?
			}
			Ok({})
		}
		Check => compare!(candidate, output, files_to_publish)
	}
}

distinct_sources : List(SourceAtlas.Named) -> List(Str)
distinct_sources = |items| Set.from_list(items.map(|item| item.source)).to_list().sort_with(by_name)

extract_sources! : Path, List(Str), List(U8) => Try({}, Str)
extract_sources! = |sources, names, compressed| {
	sources.create_dir!() ? path_error
	members = names.map(|name| "${SourceAtlas.root}/${name}")
	args = ["-xmf", "-", "-C", sources.display(), "--strip-components", "1", "--no-same-owner", "--no-same-permissions", "--"]
	_ = Run.capture_input!({ program: "bsdtar", args: args.concat(members) }, compressed) ? Run.describe
	for name in names {
		if asset_path(sources, name).type!() != Ok(IsFile) {
			return Err("upstream member is not a regular file: ${name}")
		}
	}
	Ok({})
}

hash_sources! : Path, List(Str) => Try(Dict(Str, Str), Str)
hash_sources! = |sources, names| {
	var $hashes = Dict.empty()
	for name in names {
		bytes = asset_path(sources, name).read_bytes!() ? path_error
		digest = DependencyCache.sha256!(bytes)?
		$hashes = $hashes.insert(name, digest)
	}
	Ok($hashes)
}

asset_path : Path, Str -> Path
asset_path = |root, name| name.split_on("/").fold(root, |directory, part| directory.join(part))

atlas_json : List(SourceAtlas.Placement) -> Str
atlas_json = |placements| {
	sprites = placements.map(
		|item| {
			entry = DoomWadJson.object([
				("x", DoomWadJson.number(item.x.to_str())),
				("y", DoomWadJson.number(item.y.to_str())),
				("width", DoomWadJson.number(item.width.to_str())),
				("height", DoomWadJson.number(item.height.to_str())),
				("source", DoomWadJson.text(item.source)),
				("source_sha256", DoomWadJson.text(item.source_sha256)),
			])
			(item.name, entry)
		},
	)
	DoomWadJson.render(
		DoomWadJson.object([
			("width", DoomWadJson.number(SourceAtlas.width.to_str())),
			("height", DoomWadJson.number(SourceAtlas.height.to_str())),
			("sprites", DoomWadJson.object(sprites)),
		]),
	)
}

manifest_json : List((Str, Str)) -> Str
manifest_json = |files| {
	ordered = files.sort_with(|(left, _), (right, _)| by_name(left, right))
	DoomWadJson.render(
		DoomWadJson.object([
			("project", DoomWadJson.text("Freedoom")),
			("version", DoomWadJson.text(SourceAtlas.version)),
			("release", DoomWadJson.text(SourceAtlas.release)),
			("source_url", DoomWadJson.text(SourceAtlas.url)),
			("archive_sha256", DoomWadJson.text(SourceAtlas.sha256)),
			("files", DoomWadJson.object(ordered.map(|(name, digest)| (name, DoomWadJson.text(digest))))),
		]),
	)
}

load! : Try(Str, [Download]), Path => Try(List(U8), Str)
load! = |option, scratch| {
	match option {
		Ok(path_text) => {
			path = Path.utf8(path_text)
			size = path.size_in_bytes!() ? path_error
			if size > 32_000_000 {
				return Err("Freedoom source archive exceeds 32000000 bytes")
			}
			reader = File.open_reader!(path) ? path_error
			bytes = reader.read_exactly!(size) ? |_| "could not read the complete Freedoom source archive"
			match reader.read_up_to!(1) {
				Err(EndOfInput) => {}
				_ => return Err("Freedoom source archive changed while reading")
			}
			actual = DependencyCache.sha256!(bytes)?
			if actual != SourceAtlas.sha256 {
				return Err("Freedoom archive checksum mismatch: expected ${SourceAtlas.sha256}, got ${actual}")
			}
			Ok(bytes)
		}
		Err(Download) => {
			asset = { filename: "source.tar.gz", sha256: SourceAtlas.sha256, length: Exact(SourceAtlas.archive_size) }
			response = DependencyCache.fetch_named!(scratch, asset, { url: SourceAtlas.url, timeout_ms: 60000 })?
			Ok(response.bytes)
		}
	}
}

invoke_codec! : List(Str), List(U8) => Try(Str, Str)
invoke_codec! = |args, input| {
	command = { program: "python3", args: ["-c", codec].concat(args) }
	Run.capture_input!(command, input).map_err(
		|error| match error {
			CommandFailed({ stderr, .. }) => Str.from_utf8_lossy(stderr).trim()
			_ => Run.describe(error)
		},
	)
}

copy! : Path, Path => Try({}, Str)
copy! = |source, destination| {
	parent = destination.parent() ? |_| "missing parent directory"
	parent.create_all!() ? path_error
	source.copy!(destination).map_err(|CopyErr({ operation, error, .. })| "${operation} ${source.display()}: ${error.to_str()}")
}

compare! : Path, Path, List(Str) => Try({}, Str)
compare! = |candidate, output, files| {
	var $missing = []
	var $changed = []
	for name in files {
		expected = asset_path(candidate, name).read_bytes!() ? path_error
		path = asset_path(output, name)
		match path.canonicalize!() {
			Ok(file) => {
				present = file.is_file!() ? path_error
				if !present {
					$missing = $missing.append(name)
				} else {
					actual = file.read_bytes!() ? path_error
					if actual != expected {
						$changed = $changed.append(name)
					}
				}
			}
			Err(PathErr(NotFound, _)) => {
				$missing = $missing.append(name)
			}
			Err(error) => return Err(path_error(error))
		}
	}
	if $missing.is_empty() and $changed.is_empty() {
		Ok({})
	} else {
		ranges = ApiDocsRepr.nonprinting({})
		fmt = |names| Str.join_with(names.sort_with(by_name).map(|name| ApiDocsRepr.prefix(ranges, { text: name, limit: name.count_utf8_bytes() })), ", ")
		Err("asset output differs (missing=[${fmt($missing)}], changed=[${fmt($changed)}])")
	}
}

by_name : Str, Str -> [Before, Same, After]
by_name = |left, right| by_bytes(left.to_utf8(), right.to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right| match (left, right) {
	([], []) => Same
	([], _) => Before
	(_, []) => After
	([a, .. as rest_a], [b, .. as rest_b]) => if (a < b) Before else if (a > b) After else by_bytes(rest_a, rest_b)
}

path_error : [PathErr(IOErr, Path)] -> Str
path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## Both valued options accept the ordinary flag spelling and --check selects comparison.
expect parse(["--archive", "pinned.tar.gz", "--output=out", "--check"]) == Ok(Run({ archive: Ok("pinned.tar.gz"), output: "out", mode: Check }))

## CLI spelling and missing values are rejected before archive processing.
expect [parse(["--wat"]), parse(["--archive"]), parse(["--output", "--check"])]
	== [Err("unrecognized argument: --wat"), Err("argument --archive: expected one argument"), Err("argument --output: expected one argument")]
