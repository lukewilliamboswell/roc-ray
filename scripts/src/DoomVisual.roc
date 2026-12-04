import MsaaCapture

## Verify the captured E1M1 route landmarks and the screenshots' pixel facts.
DoomVisual := [].{
	Checkpoint : {
		checkpoint : Str,
		x : F64,
		y : F64,
		angle : F64,
		sector : I64,
		floor : I64,
		ceiling : I64,
		health : I64,
		blocking_linedef : I64,
	}

	checkpoints : Bool -> List(Str)
	checkpoints = |long_route| {
		fast = [
			"spawn",
			"strafe-left",
			"strafe-right",
			"mouse-turn",
			"west-sky-portal",
			"first-corridor-wall-hole",
			"open-portal-collision",
			"sector141-aperture",
			"colu-portal-navigation",
			"door-closed",
			"door-open",
			"combat",
		]
		if (long_route) fast.append("damaging-floor") else fast
	}

	read_checkpoints : Str, List(Str) -> Try(List(Checkpoint), Str)
	read_checkpoints = |output, expected| {
		var $order = []
		var $records = Dict.empty()
		for line in output.split_on("\n") {
			if line.starts_with("{\"checkpoint\"") {
				record : Checkpoint
				record = Json.parse(line) ? |_| "invalid typed checkpoint state: ${line}"
				if !$records.contains(record.checkpoint) {
					$order = $order.append(record.checkpoint)
				}
				$records = $records.insert(record.checkpoint, record)
			}
		}
		if $order != expected {
			return Err("state checkpoints differ: got ${Str.inspect($order)}, expected ${Str.inspect(expected)}")
		}
		Ok(expected.keep_oks(|name| $records.get(name)))
	}

	header : Str, List(U8) -> Try({}, Str)
	header = |name, bytes| {
		{ width, height } = MsaaCapture.png_size(bytes) ? |_| "${name} is not a PNG"
		if bytes.take_first(16).drop_first(8) != [0, 0, 0, 13, 73, 72, 68, 82] or bytes.len() < 33 {
			return Err("${name} has an invalid PNG header")
		}
		if bytes.get(24) != Ok(8) or bytes.get(25) != Ok(6) or bytes.get(28) != Ok(0) {
			return Err("${name} is not non-interlaced RGBA8")
		}
		if width != 320 or height != 200 {
			return Err("${name} is ${width.to_str()}x${height.to_str()}, expected 320x200")
		}
		Ok({})
	}

	frame : Checkpoint, List(U8) -> Try(U64, Str)
	frame = |record, pixels| {
		name = record.checkpoint
		if pixels.len() != 320 * 200 * 4 {
			return Err("${name}.png has an invalid RGBA pixel count")
		}
		var $colors = Set.empty()
		var $visible = 0.U64
		var $pixel = 0
		while $pixel < 320 * 200 {
			byte = $pixel * 4
			r = pixels.get(byte) ?? 0
			g = pixels.get(byte + 1) ?? 0
			b = pixels.get(byte + 2) ?? 0
			a = pixels.get(byte + 3) ?? 0
			color = r.to_u32() * 16_777_216 + g.to_u32() * 65_536 + b.to_u32() * 256 + a.to_u32()
			$colors = $colors.insert(color)
			y = $pixel / 320
			x = $pixel % 320
			if y >= 128 and y < 160 and (x < 116 or x >= 204) and r.to_u64() + g.to_u64() + b.to_u64() > 24 {
				$visible = $visible + 1
			}
			$pixel = $pixel + 1
		}
		count = $colors.len()
		if count < 64 {
			return Err("${name}.png is effectively blank (${count.to_str()} colors)")
		}
		if record.ceiling <= record.floor or record.health <= 0 or record.health > 100 {
			return Err("${name} has invalid sector/player state: ${Str.inspect(record)}")
		}
		if name == "spawn" {
			if (record.sector, record.floor, record.ceiling, record.health) != (140, 0, 128, 100) {
				return Err("spawn oracle changed: ${Str.inspect(record)}")
			}
			if $visible * 4 < 7424 {
				return Err("start floor is mostly clear-color black (${$visible.to_str()}/7424 visible pixels)")
			}
		}
		Ok(count)
	}

	motion : List(Checkpoint) -> Try({}, Str)
	motion = |records| match records {
		[spawn, left, right, mouse, ..] => {
			angle = spawn.angle * 2 * 3.141592653589793
			right_x = 0 - F64.sin(angle)
			right_y = F64.cos(angle)
			lateral = |record| (record.x - spawn.x) * right_x + (record.y - spawn.y) * right_y
			if lateral(left) >= 0 or lateral(right) <= 0 {
				return Err("virtual A/D evidence has reversed lateral signs")
			}
			if mouse.angle == spawn.angle {
				return Err("virtual mouse evidence did not turn the player")
			}
			Ok({})
		}
		_ => Err("missing movement checkpoints")
	}
}

## A PNG must be RGBA8, non-interlaced and the capture's native resolution.
expect {
	header = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 1, 64, 0, 0, 0, 200, 8, 6, 0, 0, 0, 0, 0, 0, 0]
	[
		DoomVisual.header("frame.png", header),
		DoomVisual.header("frame.png", header.take_first(23)),
		DoomVisual.header("frame.png", header.take_first(25).append(2).concat(header.drop_first(26))),
	] == [Ok({}), Err("frame.png is not a PNG"), Err("frame.png is not non-interlaced RGBA8")]
}
