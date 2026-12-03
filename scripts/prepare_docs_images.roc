#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout

## Verify the manual's gallery stills, or regenerate them with ImageMagick.
## The gallery recordings are WebP animations, and a still is the midpoint
## frame by index. Verification checks the manifest and PNG headers using
## sha256sum and Perl. Updating also needs ImageMagick with WebP support.

Options : { action : [Check, Update], root : Path }

Failure : [Failed(Str)]

Entry : { recording : Str, recording_sha256 : Str, png : Str, png_sha256 : Str }

Prepared : { entry : Entry, frame : U64, file : Path }

manifest_location = "docs/images/gallery/stills.json"

manifest_name = "stills.json"

stills_directory = "docs/images/gallery"

gallery_prefix = "images/gallery/"

main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	default = { action: Check, root: script_root!() }
	match parse_options(args.map(OsStr.display), default) {
		Err(Help) => output!("usage: scripts/prepare_docs_images.roc [--update] [--root DIR]")
		Err(BadArguments) => {
			_ = Stderr.line!("usage: scripts/prepare_docs_images.roc [--update] [--root DIR]")
			Err(Exit(2))
		}
		Ok(options) =>
			match run!(options) {
				Err(Failed(reason)) => {
					_ = Stderr.line!("error: ${reason}")
					Err(Exit(1))
				}
				Ok([]) => output!("The manual's prepared images are current.")
				Ok(problems) => {
					_ = Stderr.line!("The manual's prepared images are not current:")
					for problem in problems {
						_ = Stderr.line!("  - ${problem}")
					}
					if options.action == Check {
						_ = Stderr.line!("Run blueprint run check-docs-images -- --update and commit the result.")
					}
					Err(Exit(1))
				}
			}
	}
}

# The source name is argv[0] for the shebang and `roc script.roc`. A
# compiled executable can instead use the current directory or --root.
script_root! : () => Path
script_root! = || {
	fallback = Path.utf8(".")
	match Env.program_name!() {
		Ok(name) if name.display().ends_with(".roc") =>
			match Path.canonicalize!(Path.from_raw(OsStr.to_raw(name))) {
				Ok(source) =>
					match source.parent() {
						Ok(directory) => directory.parent() ?? fallback
						Err(_) => fallback
					}
				Err(_) => fallback
			}
		_ => fallback
	}
}

parse_options : List(Str), Options -> Try(Options, [Help, BadArguments])
parse_options = |args, options|
	match args {
		[] => Ok(options)
		["--", .. as rest] => parse_options(rest, options)
		["--update", .. as rest] => parse_options(rest, { ..options, action: Update })
		["--root", root, .. as rest] if !root.is_empty() =>
			parse_options(rest, { ..options, root: Path.utf8(root) })
		["-h"] | ["--help"] => Err(Help)
		_ => Err(BadArguments)
	}

## Verification is the default action.
expect parse_options([], { action: Check, root: Path.utf8(".") }).map_ok(|options| options.action) == Ok(Check)

## The update flag selects preparation, and the root takes a separate argument.
expect parse_options(["--update", "--root", "a b"], { action: Check, root: Path.utf8(".") }) == Ok({ action: Update, root: Path.utf8("a b") })

## An incomplete root option is rejected.
expect parse_options(["--root"], { action: Check, root: Path.utf8(".") }) == Err(BadArguments)

output! : Str => Try({}, [Exit(I32)])
output! = |message| Stdout.line!(message).map_err(|_| Exit(1))

run! : Options => Try(List(Str), Failure)
run! = |options| {
	names = references!(options.root)?
	if options.action == Update {
		update!(options.root, names)?
	}
	problems!(options.root, names)
}

# Match the original AsciiDoc macro pattern including Unicode letters and
# numbers. Perl can apply those categories without widening the filename
# grammar to arbitrary non-ASCII characters.
gallery_macro = "use warnings FATAL => 'utf8'; print \"$1\\n\" while /image::?(images\\/gallery\\/[\\p{L}\\p{N}_.-]+\\.png)\\[/g"

references! : Path => Try(List(Str), Failure)
references! = |root| {
	docs = root.join("docs")
	chapters = list!(docs)?.keep_if(|path| path.display().ends_with(".adoc"))
	if chapters.is_empty() {
		return Ok([])
	}
	lines = capture!("perl", ["-CSD", "-ne", gallery_macro, "--"].map(OsStr.from_str).concat(chapters.map(Path.to_os_str)))?
	Ok(lines.split_on("\n").keep_if(|line| !line.is_empty()).fold([], append_unique).sort_with(by_text))
}

