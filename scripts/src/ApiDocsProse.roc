import ApiDocsContracts
import ApiDocsEntities
import ApiDocsHtml
import ApiDocsRepr

## Check the rendered API prose for source that would display literally.
##
##     roc-stable test scripts/src/ApiDocsProse.roc
ApiDocsProse := [].{
	check : List(ApiDocsContracts.Page) -> List(Str)
	check = |pages| {
		decoder = ApiDocsEntities.decoder({})
		nonprinting = ApiDocsRepr.nonprinting({})
		var $problems = []
		for page in pages {
			for entry in ApiDocsHtml.entries(page.source) {
				for body in ApiDocsHtml.entry_docs(entry) {
					$problems = $problems.concat(check_block({ decoder, nonprinting, location: "${page.module_name}: ${entry.id}", body }))
				}
			}
			for body in ApiDocsHtml.module_docs(page.source) {
				$problems = $problems.concat(check_block({ decoder, nonprinting, location: "${page.module_name}: module header", body }))
			}
		}
		$problems
	}
}

check_block : { decoder : ApiDocsEntities.Decoder, nonprinting : ApiDocsRepr.Nonprinting, location : Str, body : Str } -> List(Str)
check_block = |{ decoder, nonprinting, location, body }| {
	var $problems = []
	for paragraph in ApiDocsHtml.paragraphs(body) {
		text = ApiDocsHtml.doc_text(decoder, paragraph)
		bytes = text.to_utf8()
		if is_unfenced(bytes) {
			excerpt = ApiDocsRepr.prefix(nonprinting, { text, limit: 60 })
			$problems = $problems.append("${location} has a paragraph that reads as unfenced code: ${excerpt}")
		}
		match bytes {
			[42, ..] | [45, ..] | [35, ..] => {
				start = ApiDocsRepr.prefix(nonprinting, { text, limit: 1 })
				excerpt = ApiDocsRepr.prefix(nonprinting, { text, limit: 60 })
				$problems = $problems.append("${location} has a paragraph starting with ${start}, which renders literally: ${excerpt}")
			}
			_ => {}
		}
	}
	$problems
}

# Equivalent to the current anchored pattern. Whitespace was normalized
# before checking, so the only separator is an ordinary space.
is_unfenced : List(U8) -> Bool
is_unfenced = |bytes|
	match bytes {
		[first, .. as rest] if (first >= 97 and first <= 122) or first == 95 => {
			after_name = drop_name(rest)
			after_suffix = match after_name {
				[33, .. as remainder] | [63, .. as remainder] => remainder
				_ => after_name
			}
			match drop_spaces(after_suffix) {
				[40, ..] => True
				[61, next, ..] => next != 61
				_ => False
			}
		}
		_ => False
	}

drop_name : List(U8) -> List(U8)
drop_name = |bytes|
	match bytes {
		[byte, .. as rest] if (byte >= 97 and byte <= 122) or (byte >= 65 and byte <= 90) or (byte >= 48 and byte <= 57) or byte == 95 =>
			drop_name(rest)
		_ => bytes
	}

drop_spaces : List(U8) -> List(U8)
drop_spaces = |bytes|
	match bytes {
		[32, .. as rest] => drop_spaces(rest)
		_ => bytes
	}

## Assignments and calls are detected, unlike equality, a bare equals sign,
## and identifiers that begin with a capital.
expect ["value = 1", "_parse! (input)", "value == 1", "value =", "Parse(input)", "`parse(input)`"].map(|text| is_unfenced(text.to_utf8())) == [True, True, False, False, False, False]

## Report each entry doc block before the module header, in paragraph order.
expect ApiDocsProse.check([
	{
		module_name: "Demo",
		source: "<div class=\"module-doc\"><p># Header</p></div><article class=\"entry\" id=\"Demo.run!\"><div class=\"entry-doc\"><p>bind = value</p><p> &nbsp; - bullet</p></div><div class=\"entry-doc\"><p>second_call!(x)</p></div>",
	},
]) == [
	"Demo: Demo.run! has a paragraph that reads as unfenced code: 'bind = value'",
	"Demo: Demo.run! has a paragraph starting with '-', which renders literally: '- bullet'",
	"Demo: Demo.run! has a paragraph that reads as unfenced code: 'second_call!(x)'",
	"Demo: module header has a paragraph starting with '#', which renders literally: '# Header'",
]

## Render HTML entities, code spans, and whitespace before deciding.
expect ApiDocsProse.check([
	{
		module_name: "Demo",
		source: "<div class=\"module-doc\"><p>&ast;   &quot;it's quoted&quot;</p><p><code>bind = value</code></p><pre>raw = code</pre></div>",
	},
]) == ["Demo: module header has a paragraph starting with '*', which renders literally: '* \"it\\'s quoted\"'"]

## The diagnostic stops after 60 code points, before choosing quote marks.
expect {
	text = Str.join_with(List.repeat("é", 58), "")
	source = "<div class=\"module-doc\"><p>- ${text}' beyond prefix</p></div>"
	ApiDocsProse.check([{ module_name: "Demo", source }]) == [
		"Demo: module header has a paragraph starting with '-', which renders literally: '- ${text}'",
	]
}
