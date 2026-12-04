import "html5_entities.json" as html5_entities : Str

## Decode HTML character references as the Python documentation checker does.
##
## The embedded JSON snapshots the WHATWG named character references from
## Python's standard-library `html.entities.html5`. Refresh it by emitting
## that dictionary as sorted, two-space-indented ASCII JSON with a final
## newline. Python is only needed to refresh the snapshot.
ApiDocsEntities := [].{
	Decoder : Dict(Str, Str)

	## Parse the embedded table once for each validation run.
	decoder : {} -> Decoder
	decoder = |{}| Json.parse(html5_entities) ?? crash "ApiDocsEntities.decoder: invalid embedded HTML5 entity table"

	## Resolve numeric references and the longest valid named prefix. Output is
	## never decoded again, so escaped ampersands cannot expand a second time.
	decode : Decoder, Str -> Str
	decode = |names, text|
		match text.split_on("&") {
			[plain, .. as suffixes] => Str.join_with(suffixes.map(|suffix| decode_suffix(names, suffix)).prepend(plain), "")
			[] => ""
		}
}

decode_suffix : ApiDocsEntities.Decoder, Str -> Str
decode_suffix = |names, suffix| {
	if suffix.starts_with("#") {
		return decode_number(suffix)
	}
	bytes = suffix.to_utf8()
	match longest_name(names, bytes.take_first(name_length(bytes, 0))) {
		Ok({ value, length }) => "${value}${Str.from_utf8_lossy(bytes.drop_first(length))}"
		Err(_) => "&${suffix}"
	}
}

name_length : List(U8), U64 -> U64
name_length = |bytes, length|
	match bytes {
		[59, ..] => length + 1
		[byte, .. as rest] if length < 32 and is_name_byte(byte) => name_length(rest, length + 1)
		_ => length
	}

is_name_byte : U8 -> Bool
is_name_byte = |byte| (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122)

longest_name : ApiDocsEntities.Decoder, List(U8) -> Try({ value : Str, length : U64 }, [UnknownEntity])
longest_name = |names, bytes| {
	if bytes.is_empty() {
		return Err(UnknownEntity)
	}
	match names.get(Str.from_utf8_lossy(bytes)) {
		Ok(value) => Ok({ value, length: bytes.len() })
		Err(_) => longest_name(names, bytes.take_first(bytes.len() - 1))
	}
}

decode_number : Str -> Str
decode_number = |suffix| {
	bytes = suffix.drop_prefix("#").to_utf8()
	digits = match bytes {
		[120, .. as hex] | [88, .. as hex] => count_digits({ rest: hex, base: 16, value: 0, scanned: False })
		_ => count_digits({ rest: bytes, base: 10, value: 0, scanned: False })
	}
	if digits.scanned {
		rest = Str.from_utf8_lossy(digits.rest).drop_prefix(";")
		"${numeric_text(digits.value)}${rest}"
	} else {
		"&${suffix}"
	}
}

Digits : { rest : List(U8), base : U64, value : U64, scanned : Bool }

count_digits : Digits -> Digits
count_digits = |digits|
	match digits.rest {
		[byte, .. as remaining] => {
			digit = digit_value(byte)
			if digit >= digits.base {
				return digits
			}
			value = U64.min(digits.value * digits.base + digit, 0x110000)
			count_digits({ ..digits, rest: remaining, value, scanned: True })
		}
		[] => digits
	}

digit_value : U8 -> U64
digit_value = |byte|
	if byte >= 48 and byte <= 57 {
		(byte - 48).to_u64()
	} else if byte >= 65 and byte <= 70 {
		(byte - 55).to_u64()
	} else if byte >= 97 and byte <= 102 {
		(byte - 87).to_u64()
	} else {
		16
	}

numeric_text : U64 -> Str
numeric_text = |point| {
	if point > 0x10FFFF or point == 0 or (point >= 0xD800 and point <= 0xDFFF) {
		return "\u(FFFD)"
	}
	if (point >= 1 and point <= 8) or point == 11 or (point >= 14 and point <= 31) or point == 127
		or (point >= 0xFDD0 and point <= 0xFDEF) or point.bitwise_and(0xFFFF) >= 0xFFFE {
		return ""
	}
	if point >= 0x80 and point <= 0x9F {
		return utf8(legacy_c1.get(point - 0x80) ?? crash "ApiDocsEntities.numeric_text: incomplete C1 remapping")
	}
	utf8(point)
}

# HTML applies Windows-1252 remapping to numeric C1 references.
legacy_c1 : List(U64)
legacy_c1 = [
	0x20AC,
	0x81,
	0x201A,
	0x192,
	0x201E,
	0x2026,
	0x2020,
	0x2021,
	0x2C6,
	0x2030,
	0x160,
	0x2039,
	0x152,
	0x8D,
	0x17D,
	0x8F,
	0x90,
	0x2018,
	0x2019,
	0x201C,
	0x201D,
	0x2022,
	0x2013,
	0x2014,
	0x2DC,
	0x2122,
	0x161,
	0x203A,
	0x153,
	0x9D,
	0x17E,
	0x178,
]

utf8 : U64 -> Str
utf8 = |point| {
	bytes =
		if point <= 0x7F {
			[point]
		} else if point <= 0x7FF {
			[0xC0 + point.shr_wrap(6), continuation(point)]
		} else if point <= 0xFFFF {
			[0xE0 + point.shr_wrap(12), continuation(point.shr_wrap(6)), continuation(point)]
		} else {
			[0xF0 + point.shr_wrap(18), continuation(point.shr_wrap(12)), continuation(point.shr_wrap(6)), continuation(point)]
		}
	Str.from_utf8_lossy(bytes.map(U64.to_u8_wrap))
}

continuation : U64 -> U64
continuation = |point| 0x80 + point.bitwise_and(0x3F)

## Decode the longest entity, including names with a prefix alias.
expect ApiDocsEntities.decode(ApiDocsEntities.decoder({}), "&notin; &notit; &NotEqualTilde;") == "∉ ¬it; ≂̸"

## Decode HTML escaping once and leave unknown names alone.
expect ApiDocsEntities.decode(ApiDocsEntities.decoder({}), "&amp;lt;&quot;&apos;&Unknown;") == "&lt;\"'&Unknown;"

## Preserve characters outside the BMP and apply numeric C1 remapping.
expect ApiDocsEntities.decode(ApiDocsEntities.decoder({}), "&#x1F30E; &#133; &#x00e9;") == "🌎 … é"

## Replace invalid scalars and discard the HTML noncharacters.
expect ApiDocsEntities.decode(ApiDocsEntities.decoder({}), "&#x110000;&#xD800;&#0;&#xFFFF;&#11;") == "���"
