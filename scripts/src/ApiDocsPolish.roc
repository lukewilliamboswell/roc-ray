import ApiDocsHtml
import ApiDocsVisibility

## Polish the HTML produced by `roc docs` without changing its public entries.
ApiDocsPolish := [].{
	index_with_header : Str, Str -> Try(Str, [MissingHeader, MissingIndexBody])
	index_with_header = |source, entry_source| {
		header = module_header(entry_source)
		if header.is_empty() {
			return Err(MissingHeader)
		}
		marker = "        <div class=\"index-decoration\">"
		index = source.split_first(marker) ? |_| MissingIndexBody
		body = render_doc(header)
		Ok("${index.before}        <div class=\"module-doc\">\n${body}\n        </div>\n${marker}${index.after}")
	}

	site_name : Str -> Try(Str, [MissingSiteName])
	site_name = |source| find_name(source)

	Page : [Index, Module(Str), Nested]

	page : { page : Page, source : Str, current_name : Str, display_name : Str } -> Str
	page = |{ page: location, source, current_name, display_name }| {
		plain = strip_empty_module_types(source)
		replacement = { current: current_name, display: escape_html(display_name) }
		renamed = rename_title(rename_headings(plain, replacement), replacement)
		match location {
			Nested => renamed
			Index => strip_private_links(renamed)
			Module(module_name) => strip_private_links(strip_private_entries(renamed, module_name))
		}
	}
}

# Python's str.splitlines handles these separators in addition to LF.
doc_lines : Str -> List(Str)
doc_lines = |source| {
	text = Str.replace_each(source, "\r\n", "\n")
	separators = ["\r", "\u(B)", "\u(C)", "\u(1C)", "\u(1D)", "\u(1E)", "\u(85)", "\u(2028)", "\u(2029)"]
	separators.fold(text, |current, separator| Str.replace_each(current, separator, "\n")).split_on("\n")
}

module_header : Str -> Str
module_header = |source| {
	var $header = []
	for line in doc_lines(source) {
		stripped = ApiDocsHtml.trim(line)
		if stripped.starts_with("##") {
			$header = $header.append(stripped.drop_prefix("##").drop_prefix(" "))
		} else if !stripped.is_empty() {
			break
		}
	}
	ApiDocsHtml.trim(Str.join_with($header, "\n"))
}

render_doc : Str -> Str
render_doc = |text| {
	var $blocks = []
	var $paragraph = []
	var $fence = Outside
	for line in doc_lines(text) {
		trimmed = ApiDocsHtml.trim(line)
		match ($fence, trimmed.starts_with("```")) {
			(Outside, True) => {
				$blocks = flush_paragraph($blocks, $paragraph)
				$paragraph = []
				$fence = Fenced([])
			}
			(Fenced(lines), True) => {
				code = escape_html(Str.join_with(lines, "\n"))
				$blocks = $blocks.append("                <pre><code>${code}</code></pre>")
				$fence = Outside
			}
			(Fenced(lines), False) => {
				$fence = Fenced(lines.append(line))
			}
			(Outside, False) =>
				if trimmed.is_empty() {
					$blocks = flush_paragraph($blocks, $paragraph)
					$paragraph = []
				} else {
					$paragraph = $paragraph.append(trimmed)
				}
		}
	}
	Str.join_with(flush_paragraph($blocks, $paragraph), "\n")
}

flush_paragraph : List(Str), List(Str) -> List(Str)
flush_paragraph = |blocks, lines| {
	if lines.is_empty() {
		return blocks
	}
	text = Str.join_with(lines, " ")
	var $parts = []
	var $code = False
	for part in text.split_on("`") {
		escaped = escape_html(part)
		$parts = $parts.append(if ($code) "<code>${escaped}</code>" else escaped)
		$code = !$code
	}
	body = Str.join_with($parts, "")
	blocks.append("                <p>${body}</p>")
}

escape_html : Str -> Str
escape_html = |text|
	text.replace_each("&", "&amp;").replace_each("<", "&lt;").replace_each(">", "&gt;").replace_each("\"", "&quot;").replace_each("'", "&#x27;")

heading_opener = "<h1 class=\"pkg-full-name\"><a href=\""

heading_end = "</a></h1>"

read_heading : Str -> Try({ target : Str, name : Str, tail : Str }, [MalformedHeading])
read_heading = |suffix| {
	href = suffix.split_first("\"") ? |_| MalformedHeading
	if !href.after.starts_with(">") {
		return Err(MalformedHeading)
	}
	title = href.after.drop_prefix(">").split_first("<") ? |_| MalformedHeading
	if !title.after.starts_with("/a></h1>") {
		return Err(MalformedHeading)
	}
	Ok({ target: href.before, name: title.before, tail: title.after.drop_prefix("/a></h1>") })
}

find_name : Str -> Try(Str, [MissingSiteName])
find_name = |source| {
	candidate = source.split_first(heading_opener) ? |_| MissingSiteName
	match read_heading(candidate.after) {
		Ok(heading) => Ok(heading.name)
		Err(MalformedHeading) => find_name(candidate.after)
	}
}

Name : { current : Str, display : Str }

rename_headings : Str, Name -> Str
rename_headings = |source, names| {
	var $pieces = []
	var $rest = source
	while True {
		candidate = match $rest.split_first(heading_opener) {
			Ok(split) => split
			Err(_) => return Str.join_with($pieces.append($rest), "")
		}
		$pieces = $pieces.append(candidate.before).append(heading_opener)
		match read_heading(candidate.after) {
			Ok({ target, name, tail }) => {
				title = if (name == names.current) names.display else name
				$pieces = $pieces.append("${target}\">${title}${heading_end}")
				$rest = tail
			}
			Err(MalformedHeading) => {
				$rest = candidate.after
			}
		}
	}
}

