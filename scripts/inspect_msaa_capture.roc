#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Duration
import cli.Env
import cli.File
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout
import cli.System
import src/ApiDocsRepr
import src/ExampleRuntime
import src/MsaaCapture
import src/ObservatoryCapture
import src/Run

## Inspect a stopped probe, or build and run a staged fixture before inspection.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	arguments = if (args.first() == Ok("--")) args.drop_first(1) else args
	result = match arguments {
		[output, capture] => inspect!(Path.from_os_str(output), Path.from_os_str(capture))
		[mode, images, python, codec] if mode == "pixels" => pixels!(Path.from_os_str(images), { python, codec })
		[mode, entry, opt, seconds, trace, .. as options] if mode == "run" and (trace == "quiet" or trace == "verbose") => {
			reject_framebuffer_warnings = match options {
				[] => Bool.False
				[flag] if flag == "--reject-framebuffer-warnings" => Bool.True
				_ => return usage!()
			}
			run!(Path.from_os_str(entry), opt, seconds.display(), { verbose: trace == "verbose", reject_framebuffer_warnings })
		}
		_ => return usage!()
	}
	match result {
		Ok(message) => Run.say!(message).map_err(|_| Exit(1))
		Err(message) => Run.fail!({ message, code: 1 })
	}
}

usage! : () => Try({}, [Exit(I32)])
usage! = || Run.fail!({
	message: "usage: scripts/inspect_msaa_capture.roc RESULT_DIRECTORY CAPTURE.rrstats | run STAGED_MAIN OPT TIMEOUT_SECS quiet|verbose [--reject-framebuffer-warnings] | pixels CAPTURES PYTHON CODEC",
	code: 2,
})

run! : Path, OsStr, Str, { verbose : Bool, reject_framebuffer_warnings : Bool } => Try(Str, Str)
run! = |entry, opt, seconds, { verbose, reject_framebuffer_warnings }| {
	root = entry.parent() ? |_| "missing MSAA fixture directory"
	filename = entry.filename() ? |_| "missing MSAA fixture filename"
	timeout = F64.from_str(seconds) ? |_| "invalid MSAA build timeout"
	nanos = (timeout * 1000000000.0).ceiling_to_u64_try() ? |_| "invalid MSAA build timeout"
	build = Cmd.new("roc").args(["build", OsStr.from_str("--opt=${opt.display()}"), filename.to_os_str(), "--max-transitive-mb=512"])
		.cwd(root).timeout(Duration.nanos(nanos)).output_limit(NoLimit)
	result = (if (verbose) build.inherit_stdio().run!() else build.run!()) ? |error| "build MSAA capture probe: ${Str.inspect(error)}"
	if result.status != Exited(0) {
		if !verbose {
			_ = Stdout.write!(Str.from_utf8_lossy(result.stdout_bytes))
			_ = Stderr.write!(Str.from_utf8_lossy(result.stderr_bytes))
		}
		return Err("build MSAA capture probe")
	}
	binary = match System.target!().os() {
		Windows(_) => root.join("main.exe")
		_ => root.join("main")
	}
	capture = root.join("msaa.rrstats")
	command = Cmd.new(binary.to_os_str()).args(["--host-hidden", "--host-frames=601", OsStr.from_str("--host-stats-output=${capture.display()}")])
		.cwd(root).timeout(Duration.seconds(60)).output_limit(NoLimit)
	ran = command.run!() ? |error|
		match error {
			CmdErr(Cmd.Err.TimedOut(_)) => "MSAA capture probe: timed out after 60s"
			_ => "MSAA capture probe: ${Str.inspect(error)}"
		}
	code = match ran.status {
		Exited(status) => status.to_i64()
		Signaled(signal) => -signal.to_i64()
	}
	stdout = Str.from_utf8_lossy(ran.stdout_bytes)
	stderr = Str.from_utf8_lossy(ran.stderr_bytes)
	output = stdout.concat(stderr)
	ordinary = ExampleRuntime.diagnostics_with_audio({ expected: 0, actual: code, contains: [], output }, True)
	problems = if reject_framebuffer_warnings and MsaaCapture.has_framebuffer_warning([stdout, stderr]) {
		ordinary.append("output contains a raylib framebuffer warning")
	} else {
		ordinary
	}
	if !problems.is_empty() {
		if !verbose and !output.is_empty() {
			_ = Run.say!(output)
		}
		return Err(Str.join_with(problems.map(|reason| "MSAA capture probe: ${reason}"), "\n"))
	}
	inspect!(root, capture)
}

