## The structured AsciiDoc subset shared by RocRay's manual and release notes.
ReleaseNotes := [].{
	Kind : [Plain, Anchor, SourceBlock, Table, TableWithHeader]
	SourceLine : { text : Str, kind : Kind, quoted : Str }
	Inline : { line : U64, text : Str }
	Error : [BadLine({ number : U64, detail : Str }), InvalidInlineOutput]
	Plan : { lines : List(OutputLine), inline : List(Inline), outcome : [Complete, Rejected(Error)] }

	## Keep inline requests in source order, even when a later block is invalid.
	## The caller can check earlier inline markup before reporting a block error.
	plan : List(SourceLine) -> Plan
	plan = |lines| scan(
		lines,
		{
			number: 1,
			lines: [],
			inline: [],
			continuation: "",
			list_indent: "",
		},
	)

	## Fill the draft with the converted inline values and join its lines.
	render : Plan, List(Str) -> Try(Str, Error)
	render = |draft, inline| {
		if inline.len() != draft.inline.len() {
			return Err(InvalidInlineOutput)
		}
		match draft.outcome {
			Rejected(error) => Err(error)
			Complete => {
				var $lines = []
				for output in draft.lines {
					text = render_line(output, inline)?
					if text != "" or $lines.last() != Ok("") {
						$lines = $lines.append(text)
					}
				}
				Ok("${trim_text(Str.join_with($lines, "\n"))}\n")
			}
		}
	}
}

OutputLine : [Keep(Str), Place({ before : Str, index : U64 }), Row(List(U64))]

State : {
	number : U64,
	lines : List(OutputLine),
	inline : List(ReleaseNotes.Inline),
	continuation : Str,
	list_indent : Str,
}

scan : List(ReleaseNotes.SourceLine), State -> ReleaseNotes.Plan
scan = |lines, state|
	match lines {
		[] => { lines: state.lines, inline: state.inline, outcome: Complete }
		[line, .. as rest] => {
			text = line.text
			if text.starts_with("//") and !text.starts_with("///") {
				scan(rest, advance(state))
			} else if text.starts_with("////") {
				reject(state, "comment blocks are not supported")
			} else if line.kind == Anchor {
				scan(rest, advance(state))
			} else if text == "+" {
				lines_after = if (ends_with_text(state.lines)) state.lines.append(Keep("")) else state.lines
				scan(rest, { ..advance(state), continuation: state.list_indent, lines: lines_after })
			} else if trim_text(text).is_empty() {
				scan(rest, { ..emit(advance(state), Keep("")), continuation: "", list_indent: "" })
			} else {
				nonblank({ text, kind: line.kind, quoted: line.quoted, rest, state })
			}
		}
	}

