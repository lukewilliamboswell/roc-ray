## Inventory all external archive references before dead stripping. An
## undefined record is a linkage observation, not evidence of API ownership.
MacosArchiveAudit := [].{
	Reference : { archive : U64, member : Str }
	Symbol : { name : Str, references : List(Reference) }
	Archive : {
		name : Str,
		sha256 : Str,
		symbol_records_by_kind : Dict(Str, U64),
		defined_symbol_count : U64,
		referenced_symbol_count : U64,
		reader_diagnostics : List(Str),
	}
	Inspection : { record : Archive, references : Dict(Str, Set(Str)), definitions : Set(Str) }
	Report : {
		schema_version : U64,
		reader_version : Str,
		archives : List(Archive),
		scope : Str,
		limitations : Str,
		external_symbol_count : U64,
		external_symbols : List(Symbol),
	}
	Classification : {
		catalogued_system_interfaces : U64,
		application_callbacks : List(Str),
		objc_selector_stubs_resolved_via_objc_msgSend : List(Str),
		uncovered_external_symbols : List(Str),
	}

	archive_names : List(Str)
	archive_names = ["libhost.a", "libraylib.a", "libmsf_gif.a", "libvpx.a", "libsqlite3.a"]

	## Parse the POSIX records emitted by llvm-nm for the complete archive.
	inspect : { path : Str, name : Str, sha256 : Str, stdout : Str, stderr : Str } -> Try(Inspection, Str)
	inspect = |{ path, name, sha256, stdout, stderr }| {
		var $references = Dict.empty()
		var $definitions = Set.empty()
		var $kinds = Dict.empty()
		for line in lines(stdout) {
			{ member, symbol, kind } = parse_line(line, path)?
			count = $kinds.get(kind) ?? 0
			$kinds = $kinds.insert(kind, count + 1)
			match kind {
				"U" | "w" | "v" => {
					members = $references.get(symbol) ?? Set.empty()
					$references = $references.insert(symbol, members.insert(member))
				}
				"A" | "B" | "C" | "D" | "G" | "I" | "R" | "S" | "T" | "V" | "W" => {
					$definitions = $definitions.insert(symbol)
				}
				_ => return Err("unclassified llvm-nm symbol kind ${kind}: ${symbol}")
			}
		}
		Ok({
			references: $references,
			definitions: $definitions,
			record: {
				name,
				sha256,
				symbol_records_by_kind: $kinds,
				defined_symbol_count: $definitions.len(),
				referenced_symbol_count: $references.len(),
				reader_diagnostics: lines(stderr),
			},
		})
	}

	## Resolve references against definitions from any member of any input archive.
	report : Str, List(Inspection) -> Report
	report = |version, inspected| {
		var $references = Dict.empty()
		var $definitions = Set.empty()
		var $index = 0
		for archive in inspected {
			for symbol in archive.definitions.iter() {
				$definitions = $definitions.insert(symbol)
			}
			for (name, member_set) in archive.references.to_list() {
				prior = $references.get(name) ?? []
				references = ordered(member_set).map(|member| { archive: $index, member })
				$references = $references.insert(name, prior.concat(references))
			}
			$index = $index + 1
		}
		external = $references.to_list()
			.keep_if(|(name, _)| !$definitions.contains(name))
			.sort_with(|(left, _), (right, _)| by_text(left, right))
			.map(|(name, references)| { name, references })
		{
			schema_version: 1,
			reader_version: version,
			archives: inspected.map(|item| item.record),
			scope: "All external archive references minus definitions in supplied archives, before dead stripping.",
			limitations: "Does not establish ownership, weak-import behavior, final reachability, or provenance.",
			external_symbol_count: external.len(),
			external_symbols: external,
		}
	}

	## Account for host callbacks, reviewed symbols and Objective-C selector stubs.
	classify : List(Symbol), Set(Str) -> Try(Classification, Str)
	classify = |symbols, catalog| {
		external = symbols.fold(Set.empty(), |known, item| known.insert(item.name))
		callbacks = application_callbacks.keep_if(|name| external.contains(name))
		missing = application_callbacks.keep_if(|name| !external.contains(name))
		callback_exports = application_callbacks.keep_if(|name| catalog.contains(name))
		external_names = ordered(external)
		selector_stubs = external_names.keep_if(is_selector_stub)
		if !selector_stubs.is_empty() and !catalog.contains("_objc_msgSend") {
			return Err("Objective-C selector stubs require _objc_msgSend in the reviewed catalog")
		}
		uncovered = external_names.keep_if(|name| !catalog.contains(name) and !application_callbacks.contains(name) and !is_selector_stub(name))
		if !missing.is_empty() or !callback_exports.is_empty() or !uncovered.is_empty() {
			return Err(
				"{\"callbacks_in_system_catalog\": ${json_names(callback_exports)}, \"missing_application_callbacks\": ${json_names(missing)}, \"uncovered_external_symbols\": ${json_names(uncovered)}}",
			)
		}
		Ok({
			catalogued_system_interfaces: external_names.count_if(|name| catalog.contains(name)),
			application_callbacks: callbacks,
			objc_selector_stubs_resolved_via_objc_msgSend: selector_stubs,
			uncovered_external_symbols: [],
		})
	}
}

