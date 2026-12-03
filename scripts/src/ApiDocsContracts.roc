import ApiDocsHtml

## Check the representative receivers and phase sentences in rendered API docs.
## Run the fixture tests from the repository root.
##
##     roc-stable test scripts/src/ApiDocsContracts.roc
ApiDocsContracts := [].{
	Page : { module_name : Str, source : Str }

	## The Python checker reads each of these module pages explicitly.
	receiver_modules : List(Str)
	receiver_modules = receiver_inventory.map(|item| item.module_name)

	## The supplied pages must include every module in `receiver_modules`.
	## Check the exact `id` markers used by the existing docs checker.
	receivers : List(Page) -> List(Str)
	receivers = |pages| {
		var $problems = []
		for item in receiver_inventory {
			source = match pages.find_first(|page| page.module_name == item.module_name) {
				Ok(page) => page.source
				Err(_) => ""
			}
			for receiver in item.receivers {
				if !source.contains("id=\"${item.module_name}.${receiver}\"") {
					$problems = $problems.append("${item.module_name}: missing documented receiver ${receiver}")
				}
			}
		}
		$problems
	}

	## Supply module pages in path order. Entries retain their document order.
	phase_sentences : List(Page) -> List(Str)
	phase_sentences = |pages| {
		var $problems = []
		for page in pages {
			for entry in ApiDocsHtml.entries(page.source) {
				if entry.id.ends_with("!") and !has_phase_sentence(entry) {
					$problems = $problems.append("${page.module_name}: ${entry.id} has no phase sentence")
				}
			}
		}
		$problems
	}
}

receiver_inventory : List({ module_name : Str, receivers : List(Str) })
receiver_inventory = [
	{ module_name: "App", receivers: ["Input.for_tests", "Input.with_messages"] },
	{ module_name: "Camera", receivers: ["Camera2D.with_zoom"] },
	{ module_name: "Mouse", receivers: ["Snapshot.position"] },
	{ module_name: "Font", receivers: ["measure"] },
	{ module_name: "Texture", receivers: ["stub"] },
]

accepted_phase_sentences : List(Str)
accepted_phase_sentences = [
	"Legal in `init!`, `update!`, and tasks; refused in `render!`.",
	"Legal in `init!`, `update!`, and tasks. Refused in `render!`.",
	"Legal in `init!`, where it blocks startup, and in tasks, where it parks the task; refused in `update!` and `render!`.",
	"Legal in `render!` only.",
	"Legal in any callback, `render!` included.",
	"Legal in `init!`, `update!`, `render!`, and tasks.",
	"Legal only in `init!`.",
	"Legal in `update!` and in tasks; refused in `init!` and `render!`.",
	"Legal only in a task, where it parks the task; refused in `init!`, `update!`, and `render!`.",
]

has_phase_sentence : ApiDocsHtml.Entry -> Bool
has_phase_sentence = |entry|
	match ApiDocsHtml.entry_doc(entry) {
		Err(_) => False
		Ok(doc) => {
			text = phase_text(doc)
			accepted_phase_sentences.any(|sentence| text.contains(sentence))
		}
	}

phase_text : Str -> Str
phase_text = |doc| {
	code = restore_backticks(doc, [])
	text = strip_tags(code, [])
	normalize_spacing(decode_entities(text))
}

# These are the two substitutions the checker performs, in order. Match
# the first end marker; the compiler's article nesting is handled separately.
restore_backticks : Str, List(Str) -> Str
restore_backticks = |input, pieces|
	match Str.split_first(input, "<code") {
		Err(_) => Str.join_with(pieces.append(input), "")
		Ok(open) =>
			match Str.split_first(open.after, ">") {
				Err(_) => Str.join_with(pieces.append(input), "")
				Ok(start) =>
					match Str.split_first(start.after, "</code>") {
						Err(_) => Str.join_with(pieces.append(input), "")
						Ok(end) => restore_backticks(end.after, pieces.append(open.before).append("`${end.before}`"))
					}
			}
	}

