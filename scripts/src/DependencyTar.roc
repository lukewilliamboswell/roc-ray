## Fixed-metadata USTAR utilities for the independently released linker inputs.
## Both dependency producers supply their manifest as a regular archive member.
DependencyTar := [].{
	Member : { name : Str, bytes : List(U8) }
	ArchiveError : [UnsafeMember, InvalidHeader, ExtractionLimits]

	## Read the regular-member USTAR layout used by the dependency producers.
	## Hold offsets into the already bounded, authenticated archive bytes.
	inventory : List(U8) -> Try(Dict(Str, { offset : U64, size : U64 }), ArchiveError)
	inventory = |archive| {
		var $position = 0
		var $total = 0
		var $members = Dict.empty()
		while $position + 512 <= archive.len() {
			header = archive.drop_first($position).take_first(512)
			if header.all(|byte| byte == 0) {
				ending = archive.drop_first($position)
				if ending.len() >= 1024 and ending.all(|byte| byte == 0) {
					return Ok($members)
				}
				return Err(InvalidHeader)
			}
			name = read_name(header)?
			if $members.contains(name) {
				return Err(UnsafeMember)
			}
			size = read_octal(header.drop_first(124).take_first(12))?
			if $members.len() == 2048 or size > 67108864 - $total {
				return Err(ExtractionLimits)
			}
			offset = $position + 512
			end = offset + size + padding({ length: size, block: 512 })
			if end > archive.len() {
				return Err(InvalidHeader)
			}
			$members = $members.insert(name, { offset, size })
			$total = $total + size
			$position = end
		}
		Err(InvalidHeader)
	}

	Error : [InvalidMemberName(Str), DuplicateMember(Str), MemberNameTooLong(Str), MemberTooLarge(Str)]

	## Check an inventory name before using it to open a source file.
	validate_name : Str -> Try({}, Error)
	validate_name = |name| name_fields(name).map_ok(|_| {})

	## Write members in byte order with mode 0644, zero ownership and mtime,
	## and the final 10 KiB record padding used in the published artifacts.
	pack : List(Member) -> Try(List(U8), Error)
	pack = |members| {
		var $archive = []
		var $previous = First
		for member in members.sort_with(by_name) {
			if $previous == Last(member.name) {
				return Err(DuplicateMember(member.name))
			}
			header = member_header({ name: member.name, size: member.bytes.len() })?
			$archive = $archive.concat(header).concat(member.bytes).concat(List.repeat(0, padding({ length: member.bytes.len(), block: 512 })))
			$previous = Last(member.name)
		}
		ended = $archive.concat(List.repeat(0, 1024))
		Ok(ended.concat(List.repeat(0, padding({ length: ended.len(), block: 10240 }))))
	}
}

read_name : List(U8) -> Try(Str, DependencyTar.ArchiveError)
read_name = |header| {
	format = header.drop_first(257).take_first(8)
	if format != "ustar\u(0)00".to_utf8() {
		return Err(UnsafeMember)
	}
	kind = header.get(156) ? |_| InvalidHeader
	if kind != '0' and kind != 0 {
		return Err(UnsafeMember)
	}
	expected = read_octal(header.drop_first(148).take_first(8))?
	actual = header.take_first(148).concat(List.repeat(' ', 8)).concat(header.drop_first(156))
		.fold(0.U64, |sum, byte| sum + byte.to_u64())
	if actual != expected {
		return Err(InvalidHeader)
	}
	name = header_text(header.take_first(100))?
	prefix = header_text(header.drop_first(345).take_first(155))?
	path = if (prefix.is_empty()) name else "${prefix}/${name}"
	DependencyTar.validate_name(path) ? |_| UnsafeMember
	Ok(path)
}

header_text : List(U8) -> Try(Str, DependencyTar.ArchiveError)
header_text = |field| {
	length = List.find_first_index(field, |byte| byte == 0) ?? field.len()
	Str.from_utf8(field.take_first(length)).map_err(|_| UnsafeMember)
}

read_octal : List(U8) -> Try(U64, DependencyTar.ArchiveError)
read_octal = |field| {
	end = List.find_first_index(field, |byte| byte == 0) ?? field.len()
	if field.drop_first(end).any(|byte| byte != 0 and byte != ' ') {
		return Err(InvalidHeader)
	}
	digits = Str.from_utf8_lossy(field.take_first(end)).trim().to_utf8()
	if digits.is_empty() or digits.any(|byte| byte < '0' or byte > '7') {
		return Err(InvalidHeader)
	}
	Ok(digits.fold(0.U64, |value, digit| (value * 8) + (digit - '0').to_u64()))
}

padding : { length : U64, block : U64 } -> U64
padding = |{ length, block }| (block - length % block) % block

by_name : DependencyTar.Member, DependencyTar.Member -> [Before, Same, After]
by_name = |left, right| by_bytes(left.name.to_utf8(), right.name.to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([a, .. as rest_a], [b, .. as rest_b]) => if (a < b) Before else if (a > b) After else by_bytes(rest_a, rest_b)
	}

NameFields : { prefix : List(U8), name : List(U8) }

name_fields : Str -> Try(NameFields, DependencyTar.Error)
name_fields = |path| {
	components = path.split_on("/")
	bytes = path.to_utf8()
	if bytes.contains(0) or bytes.contains('\\') or components.any(|part| part == "" or part == "." or part == "..") {
		return Err(InvalidMemberName(path))
	}
	if bytes.len() <= 100 {
		return Ok({ prefix: [], name: bytes })
	}
	match split_name({ prefix: "", components }) {
		Ok(fields) => Ok(fields)
		Err(NoSplit) => Err(MemberNameTooLong(path))
	}
}