application_callbacks : List(Str)
application_callbacks = [
	"_app_config_for_host",
	"_drop_model_for_host",
	"_init_for_host",
	"_render_for_host",
	"_run_task_for_host",
	"_update_for_host",
]

is_selector_stub : Str -> Bool
is_selector_stub = |name| name.starts_with("_objc_msgSend$")

json_names : List(Str) -> Str
json_names = |names| "[${Str.join_with(names.map(Json.to_str), ", ")}]"

lines : Str -> List(Str)
lines = |text| {
	normalized = text.replace_each("\r\n", "\n")
	items = extra_line_separators.fold(normalized, |content, separator| content.replace_each(separator, "\n")).split_on("\n")
	if (items.last() == Ok("")) items.take_first(items.len() - 1) else items
}

extra_line_separators : List(Str)
extra_line_separators = ["\r", "\u(b)", "\u(c)", "\u(1c)", "\u(1d)", "\u(1e)", "\u(85)", "\u(2028)", "\u(2029)"]

symbol_whitespace : List(Str)
symbol_whitespace = extra_line_separators.concat([
	" ",
	"\t",
	"\n",
	"\u(1f)",
	"\u(a0)",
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
	"\u(200a)",
	"\u(202f)",
	"\u(205f)",
	"\u(3000)",
])

parse_line : Str, Str -> Try({ member : Str, symbol : Str, kind : Str }, Str)
parse_line = |line, archive| {
	unknown = "unrecognized llvm-nm record: ${line}"
	prefix = "${archive}["
	if !line.starts_with(prefix) {
		return Err(unknown)
	}
	fields = line.drop_prefix(prefix).split_last("]: ") ? |_| unknown
	if fields.before.is_empty() {
		return Err(unknown)
	}
	match fields.after.split_on(" ") {
		[symbol, kind, address, size]
		if !symbol.is_empty() and !symbol_whitespace.any(|space| symbol.contains(space))
			and valid_kind(kind) and (hex(address) or (!address.is_empty() and address.to_utf8().all(|byte| byte == '-')))
			and hex(size) =>
			Ok({ member: fields.before, symbol, kind })
		_ => Err(unknown)
	}
}

valid_kind : Str -> Bool
valid_kind = |kind|
	match kind.to_utf8() {
		[byte] => byte == '?' or (byte >= 'A' and byte <= 'Z') or (byte >= 'a' and byte <= 'z')
		_ => False
	}

