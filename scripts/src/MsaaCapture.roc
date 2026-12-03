## Check the MSAA probe's images and framebuffer sample fact.
MsaaCapture := [].{
	Size : { width : U64, height : U64 }
	Point : { x : U64, y : U64 }
	Pixel : List(U8)
	Fact : { cycle : I64, name : Str, value_a : I64, value_b : I64 }

	## Read the same PNG signature and IHDR dimensions as the legacy check.
	png_size : List(U8) -> Try(Size, [NotPng])
	png_size = |header| {
		signature = [137, 80, 78, 71, 13, 10, 26, 10]
		if header.len() < 24 or header.take_first(8) != signature {
			return Err(NotPng)
		}
		width = integer(header.drop_first(16).take_first(4))
		height = integer(header.drop_first(20).take_first(4))
		Ok({ width, height })
	}

	half_size : Size -> Try(Size, [InvalidSize])
	half_size = |{ width, height }| {
		density = width.div_floor_by(320)
		if density == 0 or width != 320 * density or height != 240 * density {
			Err(InvalidSize)
		} else {
			Ok({ width: width.div_floor_by(2), height: height.div_floor_by(2) })
		}
	}

	granted : List(Fact), Bool -> Try(I64, [InvalidFacts, TooFew(I64)])
	granted = |facts, require_multisampling|
		match facts {
			[{ cycle: 0, name: "default_framebuffer_samples", value_a: 4, value_b }] if value_b >= 0 =>
				if (require_multisampling and value_b < 2) Err(TooFew(value_b)) else Ok(value_b)
			_ => Err(InvalidFacts)
		}

	## Search each captured stream separately so a line cannot be joined to a
	## partial line from the other stream.
	has_framebuffer_warning : List(Str) -> Bool
	has_framebuffer_warning = |streams| streams.any(
		|stream|
			stream.replace_each("\r", "\n").split_on("\n").any(|line| line.starts_with("WARNING: FBO:")),
	)

	frame_name : Str -> Bool
	frame_name = |name| name.starts_with("half_") and name.ends_with(".png")

	size_text : Size -> Str
	size_text = |{ width, height }| "(${width.to_str()}, ${height.to_str()})"

	gradient_points : Size -> List(Point)
	gradient_points = |{ width, height }| [
		{ x: 0, y: 0 },
		{ x: width.div_floor_by(2), y: (height * 18).div_floor_by(100) },
		{ x: width.div_floor_by(2), y: (height * 82).div_floor_by(100) },
	]

	has_upright_gradient : List(Pixel) -> Bool
	has_upright_gradient = |pixels|
		match pixels {
			[[0, 0, 0, 255], [upper_red, _, upper_blue, _], [lower_red, _, lower_blue, _]] =>
				upper_red.to_i64() - upper_blue.to_i64() >= 100 and lower_blue.to_i64() - lower_red.to_i64() >= 100
			_ => False
		}

	## Sample the gradient interior, away from antialiased edges.
	comparison_points : Size -> List(Point)
	comparison_points = |{ width, height }|
		[(25, 33), (50, 27), (50, 46), (50, 71), (75, 54)].map(
			|(column, row)| {
				x: (width * column).div_floor_by(100),
				y: (height * row).div_floor_by(100),
			},
		)

	## Each Half sample corresponds to four adjacent full-resolution samples.
	source_points : Point -> List(Point)
	source_points = |{ x, y }| [
		{ x: 2 * x, y: 2 * y },
		{ x: 2 * x + 1, y: 2 * y },
		{ x: 2 * x, y: 2 * y + 1 },
		{ x: 2 * x + 1, y: 2 * y + 1 },
	]

	## Multiply the tolerance by four so fractional averages stay exact.
	matches_average : Pixel, List(Pixel) -> Bool
	matches_average = |actual, sources| {
		totals = sources.fold([0.I64, 0, 0, 0], |sums, source| sums.map2(source, |sum, channel| sum + channel.to_i64()))
		actual.map2(totals, |channel, sum| I64.abs(4 * channel.to_i64() - sum) <= 8).all(|matches| matches)
	}

	compare_half : List(Point), List(Pixel), List(Pixel) -> Try({}, [Mismatch(Point)])
	compare_half = |points, actual, full| {
		var $sources = full
		for (point, pixel) in points.map2(actual, |position, sample| (position, sample)) {
			if !matches_average(pixel, $sources.take_first(4)) {
				return Err(Mismatch(point))
			}
			$sources = $sources.drop_first(4)
		}
		Ok({})
	}
}

integer : List(U8) -> U64
integer = |bytes| bytes.fold(0.U64, |total, byte| total * 256 + byte.to_u64())

