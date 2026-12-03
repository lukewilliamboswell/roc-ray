#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.IOErr
import cli.OsStr
import cli.Path
import src/Run
import src/ScriptLocation

## Regenerate the original 16×16 sprite and short rising tone.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	args = match arguments {
		[separator, .. as rest] if separator == "--" => rest
		_ => arguments
	}
	result = match args {
		[] => match checkout_output!() {
			Ok(output) => generate!(output)
			Err(message) => Err(message)
		}
		[flag, path] if flag == "--output" => generate!(Path.from_os_str(path))
		[help] if help == "--help" or help == "-h" =>
			Run.say!("usage: generate_sprite_and_sound_assets.roc [--output DIRECTORY]").map_err(Run.describe)
		_ => return Run.fail!({ message: "usage: generate_sprite_and_sound_assets.roc [--output DIRECTORY]", code: 2 })
	}
	match result {
		Ok({}) => Ok({})
		Err(message) => Run.fail!({ message, code: 1 })
	}
}

checkout_output! : () => Try(Path, Str)
checkout_output! = || {
	scripts = ScriptLocation.directory!("generate_sprite_and_sound_assets.roc") ? |_| "could not locate the scripts directory"
	root = scripts.parent() ? |_| "could not locate the checkout"
	Ok(root.join("examples").join("sprite_and_sound").join("assets"))
}

generate! : Path => Try({}, Str)
generate! = |output| {
	png = blob!()?
	wav = boing({})
	output.create_all!() ? path_error
	output.join("blob.png").write_bytes!(png) ? path_error
	output.join("boing.wav").write_bytes!(wav).map_err(path_error)
}

rows = [
	"................",
	"................",
	"......####......",
	"....########....",
	"...##########...",
	"..############..",
	"..###ww##ww###..",
	".####wk##wk####.",
	".####wk##wk####.",
	".##############.",
	".##hh######hh##.",
	".######mm######.",
	".##############.",
	"..############..",
	"...##########...",
	"................",
]

color : U8 -> List(U8)
color = |pixel| match pixel {
	'#' => [64, 200, 140, 255]
	'w' => [255, 255, 255, 255]
	'k' | 'm' => [20, 28, 40, 255]
	'h' => [255, 150, 170, 255]
	_ => [0, 0, 0, 0]
}

blob! : () => Try(List(U8), Str)
blob! = || {
	raw = rows.fold([], |pixels, row| pixels.append(0).concat(row.to_utf8().fold([], |line, pixel| line.concat(color(pixel)))))
	compressed = Cmd.new("gzip").args(["-n", "-9", "-c"]).stdin(Bytes(raw)).run!() ? |_| "could not run gzip"
	if compressed.status != Exited(0) {
		return Err("gzip failed: ${Str.from_utf8_lossy(compressed.stderr_bytes).trim()}")
	}
	stream = compressed.stdout_bytes
	# gzip's unadorned member carries the original DEFLATE payload. PNG uses
	# a zlib header and Adler-32 trailer around that same payload.
	if stream.len() <= 18 or stream.take_first(4) != [31, 139, 8, 0]
		or stream.take_last(8) != le32(crc32(raw)).concat(le32(raw.len().to_u32_wrap())) {
		return Err("gzip produced an unexpected member")
	}
	deflate = stream.drop_first(10).take_first(stream.len() - 18)
	zlib = [0x78, 0xDA].concat(deflate).concat(be32(adler32(raw)))
	header = be32(16).concat(be32(16)).concat([8, 6, 0, 0, 0])
	Ok([137, 80, 78, 71, 13, 10, 26, 10].concat(chunk("IHDR", header)).concat(chunk("IDAT", zlib)).concat(chunk("IEND", [])))
}

chunk : Str, List(U8) -> List(U8)
chunk = |kind, data| {
	body = kind.to_utf8().concat(data)
	be32(data.len().to_u32_wrap()).concat(body).concat(be32(crc32(body)))
}

crc32 : List(U8) -> U32
crc32 = |bytes| {
	state = bytes.fold(
		0xFFFF_FFFF.U32,
		|crc, byte| {
			var $register = crc.bitwise_xor(byte.to_u32())
			var $bit = 0
			while $bit < 8 {
				mask = if ($register.bitwise_and(1) == 1) 0xEDB8_8320 else 0
				$register = $register.shr_wrap(1).bitwise_xor(mask)
				$bit = $bit + 1
			}
			$register
		},
	)
	state.bitwise_xor(0xFFFF_FFFF)
}

adler32 : List(U8) -> U32
adler32 = |bytes| {
	(sum, scan) = bytes.fold(
		(1.U32, 0.U32),
		|(low, high), byte| {
			next = (low + byte.to_u32()) % 65521
			(next, (high + next) % 65521)
		},
	)
	scan.shl_wrap(16) + sum
}

boing : {} -> List(U8)
boing = |{}| {
	rate = 22050.U32
	count = rate.div_floor_by(4)
	byte_count = count * 2
	header = "RIFF".to_utf8().concat(le32(byte_count + 36)).concat("WAVEfmt ".to_utf8()).concat(le32(16))
		.concat([1, 0, 1, 0]).concat(le32(rate)).concat(le32(rate * 2)).concat([2, 0, 16, 0])
		.concat("data".to_utf8()).concat(le32(byte_count))
	var $samples = header
	var $phase = 0.F64
	var $index = 0.U32
	while $index < count {
		t = $index.to_f64() / count.to_f64()
		frequency = 220 + 440 * t
		$phase = $phase + 2 * 3.141592653589793 * frequency / rate.to_f64()
		fade = 1 - t
		envelope = F64.min(1, $index.to_f64() / 200) * (fade * fade)
		sample = (0.6 * 32767 * envelope * F64.sin($phase)).to_i64_wrap().to_u16_wrap()
		$samples = $samples.append(sample.to_u8_wrap()).append(sample.shr_wrap(8).to_u8_wrap())
		$index = $index + 1
	}
	$samples
}

le32 : U32 -> List(U8)
le32 = |value| [value.to_u8_wrap(), value.shr_wrap(8).to_u8_wrap(), value.shr_wrap(16).to_u8_wrap(), value.shr_wrap(24).to_u8_wrap()]

be32 : U32 -> List(U8)
be32 = |value| [value.shr_wrap(24).to_u8_wrap(), value.shr_wrap(16).to_u8_wrap(), value.shr_wrap(8).to_u8_wrap(), value.to_u8_wrap()]

path_error : [PathErr(IOErr, Path)] -> Str
path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## The PNG uses the standard CRC-32 and Adler-32 variants.
expect {
	bytes = "123456789".to_utf8()
	(crc32(bytes), adler32(bytes)) == (0xCBF4_3926, 0x091E_01DE)
}