hex : Str -> Bool
hex = |value|
	!value.is_empty() and value.to_utf8().all(|byte| (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f') or (byte >= 'A' and byte <= 'F'))

ordered : Set(Str) -> List(Str)
ordered = |names| List.from_iter(names.iter()).sort_with(by_text)

by_text : Str, Str -> [Before, Same, After]
by_text = |left, right| by_bytes(left.to_utf8(), right.to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as rest_left], [y, .. as rest_right]) => if (x < y) Before else if (x > y) After else by_bytes(rest_left, rest_right)
	}

## A valid record keeps its archive member and the letter denoting symbol strength.
expect {
	result = MacosArchiveAudit.inspect({
		path: "host.a",
		name: "host.a",
		sha256: "",
		stdout: "host.a[first.o]: _external U 0 0\nhost.a[second.o]: _optional w 0 0\nhost.a[first.o]: _provided T 0 0\n",
		stderr: "first warning\n\nlast warning\n",
	})?
	{
		external: result.references.get("_external"),
		optional: result.references.get("_optional"),
		provided: ordered(result.definitions),
		count: result.record.symbol_records_by_kind.to_list().len(),
		diagnostics: result.record.reader_diagnostics,
	} == {
		external: Ok(Set.empty().insert("first.o")),
		optional: Ok(Set.empty().insert("second.o")),
		provided: ["_provided"],
		count: 3,
		diagnostics: ["first warning", "", "last warning"],
	}
}

## Malformed and unclassified records retain their distinct diagnostics.
expect {
	malformed = parse_line("unexpected heading", "host.a")
	unclassified = MacosArchiveAudit.inspect({
		path: "host.a",
		name: "host.a",
		sha256: "",
		stdout: "host.a[member.o]: _query ? -- 0",
		stderr: "",
	})
	malformed == Err("unrecognized llvm-nm record: unexpected heading")
		and unclassified == Err("unclassified llvm-nm symbol kind ?: _query")
}

## A reviewed dispatch symbol covers selector stubs alongside all application callbacks.
expect {
	names = application_callbacks.concat(["_system_api", "_objc_msgSend$setTitle:"])
	symbols = names.map(|name| { name, references: [] })
	result = MacosArchiveAudit.classify(symbols, Set.empty().insert("_system_api").insert("_objc_msgSend"))?
	result.application_callbacks == application_callbacks
		and result.objc_selector_stubs_resolved_via_objc_msgSend == ["_objc_msgSend$setTitle:"]
		and result.catalogued_system_interfaces == 1
}

## An unreviewed external remains in the closure failure report.
expect {
	symbols = application_callbacks.append("_surprise").map(|name| { name, references: [] })
	MacosArchiveAudit.classify(symbols, Set.empty())
		== Err("{\"callbacks_in_system_catalog\": [], \"missing_application_callbacks\": [], \"uncovered_external_symbols\": [\"_surprise\"]}")
}

## Objective-C block descriptors may put a non-whitespace control byte in a symbol.
expect parse_line("host.a[glfw.o]: ___block_descriptor_\u(1)event S 2d2b0 0", "host.a")
	== Ok({ member: "glfw.o", kind: "S", symbol: "___block_descriptor_\u(1)event" })

## The report keeps member references ordered by archive and then by member.
expect {
	first = MacosArchiveAudit.inspect({
		path: "host.a",
		name: "host.a",
		sha256: "",
		stdout: "host.a[z.o]: _system U 0 0\nhost.a[a.o]: _system U 0 0\nhost.a[a.o]: _local U 0 0",
		stderr: "",
	})?
	second = MacosArchiveAudit.inspect({
		path: "raylib.a",
		name: "raylib.a",
		sha256: "",
		stdout: "raylib.a[b.o]: _system w 0 0\nraylib.a[c.o]: _local T 0 0",
		stderr: "",
	})?
	MacosArchiveAudit.report("tool version", [first, second]).external_symbols
		== [{ name: "_system", references: [{ archive: 0, member: "a.o" }, { archive: 0, member: "z.o" }, { archive: 1, member: "b.o" }] }]
}
