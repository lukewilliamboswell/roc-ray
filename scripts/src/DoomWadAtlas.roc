import DoomWad
import DoomWadJson
import DoomWadMap

## Decode palette patches and pack the pinned map's two RGBA atlases.
DoomWadAtlas := [].{
	Image : { width : U64, height : U64, pixels : List(U32) }
	Alias : { frame : Str, angle : U64, mirrored : Bool }
	Metadata : [World(Str), Sprite(Str, List(Alias)), Graphic]
	Entry : { name : Str, doom_name : Str, x : U64, y : U64, width : U64, height : U64, metadata : Metadata }
	Atlas : { image : Image, entries : List(Entry) }

	presentation = ["BAL1", "BEXP", "BLUD", "PISF", "PISG", "PUFF", "SHTF", "SHTG"]
	hud = ["STBAR", "STTNUM", "STYSNUM", "STGNUM", "STKEYS", "STF", "STARMS", "STTPRCNT"]

	world : DoomWad.Archive, DoomWadMap.Names -> Try(Atlas, Str)
	world = |wad, names| {
		colors = palette(wad)?
		definitions = textures(wad)?
		var $images = []
		for name in List.from_iter(names.textures.iter()).sort_with(compare_name) {
			definition = definitions.get(name) ? |_| "referenced texture ${name} has no TEXTURE definition"
			texture = texture_image(wad, colors, definition)?
			$images = $images.append({ name: "texture/${name}", doom_name: name, metadata: World("texture"), image: texture })
		}
		for name in List.from_iter(names.flats.iter()).sort_with(compare_name) {
			raw = lump(wad, name)?
			if raw.len() != 4096 {
				return Err("referenced flat ${name} has ${raw.len().to_str()} bytes, expected 4096")
			}
			flat = { width: 64, height: 64, pixels: raw.map(|index| color(colors, index)) }
			$images = $images.append({ name: "flat/${name}", doom_name: name, metadata: World("flat"), image: flat })
		}
		pack($images)
	}

	sprites : DoomWad.Archive, List(Str) -> Try(Atlas, Str)
	sprites = |wad, prefixes| {
		colors = palette(wad)?
		directory = DoomWad.directory(wad)
		first = directory.find_first_index(|entry| entry.name == "S_START") ? |_| "IWAD has no S_START marker"
		start = first + 1
		span = directory.drop_first(start)
		length = span.find_first_index(|entry| entry.name == "S_END") ? |_| "IWAD has no S_END marker after S_START"
		var $sprites = Dict.empty()
		var $index = start
		for entry in span.take_first(length) {
			name = entry.name
			if has_prefix(name, prefixes) and entry.size >= 8 {
				bytes = DoomWad.bytes_at(wad, $index) ? |_| "could not read sprite ${name}"
				match picture(bytes, colors) {
					Ok(image) => {
						frames = aliases(name)?
						$sprites = $sprites.insert(name, { name, doom_name: name, image, metadata: Sprite(Str.from_utf8_lossy(name.to_utf8().take_first(4)), frames) })
					}
					Err(_) => {}
				}
			}
			$index = $index + 1
		}
		_ = require_prefixes(prefixes, $sprites, "no sprite lumps found for prefixes")?
		$index = 0
		for entry in directory {
			if !$sprites.contains(entry.name) and has_prefix(entry.name, hud) {
				bytes = DoomWad.bytes_at(wad, $index) ? |_| "could not read HUD graphic ${entry.name}"
				image = picture(bytes, colors)?
				$sprites = $sprites.insert(entry.name, { name: entry.name, doom_name: entry.name, image, metadata: Graphic })
			}
			$index = $index + 1
		}
		_ = require_prefixes(hud, $sprites, "no HUD graphic lumps found for prefixes")?
		pack($sprites.to_list().map(|(_, item)| item))
	}

	rgba : Image -> List(U8)
	rgba = |image|
		image.pixels.fold(
			[],
			|bytes, pixel| bytes.append(pixel.to_u8_wrap()).append(pixel.shr_wrap(8).to_u8_wrap())
				.append(pixel.shr_wrap(16).to_u8_wrap()).append(pixel.shr_wrap(24).to_u8_wrap()),
		)

	json : Atlas -> Str
	json = |atlas| DoomWadJson.render(
		DoomWadJson.object([
			("width", DoomWadJson.number(atlas.image.width.to_str())),
			("height", DoomWadJson.number(atlas.image.height.to_str())),
			("entries", DoomWadJson.array(atlas.entries.map(entry_json))),
		]),
	)

	compare_name : Str, Str -> [Before, Same, After]
	compare_name = |left, right| compare_bytes(left.to_utf8(), right.to_utf8())
}