strip_tags : Str, List(Str) -> Str
strip_tags = |input, pieces|
	match Str.split_first(input, "<") {
		Err(_) => Str.join_with(pieces.append(input), "")
		Ok(open) =>
			match Str.split_first(open.after, ">") {
				Err(_) => Str.join_with(pieces.append(input), "")
				Ok(end) => {
					next = pieces.append(open.before)
					strip_tags(end.after, if (end.before.is_empty()) next.append("<>") else next)
				}
			}
	}

# Project HTML entities onto the alphabet the phase sentences use. Named
# entities that decode to other characters cannot participate in a match.
# Preserve unrecognized text and never expand a replacement a second time.
named_entities : List({ name : Str, text : Str })
named_entities = [
	{ name: "comma;", text: "," },
	{ name: "DiacriticalGrave;", text: "`" },
	{ name: "emsp13;", text: " " },
	{ name: "emsp14;", text: " " },
	{ name: "emsp;", text: " " },
	{ name: "ensp;", text: " " },
	{ name: "excl;", text: "!" },
	{ name: "fjlig;", text: "fj" },
	{ name: "grave;", text: "`" },
	{ name: "hairsp;", text: " " },
	{ name: "MediumSpace;", text: " " },
	{ name: "nbsp;", text: " " },
	{ name: "nbsp", text: " " },
	{ name: "NewLine;", text: " " },
	{ name: "NonBreakingSpace;", text: " " },
	{ name: "numsp;", text: " " },
	{ name: "period;", text: "." },
	{ name: "puncsp;", text: " " },
	{ name: "semi;", text: ";" },
	{ name: "Tab;", text: " " },
	{ name: "ThickSpace;", text: " " },
	{ name: "thinsp;", text: " " },
	{ name: "ThinSpace;", text: " " },
	{ name: "VeryThinSpace;", text: " " },
]

decode_entities : Str -> Str
decode_entities = |text|
	match text.split_on("&") {
		[plain, .. as suffixes] => Str.join_with(suffixes.map(decode_suffix).prepend(plain), "")
		[] => ""
	}

