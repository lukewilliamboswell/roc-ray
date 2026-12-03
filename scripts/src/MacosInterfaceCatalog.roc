## Validate the reviewed macOS interface evidence before using its symbol names.
import MacosInterfaces

MacosInterfaceCatalog := [].{
	LibraryInterface : { path : Str, install_name : Str, reexports : List(Str), symbols : List(Str) }

	symbols : Str -> Try(Set(Str), Str)
	symbols = |json| {
		interfaces = read(json)?
		Ok(interfaces.fold(Set.empty(), |found, library| library.symbols.fold(found, |seen, name| seen.insert(name))))
	}

	## Project-authored linker interfaces from the same evidence used by audit.
	read : Str -> Try(List(LibraryInterface), Str)
	read = |json| {
		parsed : Try(Catalog, _)
		parsed = Json.parse(json)
		unsupported = "unsupported macOS interface catalog"
		catalog = parsed ? |_| unsupported
		if !has_fields(catalog, ["schema_version", "target", "selection", "libraries"], [])
			or text(catalog, "target") != MacosInterfaces.target
			or text(catalog, "selection").is_empty()
			or !schema_one(catalog)
			{
				return Err(unsupported)
			}
		libraries = items(catalog, "libraries") ? |_| unsupported
		var $paths = Set.empty()
		var $symbols = Set.empty()
		var $interfaces = []
		for library in libraries {
			path = validate_library(library, $paths)?
			$paths = $paths.insert(path)
			entries = items(library, "symbols") ? |_| "invalid macOS library evidence schema"
			var $names = []
			for entry in entries {
				name = validate_symbol(entry, $symbols)?
				$symbols = $symbols.insert(name)
				$names = $names.append(name)
			}
			reexports = match library.get("reexports") {
				Ok(Strings(list)) => list
				_ => []
			}
			$interfaces = $interfaces.append({ path, install_name: text(library, "install_name"), reexports, symbols: $names })
		}
		if !$paths.contains("usr/lib/libSystem.tbd") {
			return Err("macOS interface catalog requires libSystem")
		}
		Ok($interfaces)
	}
}

Catalog : Dict(Str, Field(Library))

Library : Dict(Str, Field(Symbol))

Symbol : Dict(Str, Field(Source))

Source : Dict(Str, Field(Str))

# Python's schema constrains the names of object fields as well as some value
# types. Decode both while retaining the presence of uninterpreted metadata.
Field(item) := [Text(Str), Number(Dec), Strings(List(Str)), Items(List(item)), Other].{
	parser_for : _
	parser_for = |encoding| |input| {
		parse_text = Str.parser_for(encoding)
		parse_number = Dec.parser_for(encoding)
		parse_strings : _ -> Try({ value : List(Str), rest : _ }, [InvalidJson(Str)])
		parse_strings = List.parser_for(encoding)
		parse_items = List.parser_for(encoding)
		match parse_text(input) {
			Ok({ value, rest }) => return Ok({ value: Text(value), rest })
			Err(_) => {}
		}
		match parse_number(input) {
			Ok({ value, rest }) => return Ok({ value: Number(value), rest })
			Err(_) => {}
		}
		match parse_strings(input) {
			Ok({ value, rest }) => return Ok({ value: Strings(value), rest })
			Err(_) => {}
		}
		match parse_items(input) {
			Ok({ value, rest }) => return Ok({ value: Items(value), rest })
			Err(_) => {}
		}
		rest = encoding.skip_record_field(input)?
		Ok({ value: Other, rest })
	}
}

validate_library : Library, Set(Str) -> Try(Str, Str)
validate_library = |library, seen| {
	if !has_fields(library, ["name", "path", "install_name", "path_sources", "symbols"], ["path_evidence", "load_requirement", "reexports"]) {
		return Err("invalid macOS library evidence schema")
	}
	path = text(library, "path")
	if !relative_tbd(path) or seen.contains(path) {
		return Err("invalid or duplicate macOS interface path")
	}
	if !install_name(text(library, "install_name")) {
		return Err("invalid macOS install name")
	}
	match library.get("path_sources") {
		Ok(Strings(urls)) if !urls.is_empty() and urls.all(https) => {}
		_ => return Err("macOS library requires install-path evidence")
	}
	match library.get("reexports") {
		Err(KeyNotFound) => {}
		Ok(Strings(names)) => {
			unique = names.fold(Set.empty(), |found, name| found.insert(name))
			if unique.len() != names.len() or !names.all(install_name) {
				return Err("invalid macOS reexport")
			}
		}
		_ => return Err("invalid macOS reexport")
	}
	Ok(path)
}