Tile : { name : Str, doom_name : Str, image : DoomWadAtlas.Image, metadata : DoomWadAtlas.Metadata }

Placed : { tile : Tile, x : U64, y : U64 }

Patch : { name : Str, x : I64, y : I64 }

Texture : { width : U64, height : U64, patches : List(Patch) }

palette : DoomWad.Archive -> Try(List(U32), Str)
palette = |wad| {
	raw = lump(wad, "PLAYPAL")?
	bytes = DoomWad.window(raw, 0, 768) ? |_| "PLAYPAL has no complete first palette"
	DoomWad.decode_records(
		bytes,
		3,
		|pixel| {
			r = pixel.get(0) ?? 0
			g = pixel.get(1) ?? 0
			b = pixel.get(2) ?? 0
			Ok(0xFF00_0000 + r.to_u32() + g.to_u32() * 256 + b.to_u32() * 65_536)
		},
	)
}

color : List(U32), U8 -> U32
color = |colors, index| colors.get(index.to_u64()) ?? crash "Doom palette has fewer than 256 colors"

lump : DoomWad.Archive, Str -> Try(List(U8), Str)
lump = |wad, name| DoomWad.last(wad, name).map_err(|_| "IWAD is missing lump ${name}")

empty_image : U64, U64 -> DoomWadAtlas.Image
empty_image = |width, height| { width, height, pixels: List.repeat(0.U32, width * height) }

dimensions : List(U8), U64 -> Try((U64, U64), Str)
dimensions = |bytes, offset| {
	width = DoomWad.i16(bytes, offset).to_u64_try() ? |_| "invalid Doom image dimensions"
	height = DoomWad.i16(bytes, offset + 2).to_u64_try() ? |_| "invalid Doom image dimensions"
	if width == 0 or height == 0 {
		return Err("invalid Doom image dimensions")
	}
	Ok((width, height))
}

picture : List(U8), List(U32) -> Try(DoomWadAtlas.Image, Str)
picture = |bytes, colors| {
	_ = DoomWad.window(bytes, 0, 8) ? |_| "truncated Doom picture header"
	(width, height) = dimensions(bytes, 0)?
	table = DoomWad.window(bytes, 8, width * 4) ? |_| "truncated Doom picture column table"
	var $canvas = empty_image(width, height)
	var $column = 0.U64
	while $column < width {
		start = DoomWad.u32(table, $column * 4)
		$canvas = draw_column(bytes, colors, $canvas, $column, start)?
		$column = $column + 1
	}
	Ok($canvas)
}

draw_column : List(U8), List(U32), DoomWadAtlas.Image, U64, U64 -> Try(DoomWadAtlas.Image, Str)
draw_column = |bytes, colors, image, column, offset| {
	var $cursor = offset
	var $last = -1.I64
	var $pixels = image.pixels
	while $cursor < bytes.len() {
		tag = bytes.get($cursor) ?? 255
		if tag == 255 {
			return Ok({ ..image, pixels: $pixels })
		}
		header = DoomWad.window(bytes, $cursor, 3) ? |_| "truncated Doom picture post header"
		size = (header.get(1) ?? 0).to_u64()
		_ = DoomWad.window(bytes, $cursor + 3, size + 1) ? |_| "truncated Doom picture post"
		post = bytes.drop_first($cursor + 3).take_first(size)
		row = tag.to_i64()
		$last = if (row <= $last) row + $last else row
		var $y = $last.to_u64_wrap()
		for index in post {
			if $y < image.height {
				$pixels = paint($pixels, $y * image.width + column, color(colors, index))
			}
			$y = $y + 1
		}
		$cursor = $cursor + 4 + size
	}
	Err("Doom picture column is missing its terminator")
}

paint : List(U32), U64, U32 -> List(U32)
paint = |pixels, index, value| {
	{ list, .. } = pixels.replace(index, value) ?? crash "Doom image pixel outside validated dimensions"
	list
}

textures : DoomWad.Archive -> Try(Dict(Str, Texture), Str)
textures = |wad| {
	pnames = lump(wad, "PNAMES")?
	_ = DoomWad.window(pnames, 0, 4) ? |_| "truncated PNAMES header"
	count = DoomWad.u32(pnames, 0)
	raw_names = DoomWad.window(pnames, 4, count * 8) ? |_| "truncated PNAMES table"
	names = DoomWad.decode_records(raw_names, 8, |name| DoomWad.name8(name).map_err(|_| "non-ASCII PNAMES entry"))?
	var $definitions = Dict.empty()
	for name in ["TEXTURE1", "TEXTURE2"] {
		match DoomWad.last(wad, name) {
			Err(Missing) => {}
			Ok(bytes) => {
				_ = DoomWad.window(bytes, 0, 4) ? |_| "truncated ${name} header"
				offsets = DoomWad.window(bytes, 4, DoomWad.u32(bytes, 0) * 4) ? |_| "truncated ${name} offset table"
				var $cursor = 0.U64
				while $cursor < offsets.len() {
					offset = DoomWad.u32(offsets, $cursor)
					(texture_name, definition) = texture_record(bytes, offset, names)?
					$definitions = $definitions.insert(texture_name, definition)
					$cursor = $cursor + 4
				}
			}
		}
	}
	Ok($definitions)
}

