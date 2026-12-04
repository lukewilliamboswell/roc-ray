import ApiDocsEntities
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
		decoder = ApiDocsEntities.decoder({})
		var $problems = []
		for page in pages {
			for entry in ApiDocsHtml.entries(page.source) {
				if entry.id.ends_with("!") and !has_phase_sentence(decoder, entry) {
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

has_phase_sentence : ApiDocsEntities.Decoder, ApiDocsHtml.Entry -> Bool
has_phase_sentence = |decoder, entry|
	match ApiDocsHtml.entry_doc(entry) {
		Err(_) => False
		Ok(doc) => {
			text = ApiDocsHtml.doc_text(decoder, doc)
			accepted_phase_sentences.any(|sentence| text.contains(sentence))
		}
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
expect {
	decoder = ApiDocsEntities.decoder({})
	[
		ApiDocsHtml.doc_text(decoder, "Leg&#xFFFF;al in&#x85; <code>render!</code> only."),
		ApiDocsHtml.doc_text(decoder, "Legal\u(85)in"),
	] == ["Legal in… `render!` only.", "Legal in"]
}
