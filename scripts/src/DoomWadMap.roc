import DoomWad
import DoomWadThings

## Decode classic Doom map records from the WAD directory without rendering them.
DoomWadMap := [].{
	Vertex : { x : I64, y : I64 }
	Line : { start_vertex : U64, end_vertex : U64, flags : U64, special : U64, tag : U64, right_sidedef : Try(U64, [Absent]), left_sidedef : Try(U64, [Absent]) }
	Side : { x_offset : I64, y_offset : I64, upper_texture : Str, lower_texture : Str, middle_texture : Str, sector : U64 }
	Sector : { floor_height : I64, ceiling_height : I64, floor_flat : Str, ceiling_flat : Str, light_level : I64, special : I64, tag : I64 }
	Thing : { x : I64, y : I64, angle : I64, editor_type : I64, flags : U64, sprite_prefix : Str }
	Seg : { start_vertex : U64, end_vertex : U64, angle : U64, linedef : U64, direction : U64, offset : U64 }
	Subsector : { seg_count : U64, first_seg : U64 }
	Bounds : { top : I64, bottom : I64, left : I64, right : I64 }
	Child : [NodeIndex(U64), SubsectorIndex(U64)]
	Node : { x : I64, y : I64, dx : I64, dy : I64, right_bbox : Bounds, left_bbox : Bounds, right_child : Child, left_child : Child }
	Blocks : { origin_x : I64, origin_y : I64, columns : U64, rows : U64, linedef_lists : List(List(U64)) }
	Map : {
		vertices : List(Vertex),
		linedefs : List(Line),
		sidedefs : List(Side),
		sectors : List(Sector),
		things : List(Thing),
		segs : List(Seg),
		subsectors : List(Subsector),
		nodes : List(Node),
		blockmap : Blocks,
		reject : List(U8),
	}
	Names : { textures : Set(Str), flats : Set(Str), sprites : Set(Str) }

	decode : DoomWad.Archive -> Try(Map, Str)
	decode = |wad| {
		lumps = DoomWad.map_lumps(wad, "E1M1")?
		vertices = records(lumps, "VERTEXES", 4, vertex)?
		linedefs = records(lumps, "LINEDEFS", 14, line)?
		sidedefs = records(lumps, "SIDEDEFS", 30, decode_side)?
		sectors = records(lumps, "SECTORS", 26, decode_sector)?
		things = records(lumps, "THINGS", 10, decode_thing)?
		segs = records(lumps, "SEGS", 12, seg)?
		subsectors = records(lumps, "SSECTORS", 4, subsector)?
		nodes = records(lumps, "NODES", 28, node)?
		raw_blocks = lumps.get("BLOCKMAP") ? |_| "missing BLOCKMAP"
		blockmap = blocks(raw_blocks, linedefs.len())?
		reject = lumps.get("REJECT") ? |_| "missing REJECT"
		Ok({ vertices, linedefs, sidedefs, sectors, things, segs, subsectors, nodes, blockmap, reject })
	}

	names : Map -> Names
	names = |map| {
		textures = map.sidedefs.fold(
			Set.empty(),
			|all, side| {
				values = [side.upper_texture, side.lower_texture, side.middle_texture]
				values.fold(all, |found, name| if (name.is_empty()) found else found.insert(name))
			},
		)
		flats = map.sectors.fold(Set.empty(), |all, sector| all.insert(sector.floor_flat).insert(sector.ceiling_flat))
		sprites = map.things.fold(Set.empty(), |all, thing| if (thing.sprite_prefix.is_empty()) all else all.insert(thing.sprite_prefix))
		{ textures, flats, sprites }
	}
}

records : Dict(Str, List(U8)), Str, U64, (List(U8) -> Try(element, Str)) -> Try(List(element), Str)
records = |lumps, name, width, decode| {
	bytes = lumps.get(name) ? |_| "missing ${name}"
	DoomWad.decode_records(bytes, width, decode)
}

vertex : List(U8) -> Try(DoomWadMap.Vertex, Str)
vertex = |bytes| Ok({ x: DoomWad.i16(bytes, 0), y: DoomWad.i16(bytes, 2) })

line : List(U8) -> Try(DoomWadMap.Line, Str)
line = |bytes| Ok({
	start_vertex: DoomWad.u16(bytes, 0),
	end_vertex: DoomWad.u16(bytes, 2),
	flags: DoomWad.u16(bytes, 4),
	special: DoomWad.u16(bytes, 6),
	tag: DoomWad.u16(bytes, 8),
	right_sidedef: side_index(DoomWad.u16(bytes, 10)),
	left_sidedef: side_index(DoomWad.u16(bytes, 12)),
})

side_index : U64 -> Try(U64, [Absent])
side_index = |index| if (index == 0xFFFF) Err(Absent) else Ok(index)

decode_side : List(U8) -> Try(DoomWadMap.Side, Str)
decode_side = |bytes| {
	upper_texture = optional_name(bytes, 4)?
	lower_texture = optional_name(bytes, 12)?
	middle_texture = optional_name(bytes, 20)?
	Ok({
		x_offset: DoomWad.i16(bytes, 0),
		y_offset: DoomWad.i16(bytes, 2),
		upper_texture,
		lower_texture,
		middle_texture,
		sector: DoomWad.u16(bytes, 28),
	})
}