texture_record : List(U8), U64, List(Str) -> Try((Str, Texture), Str)
texture_record = |bytes, offset, names| {
	header = DoomWad.window(bytes, offset, 22) ? |_| "truncated Doom texture record"
	name = DoomWad.name8(header.take_first(8)) ? |_| "non-ASCII Doom texture name"
	if name == "-" or name.is_empty() {
		return Err("Doom texture record is missing a name")
	}
	(width, height) = dimensions(header, 12)?
	count = DoomWad.i16(header, 20).to_u64_try() ? |_| "invalid Doom texture patch count"
	rows = DoomWad.window(bytes, offset + 22, count * 10) ? |_| "truncated Doom texture patch list"
	patches = DoomWad.decode_records(
		rows,
		10,
		|row| {
			index = DoomWad.u16(row, 4)
			patch = names.get(index) ? |_| "Doom texture ${name} references an invalid patch name"
			if patch == "-" or patch.is_empty() {
				return Err("Doom texture ${name} references a missing patch name")
			}
			Ok({ name: patch, x: DoomWad.i16(row, 0), y: DoomWad.i16(row, 2) })
		},
	)?
	Ok((name, { width, height, patches }))
}

texture_image : DoomWad.Archive, List(U32), Texture -> Try(DoomWadAtlas.Image, Str)
texture_image = |wad, colors, definition| {
	var $image = empty_image(definition.width, definition.height)
	for patch in definition.patches {
		bytes = lump(wad, patch.name)?
		patch_image = picture(bytes, colors)?
		$image = composite($image, patch_image, patch.x, patch.y)
	}
	Ok($image)
}

## The first palette is opaque and unpainted posts are transparent. Compositing
## has exactly two cases, replacing the destination pixel or leaving it alone.
composite : DoomWadAtlas.Image, DoomWadAtlas.Image, I64, I64 -> DoomWadAtlas.Image
composite = |destination, source, x, y| {
	var $pixels = destination.pixels
	var $index = 0.U64
	for pixel in source.pixels {
		if pixel != 0 {
			row = ($index / source.width).to_i64_wrap() + y
			column = ($index % source.width).to_i64_wrap() + x
			if row >= 0 and column >= 0 and row < destination.height.to_i64_wrap() and column < destination.width.to_i64_wrap() {
				$pixels = paint($pixels, row.to_u64_wrap() * destination.width + column.to_u64_wrap(), pixel)
			}
		}
		$index = $index + 1
	}
	{ ..destination, pixels: $pixels }
}

has_prefix : Str, List(Str) -> Bool
has_prefix = |name, prefixes| prefixes.any(|prefix| name.starts_with(prefix))

require_prefixes : List(Str), Dict(Str, Tile), Str -> Try({}, Str)
require_prefixes = |prefixes, images, label| {
	names = images.to_list().map(|(name, _)| name)
	missing = prefixes.keep_if(|prefix| !names.any(|name| name.starts_with(prefix)))
	if missing.is_empty() {
		return Ok({})
	}
	Err("${label}: ${Str.inspect(missing.sort_with(DoomWadAtlas.compare_name))}")
}

aliases : Str -> Try(List(DoomWadAtlas.Alias), Str)
aliases = |name| {
	suffix = name.to_utf8().drop_first(4)
	match suffix {
		[a, b] => Ok([alias(a, b, False, name)?])
		[a, b, c, d] => Ok([alias(a, b, False, name)?, alias(c, d, True, name)?])
		_ => Err("unexpected Doom sprite lump name: ${name}")
	}
}

alias : U8, U8, Bool, Str -> Try(DoomWadAtlas.Alias, Str)
alias = |frame, view, mirrored, name| {
	alpha = (frame >= 65 and frame <= 90) or (frame >= 97 and frame <= 122)
	if !alpha or view < 48 or view > 57 {
		return Err("unexpected Doom sprite lump name: ${name}")
	}
	Ok({ frame: Str.from_utf8_lossy([frame]), angle: (view - 48).to_u64(), mirrored })
}

