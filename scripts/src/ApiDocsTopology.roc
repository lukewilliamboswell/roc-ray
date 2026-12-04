import ApiDocsEntities
import ApiDocsHtml

## Data checks for the API site's exposed pages and relative links.
##
##     roc-stable test scripts/src/ApiDocsTopology.roc
ApiDocsTopology := [].{
	Link : { raw : Str, target : Str }

	## Read the first exposes list or a package declaration at line start.
	exposed_modules : Str -> Try(List(Str), [MissingExposes])
	exposed_modules = |source| scan_exposed("\n${source}")

	## Preserve header order, including repeated declarations.
	modules : { label : Str, index_present : Bool, declared : List(Str), present : List(Str) } -> List(Str)
	modules = |{ label, index_present, declared, present }| {
		pages = declared.keep_if(|name| !present.contains(name)).map(|name| "${label}: no page for exposed module ${name}")
		if index_present {
			pages
		} else {
			pages.prepend("${label}: missing index.html")
		}
	}

	## Keep the encoded attribute for diagnostics and the decoded path for
	## lookup. Ignore fragments, query strings, and the same absolute links
	## the Python checker ignores.
	local_links : ApiDocsEntities.Decoder, Str -> List(Link)
	local_links = |decoder, source| collect_links(decoder, source, [])
}

scan_exposed : Str -> Try(List(Str), [MissingExposes])
scan_exposed = |source| {
	matches = (Str.split_first(source, "exposes"), Str.split_first(source, "\npackage"))
	suffix =
		match matches {
			(Ok(exposed), Ok(packaged)) =>
				if exposed.before.count_utf8_bytes() < packaged.before.count_utf8_bytes() {
					exposed.after
				} else {
					packaged.after
				}
			(Ok(exposed), Err(_)) => exposed.after
			(Err(_), Ok(packaged)) => packaged.after
			(Err(_), Err(_)) => return Err(MissingExposes)
		}
	remainder = ApiDocsHtml.trim_start(suffix)
	if remainder.starts_with("[") {
		match Str.split_first(remainder.drop_prefix("["), "]") {
			Ok(list) => Ok(list.before.split_on(",").map(ApiDocsHtml.trim).keep_if(|name| !name.is_empty()))
			Err(_) => scan_exposed(suffix)
		}
	} else {
		scan_exposed(suffix)
	}
}

collect_links : ApiDocsEntities.Decoder, Str, List(ApiDocsTopology.Link) -> List(ApiDocsTopology.Link)
collect_links = |decoder, source, collected|
	match Str.split_first(source, "<a href=\"") {
		Err(_) => collected
		Ok(opened) =>
			match Str.split_first(opened.after, "\"") {
				Err(_) => collected
				Ok(closed) => {
					raw = closed.before
					decoded = ApiDocsEntities.decode(decoder, raw)
					target = before_separator(before_separator(decoded, "#"), "?")
					next =
						if target.is_empty() or is_absolute(target) {
							collected
						} else {
							collected.append({ raw, target })
						}
					collect_links(decoder, closed.after, next)
				}
			}
	}

before_separator : Str, Str -> Str
before_separator = |text, separator|
	match Str.split_first(text, separator) {
		Ok(found) => found.before
		Err(_) => text
	}

is_absolute : Str -> Bool
is_absolute = |text| ["http:", "https:", "mailto:", "/"].any(|prefix| text.starts_with(prefix))

## Preserve the first matching header, order and repetition.
expect ApiDocsTopology.exposed_modules("platform \"\"\n\texposes \n  [Alpha, \n Beta,, Alpha]\npackage [Later]") == Ok(["Alpha", "Beta", "Alpha"])

## Package declarations must begin a line.
expect ApiDocsTopology.exposed_modules("  package [Ignored]\npackage [First]\nexposes [Later]") == Ok(["First"])

## Accept Python's whitespace around exposed module names.
expect ApiDocsTopology.exposed_modules("exposes\u(1C)[\u(85)Alpha\u(2009), Beta ]") == Ok(["Alpha", "Beta"])

## A marker without brackets is not an exposes declaration.
expect ApiDocsTopology.exposed_modules("package Earlier\nexposes missing brackets") == Err(MissingExposes)

## Index and exposed-page errors follow the order of the header.
expect ApiDocsTopology.modules({ label: "platform", index_present: False, declared: ["Missing", "Present", "Missing"], present: ["Present"] }) == [
	"platform: missing index.html",
	"platform: no page for exposed module Missing",
	"platform: no page for exposed module Missing",
]

## Link diagnostics retain the raw spelling while lookup uses decoded text.
expect ApiDocsTopology.local_links(
	ApiDocsEntities.decoder({}),
	"<a href=\"../Caf&eacute;&sol;index.html&#35;topic\">one</a><a href=\"notes&amp;draft.html?x=1#intro\">two</a>",
) == [
	{ raw: "../Caf&eacute;&sol;index.html&#35;topic", target: "../Café/index.html" },
	{ raw: "notes&amp;draft.html?x=1#intro", target: "notes&draft.html" },
]

## Ignore only the same external and empty links as the existing checker.
expect ApiDocsTopology.local_links(
	ApiDocsEntities.decoder({}),
	"<a href=\"\"><a href=\"#only\"><a href=\"?only\"><a href=\"https&colon;//example.com\"><a href=\"//example.com\"><a href=\"/root\"><a href=\"mailto:a\"><a href=\"HTTPS://example.com\"><a class=\"ignored\" href=\"elsewhere\">",
) == [{ raw: "HTTPS://example.com", target: "HTTPS://example.com" }]
