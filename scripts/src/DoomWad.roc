## Read the ordered, little-endian lump directory of a Doom IWAD.
DoomWad := [].{
	Archive := { bytes : List(U8), directory : List(Entry), by_name : Dict(Str, Entry) }
	Entry : { name : Str, offset : U64, size : U64 }

	read : List(U8) -> Try(Archive, Str)
	read = |bytes| {
		if bytes.len() < 12 {
			return Err("truncated IWAD header")
		}
		if bytes.take_first(4) != "IWAD".to_utf8() {
			return Err("expected IWAD magic")
		}
		count = u32(bytes, 4)
		offset = u32(bytes, 8)
		if count > 0x7FFF_FFFF or offset < 12 or offset > 0x7FFF_FFFF {
			return Err("invalid IWAD directory count or offset")
		}
		_ = window(bytes, offset, count * 16) ? |_| "truncated IWAD directory"
		var $directory = []
		var $by_name = Dict.empty()
		var $index = 0.U64
		while $index < count {
			entry_offset = offset + $index * 16
			start = u32(bytes, entry_offset)
			size = u32(bytes, entry_offset + 4)
			name = name8(bytes.drop_first(entry_offset + 8).take_first(8)) ? |_| "non-ASCII IWAD lump name at index ${$index.to_str()}"
			if start > 0x7FFF_FFFF or size > 0x7FFF_FFFF or start > bytes.len() or size > bytes.len() - start {
				return Err("IWAD lump ${name} at index ${$index.to_str()} exceeds the archive bounds")
			}
			entry = { name, offset: start, size }
			$directory = $directory.append(entry)
			$by_name = $by_name.insert(name, entry)
			$index = $index + 1
		}
		Ok(Archive.{ bytes, directory: $directory, by_name: $by_name })
	}

	directory : Archive -> List(Entry)
	directory = |Archive.{ directory: entries, .. }| entries

	bytes_at : Archive, U64 -> Try(List(U8), [OutOfBounds])
	bytes_at = |Archive.{ directory: entries, bytes, .. }, index| {
		entry = entries.get(index)?
		Ok(bytes.drop_first(entry.offset).take_first(entry.size))
	}

	## Doom resolves names from the last directory entry bearing each name.
	last : Archive, Str -> Try(List(U8), [Missing])
	last = |Archive.{ by_name, bytes, .. }, name| {
		entry = by_name.get(name) ? |_| Missing
		Ok(bytes.drop_first(entry.offset).take_first(entry.size))
	}

	## A classic Doom map is the first matching marker followed by ten typed lumps.
	map_lumps : Archive, Str -> Try(Dict(Str, List(U8)), Str)
	map_lumps = |archive, marker| {
		entries = directory(archive)
		marker_index = entries.find_first_index(|entry| entry.name == marker) ? |_| "IWAD is missing map ${marker}"
		expected = ["THINGS", "LINEDEFS", "SIDEDEFS", "VERTEXES", "SEGS", "SSECTORS", "NODES", "SECTORS", "REJECT", "BLOCKMAP"]
		actual = entries.drop_first(marker_index + 1).take_first(expected.len()).map(|entry| entry.name)
		if expected != actual {
			return Err("${marker} is not a classic Doom map: ${Str.inspect(actual)}")
		}
		var $lumps = Dict.empty()
		var $index = marker_index + 1
		for name in expected {
			data = bytes_at(archive, $index) ? |_| "${marker} map lump ${name} is missing"
			$lumps = $lumps.insert(name, data)
			$index = $index + 1
		}
		Ok($lumps)
	}

	## Names remove only trailing NUL padding. ASCII preserves case and aliases.
	name8 : List(U8) -> Try(Str, [NotAscii])
	name8 = |bytes| {
		if bytes.any(|byte| byte > 127) {
			return Err(NotAscii)
		}
		var $length = bytes.len()
		while $length > 0 and bytes.get($length - 1) == Ok(0) {
			$length = $length - 1
		}
		Ok(Str.from_utf8_lossy(bytes.take_first($length)))
	}

	## Admit a byte range before decoding its numeric fields.
	window : List(U8), U64, U64 -> Try(List(U8), [OutOfBounds])
	window = |bytes, offset, size| {
		if offset > bytes.len() or size > bytes.len() - offset {
			return Err(OutOfBounds)
		}
		Ok(bytes.drop_first(offset).take_first(size))
	}

	## Decode fields at offsets already checked against a record's size.
	u16 : List(U8), U64 -> U64
	u16 = |bytes, offset| byte_at(bytes, offset) + byte_at(bytes, offset + 1) * 256

	i16 : List(U8), U64 -> I64
	i16 = |bytes, offset| u16(bytes, offset).to_i16_wrap().to_i64()

	u32 : List(U8), U64 -> U64
	u32 = |bytes, offset| u16(bytes, offset) + u16(bytes, offset + 2) * 65_536

	decode_records : List(U8), U64, (List(U8) -> Try(item, Str)) -> Try(List(item), Str)
	decode_records = |bytes, width, decode| {
		if width == 0 or bytes.len() % width != 0 {
			return Err("lump size ${bytes.len().to_str()} is not divisible by record size ${width.to_str()}")
		}
		var $records = []
		var $offset = 0.U64
		while $offset < bytes.len() {
			$records = $records.append(decode(bytes.drop_first($offset).take_first(width))?)
			$offset = $offset + width
		}
		Ok($records)
	}
}

byte_at : List(U8), U64 -> U64
byte_at = |bytes, offset| (bytes.get(offset) ?? crash "WAD field read before checking its bounds").to_u64()

fixture = [
	73,
	87,
	65,
	68,
	2,
	0,
	0,
	0,
	14,
	0,
	0,
	0,
	91,
	92,
	12,
	0,
	0,
	0,
	1,
	0,
	0,
	0,
	78,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
	13,
	0,
	0,
	0,
	1,
	0,
	0,
	0,
	78,
	0,
	0,
	0,
	0,
	0,
	0,
	0,
]

## Ordered reads retain duplicate entries while name lookup selects the last.
expect {
	wad = DoomWad.read(fixture)?
	Ok((DoomWad.bytes_at(wad, 0), DoomWad.last(wad, "N"))) == Ok((Ok([91]), Ok([92])))
}

## Both the directory region and each payload must be inside the same archive.
expect {
	bad_size = fixture.take_first(18).append(255).concat(fixture.drop_first(19))
	[DoomWad.read(fixture.take_first(45)).map_ok(DoomWad.directory), DoomWad.read(bad_size).map_ok(DoomWad.directory)]
		== [Err("truncated IWAD directory"), Err("IWAD lump N at index 0 exceeds the archive bounds")]
}

## Directory entries use signed 32-bit ranges and ASCII names.
expect {
	negative_offset = fixture.take_first(14).concat([0, 0, 0, 128]).concat(fixture.drop_first(18))
	non_ascii = fixture.take_first(22).append(128).concat(fixture.drop_first(23))
	[
		DoomWad.read(negative_offset).map_ok(DoomWad.directory),
		DoomWad.read(non_ascii).map_ok(DoomWad.directory),
	] == [
		Err("IWAD lump N at index 0 exceeds the archive bounds"),
		Err("non-ASCII IWAD lump name at index 0"),
	]
}