pack : List(Tile) -> Try(DoomWadAtlas.Atlas, Str)
pack = |tiles| {
	width = 2048.U64
	padding = 2.U64
	var $x = padding
	var $y = padding
	var $row_height = 0.U64
	var $positions = []
	for tile in tiles.sort_with(tile_order) {
		if tile.image.width + 2 * padding > width {
			return Err("atlas tile exceeds the sheet width: ${tile.name}")
		}
		if $x + tile.image.width + padding > width {
			$x = padding
			$y = $y + $row_height + padding
			$row_height = 0
		}
		$positions = $positions.append({ tile, x: $x, y: $y })
		$x = $x + tile.image.width + padding
		$row_height = $row_height.max(tile.image.height)
	}
	used = $y + $row_height + padding
	var $height = 64.U64
	while $height < used {
		$height = $height * 2
	}
	var $atlas = empty_image(width, $height)
	var $entries = []
	for { tile, x, y } in $positions.sort_with(place_order) {
		$atlas = composite($atlas, tile.image, x.to_i64_wrap(), y.to_i64_wrap())
		$entries = $entries.append({ name: tile.name, doom_name: tile.doom_name, x, y, width: tile.image.width, height: tile.image.height, metadata: tile.metadata })
	}
	Ok({ image: $atlas, entries: $entries })
}

tile_order : Tile, Tile -> [Before, Same, After]
tile_order = |left, right| {
	a = left.image
	b = right.image
	if a.height > b.height or (a.height == b.height and a.width > b.width) {
		Before
	}
	else if a.height == b.height and a.width == b.width {
		DoomWadAtlas.compare_name(left.name, right.name)
	}
	else {
		After
	}
}

place_order : Placed, Placed -> [Before, Same, After]
place_order = |left, right| DoomWadAtlas.compare_name(left.tile.name, right.tile.name)

compare_bytes : List(U8), List(U8) -> [Before, Same, After]
compare_bytes = |left, right| match (left, right) {
	([], []) => Same
	([], _) => Before
	(_, []) => After
	([a, .. as lhs], [b, .. as rhs]) => if (a < b) Before else if (a > b) After else compare_bytes(lhs, rhs)
}

entry_json : DoomWadAtlas.Entry -> DoomWadJson.Value
entry_json = |entry| {
	rect = DoomWadJson.object([
		("x", DoomWadJson.number(entry.x.to_str())),
		("y", DoomWadJson.number(entry.y.to_str())),
		("width", DoomWadJson.number(entry.width.to_str())),
		("height", DoomWadJson.number(entry.height.to_str())),
	])
	fields = [("name", DoomWadJson.text(entry.name)), ("rect", rect)]
	suffix = match entry.metadata {
		World(kind) => [("kind", DoomWadJson.text(kind)), ("doom_name", DoomWadJson.text(entry.doom_name))]
		Sprite(prefix, frames) => [
			("kind", DoomWadJson.text("sprite")),
			("doom_name", DoomWadJson.text(entry.doom_name)),
			("sprite", DoomWadJson.text(prefix)),
			("aliases", DoomWadJson.array(frames.map(alias_json))),
		]
		Graphic => [
			("kind", DoomWadJson.text("graphic")),
			("doom_name", DoomWadJson.text(entry.doom_name)),
			("sprite", DoomWadJson.text("")),
			("aliases", DoomWadJson.array([])),
		]
	}
	DoomWadJson.object(fields.concat(suffix))
}

alias_json : DoomWadAtlas.Alias -> DoomWadJson.Value
alias_json = |entry| DoomWadJson.object([
	("frame", DoomWadJson.text(entry.frame)),
	("angle", DoomWadJson.number(entry.angle.to_str())),
	("mirrored", DoomWadJson.boolean(entry.mirrored)),
])

## A large-patch post can use a relative row even after transparency gaps.
expect {
	colors = List.repeat(0xFF12_3456.U32, 256)
	bytes = [1, 0, 7, 0, 0, 0, 0, 0, 12, 0, 0, 0, 4, 1, 0, 5, 0, 2, 1, 0, 6, 0, 255]
	picture(bytes, colors) == Ok({ width: 1, height: 7, pixels: [0, 0, 0, 0, 0xFF12_3456, 0, 0xFF12_3456] })
}

## Two sprite suffix pairs carry one ordinary frame and one mirrored alias.
expect aliases("PISGA1B7") == Ok([{ frame: "A", angle: 1, mirrored: False }, { frame: "B", angle: 7, mirrored: True }])

## A column without a terminator is rejected at the end of the lump.
expect {
	colors = List.repeat(0xFF00_0000.U32, 256)
	bytes = [1, 0, 7, 0, 0, 0, 0, 0, 12, 0, 0, 0, 4, 1, 0, 5, 0]
	picture(bytes, colors) == Err("Doom picture column is missing its terminator")
}