validate_symbol : Symbol, Set(Str) -> Try(Str, Str)
validate_symbol = |entry, seen| {
	schema_error = "invalid macOS symbol evidence schema"
	if !has_fields(entry, ["name", "sources"], []) {
		return Err(schema_error)
	}
	sources = items(entry, "sources") ? |_| schema_error
	name = text(entry, "name")
	if !symbol_name(name) or seen.contains(name) {
		return Err("invalid or duplicate macOS symbol")
	}
	if sources.is_empty() {
		return Err("macOS symbol requires source evidence: ${name}")
	}
	for source in sources {
		validate_source(source, name)?
	}
	if sources.all(
		|source| {
			url = text(source, "url")
			url.contains("github.com/raysan5/") or url.contains("docs.rs/")
		},
	) {
		return Err("macOS symbol has requirement context but no authoritative declaration: ${name}")
	}
	Ok(name)
}

validate_source : Source, Str -> Try({}, Str)
validate_source = |source, name| {
	url = text(source, "url")
	digest = text(source, "response_sha256").to_utf8()
	if !https(url) or digest.len() != 64 or !digest.all(lower_hex) {
		return Err("macOS symbol requires hash-bound HTTPS evidence: ${name}")
	}
	match text(source, "evidence_kind") {
		"exact_C_identifier" => {
			required = ["data_url", "external_id", "title", "documented_modules", "retrieved_at"]
			if (required.all(|key| source.contains(key))) Ok({}) else Err("incomplete documentation evidence: ${name}")
		}
		"exact_function_name_in_manpage_synopsis" => {
			if (source.contains("documented_modules") and source.contains("retrieved_at")) Ok({}) else Err("incomplete manual-page evidence: ${name}")
		}
		"public_open_source_identifier" | "public_open_source_ABI_suffix" => {
			if (!text(source, "identifier").is_empty()) Ok({}) else Err("incomplete open-source evidence: ${name}")
		}
		_ => Err("unsupported macOS evidence kind: ${name}")
	}
}

has_fields : Dict(Str, Field(item)), List(Str), List(Str) -> Bool
has_fields = |object, required, optional|
	required.all(|key| object.contains(key)) and object.to_list().all(|(key, _)| required.contains(key) or optional.contains(key))

text : Dict(Str, Field(item)), Str -> Str
text = |object, field|
	match object.get(field) {
		Ok(Text(value)) => value
		_ => ""
	}

items : Dict(Str, Field(item)), Str -> Try(List(item), [NotAList])
items = |object, field|
	match object.get(field) {
		Ok(Items(value)) => Ok(value)
		Ok(Strings([])) => Ok([])
		_ => Err(NotAList)
	}

schema_one : Catalog -> Bool
schema_one = |catalog|
	match catalog.get("schema_version") {
		Ok(Number(1)) => True
		_ => False
	}

relative_tbd : Str -> Bool
relative_tbd = |name|
	name.ends_with(".tbd") and !name.contains("\\")
		and name.split_on("/").all(|part| part != "" and part != "." and part != "..")
		and name.split_on("/").last() != Ok(".tbd")

install_name : Str -> Bool
install_name = |name| {
	path = if (name.starts_with("/usr/lib/")) name.drop_prefix("/usr/lib/") else name.drop_prefix("/System/Library/Frameworks/")
	path != name and !path.is_empty() and path.to_utf8().all(|byte| alnum(byte) or ['_', '.', '/', '+', '-'].contains(byte))
}

symbol_name : Str -> Bool
symbol_name = |name|
	match name.to_utf8() {
		[head, .. as tail] => {
			(letter(head) or head == '_' or head == '$')
				and tail.all(|byte| alnum(byte) or byte == '_' or byte == '$' or byte == '.')
		}
		[] => False
	}

letter : U8 -> Bool
letter = |byte| (byte >= 'A' and byte <= 'Z') or (byte >= 'a' and byte <= 'z')

alnum : U8 -> Bool
alnum = |byte| letter(byte) or (byte >= '0' and byte <= '9')

lower_hex : U8 -> Bool
lower_hex = |byte| (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f')

https : Str -> Bool
https = |url| url.starts_with("https://")

## The catalog and every library must have their reviewed set of fields.
expect MacosInterfaceCatalog.symbols("{\"schema_version\":1,\"target\":\"x86_64-macos+arm64-macos\",\"selection\":\"tested\",\"libraries\":[],\"extra\":1}")
	== Err("unsupported macOS interface catalog")

## A library without symbols cannot bypass the libSystem requirement.
expect MacosInterfaceCatalog.symbols("{\"schema_version\":1,\"target\":\"x86_64-macos+arm64-macos\",\"selection\":\"tested\",\"libraries\":[]}")
	== Err("macOS interface catalog requires libSystem")
