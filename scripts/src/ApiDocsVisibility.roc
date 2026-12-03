## Check private names in the HTML emitted by `roc docs`.
##
## This is the visibility portion of `scripts/build_docs.py`. The caller
## supplies the App page and all of the platform's pages, including its index.
## It returns the existing diagnostics in their reporting order.
##
## Run the fixture tests from the repository root.
##
##     roc-stable test scripts/src/ApiDocsVisibility.roc
ApiDocsVisibility := [].{
	check : { app_page : Str, platform_pages : List(Str) } -> List(Str)
	check = |{ app_page, platform_pages }| {
		app_blocks = entry_bodies(app_page).concat(module_bodies(app_page, []))
		platform_html = Str.join_with(platform_pages, "")
		boundary = internal_types
			.keep_if(|term| app_blocks.any(|body| body.contains(term)))
			.map(|term| "App: private boundary term leaked into docs: ${term}")
		adapters = private_entries
			.keep_if(|term| platform_html.contains(term))
			.map(|term| "platform: private adapter entry leaked into docs: ${term}")
		boundary.concat(adapters)
	}
}

internal_types : List(Str)
internal_types = [
	"SubmittedRequest",
	"RawResponse",
	"PendingResponse",
	"RawCaptureStatus",
	"AppHost",
	"AppTransport",
	"CommandApply",
	# The current checker reports this name twice. Preserve its diagnostic
	# sequence during the port.
	"AppTransport",
]

private_entries : List(Str)
private_entries = [
	"Assets.Store.for_host",
	"Draw.Frame.from_host",
	"Draw.Font.from_host!",
	"Draw.Font.for_host",
	"Draw.RenderTexture.for_host",
	"Keys.exit_key_code",
	"Mouse.cursor_code",
	"Mouse.cursor_mode_code",
	"Sqlite.Row.integer",
]

entry_opener = "<article class=\"entry"

module_opener = "<div class=\"module-doc\">"

# A receiver article is nested inside its nominal. An entry's text runs to
# the next matching entry opener, even when the enclosing article has not
# closed. A malformed opener inside an entry remains part of its body.
entry_bodies : Str -> List(Str)
entry_bodies = |source| {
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
						$current = Inside("${previous}${entry_opener}${suffix}")
					}
				}
		}
	}
	match $current {
		Outside => $bodies
		Inside(body) => $bodies.append(body)
	}
}

entry_body : Str -> Try(Str, [InvalidEntry])
entry_body = |suffix| {
	class = Str.split_first(suffix, "\"") ? |_| InvalidEntry
	if !class.after.starts_with(" id=\"") {
		return Err(InvalidEntry)
	}
	id = Str.split_first(class.after.drop_prefix(" id=\""), "\"") ? |_| InvalidEntry
	if id.before.is_empty() or !id.after.starts_with(">") {
		Err(InvalidEntry)
	} else {
		Ok(id.after.drop_prefix(">"))
	}
}

module_bodies : Str, List(Str) -> List(Str)
module_bodies = |source, bodies|
	match Str.split_first(source, module_opener) {
		Err(_) => bodies
		Ok(opened) =>
			match Str.split_first(opened.after, "</div>") {
				Err(_) => bodies
				Ok(closed) => module_bodies(closed.after, bodies.append(closed.before))
			}
	}

## App chrome and valid entry IDs lie outside the entry bodies.
expect ApiDocsVisibility.check({
	app_page: "<nav>AppHost</nav><article class=\"entry nominal\" id=\"App.RawResponse\"><p>Public prose.</p></article>",
	platform_pages: ["<a href=\"./App/#App.Input\">Input</a>"],
}) == []

## A module header is checked even when its page has no entries.
expect ApiDocsVisibility.check({
	app_page: "<div class=\"module-doc\"><p>RawCaptureStatus</p></div>",
	platform_pages: [],
}) == ["App: private boundary term leaked into docs: RawCaptureStatus"]

## A nested receiver's documentation is checked within the parent article.
expect ApiDocsVisibility.check({
	app_page: "<article class=\"entry nominal\" id=\"App.Input\"><article class=\"entry method\" id=\"App.Input.read\"><p>RawResponse</p></article></article>",
	platform_pages: [],
}) == ["App: private boundary term leaked into docs: RawResponse"]

## A malformed opener inside an entry leaves its text visible to the checker.
expect ApiDocsVisibility.check({
	app_page: "<article class=\"entry\" id=\"App.Input\"><article class=\"entry\" data-term=\"CommandApply\">",
	platform_pages: [],
}) == ["App: private boundary term leaked into docs: CommandApply"]

## An omitted module close and an empty entry ID do not start doc blocks.
expect ApiDocsVisibility.check({
	app_page: "<div class=\"module-doc\">AppHost<article class=\"entry\" id=\"\">CommandApply",
	platform_pages: [],
}) == []

## Boundary diagnostics retain policy order and the existing repeated report.
expect ApiDocsVisibility.check({
	app_page: "<div class=\"module-doc\">AppTransport CommandApply AppHost PendingResponse RawCaptureStatus RawResponse SubmittedRequest</div>",
	platform_pages: [],
}) == [
	"App: private boundary term leaked into docs: SubmittedRequest",
	"App: private boundary term leaked into docs: RawResponse",
	"App: private boundary term leaked into docs: PendingResponse",
	"App: private boundary term leaked into docs: RawCaptureStatus",
	"App: private boundary term leaked into docs: AppHost",
	"App: private boundary term leaked into docs: AppTransport",
	"App: private boundary term leaked into docs: CommandApply",
	"App: private boundary term leaked into docs: AppTransport",
]

## Private entries include sidebar links, and follow boundary diagnostics.
expect ApiDocsVisibility.check({
	app_page: "<div class=\"module-doc\">SubmittedRequest</div>",
	platform_pages: [
		"<a href=\"Draw/#Draw.Frame.from_host\">Frame.from_host</a>",
		"<a href=\"Assets/#Assets.Store.for_host\">Store.for_host</a>",
		"Draw.Font.from_host! Draw.Font.for_host Draw.RenderTexture.for_host Keys.exit_key_code",
		"Mouse.cursor_code Mouse.cursor_mode_code Sqlite.Row.integer",
	],
}) == [
	"App: private boundary term leaked into docs: SubmittedRequest",
	"platform: private adapter entry leaked into docs: Assets.Store.for_host",
	"platform: private adapter entry leaked into docs: Draw.Frame.from_host",
	"platform: private adapter entry leaked into docs: Draw.Font.from_host!",
	"platform: private adapter entry leaked into docs: Draw.Font.for_host",
	"platform: private adapter entry leaked into docs: Draw.RenderTexture.for_host",
	"platform: private adapter entry leaked into docs: Keys.exit_key_code",
	"platform: private adapter entry leaked into docs: Mouse.cursor_code",
	"platform: private adapter entry leaked into docs: Mouse.cursor_mode_code",
	"platform: private adapter entry leaked into docs: Sqlite.Row.integer",
]

## The platform scan preserves the current checker's concatenation of pages.
expect ApiDocsVisibility.check({
	app_page: "",
	platform_pages: ["Sqlite.Row.", "integer"],
}) == ["platform: private adapter entry leaked into docs: Sqlite.Row.integer"]