## The PNG size fields are big-endian and the signature is mandatory.
expect {
	header = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 2, 128, 0, 0, 1, 224]
	[MsaaCapture.png_size(header), MsaaCapture.png_size(header.take_first(23)), MsaaCapture.png_size([0].concat(header.drop_first(1)))]
		== [Ok({ width: 640, height: 480 }), Err(NotPng), Err(NotPng)]
}

## Retina and ordinary displays use a common positive integer density.
expect [
	MsaaCapture.half_size({ width: 640, height: 480 }),
	MsaaCapture.half_size({ width: 320, height: 240 }),
	MsaaCapture.half_size({ width: 0, height: 0 }),
	MsaaCapture.half_size({ width: 640, height: 240 }),
	MsaaCapture.half_size({ width: 321, height: 240 }),
] == [Ok({ width: 320, height: 240 }), Ok({ width: 160, height: 120 }), Err(InvalidSize), Err(InvalidSize), Err(InvalidSize)]

## A driver refusal is valid data unless the runner requires a grant.
expect {
	fact = { cycle: 0, name: "default_framebuffer_samples", value_a: 4, value_b: 0 }
	[MsaaCapture.granted([fact], False), MsaaCapture.granted([fact], True), MsaaCapture.granted([fact, fact], False), MsaaCapture.granted([{ ..fact, value_b: -1 }], False)]
		== [Ok(0), Err(TooFew(0)), Err(InvalidFacts), Err(InvalidFacts)]
}

## An FBO warning at the start of either stream or a line is strict evidence.
expect [
	MsaaCapture.has_framebuffer_warning(["ordinary output without a newline", "WARNING: FBO: Attachment is incomplete"]),
	MsaaCapture.has_framebuffer_warning(["first line\r\nWARNING: FBO: Buffer is incomplete", ""]),
	MsaaCapture.has_framebuffer_warning(["WARNING: AUDIO: Failed to initialize playback device", "INFO: WARNING: FBO: quoted text"]),
	MsaaCapture.has_framebuffer_warning(["WARNING: ", "FBO: two unrelated streams"]),
] == [Bool.True, Bool.True, Bool.False, Bool.False]

## The upright gradient samples include the clear-color corner and the center column.
expect MsaaCapture.gradient_points({ width: 320, height: 240 }) == [{ x: 0, y: 0 }, { x: 160, y: 43 }, { x: 160, y: 196 }]

## The Half comparison samples stay inside the gradient's edges.
expect MsaaCapture.comparison_points({ width: 160, height: 120 }) == [
	{ x: 40, y: 39 },
	{ x: 80, y: 32 },
	{ x: 80, y: 55 },
	{ x: 80, y: 85 },
	{ x: 120, y: 64 },
]

## Each Half sample maps to the corresponding two rows and two columns.
expect MsaaCapture.source_points({ x: 40, y: 39 }) == [{ x: 80, y: 78 }, { x: 81, y: 78 }, { x: 80, y: 79 }, { x: 81, y: 79 }]

## A 100-value color difference passes only with upright colors and opaque black in the corner.
expect {
	black = [0, 0, 0, 255]
	red = [150, 0, 50, 255]
	blue = [50, 0, 150, 255]
	[MsaaCapture.has_upright_gradient([black, red, blue]), MsaaCapture.has_upright_gradient([black, blue, red]), MsaaCapture.has_upright_gradient([[0, 0, 0, 0], red, blue]), MsaaCapture.has_upright_gradient([black, [149, 0, 50, 255], blue])]
		== [True, False, False, False]
}

## The two-value tolerance includes exact endpoints and applies to all RGBA channels.
expect {
	sources = [[50, 50, 50, 255], [50, 50, 50, 255], [51, 50, 50, 255], [50, 50, 50, 255]]
	[MsaaCapture.matches_average([52, 48, 50, 253], sources), MsaaCapture.matches_average([48, 50, 50, 255], sources), MsaaCapture.matches_average([50, 50, 50, 252], sources)]
		== [True, False, False]
}

## The first incorrect Half pixel is reported in sampling order.
expect {
	first = { x: 40, y: 39 }
	second = { x: 80, y: 32 }
	black = [0, 0, 0, 255]
	pale = [100, 100, 100, 255]
	full = [black, black, black, black, pale, pale, pale, pale]
	[MsaaCapture.compare_half([first, second], [black, pale], full), MsaaCapture.compare_half([first, second], [black, black], full), MsaaCapture.compare_half([first, second], [pale, black], full)]
		== [Ok({}), Err(Mismatch(second)), Err(Mismatch(first))]
}
