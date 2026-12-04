app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Draw
import rr.Files
import rr.Sqlite
import rr.Task
import rr.Permission

## Does a value written to a database come back as the value that was written?
##
## Nothing else in the suite runs a query, so a binding that bound the wrong
## column, a decoder that read the wrong cell, a payload offset off by one, or
## an error that arrived as success would pass every other stage. This probe
## writes one row holding all five `Value` kinds, reads it back, compares each
## one, and then walks the error paths that an app is most likely to hit.
##
## It runs from a scratch directory and only ever touches `probe_out/`, so it
## leaves nothing behind in the tree.
Model : { checked : Bool }

Msg : [Checked(U64)]

Verdict : [Passed, WrongResult]

## Encodes the verdict for the external probe runner.
exit_code : Verdict -> I64
exit_code = |verdict|
	match verdict {
		Passed => 0
		WrongResult => 3
	}

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init({ title: "sqlite", permissions: [Directory({ path: "probe_out", mode: ReadWrite })] }, |_io| Ok({ checked: Bool.False }))

## A correct run scores every bit. Any property that does not hold subtracts
## its own bit, so the exit code says which property went wrong.
expected_score : U64
expected_score = 65535

score : Bool, U64 -> U64
score = |held, bit| if (held) bit else 0

## Award a bit for a property that held.
expect score(Bool.True, 8) == 8

## An unmet property contributes no bit.
expect score(Bool.False, 8) == 0

## The expected score includes every property bit.
expect 1 + 2 + 4 + 8 + 16 + 32 + 64 + 128 + 256 + 512 + 1024 + 2048 + 4096 + 8192 + 16384 + 32768 == expected_score

## Text with a NUL-unsafe shape on purpose: a binding that went through a C
## string would truncate at the newline-free tail, and a length-confused one
## would drop the last character.
probe_text : Str
probe_text = "row one\nsecond line\u(e9)\u(2713)"

## Bytes that are not valid UTF-8, so a blob that took the text path would come
## back mangled rather than equal.
probe_blob : List(U8)
probe_blob = [0, 1, 0xff, 0xfe, 0x80, 0]

schema : Str
schema = "CREATE TABLE kinds(i INTEGER NOT NULL, r REAL NOT NULL, s TEXT NOT NULL, b BLOB NOT NULL, n TEXT); CREATE TABLE unique_names(name TEXT NOT NULL UNIQUE);"

## Write every `Value` kind, read them back, and compare.
check! : App.Io => Msg
check! = |io| {
	# A database opens beneath a writable directory handle, which is created
	# on the way.
	out =
		match io.files().open_dir!("probe_out") {
			Ok(dir) => dir
			Err(_) => return Checked(0)
		}

	db =
		match io.sqlite().open!(out, { path: "probe.db" }) {
			Ok(opened) => opened
			Err(_) => return Checked(0)
		}

	match db.execute_script!(schema) {
		Ok({}) => {}
		Err(_) => return Checked(0)
	}

	inserted =
		db.execute!(
			"INSERT INTO kinds VALUES (:i, :r, :s, :b, :n)",
			[
				{ name: ":i", value: Integer(-4242) },
				{ name: ":r", value: Real(1.5) },
				{ name: ":s", value: String(probe_text) },
				{ name: ":b", value: Bytes(probe_blob) },
				{ name: ":n", value: Null },
			],
		)

	outcome =
		match inserted {
			Ok(found) => found
			Err(_) => return Checked(0)
		}

	# One row changed, and the rowid of a fresh table's first row is 1.
	changed = score(outcome.changes == 1, 1)
	rowid = score(outcome.last_insert_rowid == 1, 2)

	row =
		match db.query_exactly_one!("SELECT i, r, s, b, n FROM kinds", []) {
			Ok(found) => found
			Err(_) => return Checked(changed + rowid)
		}

	read_back =
		score(Sqlite.Row.i64(row, "i") == Ok(-4242), 4)
			+ score(Sqlite.Row.f64(row, "r") == Ok(1.5), 8)
			+ score(Sqlite.Row.str(row, "s") == Ok(probe_text), 16)
			+ score(Sqlite.Row.bytes(row, "b") == Ok(probe_blob), 32)
			+ score(Sqlite.Row.nullable_str(row, "n") == Ok(Null), 64)

	# Column names travel beside the values, so a name the query did not select
	# has to be missing rather than resolving to a neighbouring column.
	names = score(Sqlite.Row.names(row) == ["i", "r", "s", "b", "n"], 128)
	missing = score(Sqlite.Row.i64(row, "nope") == Err(NoSuchField("nope")), 256)

	# A prepared statement run twice must answer for its own bindings each time
	# rather than reusing the previous run's.
	reused =
		match db.prepare!("SELECT :n + 1 AS answer") {
			Err(_) => 0
			Ok(stmt) => {
				first = stmt.query_exactly_one!([{ name: ":n", value: Integer(1) }])
				second = stmt.query_exactly_one!([{ name: ":n", value: Integer(41) }])
				match (first, second) {
					(Ok(a), Ok(b)) =>
						score(
							Sqlite.Row.i64(a, "answer") == Ok(2) and Sqlite.Row.i64(b, "answer") == Ok(42),
							512,
						)
					_ => 0
				}
			}
		}

	# A database path is confined like any other: one that would leave the
	# handle is refused as `PathInvalid` before SQLite sees it.
	escaped =
		match io.sqlite().open!(out, { path: "../escaped.db" }) {
			Err(PathInvalid) => 2048
			_ => 0
		}

	Checked(changed + rowid + read_back + names + missing + reused + escaped + error_paths!(db) + score(open_options!(io.sqlite(), out), 4096) + boundary_errors!(io.sqlite(), db))
}

