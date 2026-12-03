#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Env
import cli.File
import cli.OsStr
import cli.Path
import src/ApiDocsRepr
import src/MsaaCapture
import src/ObservatoryCapture
import src/Run

## Inspect the stopped probe's captured images and sample facts read-only.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args|
	match args {
		[output, capture] =>
			match inspect!(Path.from_os_str(output), Path.from_os_str(capture)) {
				Ok(message) => Run.say!(message).map_err(|_| Exit(1))
				Err(message) => Run.fail!({ message, code: 1 })
			}
		_ => Run.fail!({ message: "usage: scripts/inspect_msaa_capture.roc RESULT_DIRECTORY CAPTURE.rrstats", code: 2 })
	}

inspect! : Path, Path => Try(Str, Str)
inspect! = |root, capture| {
	images = root.join("captures")
	zero = match images.join("empty.gif").canonicalize!() {
		Ok(_) => True
		Err(PathErr(NotFound, _)) => False
		Err(error) => return Err(path_error(error))
	}
	if zero {
		return Err("MSAA zero-frame recording created an empty.gif")
	}
	image_size = png_size!(images.join("screenshot.png"))?
	full_size = image_size ? |_| "MSAA screenshot is not a PNG"
	full = MsaaCapture.size_text(full_size)
	half_size = MsaaCapture.half_size(full_size) ? |_| "MSAA screenshot has invalid dimensions: ${full}"
	half = MsaaCapture.size_text(half_size)
	var $frames = Dict.empty()
	for path in images.list!() ? path_error {
		filename = path.filename() ? |_| "capture path did not have a filename"
		name = filename.display()
		if MsaaCapture.frame_name(name) {
			size = png_size!(path)?
			$frames = $frames.insert(name, size)
		}
	}
	wanted = Dict.empty().insert("half_00000.png", Ok(half_size)).insert("half_00001.png", Ok(half_size))
	if $frames != wanted {
		ranges = ApiDocsRepr.nonprinting({})
		actual = $frames.to_list().map(|(name, size)| "${quoted(ranges, name)}: ${size.map_ok(MsaaCapture.size_text) ?? "None"}")
		return Err("MSAA Half recording expected two ${half} PNGs, found {${Str.join_with(actual, ", ")}}")
	}
	rows = ObservatoryCapture.query_finalized!(capture, "SELECT cycle, name, value_a, value_b FROM gpu_facts WHERE kind=8", Json.parse)
	facts : List(MsaaCapture.Fact)
	facts = rows ? |Failed(reason)| "read MSAA capture probe output: ${reason}"
	uses_msaa = Env.var_str!("ROC_RAY_REQUIRE_MULTISAMPLING") == Ok("1")
	granted = MsaaCapture.granted(facts, uses_msaa) ? |error|
		match error {
			InvalidFacts => {
				ranges = ApiDocsRepr.nonprinting({})
				views = facts.map(|row| "(${row.cycle.to_str()}, ${quoted(ranges, row.name)}, ${row.value_a.to_str()}, ${row.value_b.to_str()})")
				"MSAA Observatory sample counts are missing or invalid: [${Str.join_with(views, ", ")}]"
			}
			TooFew(count) => "MSAA probe requested 4 samples but the driver granted ${count.to_str()}"
		}
	Ok("    requested 4 samples, granted ${granted.to_str()}; screenshot ${full}, two Half frames ${half}")
}

png_size! : Path => Try(Try(MsaaCapture.Size, [NotPng]), Str)
png_size! = |path| {
	reader = File.open_reader!(path) ? path_error
	match reader.read_exactly!(24) {
		Ok(header) => Ok(MsaaCapture.png_size(header))
		Err(UnexpectedEndOfInput) => Ok(Err(NotPng))
		Err(FileErr(cause)) => Err("read MSAA capture probe output: ${path.display()}: ${cause.to_str()}")
	}
}

quoted : ApiDocsRepr.Nonprinting, Str -> Str
quoted = |ranges, value| ApiDocsRepr.prefix(ranges, { text: value, limit: value.to_utf8().len() })

path_error = |PathErr(cause, path)| "read MSAA capture probe output: ${path.display()}: ${cause.to_str()}"
