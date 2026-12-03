import "python_nonprinting.json" as python_nonprinting : Str

## Quote a diagnostic snippet with Python's string representation.
##
## The embedded ranges snapshot Python's Unicode 16.0.0 `str.isprintable`
## classification. Group consecutive code points for which it returns false
## over the range U+0000 to U+10FFFF to reproduce the snapshot.
ApiDocsRepr := [].{
	Nonprinting : List({ first : U64, last : U64 })

	## Read the range table once per report.
	nonprinting : {} -> Nonprinting
	nonprinting = |{}| {
		data : { unicode_version : Str, ranges : Nonprinting }
		data = Json.parse(python_nonprinting) ?? crash "ApiDocsRepr.nonprinting: invalid embedded Unicode ranges"
		data.ranges
	}

	## Apply repr to a prefix of at most `limit` Unicode code points.
	prefix : Nonprinting, { text : Str, limit : U64 } -> Str
	prefix = |ranges, { text, limit }| {
		scalars = take_scalars(text.to_utf8(), limit, [])
		has_single = scalars.any(|item| item.point == 39)
		has_double = scalars.any(|item| item.point == 34)
		quote = if (has_single and !has_double) "\"" else "'"
		body = Str.join_with(scalars.map(|item| escape(ranges, { item, quote })), "")
		"${quote}${body}${quote}"
	}
}

Scalar : { point : U64, text : Str }

take_scalars : List(U8), U64, List(Scalar) -> List(Scalar)
take_scalars = |bytes, remaining, collected|
	match bytes {
		[first, .. as rest] if remaining > 0 => {
			width =
				if first < 0x80 {
					1
				} else if first < 0xE0 {
					2
				} else if first < 0xF0 {
					3
				} else {
					4
				}
			mask = [0x7F, 0x1F, 0x0F, 0x07].get(width - 1) ?? crash "ApiDocsRepr.take_scalars: invalid UTF-8 width"
			tail = rest.take_first(width - 1)
			point = tail.fold(first.bitwise_and(mask).to_u64(), |acc, byte| acc * 64 + byte.bitwise_and(0x3F).to_u64())
			text = Str.from_utf8_lossy(bytes.take_first(width))
			take_scalars(bytes.drop_first(width), remaining - 1, collected.append({ point, text }))
		}
		_ => collected
	}

escape : ApiDocsRepr.Nonprinting, { item : Scalar, quote : Str } -> Str
escape = |ranges, { item, quote }| {
	if item.text == quote or item.point == 92 {
		return "\\${item.text}"
	}
	if item.point >= 32 and item.point <= 126 {
		return item.text
	}
	match item.point {
		9 => "\\t"
		10 => "\\n"
		13 => "\\r"
		_ =>
			if !is_nonprinting(ranges, { point: item.point, low: 0, high: ranges.len() }) {
				item.text
			} else if item.point <= 0xFF {
				"\\x${hex(item.point, 2)}"
			} else if item.point <= 0xFFFF {
				"\\u${hex(item.point, 4)}"
			} else {
				"\\U${hex(item.point, 8)}"
			}
	}
}

is_nonprinting : ApiDocsRepr.Nonprinting, { point : U64, low : U64, high : U64 } -> Bool
is_nonprinting = |ranges, search| {
	if search.low >= search.high {
		return False
	}
	middle = search.low + (search.high - search.low) / 2
	range = ranges.get(middle) ?? crash "ApiDocsRepr.is_nonprinting: Unicode range index out of bounds"
	if search.point < range.first {
		is_nonprinting(ranges, { ..search, high: middle })
	} else if search.point > range.last {
		is_nonprinting(ranges, { ..search, low: middle + 1 })
	} else {
		True
	}
}

hex : U64, U64 -> Str
hex = |point, width| Str.from_utf8_lossy(hex_bytes(point, width, []))

hex_bytes : U64, U64, List(U8) -> List(U8)
hex_bytes = |point, remaining, bytes|
	if remaining == 0 {
		bytes
	} else {
		digit = "0123456789abcdef".to_utf8().get(point.bitwise_and(15)) ?? crash "ApiDocsRepr.hex_bytes: invalid hex digit"
		hex_bytes(point.shr_wrap(4), remaining - 1, bytes.prepend(digit))
	}

## With a single quote and no double quote, Python picks double quotes.
expect ApiDocsRepr.prefix(ApiDocsRepr.nonprinting({}), { text: "isn't", limit: 60 }) == "\"isn't\""

## If both quotes are present, Python escapes the single quote and backslash.
expect ApiDocsRepr.prefix(ApiDocsRepr.nonprinting({}), { text: "'\"\\", limit: 60 }) == "'\\'\"\\\\'"

## The prefix counts code points rather than bytes or graphemes.
expect ApiDocsRepr.prefix(ApiDocsRepr.nonprinting({}), { text: "é🌎e\u(301)", limit: 3 }) == "'é🌎e'"

## Print graphic Unicode and use Python's lower-case escapes for other characters.
expect ApiDocsRepr.prefix(ApiDocsRepr.nonprinting({}), { text: "\t\n\r\u(85)\u(200D)\u(F0000)✨", limit: 60 }) == "'\\t\\n\\r\\x85\\u200d\\U000f0000✨'"