split_name : { prefix : Str, components : List(Str) } -> Try(NameFields, [NoSplit])
split_name = |{ prefix, components }|
	match components {
		[component, .. as rest] if !rest.is_empty() => {
			left = if (prefix.is_empty()) component else "${prefix}/${component}"
			left_bytes = left.to_utf8()
			right = Str.join_with(rest, "/").to_utf8()
			if left_bytes.len() > 155 {
				Err(NoSplit)
			} else if right.len() <= 100 {
				Ok({ prefix: left_bytes, name: right })
			} else {
				split_name({ prefix: left, components: rest })
			}
		}
		_ => Err(NoSplit)
	}

padded : { bytes : List(U8), width : U64 } -> List(U8)
padded = |{ bytes, width }| bytes.concat(List.repeat(0, width - bytes.len()))

octal : { value : U64, digits : U64 } -> List(U8)
octal = |{ value, digits }| octal_from_right({ value, digits, suffix: [0] })

octal_from_right : { value : U64, digits : U64, suffix : List(U8) } -> List(U8)
octal_from_right = |{ value, digits, suffix }| {
	if digits == 0 {
		suffix
	} else {
		byte = (value % 8).to_u8_wrap() + '0'
		octal_from_right({ value: value // 8, digits: digits - 1, suffix: [byte].concat(suffix) })
	}
}

member_header : { name : Str, size : U64 } -> Try(List(U8), DependencyTar.Error)
member_header = |{ name, size }| {
	fields = name_fields(name)?
	if size >= 8589934592 {
		return Err(MemberTooLarge(name))
	}

	# Checksum bytes are spaces while computing the unsigned header sum.
	start = padded({ bytes: fields.name, width: 100 })
		.concat("0000644\u(0)0000000\u(0)0000000\u(0)".to_utf8())
		.concat(octal({ value: size, digits: 11 }))
		.concat("00000000000\u(0)".to_utf8())
	end = ['0']
		.concat(List.repeat(0, 100))
		.concat("ustar\u(0)00".to_utf8())
		.concat(List.repeat(0, 80))
		.concat(padded({ bytes: fields.prefix, width: 155 }))
		.concat(List.repeat(0, 12))
	blank_checksum = List.repeat(' ', 8)
	total = start.concat(blank_checksum).concat(end).fold(0.U64, |sum, byte| sum + byte.to_u64())
	Ok(start.concat(octal({ value: total, digits: 6 })).append(' ').concat(end))
}

## Empty archives include both end markers and the rest of the final record.
expect DependencyTar.pack([]) == Ok(List.repeat(0, 10240))

## Regular data begins on the second block, followed by zero padding.
expect {
	bytes = DependencyTar.pack([{ name: "targets/host.a", bytes: [3, 5, 7] }]) ?? crash "DependencyTar.pack: regular fixture must fit"
	{ length: bytes.len(), body: bytes.drop_first(512).take_first(5) }
		== { length: 10240, body: [3, 5, 7, 0, 0] }
}

## Long UTF-8 paths use the first prefix that lets the name fit.
expect {
	start = Str.repeat("é", 43)
	name_fields("${start}/next/${Str.repeat("a", 92)}").map_ok(|fields| fields.prefix) == Ok(start.to_utf8())
}

## A name that cannot be split is refused before packing.
expect {
	name = Str.repeat("x", 101)
	name_fields(name) == Err(MemberNameTooLong(name))
}

## Unsafe member names are refused before archive bytes are emitted.
expect ["../escape", "/absolute", "targets//archive", "targets/./member", "targets\\member", "name\u(0)rest"].map(name_fields)
	== ["../escape", "/absolute", "targets//archive", "targets/./member", "targets\\member", "name\u(0)rest"].map(|name| Err(InvalidMemberName(name)))

## Repeated names would make the manifest ambiguous.
expect DependencyTar.pack([{ name: "target", bytes: [] }, { name: "target", bytes: [1] }]) == Err(DuplicateMember("target"))

## Oversized USTAR size fields fail before writing the header.
expect member_header({ name: "target", size: 8589934592 }) == Err(MemberTooLarge("target"))

## Inventory offsets locate the original member bytes, including a prefixed name.
expect {
	name = "targets/macos-sysroot/${Str.repeat("long/", 21)}index.tbd"
	bytes = DependencyTar.pack([{ name, bytes: [3, 5, 7] }])?
	members = DependencyTar.inventory(bytes)?
	member = members.get(name)?
	bytes.drop_first(member.offset).take_first(member.size) == [3, 5, 7]
}

## A regular header with changed bytes fails its checksum.
expect {
	bytes = DependencyTar.pack([{ name: "dependency.json", bytes: [] }])?
	altered = ['x'].concat(bytes.drop_first(1))
	match DependencyTar.inventory(altered) {
		Err(InvalidHeader) => True
		_ => False
	}
}

## A non-regular tar member is refused before it enters the inventory.
expect {
	bytes = DependencyTar.pack([{ name: "dependency.json", bytes: [] }])?
	link = bytes.take_first(156).append('2').concat(bytes.drop_first(157))
	match DependencyTar.inventory(link) {
		Err(UnsafeMember) => True
		_ => False
	}
}