nonblank : { text : Str, kind : ReleaseNotes.Kind, quoted : Str, rest : List(ReleaseNotes.SourceLine), state : State } -> ReleaseNotes.Plan
nonblank = |{ text, kind, quoted, rest, state }| {
	prefix = Str.split_first(text, " ")
	match prefix {
		Ok({ before, after }) if (!after.is_empty() and repeated(before, '=')) =>
			scan(rest, advance(record_inline(state, { before: "${Str.repeat("#", before.to_utf8().len())} ", text: after })))
		_ =>
			if text == "'''" {
				scan(rest, emit(advance(state), Keep("---")))
			} else if kind == SourceBlock {
				listing({ rest, state, language: text.drop_prefix("[source").drop_suffix("]").drop_prefix(",") })
			} else if kind == Table or kind == TableWithHeader or text == "|===" {
				if text == "|===" {
					table_rows(rest, advance(state), { opening: state.number, header: False, rows: [] })
				} else {
					match rest {
						[{ text: "|===", kind: _, quoted: _ }, .. as body] => table_rows(body, advance(advance(state)), { opening: state.number, header: kind == TableWithHeader, rows: [] })
						_ => reject(state, "table attributes must be followed by |===")
					}
				}
			} else {
				paragraph({ text, quoted, prefix, rest, state })
			}
	}
}

paragraph : { text : Str, quoted : Str, prefix : Try({ before : Str, after : Str }, [NotFound]), rest : List(ReleaseNotes.SourceLine), state : State } -> ReleaseNotes.Plan
paragraph = |{ text, quoted, prefix, rest, state }| {
	match prefix {
		Ok({ before, after }) if (repeated(before, '*') or repeated(before, '.')) => {
			marker = if (before.starts_with("*")) "- " else "1. "
			indent = Str.repeat("  ", before.to_utf8().len() - 1)
			next = record_inline(state, { before: "${indent}${marker}", text: after })
			scan(rest, { ..advance(next), list_indent: "${indent}${Str.repeat(" ", marker.to_utf8().len())}", continuation: "" })
		}
		_ => {
			if ["[", ":", "include::", "ifdef::", "ifndef::", "endif::", "image::", "....", "____", "====", "****", "----"].any(|token| text.starts_with(token)) {
				reject(state, "unsupported AsciiDoc construct: ${quoted}")
			} else {
				indent = if (!state.continuation.is_empty()) state.continuation else if (ends_with_text(state.lines)) state.list_indent else ""
				scan(rest, advance(record_inline(state, { before: indent, text })))
			}
		}
	}
}

listing : { rest : List(ReleaseNotes.SourceLine), state : State, language : Str } -> ReleaseNotes.Plan
listing = |{ rest, state, language }|
	match rest {
		[{ text: "----", kind: _, quoted: _ }, .. as body] =>
			listing_body(body, emit(advance(advance(state)), Keep("${state.continuation}\u(60)\u(60)\u(60)${language}")), state.number)
		_ => reject(state, "[source] must be followed by a ---- block")
	}

listing_body : List(ReleaseNotes.SourceLine), State, U64 -> ReleaseNotes.Plan
listing_body = |body, state, opening|
	match body {
		[] => reject({ ..state, number: opening }, "unterminated ---- block")
		[{ text: "----", kind: _, quoted: _ }, .. as rest] =>
			scan(rest, emit(advance(state), Keep("${state.continuation}\u(60)\u(60)\u(60)")))
		[{ text, kind: _, quoted: _ }, .. as rest] =>
			listing_body(rest, emit(advance(state), Keep(if (text.is_empty()) "" else "${state.continuation}${text}")), opening)
	}

TableState : { opening : U64, header : Bool, rows : List(List(U64)) }

table_rows : List(ReleaseNotes.SourceLine), State, TableState -> ReleaseNotes.Plan
table_rows = |lines, state, table|
	match lines {
		[] => reject({ ..state, number: table.opening }, "unterminated table")
		[{ text: "|===", kind: _, quoted: _ }, .. as rest] => close_table({ state, table, rest })
		[{ text, kind: _, quoted: _ }, .. as rest] if trim_text(text).is_empty() => table_rows(rest, advance(state), table)
		[{ text, kind: _, quoted }, ..] if !text.starts_with("|") =>
			reject(state, "a table row must start with '|': ${quoted}")
		[{ text, kind: _, quoted: _ }, .. as rest] => {
			cells = split_cells(text.to_utf8().drop_first(1), [], [])
			var $inline = state.inline
			var $row = []
			for cell in cells {
				$row = $row.append($inline.len())
				$inline = $inline.append({ line: state.number, text: cell })
			}
			table_rows(rest, { ..advance(state), inline: $inline }, { ..table, rows: table.rows.append($row) })
		}
	}

close_table : { state : State, table : TableState, rest : List(ReleaseNotes.SourceLine) } -> ReleaseNotes.Plan
close_table = |{ state, table, rest }|
	match table.rows {
		[] => reject({ ..state, number: table.opening }, "empty table")
		[head, .. as body] => {
			width = head.len()
			if body.any(|row| row.len() != width) {
				reject({ ..state, number: table.opening }, "every table row must be one line with the same number of cells")
			} else {
				header = if (table.header) Row(head) else Keep(markdown_row(List.repeat("", width)))
				delimiter = Keep("|${Str.join_with(List.repeat(" --- ", width), "|")}|")
				body_rows = if (table.header) body else table.rows
				scan(rest, { ..advance(state), lines: state.lines.append(header).append(delimiter).concat(body_rows.map(|row| Row(row))) })
			}
		}
	}

split_cells : List(U8), List(U8), List(Str) -> List(Str)
split_cells = |remaining, current, cells|
	match remaining {
		[] => cells.append(trim_text(Str.from_utf8_lossy(current)))
		['\\', '|', .. as rest] => split_cells(rest, current.append('\\').append('|'), cells)
		['|', .. as rest] => split_cells(rest, [], cells.append(trim_text(Str.from_utf8_lossy(current))))
		[byte, .. as rest] => split_cells(rest, current.append(byte), cells)
	}

render_line : OutputLine, List(Str) -> Try(Str, ReleaseNotes.Error)
render_line = |line, inline|
	match line {
		Keep(text) => Ok(text)
		Place({ before, index }) =>
			inline.get(index).map_ok(|text| "${before}${text}").map_err(|_| InvalidInlineOutput)
		Row(indices) => {
			var $cells = []
			for index in indices {
				text = inline.get(index).map_err(|_| InvalidInlineOutput)?
				$cells = $cells.append(text)
			}
			Ok(markdown_row($cells))
		}
	}

markdown_row : List(Str) -> Str
markdown_row = |cells| "| ${Str.join_with(cells, " | ")} |"

advance : State -> State
advance = |state| { ..state, number: state.number + 1 }

emit : State, OutputLine -> State
emit = |state, line| { ..state, lines: state.lines.append(line) }

record_inline : State, { before : Str, text : Str } -> State
record_inline = |state, { before, text }| {
	..state,
	inline: state.inline.append({ line: state.number, text }),
	lines: state.lines.append(Place({ before, index: state.inline.len() })),
}

ends_with_text : List(OutputLine) -> Bool
ends_with_text = |lines|
	match lines.last() {
		Err(_) | Ok(Keep("")) => False
		_ => True
	}

repeated : Str, U8 -> Bool
repeated = |text, byte| !text.is_empty() and text.to_utf8().all(|part| part == byte)

reject : State, Str -> ReleaseNotes.Plan
reject = |state, detail| {
	lines: state.lines,
	inline: state.inline,
	outcome: Rejected(BadLine({ number: state.number, detail })),
}

# Python also treats the unit separator as whitespace. The other ASCII
# separators it strips have already been consumed by splitlines.
trim_text : Str -> Str
trim_text = |text| {
	outer = text.trim()
	inner = outer.drop_prefix("\u(1f)").drop_suffix("\u(1f)")
	if (inner == outer) outer else trim_text(inner)
}

## The whitespace definition matches the existing release converter.
expect trim_text(" \u(1f)\u(a0) name \u(1f) ") == "name"

## Inline requests precede a structural error later in the document.
expect {
	draft = ReleaseNotes.plan([{ text: "= Title", kind: Plain, quoted: "" }, { text: "include::other[]", kind: Plain, quoted: "'include::other[]'" }])
	{ inline: draft.inline, outcome: draft.outcome } == {
		inline: [{ line: 1, text: "Title" }],
		outcome: Rejected(BadLine({ number: 2, detail: "unsupported AsciiDoc construct: 'include::other[]'" })),
	}
}

## Plain prose, headings and nested bullets retain their presentation order.
expect {
	draft = ReleaseNotes.plan([
		{ text: "= Title", kind: Plain, quoted: "" },
		{ text: "", kind: Plain, quoted: "" },
		{ text: "* First", kind: Plain, quoted: "" },
		{ text: "** Details", kind: Plain, quoted: "" },
		{ text: "Continuation", kind: Plain, quoted: "" },
	])
	ReleaseNotes.render(draft, ["Title", "First", "Details", "Continuation"]) == Ok("# Title\n\n- First\n  - Details\n    Continuation\n")
}

## Table cells are converted individually and escaped pipes stay inside cells.
expect split_cells("one | \\|two\\| |".to_utf8(), [], []) == ["one", "\\|two\\|", ""]