append_unique : List(Str), Str -> List(Str)
append_unique = |paths, path| if (paths.contains(path)) paths else paths.append(path)

by_text : Str, Str -> [Before, Same, After]
by_text = |a, b| by_bytes(a.to_utf8(), b.to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |a, b|
	match (a, b) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as xs], [y, .. as ys]) => if (x < y) Before else if (x > y) After else by_bytes(xs, ys)
	}

read_manifest! : Path => Try(List(Entry), Failure)
read_manifest! = |root| {
	path = root.join(manifest_location)
	match Path.read_utf8!(path) {
		Err(PathErr(NotFound, _)) => Ok([])
		Err(PathErr(cause, _)) => Err(Failed("could not read ${path.display()}: ${cause.to_str()}"))
		Ok(json) => decode_manifest(json).map_err(|_| Failed("invalid gallery manifest ${path.display()}"))
	}
}

decode_manifest : Str -> Try(List(Entry), [InvalidManifest])
decode_manifest = |json| {
	parsed : Try({ stills : Try(List(Entry), [Missing]) }, _)
	parsed = Json.parse(json)
	content = parsed ? |_| InvalidManifest
	Ok(content.stills ?? [])
}

## Other manifest fields remain readable by the verifier.
expect decode_manifest("{\"position\":0.5,\"stills\":[{\"recording\":\"docs/gallery/demo.webp\",\"recording_sha256\":\"a\",\"frame\":2,\"png\":\"images/gallery/demo.png\",\"png_sha256\":\"b\"}]}") == Ok([
	{ recording: "docs/gallery/demo.webp", recording_sha256: "a", png: "images/gallery/demo.png", png_sha256: "b" },
])

## Legacy manifests with no still list act like empty lists.
expect decode_manifest("{}") == Ok([])

## A still with the wrong shape fails the check.
expect decode_manifest("{\"stills\":[{}]}") == Err(InvalidManifest)

problems! : Path, List(Str) => Try(List(Str), Failure)
problems! = |root, references| {
	entries = read_manifest!(root)?
	docs = root.join("docs")
	var $problems = []
	for entry in entries {
		$problems = $problems.concat(entry_problems!({ root, docs, entry })?)
	}
	for missing in references.keep_if(|path| !entries.any(|entry| entry.png == path)) {
		$problems = $problems.append("${missing} is shown in the manual but has no recording in ${manifest_name}")
	}
	png_problems = inspect_png_tree!(docs.join("images"), "images")?
	Ok($problems.concat(png_problems))
}

entry_problems! : { root : Path, docs : Path, entry : Entry } => Try(List(Str), Failure)
entry_problems! = |{ root, docs, entry }| {
	recording = digest!({ path: root.join(entry.recording), expected: entry.recording_sha256 })?
	still = digest!({ path: docs.join(entry.png), expected: entry.png_sha256 })?
	recording_problems = match recording {
		Current => []
		Missing => ["${manifest_name}: ${entry.recording} no longer exists"]
		Changed => ["${entry.png}: ${entry.recording} has changed since the still was made"]
	}
	still_problems = match still {
		Current => []
		Missing => ["${entry.png} is missing"]
		Changed => ["${entry.png} does not match its recorded digest"]
	}
	Ok(recording_problems.concat(still_problems))
}

digest! : { path : Path, expected : Str } => Try([Current, Missing, Changed], Failure)
digest! = |{ path, expected }| {
	if !(is_file!(path)?) {
		Ok(Missing)
	} else {
		actual = sha256!(path)?
		Ok(if (actual == expected) Current else Changed)
	}
}

