import ApiDocsEntities

## Entry and documentation boundaries in the HTML emitted by `roc docs`.
ApiDocsHtml := [].{
	Entry : { id : Str, body : Str }

	entries : Str -> List(Entry)
	entries = |source| parse_entries(source)

	module_docs : Str -> List(Str)
	module_docs = |source| section_bodies(source, { opener: "<div class=\"module-doc\">", closer: "</div>" }, [])

	entry_doc : Entry -> Try(Str, [MissingDoc])
	entry_doc = |entry| {
		open = Str.split_first(entry.body, "<div class=\"entry-doc\">") ? |_| MissingDoc
		close = Str.split_first(open.after, "</div>") ? |_| MissingDoc
		Ok(close.before)
	}

	## Trim the same Unicode whitespace as the Python checker.
	trim : Str -> Str
	trim = |text| trim_end(trim_start(text))

	trim_end : Str -> Str
	trim_end = |text|
		match whitespace_text.find_first(|space| text.ends_with(space)) {
			Ok(space) => trim_end(text.drop_suffix(space))
			Err(_) => text
		}

	## Read the exact compiler entry opener after its fixed class prefix.
	entry_after_opener : Str -> Try(Entry, [InvalidEntry])
	entry_after_opener = |suffix| {
		class = Str.split_first(suffix, "\"") ? |_| InvalidEntry
		if !class.after.starts_with(" id=\"") {
			return Err(InvalidEntry)
		}
		id = Str.split_first(class.after.drop_prefix(" id=\""), "\"") ? |_| InvalidEntry
		if id.before.is_empty() or !id.after.starts_with(">") {
			Err(InvalidEntry)
		} else {
			Ok({ id: id.before, body: id.after.drop_prefix(">") })
		}
	}

	trim_start : Str -> Str
	trim_start = |text|
		match whitespace_text.find_first(|space| text.starts_with(space)) {
			Ok(space) => trim_start(text.drop_prefix(space))
			Err(_) => text
		}

	normalize_spacing : Str -> Str
	normalize_spacing = |text| {
		spaced = whitespace_text.fold(text, |acc, space| Str.replace_each(acc, space, " "))
		Str.join_with(spaced.split_on(" ").keep_if(|word| !word.is_empty()), " ")
	}

	entry_docs : Entry -> List(Str)
	entry_docs = |entry| section_bodies(entry.body, { opener: "<div class=\"entry-doc\">", closer: "</div>" }, [])

	paragraphs : Str -> List(Str)
	paragraphs = |source| section_bodies(source, { opener: "<p>", closer: "</p>" }, [])

	## Render code spans as backticks and normalize visible prose.
	doc_text : ApiDocsEntities.Decoder, Str -> Str
	doc_text = |decoder, source| {
		code = restore_backticks(source, [])
		text = strip_tags(code, [])
		normalize_spacing(ApiDocsEntities.decode(decoder, text))
	}

}

entry_opener = "<article class=\"entry"

# A receiver article is nested inside its nominal. An entry's text runs to
# the next matching entry opener, even when the enclosing article has not
# closed. A malformed opener inside an entry remains part of its body.
parse_entries : Str -> List(ApiDocsHtml.Entry)
parse_entries = |source| {
	var $current = Outside
	var $bodies = []
	for suffix in source.split_on(entry_opener).drop_first(1) {
		match ApiDocsHtml.entry_after_opener(suffix) {
			Ok(body) => {
				match $current {
					Outside => {}
					Inside(previous) => {
						$bodies = $bodies.append(previous)
					}
				}
				$current = Inside(body)
			}
			Err(InvalidEntry) =>
				match $current {
					Outside => {}
					Inside(previous) => {
						$current = Inside({ ..previous, body: "${previous.body}${entry_opener}${suffix}" })
					}
				}
		}
	}
	match $current {
		Outside => $bodies
		Inside(body) => $bodies.append(body)
	}
}

section_bodies : Str, { opener : Str, closer : Str }, List(Str) -> List(Str)
section_bodies = |source, section, bodies|
	match Str.split_first(source, section.opener) {
		Err(_) => bodies
		Ok(opened) =>
			match Str.split_first(opened.after, section.closer) {
				Err(_) => bodies
				Ok(closed) => section_bodies(closed.after, section, bodies.append(closed.before))
			}
	}

whitespace_text : List(Str)
whitespace_text = [
	" ",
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
