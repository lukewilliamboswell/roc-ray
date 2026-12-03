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
		match entry_body(suffix) {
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

entry_body : Str -> Try(ApiDocsHtml.Entry, [InvalidEntry])
entry_body = |suffix| {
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