inspect_png_tree! : Path, Str => Try(List(Str), Failure)
inspect_png_tree! = |directory, relative| {
	entries = match Path.list!(directory) {
		Ok(found) => found
		Err(PathErr(NotFound, _)) => return Ok([])
		Err(PathErr(cause, _)) => return Err(Failed("could not list ${directory.display()}: ${cause.to_str()}"))
	}
	var $problems = []
	for path in entries.sort_with(|a, b| by_text(a.display(), b.display())) {
		name = (path.filename() ? |_| Failed("could not read the name under ${relative}")).display()
		location = "${relative}/${name}"
		match Path.type!(path) {
			Ok(IsDir) => {
				$problems = $problems.concat(inspect_png_tree!(path, location)?)
			}
			Ok(_) if name.ends_with(".png") => {
				bytes = Path.read_bytes!(path) ? |PathErr(cause, _)| Failed("could not read ${location}: ${cause.to_str()}")
				match check_png(bytes) {
					Ok({}) => {}
					Err(NotPng) => {
						$problems = $problems.append("${location}: not a PNG")
					}
					Err(UnsupportedPng) => {
						$problems = $problems.append("${location}: not a non-interlaced 8-bit RGB or RGBA PNG")
					}
				}
			}
			Ok(_) => {}
			Err(PathErr(cause, _)) => return Err(Failed("could not inspect ${location}: ${cause.to_str()}"))
		}
	}
	Ok($problems)
}

check_png : List(U8) -> Try({}, [NotPng, UnsupportedPng])
check_png = |bytes|
	match bytes {
		[137, 80, 78, 71, 13, 10, 26, 10, _, _, _, _, 73, 72, 68, 82, _, _, _, _, _, _, _, _, depth, colour, _, _, interlace, ..] =>
			if (depth == 8 and (colour == 2 or colour == 6) and interlace == 0) Ok({}) else Err(UnsupportedPng)
		_ => Err(NotPng)
	}

png_header : List(U8)
png_header = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1]

## RGB and RGBA headers are supported.
expect [check_png(png_header.concat([8, 2, 0, 0, 0])), check_png(png_header.concat([8, 6, 0, 0, 0]))] == [Ok({}), Ok({})]

## Palette images and interlaced images are refused by the renderer.
expect [check_png(png_header.concat([8, 3, 0, 0, 0])), check_png(png_header.concat([8, 2, 0, 0, 1]))] == [Err(UnsupportedPng), Err(UnsupportedPng)]

## A truncated header fails with a diagnostic.
expect check_png(png_header) == Err(NotPng)

update! : Path, List(Str) => Try({}, Failure)
update! = |root, references| {
	result = Env.with_temp_dir!(|directory| prepare_and_publish!({ root, directory, references }))
	match result {
		Ok({}) => Ok({})
		Err(TempDirErr(cause)) => Err(Failed("could not create a temporary directory: ${cause.to_str()}"))
		Err(CallbackErr(Failed(reason))) => Err(Failed(reason))
		Err(CleanupErr(cause, directory)) => Err(Failed("could not remove ${directory.display()}: ${cause.to_str()}"))
		Err(CallbackAndCleanupErr(Failed(reason), cause, directory)) =>
			Err(Failed("${reason}; could not remove ${directory.display()}: ${cause.to_str()}"))
	}
}

prepare_and_publish! : { root : Path, directory : Path, references : List(Str) } => Try({}, Failure)
prepare_and_publish! = |{ root, directory, references }| {
	# Decode every referenced animation successfully before touching old stills.
	var $prepared = []
	for png in references {
		$prepared = $prepared.append(prepare_still!({ root, directory, png })?)
	}
	output_dir = root.join(stills_directory)
	Path.create_all!(output_dir) ? |PathErr(cause, _)| Failed("could not create ${output_dir.display()}: ${cause.to_str()}")
	for still in $prepared {
		destination = root.join("docs/${still.entry.png}")
		Path.copy!(still.file, destination) ? |CopyErr(detail)| Failed("could not write ${destination.display()}: ${detail.error.to_str()}")
	}
	for path in list!(output_dir)? {
		name = (path.filename() ? |_| Failed("could not read the name under ${output_dir.display()}")).display()
		if name.ends_with(".png") and !references.contains("${gallery_prefix}${name}") {
			Path.delete!(path) ? |PathErr(cause, _)| Failed("could not remove ${path.display()}: ${cause.to_str()}")
		}
	}
	manifest = root.join(manifest_location)
	Path.write_utf8!(manifest, render_manifest($prepared)).map_err(|PathErr(cause, _)| Failed("could not write ${manifest.display()}: ${cause.to_str()}"))
}

