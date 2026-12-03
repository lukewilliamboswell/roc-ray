package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	}

import cli.Path
import ApiDocsRepr
import ObservatoryMath
import Run

## Validate the finalized capture and issue read-only queries against it.
ObservatoryCapture := [].{
	Error : [Failed(Str)]

	Status : { status : Str, reason : Str }

	Capture : {
		path : Path,
		metadata : Dict(Str, Str),
		tables : Set(Str),
		statuses : Dict(Str, Status),
	}

	open! : Path => Try(Capture, Error)
	open! = |input| {
		path = input.absolute!() ? |PathErr(cause, _)| Failed("cannot open capture read-only: ${cause.to_str()}")
		tables = read!(path, "SELECT name FROM sqlite_master WHERE type='table'", Json.parse)?.map(|row| row.name) |> Set.from_list
		if !tables.contains("metadata") {
			return Err(Failed("missing metadata table"))
		}
		keys = read!(path, "SELECT key,value FROM metadata", Json.parse)?
		metadata = keys.fold(Dict.empty(), |acc, row| acc.insert(row.key, row.value))
		_ = validate_metadata(metadata)?
		health = read!(path, "SELECT writer_failed,output_limited,omitted_events FROM recorder_health WHERE id=1", Json.parse)?
		row = health.first() ? |_| Failed("missing recorder health")
		writer_failed : I64
		writer_failed = row.writer_failed
		limited : I64
		limited = row.output_limited
		omitted : I64
		omitted = row.omitted_events
		if writer_failed != 0 or limited != 0 or omitted != 0 {
			return Err(Failed("capture is incomplete: writer_failed=${writer_failed.to_str()} output_limited=${limited.to_str()} omitted_events=${omitted.to_str()}"))
		}
		if !tables.contains("measurement_status") {
			return Err(Failed("missing schema-v1 measurement_status contract"))
		}
		measurements = read!(path, "SELECT name,status,reason FROM measurement_status", Json.parse)?
		if measurements.any(|item| item.status == "unfinalized") {
			return Err(Failed("capture has unfinalized measurement status"))
		}
		statuses = measurements.fold(Dict.empty(), |acc, item| acc.insert(item.name, { status: item.status, reason: item.reason }))
		Ok({ path, metadata, tables, statuses })
	}

	query! : Capture, Str, Parser(row) => Try(List(row), Error)
	query! = |capture, sql, parse| read!(capture.path, sql, parse)

	query_one! : Capture, Str, Parser(row) => Try(row, Error)
	query_one! = |capture, sql, parse| {
		rows = query!(capture, sql, parse)?
		rows.first().map_err(|_| Failed("invalid capture schema: SQLite query returned no rows"))
	}

	available : Capture, Str, Str -> Bool
	available = |capture, table, family| {
		status = capture.statuses.get(family)
		capture.tables.contains(table) and status.map_ok(|item| item.status == "complete") == Ok(True)
	}

	require_cycles : Capture -> Try({}, Error)
	require_cycles = |capture| {
		item = capture.statuses.get("cycle_summary") ?? { status: "unavailable", reason: "missing status" }
		if item.status == "complete" {
			Ok({})
		} else {
			Err(Failed("cycle summary evidence is ${item.status}: ${item.reason}"))
		}
	}

	unavailable : Capture, Str, Str -> Str
	unavailable = |capture, family, label| {
		item = capture.statuses.get(family) ?? { status: "unavailable", reason: "measurement status is missing" }
		"  ${label}: unavailable (evidence=${item.status}: ${item.reason})"
	}
}

validate_metadata : Dict(Str, Str) -> Try({}, ObservatoryCapture.Error)
validate_metadata = |metadata| {
	text = metadata.get("schema_version") ?? ""
	version = I128.from_str(text.trim()) ? |_| Failed("invalid schema_version metadata")
	if version != 1 {
		return Err(Failed("unsupported schema version ${version.to_str()}; expected 1"))
	}
	if metadata.get("clean_shutdown") != Ok("1") {
		return Err(Failed("capture did not record a clean shutdown"))
	}
	final = metadata.get("final_state") ?? "missing"
	if final != "complete" {
		rendered = ObservatoryMath.quote(ApiDocsRepr.nonprinting({}), final)
		return Err(Failed("capture final state is ${rendered}, not 'complete'"))
	}
	Ok({})
}

Parser(row) : Str -> Try(List(row), [InvalidJson(Str)])

read! : Path, Str, Parser(row) => Try(List(row), ObservatoryCapture.Error)
read! = |path, sql, parse| {
	# Absolute native paths are passed as arguments, never as URI text or SQL.
	# Skip user init scripts, enable shell safe mode, and independently
	# restrict writes and schema capabilities on each fresh connection.
	arguments = [
		"-batch",
		"-bail",
		"-safe",
		"-readonly",
		"-json",
		"-init",
		"/dev/null",
		path.display(),
		"PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; ${sql}",
	]
	output = Run.capture!({ program: "sqlite3", args: arguments }) ? sqlite_error
	if output.trim().is_empty() {
		Ok([])
	} else {
		parse(output).map_err(|_| Failed("invalid capture schema: SQLite query returned unexpected rows"))
	}
}

sqlite_error : Run.Error -> ObservatoryCapture.Error
sqlite_error = |error|
	match error {
		CommandFailed({ stderr, .. }) => {
			text = Str.from_utf8_lossy(stderr).trim()
			first = text.split_on("\n").first() ?? text
			if first.starts_with("Error: unable to open database ") {
				Failed("cannot open capture read-only: unable to open database file")
			} else {
				unwrapped = first.drop_prefix("Error: in prepare, ").drop_prefix("Error: stepping, ").drop_prefix("Error: ")
				detail = if (unwrapped.starts_with("file is not a database")) "file is not a database" else unwrapped
				Failed("invalid capture schema: ${detail}")
			}
		}
		_ => Failed(Run.describe(error))
	}
