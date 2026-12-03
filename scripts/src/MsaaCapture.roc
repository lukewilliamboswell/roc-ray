## Check the MSAA probe's image geometry and framebuffer sample fact.
MsaaCapture := [].{
	Size : { width : U64, height : U64 }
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