prepare_still! : { root : Path, directory : Path, png : Str } => Try(Prepared, Failure)
prepare_still! = |{ root, directory, png }| {
	name = png.drop_prefix(gallery_prefix).drop_suffix(".png")
	recording = "docs/gallery/${name}.webp"
	source = root.join(recording)
	if !(is_file!(source)?) {
		return Err(Failed("the manual shows ${png}, but ${recording} does not exist"))
	}
	file = directory.join("${name}.png")
	listing = capture!("magick", [OsStr.from_str("identify"), OsStr.from_str("-ping"), OsStr.from_str("-format"), OsStr.from_str("%n\n"), source.to_os_str()])?
	frames = (listing.split_on("\n").first() ? |_| Failed("could not count the frames in ${recording}")).trim()
	count = U64.from_str(frames) ? |_| Failed("invalid frame count for ${recording}")
	if count == 0 {
		return Err(Failed("no frames in ${recording}"))
	}
	frame = count / 2
	args = [source.to_os_str(), OsStr.from_str("-coalesce")].concat(frame_selection({ count, frame }).map(OsStr.from_str))
	_ = capture!("magick", args.concat(["-alpha", "off", "-depth", "8", "-strip", "-define", "png:compression-level=9", "PNG24:${file.display()}"].map(OsStr.from_str)))?
	Ok({
		file,
		frame,
		entry: {
			recording,
			recording_sha256: sha256!(source)?,
			png,
			png_sha256: sha256!(file)?,
		},
	})
}

frame_selection : { count : U64, frame : U64 } -> List(Str)
frame_selection = |{ count, frame }| {
	before = if (frame > 0) ["-delete", "0-${(frame - 1).to_str()}"] else []
	after = if (frame + 1 < count) ["-delete", "1--1"] else []
	before.concat(after)
}

## A one-frame WebP needs no frame deletion.
expect frame_selection({ count: 1, frame: 0 }) == []

## An interior frame discards both sides after coalescing.
expect frame_selection({ count: 5, frame: 2 }) == ["-delete", "0-1", "-delete", "1--1"]

render_manifest : List(Prepared) -> Str
render_manifest = |stills| {
	if stills.is_empty() {
		"{\n  \"position\": 0.5,\n  \"stills\": []\n}\n"
	} else {
		rows = stills.map(|still| render_entry({ entry: still.entry, frame: still.frame }))
		"{\n  \"position\": 0.5,\n  \"stills\": [\n${Str.join_with(rows, ",\n")}\n  ]\n}\n"
	}
}

render_entry : { entry : Entry, frame : U64 } -> Str
render_entry = |{ entry, frame }|
	"    {\n      \"recording\": ${Json.to_str(entry.recording)},\n      \"recording_sha256\": ${Json.to_str(entry.recording_sha256)},\n      \"frame\": ${frame.to_str()},\n      \"png\": ${Json.to_str(entry.png)},\n      \"png_sha256\": ${Json.to_str(entry.png_sha256)}\n    }"

sha256! : Path => Try(Str, Failure)
sha256! = |path| {
	# Both GNU and macOS sha256sum put the digest before the filename.
	sum = capture!("sha256sum", [OsStr.from_str("--"), path.to_os_str()])?
	value = (sum.trim().split_on(" ").first() ? |_| Failed("could not read the SHA-256 digest of ${path.display()}")).drop_prefix("\\")
	if value.to_utf8().len() == 64 {
		Ok(value)
	} else {
		Err(Failed("invalid SHA-256 digest for ${path.display()}"))
	}
}

is_file! : Path => Try(Bool, Failure)
is_file! = |path| {
	# The old checker follows links to files and treats broken links as missing.
	canonical = match Path.canonicalize!(path) {
		Ok(found) => found
		Err(PathErr(NotFound, _)) => return Ok(False)
		Err(PathErr(cause, _)) => return Err(Failed("could not inspect ${path.display()}: ${cause.to_str()}"))
	}
	Path.is_file!(canonical).map_err(|PathErr(cause, _)| Failed("could not inspect ${path.display()}: ${cause.to_str()}"))
}

list! : Path => Try(List(Path), Failure)
list! = |path|
	Path.list!(path).map_err(|PathErr(cause, _)| Failed("could not list ${path.display()}: ${cause.to_str()}"))

capture! : Str, List(OsStr) => Try(Str, Failure)
capture! = |program, args|
	match Cmd.run!(OsStr.from_str(program), args) {
		Ok(result) =>
			match result.status {
				Exited(0) => Str.from_utf8(result.stdout_bytes).map_err(|_| Failed("${program} did not write UTF-8 text"))
				_ => Err(Failed("${program} failed: ${Str.from_utf8_lossy(result.stderr_bytes).trim()}"))
			}
		Err(_) => Err(Failed("could not run ${program}"))
	}