inspect! : Path, Path => Try(Str, Str)
inspect! = |root, capture| {
	{ full, half } = image_sizes!(root.join("captures"))?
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
	Ok("    requested 4 samples, granted ${granted.to_str()}; screenshot ${MsaaCapture.size_text(full)}, two Half frames ${MsaaCapture.size_text(half)}")
}

image_sizes! : Path => Try({ full : MsaaCapture.Size, half : MsaaCapture.Size }, Str)
image_sizes! = |images| {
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
	Ok({ full: full_size, half: half_size })
}

PixelDecoder : { python : OsStr, codec : OsStr }

pixels! : Path, PixelDecoder => Try(Str, Str)
pixels! = |images, decoder| {
	{ full, half } = image_sizes!(images)?
	points = MsaaCapture.comparison_points(half)
	full_pixels = read_pixels!(decoder, images.join("screenshot.png"), full, MsaaCapture.gradient_points(full).concat(points.join_map(MsaaCapture.source_points)))?
	if !MsaaCapture.has_upright_gradient(full_pixels.take_first(3)) {
		return Err("MSAA screenshot does not show the expected upright gradient.")
	}
	for name in ["half_00000.png", "half_00001.png"] {
		half_pixels = read_pixels!(decoder, images.join(name), half, MsaaCapture.gradient_points(half).concat(points))?
		if !MsaaCapture.has_upright_gradient(half_pixels.take_first(3)) {
			return Err("MSAA ${name} does not show the expected upright gradient.")
		}
		MsaaCapture.compare_half(points, half_pixels.drop_first(3), full_pixels.drop_first(3))
			? |Mismatch({ x, y })| "MSAA ${name} pixel at ${x.to_str()},${y.to_str()} does not match its 2×2 screenshot average."
	}
	Ok("    screenshot and Half PNG pixels match the expected gradient")
}

read_pixels! : PixelDecoder, Path, MsaaCapture.Size, List(MsaaCapture.Point) => Try(List(MsaaCapture.Pixel), Str)
read_pixels! = |{ python, codec }, path, size, points| {
	result = Cmd.new(python).args([codec, path.to_os_str(), OsStr.from_str(Json.to_str(points))])
		.timeout(Duration.seconds(30)).output_limit(MaxBytes(8192)).run!() ? |error| "read MSAA capture pixels: ${Str.inspect(error)}"
	if result.status != Exited(0) {
		reason = Str.from_utf8_lossy(result.stderr_bytes).trim()
		return Err(if (reason.is_empty()) "read MSAA capture pixels: decoder failed for ${path.display()}" else reason)
	}
	decoded : { width : U64, height : U64, samples : List(MsaaCapture.Pixel) }
	decoded = Json.parse(Str.from_utf8_lossy(result.stdout_bytes)) ? |_| "read MSAA capture pixels: invalid decoder output for ${path.display()}"
	if { width: decoded.width, height: decoded.height } != size {
		return Err("read MSAA capture pixels: unexpected decoded dimensions for ${path.display()}")
	}
	if decoded.samples.len() != points.len() or !decoded.samples.all(|sample| sample.len() == 4) {
		return Err("read MSAA capture pixels: incomplete RGBA samples for ${path.display()}")
	}
	Ok(decoded.samples)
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