## Check shared limits across each authority and the read-only open mode.
open_options! : Sqlite.Service, Files.Dir => Bool
open_options! = |sqlite, out| {
	writable =
		match sqlite.open!(out, { path: "probe.db", max_result_bytes: 0 }) {
			Ok(db) => db.query!("SELECT 'x' AS payload", []) == Err(ResultTooLarge)
			Err(_) => Bool.False
		}
	read_only =
		match sqlite.open_read!(out.read_only(), { path: "probe.db", busy_timeout_ms: 0, max_result_bytes: 1 }) {
			Ok(db) =>
				db.query!("SELECT 'xx' AS payload", []) == Err(ResultTooLarge)
					and match db.execute!("DELETE FROM kinds", []) {
						Err(SqliteError(ReadOnly, _)) => Bool.True
						_ => Bool.False
					}
			Err(_) => Bool.False
		}
	memory =
		match sqlite.open_memory!({ max_result_bytes: 0 }) {
			Ok(db) =>
				db.query!("SELECT '' AS empty, x'' AS empty_blob, 1 AS number", []).is_ok()
					and db.query!("SELECT x'00' AS payload", []) == Err(ResultTooLarge)
			Err(_) => Bool.False
		}
	writable and read_only and memory
}

## The failures an app is most likely to meet, each as its own typed outcome.
error_paths! : Sqlite.Database => U64
error_paths! = |db| {
	# A SELECT handed to execute! has nowhere to put its rows.
	wrong_call =
		match db.execute!("SELECT 1", []) {
			Err(RowsReturnedUseQueryInstead) => Bool.True
			_ => Bool.False
		}

	# A UNIQUE violation is Constraint even though SQLite reports the extended
	# code 2067, which is what the primary-code reduction is for.
	insert_name! = |name|
		db.execute!("INSERT INTO unique_names VALUES (:name)", [{ name: ":name", value: String(name) }])

	constrained =
		match (insert_name!("only"), insert_name!("only")) {
			(Ok(_), Err(SqliteError(Constraint, _))) => Bool.True
			_ => Bool.False
		}

	syntax =
		match db.query!("SELEKT nope", []) {
			Err(SqliteError(Error, _)) => Bool.True
			_ => Bool.False
		}

	no_rows =
		match db.query_exactly_one!("SELECT 1 WHERE 0", []) {
			Err(NoRowsReturned) => Bool.True
			_ => Bool.False
		}

	too_many =
		match db.query_exactly_one!("SELECT 1 UNION ALL SELECT 2", []) {
			Err(TooManyRowsReturned) => Bool.True
			_ => Bool.False
		}

	# The test stub supplies no database authority.
	stub = Sqlite.Database.stub
	stubbed = match (stub.query!("SELECT 1", []), Sqlite.Statement.stub.query!([])) {
		(Err(PermissionDenied), Err(PermissionDenied)) => Bool.True
		_ => Bool.False
	}

	# A query string holding two statements is refused, not half run.
	multiple =
		match db.query!("SELECT 1; SELECT 2", []) {
			Err(MultipleStatements) => Bool.True
			_ => Bool.False
		}

	# `ATTACH` is disabled on every connection, so a database cannot reach a
	# second file.
	attached =
		match db.execute!("ATTACH DATABASE 'other.db' AS other", []) {
			Err(SqliteError(_, _)) => Bool.True
			_ => Bool.False
		}

	score(
		wrong_call and constrained and syntax and no_rows and too_many and stubbed and multiple and attached,
		1024,
	)
}

## Exercise tagged failures that cross the native result boundary.
boundary_errors! : Sqlite.Service, Sqlite.Database => U64
boundary_errors! = |sqlite, db| {
	bad_text = db.query!("SELECT 1, 'ok' UNION ALL SELECT 2, CAST(x'ff' AS TEXT)", [])
	unknown = db.query!("SELECT :known", [{ name: ":misspelled", value: Integer(1) }])
	max_payload = 64 * 1024 * 1024
	max_busy_timeout_ms = 2_147_483_647
	payload = sqlite.open_memory!({ max_result_bytes: max_payload + 1 })
	busy = sqlite.open_memory!({ busy_timeout_ms: max_busy_timeout_ms + 1 })
	limits = match (payload, busy) {
		(Err(LimitExceedsMax(payload_limit)), Err(LimitExceedsMax(busy_limit))) =>
			payload_limit == { requested: max_payload + 1, max: max_payload }
				and busy_limit == { requested: max_busy_timeout_ms + 1, max: max_busy_timeout_ms }
		_ => Bool.False
	}
	score(bad_text == Err(TextNotUtf8({ row: 1, column: 1 })), 8192)
		+ score(unknown == Err(UnknownParameter(":misspelled")), 16384)
		+ score(limits, 32768)
}

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, io| {
	if !model.checked {
		Task.spawn!(input, || check!(io))
		Ok({ checked: Bool.True })
	} else {
		match verdict(input.messages) {
			Ok(result) => Err(Exit(exit_code(result)))
			Err(Pending) => Ok(model)
		}
	}
}

## Checks the bitmap of successful operations returned by the SQLite task.
verdict : List(Msg) -> Try(Verdict, [Pending])
verdict = |messages|
	match messages.first() {
		Ok(Checked(found)) => Ok(if (found == expected_score) Passed else WrongResult)
		Err(_) => Err(Pending)
	}

## Every operation needs to score its bit.
expect verdict([Checked(expected_score)]) == Ok(Passed)

## Missing a bit fails the probe.
expect verdict([Checked(expected_score - 1)]) == Ok(WrongResult)

## The probe waits for the task reply.
expect verdict([]) == Err(Pending)

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |_model, _frame| Ok({})