rename_title : Str, Name -> Str
rename_title = |source, names|
	match source.split_first("<title>${names.current} Docs</title>") {
		Ok({ before, after }) => "${before}<title>${names.display} Docs</title>${after}"
		Err(_) => source
	}

strip_empty_module_types : Str -> Str
strip_empty_module_types = |source| {
	empty_type = "<pre class=\"entry-type-def\"><code class=\"entry-type-def-code\">:= []</code></pre>"
	remove_matches(source, empty_type, |suffix| Ok(suffix))
}

strip_private_entries : Str, Str -> Str
strip_private_entries = |source, module_name| {
	private = ApiDocsVisibility.private_entries.keep_if(|id| id.starts_with("${module_name}."))
	if private.is_empty() {
		return source
	}
	remove_matches(
		source,
		"<article class=\"entry",
		|suffix| {
			entry = ApiDocsHtml.entry_after_opener(suffix) ? |_| NoMatch
			if !private.contains(entry.id) {
				return Err(NoMatch)
			}
			block = entry.body.split_first("</article>") ? |_| NoMatch
			Ok(block.after)
		},
	)
}

strip_private_links : Str -> Str
strip_private_links = |source| {
	links = ApiDocsVisibility.private_entries.map(
		|id| {
			parts = id.split_first(".") ?? crash "ApiDocsPolish: private entry lacks module name"
			"href=\"${parts.before}/#${id}\""
		},
	)
	relative_links = links.map(|link| link.replace_each("href=\"", "href=\"../"))
	removed = links.concat(relative_links)
	remove_matches(
		source,
		"<li",
		|suffix| {
			item = suffix.split_first(">") ? |_| NoMatch
			child = ApiDocsHtml.trim_start(item.after)
			if !child.starts_with("<a") {
				return Err(NoMatch)
			}
			anchor = child.split_first(">") ? |_| NoMatch
			if !removed.any(|href| anchor.before.contains(href)) {
				return Err(NoMatch)
			}
			block = anchor.after.split_first("</li>") ? |_| NoMatch
			Ok(block.after)
		},
	)
}

# Search for the next compiler-shaped block. As with the established
# substitutions, whitespace immediately before a removed block goes with it.
remove_matches : Str, Str, (Str -> Try(Str, [NoMatch])) -> Str
remove_matches = |source, opener, after_removed| {
	var $pieces = []
	var $rest = source
	while True {
		candidate = match $rest.split_first(opener) {
			Ok(split) => split
			Err(_) => return Str.join_with($pieces.append($rest), "")
		}
		match after_removed(candidate.after) {
			Ok(after) => {
				$pieces = $pieces.append(ApiDocsHtml.trim_end(candidate.before))
				$rest = after
			}
			Err(NoMatch) => {
				$pieces = $pieces.append(candidate.before).append(opener)
				$rest = candidate.after
			}
		}
	}
}

## Read the platform's first doc block and preserve indentation in a fence.
expect module_header("\n  ## First.\r\n##\r\n## ```roc\n##    n = 1\n## ```\nplatform {}\n## Later.") == "First.\n\n```roc\n   n = 1\n```"

## A header paragraph escapes HTML and renders inline code before its next fence.
expect render_doc(" `x < 2` & 'yes'\nsecond line\n\n```roc\nn = \"\">\"\n```\n\n```\nomit this unfinished fence") == "                <p><code>x &lt; 2</code> &amp; &#x27;yes&#x27; second line</p>\n                <pre><code>n = &quot;&quot;&gt;&quot;</code></pre>"

## Rename only the current package heading and the first matching title.
expect {
	source = "<title>main Docs</title><h1 class=\"pkg-full-name\"><a href=\"../\">main</a></h1><h1 class=\"pkg-full-name\"><a href=\"../\">other</a></h1><title>main Docs</title>"
	names = { current: "main", display: "roc-ray" }
	ApiDocsPolish.site_name(source) == Ok("main")
		and rename_title(rename_headings(source, names), names) == "<title>roc-ray Docs</title><h1 class=\"pkg-full-name\"><a href=\"../\">roc-ray</a></h1><h1 class=\"pkg-full-name\"><a href=\"../\">other</a></h1><title>main Docs</title>"
}

## Keep the enclosing nominal, public receiver and their sidebar entries.
expect {
	source = "<article class=\"entry nominal\" id=\"Draw.Frame\"> \n<article class=\"entry method\" id=\"Draw.Frame.from_host\">private</article>\n<article class=\"entry method\" id=\"Draw.Frame.draw!\">public</article></article>"
	sidebar = "<ul> \n<li class=\"item\"><a href=\"../Draw/#Draw.Frame.from_host\">private</a></li>\n<li><a href=\"Draw/#Draw.Frame.draw!\">public</a></li></ul>"
	strip_private_entries(source, "Draw") == "<article class=\"entry nominal\" id=\"Draw.Frame\">\n<article class=\"entry method\" id=\"Draw.Frame.draw!\">public</article></article>"
		and strip_private_links(sidebar) == "<ul>\n<li><a href=\"Draw/#Draw.Frame.draw!\">public</a></li></ul>"
}

## Only the compiler's empty type definition is suppressed.
expect strip_empty_module_types("Title \u(A0)\n <pre class=\"entry-type-def\"><code class=\"entry-type-def-code\">:= []</code></pre>\n<pre>:= []</pre>") == "Title\n<pre>:= []</pre>"