decode_suffix : Str -> Str
decode_suffix = |suffix| {
	if suffix.starts_with("#") {
		return decode_number(suffix)
	}
	match named_entities.find_first(|entity| suffix.starts_with(entity.name)) {
		Ok(entity) => "${entity.text}${suffix.drop_prefix(entity.name)}"
		Err(_) => "&${suffix}"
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
		"${codepoint_for_phase(digits.value)}${rest}"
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

# Preserve ASCII, spaces and the HTML numeric references that disappear.
# Other code points are represented by a character no phase sentence uses.
codepoint_for_phase : U64 -> Str
codepoint_for_phase = |point| {
	if point > 0x10FFFF or point == 0 {
		return "~"
	}
	if (point >= 1 and point <= 8) or point == 11 or (point >= 14 and point <= 31) or point == 127
		or (point >= 0xFDD0 and point <= 0xFDEF) or point.bitwise_and(0xFFFF) >= 0xFFFE {
		return ""
	}
	if point < 127 {
		return Str.from_utf8_lossy([U64.to_u8_wrap(point)])
	}
	# HTML remaps the C1 references, including 0x85, before the whitespace
	# pass. The ASCII branch above already handled the valid C0 spaces.
	if point >= 0xA0 and whitespace_points.contains(point) {
		" "
	} else {
		"~"
	}
}

whitespace_points : List(U64)
whitespace_points = [
	9,
	10,
	11,
	12,
	13,
	28,
	29,
	30,
	31,
	32,
	0x85,
	0xA0,
	0x1680,
	0x2000,
	0x2001,
	0x2002,
	0x2003,
	0x2004,
	0x2005,
	0x2006,
	0x2007,
	0x2008,
	0x2009,
	0x200A,
	0x2028,
	0x2029,
	0x202F,
	0x205F,
	0x3000,
]

whitespace_text : List(Str)
whitespace_text = [
	"\u(9)",
	"\u(A)",
	"\u(B)",
	"\u(C)",
	"\u(D)",
	"\u(1C)",
	"\u(1D)",
	"\u(1E)",
	"\u(1F)",
	"\u(85)",
	"\u(A0)",
	"\u(1680)",
	"\u(2000)",
	"\u(2001)",
	"\u(2002)",
	"\u(2003)",
	"\u(2004)",
	"\u(2005)",
	"\u(2006)",
	"\u(2007)",
	"\u(2008)",
	"\u(2009)",
	"\u(200A)",
	"\u(2028)",
	"\u(2029)",
	"\u(202F)",
	"\u(205F)",
	"\u(3000)",
]

normalize_spacing : Str -> Str
normalize_spacing = |text| {
	spaced = whitespace_text.fold(text, |acc, space| Str.replace_each(acc, space, " "))
	Str.join_with(spaced.split_on(" ").keep_if(|word| !word.is_empty()), " ")
}

## Representative receivers require exact markers on their defining page.
expect ApiDocsContracts.receivers([
	{ module_name: "App", source: "<p id=\"App.Input.for_tests\">" },
	{ module_name: "Camera", source: "<p id=\"Camera.Camera2D.with_zoom\">" },
	{ module_name: "Mouse", source: "<p id=\"Mouse.Snapshot.position-other\">" },
	{ module_name: "Font", source: "<a href=\"#Font.measure\">Measure</a>" },
	{ module_name: "Texture", source: "<p id=\"Texture.stub\">" },
]) == [
	"App: missing documented receiver Input.with_messages",
	"Mouse: missing documented receiver Snapshot.position",
	"Font: missing documented receiver measure",
]

## Accept all the existing phase sentences.
expect {
	source = Str.join_with(accepted_phase_sentences.map(|sentence| "<article class=\"entry\" id=\"Draw.test!\"><div class=\"entry-doc\">${sentence}</div>"), "")
	ApiDocsContracts.phase_sentences([{ module_name: "Draw", source }]) == []
}

## Unescape punctuation and fold whitespace when reading rendered code spans.
expect ApiDocsContracts.phase_sentences([
	{
		module_name: "Draw",
		source: "<article class=\"entry\" id=\"Draw.paint!\"><div class=\"entry-doc\"><p>&#76;egal&nbsp;in\n <code class=\"roc\">render&excl;</code>&#x2003; only&period;</p></div>",
	},
]) == []

## Check the effect's own first doc block even inside a documented nominal.
expect ApiDocsContracts.phase_sentences([
	{
		module_name: "Draw",
		source: "<div class=\"module-doc\">Legal in <code>render!</code> only.</div><article class=\"entry nominal\" id=\"Draw.Frame\"><div class=\"entry-doc\">Legal in <code>render!</code> only.</div><article class=\"entry method\" id=\"Draw.Frame.draw!\"><div class=\"entry-doc\"><p>Draw the frame.</p></div><div class=\"entry-doc\">Legal in <code>render!</code> only.</div></article></article>",
	},
]) == ["Draw: Draw.Frame.draw! has no phase sentence"]

## Keep module and entry order, and skip pure entries.
expect ApiDocsContracts.phase_sentences([
	{ module_name: "App", source: "<article class=\"entry\" id=\"App.test!\"><article class=\"entry\" id=\"App.pure\">" },
	{ module_name: "Draw", source: "<article class=\"entry\" id=\"Draw.z!\"><article class=\"entry\" id=\"Draw.a!\">" },
]) == [
	"App: App.test! has no phase sentence",
	"Draw: Draw.z! has no phase sentence",
	"Draw: Draw.a! has no phase sentence",
]

## Numeric references drop the same prohibited code points and do not
## treat a numeric C1 reference as a space.
expect [phase_text("Leg&#xFFFF;al in&#x85; <code>render!</code> only."), phase_text("Legal\u(85)in")] == [
	"Legal in~ `render!` only.",
	"Legal in",
]