decode_sector : List(U8) -> Try(DoomWadMap.Sector, Str)
decode_sector = |bytes| {
	floor_flat = optional_name(bytes, 4)?
	ceiling_flat = optional_name(bytes, 12)?
	if floor_flat.is_empty() or ceiling_flat.is_empty() {
		return Err("sector has no floor or ceiling flat")
	}
	Ok({
		floor_height: DoomWad.i16(bytes, 0),
		ceiling_height: DoomWad.i16(bytes, 2),
		floor_flat,
		ceiling_flat,
		light_level: DoomWad.i16(bytes, 20),
		special: DoomWad.i16(bytes, 22),
		tag: DoomWad.i16(bytes, 24),
	})
}

optional_name : List(U8), U64 -> Try(Str, Str)
optional_name = |bytes, offset| {
	name = DoomWad.name8(bytes.drop_first(offset).take_first(8)) ? |_| "non-ASCII map texture name"
	Ok(if (name == "-") "" else name)
}

decode_thing : List(U8) -> Try(DoomWadMap.Thing, Str)
decode_thing = |bytes| {
	editor_type = DoomWad.i16(bytes, 6)
	kind = DoomWadThings.lookup(editor_type)?
	Ok({
		x: DoomWad.i16(bytes, 0),
		y: DoomWad.i16(bytes, 2),
		angle: DoomWad.i16(bytes, 4),
		editor_type,
		flags: DoomWad.u16(bytes, 8),
		sprite_prefix: kind.sprite_prefix,
	})
}

seg : List(U8) -> Try(DoomWadMap.Seg, Str)
seg = |bytes| Ok({
	start_vertex: DoomWad.u16(bytes, 0),
	end_vertex: DoomWad.u16(bytes, 2),
	angle: DoomWad.u16(bytes, 4),
	linedef: DoomWad.u16(bytes, 6),
	direction: DoomWad.u16(bytes, 8),
	offset: DoomWad.u16(bytes, 10),
})

subsector : List(U8) -> Try(DoomWadMap.Subsector, Str)
subsector = |bytes| Ok({ seg_count: DoomWad.u16(bytes, 0), first_seg: DoomWad.u16(bytes, 2) })

node : List(U8) -> Try(DoomWadMap.Node, Str)
node = |bytes| Ok({
	x: DoomWad.i16(bytes, 0),
	y: DoomWad.i16(bytes, 2),
	dx: DoomWad.i16(bytes, 4),
	dy: DoomWad.i16(bytes, 6),
	right_bbox: bounds(bytes, 8),
	left_bbox: bounds(bytes, 16),
	right_child: child(DoomWad.u16(bytes, 24)),
	left_child: child(DoomWad.u16(bytes, 26)),
})

bounds : List(U8), U64 -> DoomWadMap.Bounds
bounds = |bytes, offset| {
	top: DoomWad.i16(bytes, offset),
	bottom: DoomWad.i16(bytes, offset + 2),
	left: DoomWad.i16(bytes, offset + 4),
	right: DoomWad.i16(bytes, offset + 6),
}

child : U64 -> DoomWadMap.Child
child = |value| if (value >= 0x8000) SubsectorIndex(value - 0x8000) else NodeIndex(value)

blocks : List(U8), U64 -> Try(DoomWadMap.Blocks, Str)
blocks = |bytes, line_count| {
	_ = DoomWad.window(bytes, 0, 8) ? |_| "truncated BLOCKMAP header"
	origin_x = DoomWad.i16(bytes, 0)
	origin_y = DoomWad.i16(bytes, 2)
	columns = DoomWad.i16(bytes, 4).to_u64_try() ? |_| "invalid BLOCKMAP dimensions"
	rows = DoomWad.i16(bytes, 6).to_u64_try() ? |_| "invalid BLOCKMAP dimensions"
	if columns == 0 or rows == 0 {
		return Err("invalid BLOCKMAP dimensions")
	}
	table_size = columns * rows * 2
	minimum_start = 8 + table_size
	table = DoomWad.window(bytes, 8, table_size) ? |_| "truncated BLOCKMAP offset table"
	linedef_lists = DoomWad.decode_records(
		table,
		2,
		|field| {
			start = DoomWad.u16(field, 0) * 2
			if start < minimum_start {
				return Err("BLOCKMAP list offset intersects the offset table")
			}
			dummy = DoomWad.window(bytes, start, 2) ? |_| "BLOCKMAP list offset is out of bounds"
			if DoomWad.u16(dummy, 0) != 0 {
				return Err("BLOCKMAP list lacks its leading zero word")
			}
			block_lines(bytes, start + 2, line_count)
		},
	)?
	Ok({ origin_x, origin_y, columns, rows, linedef_lists })
}

block_lines : List(U8), U64, U64 -> Try(List(U64), Str)
block_lines = |bytes, start, line_count| {
	var $offset = start
	var $lines = []
	while $offset + 2 <= bytes.len() {
		line_index = DoomWad.u16(bytes, $offset)
		if line_index == 0xFFFF {
			return Ok($lines)
		}
		if line_index >= 0x8000 or line_index >= line_count {
			return Err("BLOCKMAP references an invalid linedef")
		}
		$lines = $lines.append(line_index)
		$offset = $offset + 2
	}
	Err("BLOCKMAP list is missing its terminator")
}

## Keep linedef zero when it follows the dummy zero and refuse unterminated lists.
expect {
	data = [0, 0, 0, 0, 1, 0, 1, 0, 5, 0, 0, 0, 0, 0, 255, 255]
	[blocks(data, 1).map_ok(|map| map.linedef_lists), blocks(data.take_first(14), 1).map_ok(|map| map.linedef_lists)]
		== [Ok([[0]]), Err("BLOCKMAP list is missing its terminator")]
}
