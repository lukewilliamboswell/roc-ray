## SQLite connections, prepared statements, queries, and typed outcomes.
##
## All database effects wait. They are legal in `init!`, where they block
## startup, and in tasks, where they park the task. They are refused in
## `update!` and `render!`.
##
## Use `db.query!` and `db.execute!` for one-off SQL. Retain a prepared
## `Statement` from `db.prepare!` when reusing the same query or command. Transactions use
## explicit `BEGIN`, `COMMIT`, and `ROLLBACK` SQL.
##
## `Database` and `Statement` are reference-counted host resources. Final release closes
## them automatically; `Database.close!` provides deliberate early closure.
##
## A database file is named beneath a `Files` directory handle, so it lives
## where the app may write -- usually `io.files().open_app_data!()` -- and nowhere
## else. `open_memory!` creates a private in-memory database, which needs no
## handle. `ATTACH` is disabled on every connection: a database cannot open a
## second file.
##
## At most eight connections and sixty-four statements may be open.
## Queries return `ResultTooLarge` above one million cells or the
## connection's `max_result_bytes` limit, which defaults to 16 MiB.
## When eight SQLite jobs are already queued or running, the next call
## returns `WorkerPoolFull`. SQLite reports database locks as `Busy`.
import Resource
import Host
import Files

Sqlite := [].{

	## A value stored in, or read out of, a database column. Use `Null`,
	## `Integer(I64)`, `Real(F64)`, `String(Str)`, or `Bytes(List(U8))`.
	Value : Host.SqliteValue

	## The five things a `Value` can be, without the payload. Reported by
	## `UnexpectedType` when a column held something other than what a decoder
	## asked for.
	ValueKind : [Null, Integer, Real, String, Bytes]

	## A named parameter binding. `name` includes SQLite's parameter prefix, so
	## `{ name: ":id", value: Integer(42) }` binds `:id`.
	##
	## An unknown binding name reports `UnknownParameter(name)` before
	## the statement runs.
	Binding : Host.SqliteBinding

	## SQLite's own result codes.
	##
	## Extended result codes are reduced to the primary code they extend, so a
	## `UNIQUE` violation is `Constraint` rather than a number an app would have
	## to know. The accompanying `Str` holds SQLite's message, which is where
	## the detail went.
	##
	## `Interrupt` is what shutdown looks like from inside a query. Rather than
	## making the window wait for a long statement to finish, the host
	## interrupts every connection with a statement still running, and each of
	## those calls returns `SqliteError(Interrupt, _)`. A task that treats it as a database
	## failure will report one on the way out; a task that is about to be
	## cancelled anyway has nothing to report.
	ErrorCode : [
		Error,
		Internal,
		Perm,
		Abort,
		Busy,
		Locked,
		NoMem,
		ReadOnly,
		Interrupt,
		IOErr,
		Corrupt,
		NotFound,
		Full,
		CanNotOpen,
		Protocol,
		Empty,
		Schema,
		TooBig,
		Constraint,
		Mismatch,
		Misuse,
		NoLFS,
		AuthDenied,
		Format,
		OutOfRange,
		NotADatabase,
		Notice,
		Warning,
		Row,
		Done,
		Unknown(I64),
	]

	## Why a connection was not opened.
	##
	## `PathInvalid` is a path that leaves its root or meets a symbolic link.
	## `PermissionDenied` means the directory or service supplies no authority.
	## `TooManyConnections` means eight connections are already open.
	## `LimitExceedsMax` gives the requested limit and ceiling.
	OpenError : [
		LimitExceedsMax({ requested : U64, max : U64 }),
		PathInvalid,
		PermissionDenied,
		SqliteError(ErrorCode, Str),
		TooManyConnections,
		WorkerPoolFull,
	]

	## Why a statement was not prepared.
	##
	## `MultipleStatements` is a string holding more than one statement.
	## Use `execute_script!` to run several. `TooManyStatements` means the
	## platform already has sixty-four prepared statements.
	PrepareError : [MultipleStatements, PermissionDenied, SqliteError(ErrorCode, Str), TooManyStatements, WorkerPoolFull]

	## Why a query produced no rows to decode.
	##
	## `ResultTooLarge` reports a result exceeding the cell or byte limit.
	## `TextNotUtf8` names an invalid TEXT cell by its zero-based row and
	## column. `ColumnNameNotUtf8` reports a column name by its zero-based index.
	QueryError : [
		ColumnNameNotUtf8(U64),
		InvalidResultShape,
		MultipleStatements,
		PermissionDenied,
		ResultTooLarge,
		SqliteError(ErrorCode, Str),
		TextNotUtf8({ row : U64, column : U64 }),
		UnknownParameter(Str),
		WorkerPoolFull,
	]

	## Why a statement that should change data did not answer with a count.
	##
	## `RowsReturnedUseQueryInstead` reports that the statement produced rows.
	ExecuteError : [
		ColumnNameNotUtf8(U64),
		MultipleStatements,
		PermissionDenied,
		ResultTooLarge,
		RowsReturnedUseQueryInstead,
		SqliteError(ErrorCode, Str),
		TextNotUtf8({ row : U64, column : U64 }),
		UnknownParameter(Str),
		WorkerPoolFull,
	]

	## Why a query did not produce exactly one row.
	ExactlyOneError : [
		ColumnNameNotUtf8(U64),
		InvalidResultShape,
		MultipleStatements,
		NoRowsReturned,
		PermissionDenied,
		ResultTooLarge,
		SqliteError(ErrorCode, Str),
		TextNotUtf8({ row : U64, column : U64 }),
		TooManyRowsReturned,
		UnknownParameter(Str),
		WorkerPoolFull,
	]

	## Why closing a connection or running a script failed.
	StatusError : [PermissionDenied, SqliteError(ErrorCode, Str), WorkerPoolFull]

	## Why a column did not decode.
	##
	## `NoSuchField` names a column the row does not have -- usually a name
	## that does not match the `SELECT`. `UnexpectedType` reports what was
	## actually there. `IntOutOfBounds` is an integer that does not fit the
	## width asked for.
	DecodeError : [NoSuchField(Str), UnexpectedType(ValueKind), IntOutOfBounds]

	## How a connection is opened.
	##
	## `ReadWriteCreate` creates the file if it is not there. `ReadOnly` opens
	## an existing database for reading only, and the host locks that
	## connection down further: schema-rewriting tricks are disabled and
	## `ATTACH` cannot open a second file, so a connection opened to visualize
	## someone else's data cannot be talked into writing.
	Mode : Host.SqliteMode

	## Open a database beneath a writable directory with defaulted options.
	##
	## `busy_timeout_ms` bounds how long a statement waits for a database
	## lock before SQLite reports `Busy`. Zero attempts the lock once.
	## `max_result_bytes` caps text and blob bytes in one result. Zero
	## permits results without text or blob bytes.
	##
	## The maximum lock wait is 2,147,483,647 milliseconds. The maximum
	## result payload is 64 MiB.
	OpenRequest := {
		path : Str,
		mode : Mode ?? ReadWriteCreate,
		busy_timeout_ms : U64 ?? default_busy_timeout_ms,
		max_result_bytes : U64 ?? default_max_result_bytes,
	}

	## Open an existing database beneath a read-only directory. The mode is
	## always read-only and follows from the handle.
	OpenReadRequest := {
		path : Str,
		busy_timeout_ms : U64 ?? default_busy_timeout_ms,
		max_result_bytes : U64 ?? default_max_result_bytes,
	}

	## Limits for a private in-memory connection.
	MemoryOptions := {
		busy_timeout_ms : U64 ?? default_busy_timeout_ms,
		max_result_bytes : U64 ?? default_max_result_bytes,
	}

	## What a statement that changes data did.
	##
	## `changes` counts the rows the statement inserted, updated, or deleted.
	## `last_insert_rowid` is the rowid of the most recent successful insert on
	## this connection, and is only meaningful after one.
	Outcome : { changes : I64, last_insert_rowid : I64 }

	## An open database connection.
	##
	## The host owns the connection; this is a reference-counted handle to it.
	## Keep it in the model, copy it freely, and let the last reference close
	## it.
	Database :: Resource.Db.{

		## Close this connection now rather than when its last handle is
		## released.
		##
		## Releasing the final handle closes the connection anyway, so this is
		## never required for safety. It exists because closing a database in
		## WAL mode may checkpoint, which is real disk work: doing it here, on
		## a task, keeps it off the frame the last handle happened to be
		## dropped in.
		##
		## Prepared statements retain the connection. Explicitly closing it
		## makes later queries fail with SqliteError(Misuse, _); SQLite defers
		## releasing its native handle until its statements are finalized.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		close! : Database => Try({}, StatusError)
		close! = |Database.(db)| status(Host.sqlite_close!(db))

		## Compile one statement for repeated use.
		##
		## The string must hold exactly one statement; several is
		## `MultipleStatements`, and `execute_script!` is the call that runs those.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		prepare! : Database, Str => Try(Statement, PrepareError)
		prepare! = |Database.(db), query| {
			# closed error union to open error union
			match Host.sqlite_prepare!(db, query) {
				Ok(stmt) => Ok(Statement.(stmt))
				Err(TooManyStatements) => Err(TooManyStatements)
				Err(PermissionDenied) => Err(PermissionDenied)
				Err(WorkerPoolFull) => Err(WorkerPoolFull)
				Err(MultipleStatements) => Err(MultipleStatements)
				Err(SqliteError(failure)) => Err(sqlite_err(failure))
			}
		}

		## Run one statement that changes data and does not return rows.
		##
		## This does not occupy a prepared-statement slot: the statement is
		## compiled, run, and finalized inside the call. Use `prepare!` when the
		## same SQL runs many times.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		execute! : Database, Str, List(Binding) => Try(Outcome, ExecuteError)
		execute! = |Database.(db), query, bindings|
			executed(Host.sqlite_run_once!(db, query, bindings))

		## Run one query and decode every row it returns.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		query! : Database, Str, List(Binding) => Try(List(Row), QueryError)
		query! = |Database.(db), query, bindings|
			queried(Host.sqlite_run_once!(db, query, bindings))

		## Run one query that must return exactly one row.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		query_exactly_one! : Database, Str, List(Binding) => Try(Row, ExactlyOneError)
		query_exactly_one! = |Database.(db), query, bindings|
			exactly_one(Host.sqlite_run_once!(db, query, bindings))

		## Run every statement in a script, for schema setup and migrations.
		##
		## Takes no bindings and returns no rows, because a script is SQL the app
		## wrote rather than SQL assembled from input. Anything that needs a
		## parameter, or returns data, is a query.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		execute_script! : Database, Str => Try({}, StatusError)
		execute_script! = |Database.(db), script| status(Host.sqlite_exec_script!(db, script))

		## Resource-free connection for building a model in a pure `expect`.
		##
		## Database effects through this stub return `PermissionDenied`.
		stub : Database
		stub = Database.(Resource.Handle.stub({}))
	}

	## One row of a result, with its column names.
	##
	## A row is ordinary Roc data by the time an app sees it: the whole result
	## crossed the boundary at once, so reading a column is a lookup rather
	## than an effect. Decode with the methods below.
	Row :: List({ name : Str, value : Value }).{

		## Two rows are equal when their names and values are.
		is_eq : _

		## Construct a row from columns in query order.
		from_columns : List({ name : Str, value : Value }) -> Row
		from_columns = |columns| Row.(columns)

		## This row's column names, in the order the query selected them.
		names : Row -> List(Str)
		names = |Row.(columns)| columns.map(|column| column.name)

		## This row's values, in column order.
		values : Row -> List(Value)
		values = |Row.(columns)| columns.map(|column| column.value)

		## The value in the first column with a given name, still tagged.
		value : Row, Str -> Try(Value, [NoSuchField(Str)])
		value = |Row.(columns), name|
			match columns.find_first(|column| column.name == name) {
				Ok(column) => Ok(column.value)
				Err(_) => Err(NoSuchField(name))
			}

		## Decode a `TEXT` column.
		str : Row, Str -> Try(Str, DecodeError)
		str = |row, name|
			match Row.value(row, name)? {
				String(text) => Ok(text)
				other => Err(UnexpectedType(kind_of(other)))
			}

		## Decode a `BLOB` column.
		bytes : Row, Str -> Try(List(U8), DecodeError)
		bytes = |row, name|
			match Row.value(row, name)? {
				Bytes(blob) => Ok(blob)
				other => Err(UnexpectedType(kind_of(other)))
			}

		## Decode a `REAL` column.
		f64 : Row, Str -> Try(F64, DecodeError)
		f64 = |row, name|
			match Row.value(row, name)? {
				Real(number) => Ok(number)
				other => Err(UnexpectedType(kind_of(other)))
			}

		## Decode an `INTEGER` column that must fit in an `I32`.
		i32 : Row, Str -> Try(I32, DecodeError)
		i32 = |row, name| in_bounds(I64.to_i32_try(Row.i64(row, name)?))

		## Decode an `INTEGER` column that must fit in an `I16`.
		i16 : Row, Str -> Try(I16, DecodeError)
		i16 = |row, name| in_bounds(I64.to_i16_try(Row.i64(row, name)?))

		## Decode an `INTEGER` column that must fit in an `I8`.
		i8 : Row, Str -> Try(I8, DecodeError)
		i8 = |row, name| in_bounds(I64.to_i8_try(Row.i64(row, name)?))

		## Decode a non-negative `INTEGER` column.
		u64 : Row, Str -> Try(U64, DecodeError)
		u64 = |row, name| in_bounds(I64.to_u64_try(Row.i64(row, name)?))

		## Decode an `INTEGER` column that must fit in a `U32`.
		u32 : Row, Str -> Try(U32, DecodeError)
		u32 = |row, name| in_bounds(I64.to_u32_try(Row.i64(row, name)?))

		## Decode an `INTEGER` column that must fit in a `U16`.
		u16 : Row, Str -> Try(U16, DecodeError)
		u16 = |row, name| in_bounds(I64.to_u16_try(Row.i64(row, name)?))

		## Decode an `INTEGER` column that must fit in a `U8`.
		u8 : Row, Str -> Try(U8, DecodeError)
		u8 = |row, name| in_bounds(I64.to_u8_try(Row.i64(row, name)?))

		## Decode a nullable `TEXT` column.
		nullable_str : Row, Str -> Try([String(Str), Null], DecodeError)
		nullable_str = |row, name|
			match Row.value(row, name)? {
				Null => Ok(Null)
				String(text) => Ok(String(text))
				other => Err(UnexpectedType(kind_of(other)))
			}

		## Decode a nullable `BLOB` column.
		nullable_bytes : Row, Str -> Try([Bytes(List(U8)), Null], DecodeError)
		nullable_bytes = |row, name|
			match Row.value(row, name)? {
				Null => Ok(Null)
				Bytes(blob) => Ok(Bytes(blob))
				other => Err(UnexpectedType(kind_of(other)))
			}

		## Decode a nullable `REAL` column.
		nullable_f64 : Row, Str -> Try([Real(F64), Null], DecodeError)
		nullable_f64 = |row, name|
			match Row.value(row, name)? {
				Null => Ok(Null)
				Real(number) => Ok(Real(number))
				other => Err(UnexpectedType(kind_of(other)))
			}

		## Decode a nullable `INTEGER` column.
		nullable_i64 : Row, Str -> Try([Integer(I64), Null], DecodeError)
		nullable_i64 = |row, name|
			match Row.value(row, name)? {
				Null => Ok(Null)
				Integer(number) => Ok(Integer(number))
				other => Err(UnexpectedType(kind_of(other)))
			}

		## Decode an `INTEGER` column.
		i64 : Row, Str -> Try(I64, DecodeError)
		i64 = |row, name|
			match row.value(name)? {
				Integer(number) => Ok(number)
				other => Err(UnexpectedType(kind_of(other)))
			}
	}

	## A compiled statement, ready to run again with different bindings.
	##
	## Preparing once and running many times skips re-parsing the SQL, which is
	## what a per-frame or per-record write wants. The host owns the compiled
	## statement; the last handle released finalizes it, and the connection it
	## came from stays open at least that long.
	Statement :: Resource.Stmt.{

		## Run this statement, which must not return rows.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		execute! : Statement, List(Binding) => Try(Outcome, ExecuteError)
		execute! = |Statement.(stmt), bindings|
			executed(Host.sqlite_run_stmt!(stmt, bindings))

		## Run this statement and decode every row it returns.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		query! : Statement, List(Binding) => Try(List(Row), QueryError)
		query! = |Statement.(stmt), bindings|
			queried(Host.sqlite_run_stmt!(stmt, bindings))

		## Run this statement, which must return exactly one row.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		query_exactly_one! : Statement, List(Binding) => Try(Row, ExactlyOneError)
		query_exactly_one! = |Statement.(stmt), bindings|
			exactly_one(Host.sqlite_run_stmt!(stmt, bindings))

		## Resource-free statement value for pure tests. See `Database.stub`.
		stub : Statement
		stub = Statement.(Resource.Handle.stub({}))
	}

	## Describe an error code, for a log line or an error screen.
	errcode_to_str : ErrorCode -> Str
	errcode_to_str = |code|
		match code {
			Error => "Error: SQL error or missing database"
			Internal => "Internal: internal logic error in SQLite"
			Perm => "Perm: access permission denied"
			Abort => "Abort: callback routine requested an abort"
			Busy => "Busy: the database file is locked"
			Locked => "Locked: a table in the database is locked"
			NoMem => "NoMem: an allocation failed"
			ReadOnly => "ReadOnly: attempt to write a readonly database"
			Interrupt => "Interrupt: operation was interrupted"
			IOErr => "IOErr: a disk I/O error occurred"
			Corrupt => "Corrupt: the database disk image is malformed"
			NotFound => "NotFound: unknown opcode in file control"
			Full => "Full: insertion failed because the database is full"
			CanNotOpen => "CanNotOpen: unable to open the database file"
			Protocol => "Protocol: database lock protocol error"
			Empty => "Empty: the database is empty"
			Schema => "Schema: the database schema changed"
			TooBig => "TooBig: string or blob exceeds the size limit"
			Constraint => "Constraint: abort due to constraint violation"
			Mismatch => "Mismatch: data type mismatch"
			Misuse => "Misuse: library used incorrectly"
			NoLFS => "NoLFS: uses OS features unsupported on this host"
			AuthDenied => "AuthDenied: authorization denied"
			Format => "Format: auxiliary database format error"
			OutOfRange => "OutOfRange: a bound parameter is out of range"
			NotADatabase => "NotADatabase: the file is not a database"
			Notice => "Notice: notification from the SQLite log"
			Warning => "Warning: warning from the SQLite log"
			Row => "Row: another row is ready"
			Done => "Done: the statement has finished"
			Unknown(other) => "Unknown: result code ${I64.to_str(other)}"
		}

	## Opaque SQLite authority supplied by App.Io. Opening a file also takes the
	## directory handle it is in.
	Service :: Resource.Authority.{

		## Private platform construction; no application can manufacture the argument.
		for_host : Resource.Authority -> Service
		for_host = |authority| Service.(authority)

		## Open a database beneath a writable directory.
		##
		## Use `{ path: "scores.db" }` for read/write/create mode and the
		## default limits. A path that leaves its root or meets a symbolic
		## link returns `PathInvalid`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		open! : Service, Files.Dir, OpenRequest => Try(Database, OpenError)
		open! = |Service.(authority), dir, { path, mode, busy_timeout_ms, max_result_bytes }|
			perform_open!({ authority, target: OnDisk({ dir: dir.for_host(), path }), mode, busy_timeout_ms, max_result_bytes })

		## Open an existing database beneath any directory handle, read-only.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		open_read! : Service, Files.ReadDir, OpenReadRequest => Try(Database, OpenError)
		open_read! = |Service.(authority), dir, { path, busy_timeout_ms, max_result_bytes }|
			perform_open!({ authority, target: OnDisk({ dir: dir.for_host(), path }), mode: ReadOnly, busy_timeout_ms, max_result_bytes })

		## Open a private in-memory database with defaulted limits.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		open_memory! : Service, MemoryOptions => Try(Database, OpenError)
		open_memory! = |Service.(authority), { busy_timeout_ms, max_result_bytes }|
			perform_open!({ authority, target: InMemory, mode: ReadWriteCreate, busy_timeout_ms, max_result_bytes })

	}

}

default_busy_timeout_ms : U64
default_busy_timeout_ms = 5_000

default_max_result_bytes : U64
default_max_result_bytes = 16 * 1024 * 1024

kind_of : Sqlite.Value -> Sqlite.ValueKind
kind_of = |value|
	match value {
		Null => Null
		Integer(_) => Integer
		Real(_) => Real
		String(_) => String
		Bytes(_) => Bytes
	}

## A null value reports the null kind.
expect kind_of(Null) == Null

## An integer value reports the integer kind.
expect kind_of(Integer(1)) == Integer

## A real value reports the real kind.
expect kind_of(Real(2.5)) == Real

## A string value reports the string kind.
expect kind_of(String("name")) == String

## A byte list reports the bytes kind.
expect kind_of(Bytes([1, 2])) == Bytes

in_bounds : Try(a, b) -> Try(a, [IntOutOfBounds])
in_bounds = |result|
	match result {
		Ok(value) => Ok(value)
		Err(_) => Err(IntOutOfBounds)
	}

## A representable integer conversion keeps its value.
expect in_bounds(Ok(1)) == Ok(1)

## An out-of-bounds integer conversion reports the range error.
expect in_bounds(I64.to_u8_try(-1)) == Err(IntOutOfBounds)

## Rebuild the tag union from the host's code and message.
##
## An extended result code is reduced to the primary code it extends -- SQLite
## builds one as `primary | (detail << 8)` -- so a `UNIQUE` violation is
## `Constraint` and the detail stays in the message. Without this an app
## matching on `Constraint` would miss every constraint SQLite bothered to be
## specific about.
sqlite_err : Host.SqliteFailure -> [SqliteError(Sqlite.ErrorCode, Str)]
sqlite_err = |{ code, message }| SqliteError(errcode_from_i64(code % 256), message)

errcode_from_i64 : I64 -> Sqlite.ErrorCode
errcode_from_i64 = |code|
	match code {
		1 => Error
		2 => Internal
		3 => Perm
		4 => Abort
		5 => Busy
		6 => Locked
		7 => NoMem
		8 => ReadOnly
		9 => Interrupt
		10 => IOErr
		11 => Corrupt
		12 => NotFound
		13 => Full
		14 => CanNotOpen
		15 => Protocol
		16 => Empty
		17 => Schema
		18 => TooBig
		19 => Constraint
		20 => Mismatch
		21 => Misuse
		22 => NoLFS
		23 => AuthDenied
		24 => Format
		25 => OutOfRange
		26 => NotADatabase
		27 => Notice
		28 => Warning
		100 => Row
		101 => Done
		other => Unknown(other)
	}

## Decode every SQLite primary result code and retain unknown codes.
expect {
	codes = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 100, 101, 77]
	expected : List(Sqlite.ErrorCode)
	expected = [
		Error,
		Internal,
		Perm,
		Abort,
		Busy,
		Locked,
		NoMem,
		ReadOnly,
		Interrupt,
		IOErr,
		Corrupt,
		NotFound,
		Full,
		CanNotOpen,
		Protocol,
		Empty,
		Schema,
		TooBig,
		Constraint,
		Mismatch,
		Misuse,
		NoLFS,
		AuthDenied,
		Format,
		OutOfRange,
		NotADatabase,
		Notice,
		Warning,
		Row,
		Done,
		Unknown(77),
	]
	codes.map(errcode_from_i64) == expected
}

## The diagnostic descriptions name every known SQLite result code.
expect {
	codes = [
		Error,
		Internal,
		Perm,
		Abort,
		Busy,
		Locked,
		NoMem,
		ReadOnly,
		Interrupt,
		IOErr,
		Corrupt,
		NotFound,
		Full,
		CanNotOpen,
		Protocol,
		Empty,
		Schema,
		TooBig,
		Constraint,
		Mismatch,
		Misuse,
		NoLFS,
		AuthDenied,
		Format,
		OutOfRange,
		NotADatabase,
		Notice,
		Warning,
		Row,
		Done,
	]
	actual_report = codes.map(|code| Sqlite.errcode_to_str(code).split_on(":").first())
	expected_report = codes.map(|code| Ok(Str.inspect(code)))
	actual_report == expected_report
}

## An unrecognized SQLite result has a number in its diagnostic.
expect Sqlite.errcode_to_str(Unknown(77)) == "Unknown: result code 77"

## 2067 is SQLITE_CONSTRAINT_UNIQUE: primary code 19 with detail 8 above it.
expect sqlite_err({ code: 2067, message: "unique" }) == SqliteError(Constraint, "unique")

## A busy SQLite error preserves its diagnostic text.
expect sqlite_err({ code: 5, message: "busy" }) == SqliteError(Busy, "busy")

## Translate a closed hosted status result to the public error variants.
status : Try({}, Host.SqliteStatusError) -> Try({}, Sqlite.StatusError)
status = |result|
	match result {
		Ok({}) => Ok({})
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(SqliteError(failure)) => Err(sqlite_err(failure))
		Err(WorkerPoolFull) => Err(WorkerPoolFull)
	}

## Translate a closed hosted query error to the public error variants.
query_error : Host.SqliteQueryError -> [
	ColumnNameNotUtf8(U64),
	MultipleStatements,
	PermissionDenied,
	ResultTooLarge,
	SqliteError(Sqlite.ErrorCode, Str),
	TextNotUtf8({ row : U64, column : U64 }),
	UnknownParameter(Str),
	WorkerPoolFull,
]
query_error = |error|
	match error {
		ColumnNameNotUtf8(column) => ColumnNameNotUtf8(column)
		MultipleStatements => MultipleStatements
		PermissionDenied => PermissionDenied
		ResultTooLarge => ResultTooLarge
		SqliteError(failure) => sqlite_err(failure)
		TextNotUtf8(location) => TextNotUtf8(location)
		UnknownParameter(name) => UnknownParameter(name)
		WorkerPoolFull => WorkerPoolFull
	}

## Turn a finished query into rows, or into the reason there are none.
queried : Try(Host.SqliteRows, Host.SqliteQueryError) -> Try(List(Sqlite.Row), Sqlite.QueryError)
queried = |result|
	match result {
		Ok(rows) => decode_rows(rows)
		Err(error) => Err(query_error(error))
	}

## Read the outcome of a statement that produced no rows.
executed : Try(Host.SqliteRows, Host.SqliteQueryError) -> Try(Sqlite.Outcome, Sqlite.ExecuteError)
executed = |result|
	match result {
		Ok(rows) =>
			if rows.row_count == 0 {
				Ok({ changes: rows.changes, last_insert_rowid: rows.last_insert_rowid })
			} else {
				Err(RowsReturnedUseQueryInstead)
			}
		Err(error) => Err(query_error(error))
	}

## Decode the only row or report that the query did not return exactly one.
exactly_one : Try(Host.SqliteRows, Host.SqliteQueryError) -> Try(Sqlite.Row, Sqlite.ExactlyOneError)
exactly_one = |result|
	match result {
		Err(error) => Err(query_error(error))
		Ok(rows) =>
			match rows.row_count {
				0 => Err(NoRowsReturned)
				1 =>
					match decode_rows(rows)? {
						[row] => Ok(row)
						_ => Err(InvalidResultShape)
					}
				_ => Err(TooManyRowsReturned)
			}
	}

## Pair the column names and values in each row after checking the shape.
decode_rows : Host.SqliteRows -> Try(List(Sqlite.Row), [InvalidResultShape])
decode_rows = |result| {
	width = result.names.len()
	cell_count = result.cells.len()
	if result.row_count == 0 {
		if (cell_count == 0) Ok([]) else Err(InvalidResultShape)
	} else if width == 0 {
		Err(InvalidResultShape)
	} else if cell_count / width != result.row_count or cell_count % width != 0 {
		Err(InvalidResultShape)
	} else {
		var $rows = []
		var $offset = 0
		while $offset < cell_count {
			var $columns = []
			for name in result.names {
				value = result.cells.get($offset) ? |_| InvalidResultShape
				$columns = $columns.append({ name, value })
				$offset = $offset + 1
			}
			$rows = $rows.append(Sqlite.Row.from_columns($columns))
		}
		Ok($rows)
	}
}

empty_rows : Host.SqliteRows
empty_rows = { names: [], cells: [], row_count: 0, changes: 3, last_insert_rowid: 7 }

two_rows : Host.SqliteRows
two_rows = {
	names: ["id", "ratio", "label", "blob", "optional"],
	cells: [Integer(8), Real(1.5), String("one"), Bytes([0xff]), Null, Integer(9), Real(2.5), String("two"), Bytes([]), Null],
	row_count: 2,
	changes: 0,
	last_insert_rowid: 7,
}

## The status adapter preserves success, typed refusals, and SQLite errors.
expect {
	actual =
		\\success: ${Str.inspect(status(Ok({})))}
		\\stub: ${Str.inspect(status(Err(PermissionDenied)))}
		\\pool: ${Str.inspect(status(Err(WorkerPoolFull)))}
		\\SQLite: ${Str.inspect(status(Err(SqliteError({ code: 5, message: "locked" }))))}
	expected =
		\\success: Ok({})
		\\stub: Err(PermissionDenied)
		\\pool: Err(WorkerPoolFull)
		\\SQLite: Err(SqliteError(Busy, "locked"))
	actual == expected
}

## The query adapter preserves every named failure and its payload.
expect {
	inputs : List(Host.SqliteQueryError)
	inputs = [
		ColumnNameNotUtf8(2),
		MultipleStatements,
		PermissionDenied,
		ResultTooLarge,
		SqliteError({ code: 5, message: "locked" }),
		TextNotUtf8({ row: 3, column: 2 }),
		UnknownParameter(":alias"),
		WorkerPoolFull,
	]
	expected = [
		Err(ColumnNameNotUtf8(2)),
		Err(MultipleStatements),
		Err(PermissionDenied),
		Err(ResultTooLarge),
		Err(SqliteError(Busy, "locked")),
		Err(TextNotUtf8({ row: 3, column: 2 })),
		Err(UnknownParameter(":alias")),
		Err(WorkerPoolFull),
	]
	inputs.map(|error| queried(Err(error))) == expected
}

## A query can return zero rows.
expect queried(Ok(empty_rows)) == Ok([])

## Row-major values retain their types, names, and row order.
expect {
	rows = decode_rows(two_rows)?
	expected_values : List(List(Sqlite.Value))
	expected_values = [
		[Integer(8), Real(1.5), String("one"), Bytes([0xff]), Null],
		[Integer(9), Real(2.5), String("two"), Bytes([]), Null],
	]
	actual =
		\\names: ${Str.inspect(rows.map(Sqlite.Row.names) == [two_rows.names, two_rows.names])}
		\\values: ${Str.inspect(rows.map(Sqlite.Row.values) == expected_values)}
	expected =
		\\names: True
		\\values: True
	actual == expected
}

## An incomplete final row is rejected instead of dropped or padded.
expect decode_rows({ ..two_rows, cells: [Integer(8)] }) == Err(InvalidResultShape)

## Unexpected cells cannot disappear from an empty result.
expect decode_rows({ ..empty_rows, cells: [Null] }) == Err(InvalidResultShape)

## A nonempty result must name its columns.
expect decode_rows({ ..two_rows, names: [] }) == Err(InvalidResultShape)

## Execute reports the counts when a statement returns no rows.
expect executed(Ok(empty_rows)) == Ok({ changes: 3, last_insert_rowid: 7 })

## Execute refuses results that belong to query.
expect executed(Ok(two_rows)) == Err(RowsReturnedUseQueryInstead)

## Execute preserves a typed worker refusal.
expect executed(Err(WorkerPoolFull)) == Err(WorkerPoolFull)

## Exactly one returns the sole row.
expect exactly_one(Ok({ ..two_rows, names: ["id"], cells: [Integer(8)], row_count: 1 }))
	== Ok(Sqlite.Row.from_columns([{ name: "id", value: Integer(8) }]))

## Exactly one distinguishes an empty result from too many rows.
expect {
	actual =
		\\empty: ${Str.inspect(exactly_one(Ok(empty_rows)))}
		\\two rows: ${Str.inspect(exactly_one(Ok(two_rows)))}
	expected =
		\\empty: Err(NoRowsReturned)
		\\two rows: Err(TooManyRowsReturned)
	actual == expected
}

## A claimed single row missing its cells is a malformed result.
expect exactly_one(Ok({ ..empty_rows, names: ["id"], row_count: 1 })) == Err(InvalidResultShape)

## Exactly one retains a typed SQLite result failure.
expect exactly_one(Err(UnknownParameter(":id"))) == Err(UnknownParameter(":id"))

## An integer column is accessible by name.
expect Sqlite.Row.i64(Sqlite.Row.from_columns([{ name: "id", value: Integer(3) }, { name: "name", value: String("ok") }]), "id") == Ok(3)

## A text column is accessible by name.
expect Sqlite.Row.str(Sqlite.Row.from_columns([{ name: "id", value: Integer(3) }, { name: "name", value: String("ok") }]), "name") == Ok("ok")

## A mismatched column type reports its actual kind.
expect Sqlite.Row.str(Sqlite.Row.from_columns([{ name: "id", value: Integer(3) }]), "id") == Err(UnexpectedType(Integer))

## A missing name is reported with the requested name.
expect Sqlite.Row.i64(Sqlite.Row.from_columns([{ name: "id", value: Integer(3) }]), "missing") == Err(NoSuchField("missing"))

## An integer below U8's range is rejected.
expect Sqlite.Row.u8(Sqlite.Row.from_columns([{ name: "id", value: Integer(-1) }]), "id") == Err(IntOutOfBounds)

## An integer above U8's range is rejected.
expect Sqlite.Row.u8(Sqlite.Row.from_columns([{ name: "id", value: Integer(300) }]), "id") == Err(IntOutOfBounds)

## An integer in U8's range is converted.
expect Sqlite.Row.u8(Sqlite.Row.from_columns([{ name: "id", value: Integer(200) }]), "id") == Ok(200)

## A nullable text column reports a null value.
expect Sqlite.Row.nullable_str(Sqlite.Row.from_columns([{ name: "n", value: Null }]), "n") == Ok(Null)

## A nullable text column wraps a present value.
expect Sqlite.Row.nullable_str(Sqlite.Row.from_columns([{ name: "n", value: String("x") }]), "n") == Ok(String("x"))

## A nullable real column wraps a present value.
expect Sqlite.Row.nullable_f64(Sqlite.Row.from_columns([{ name: "n", value: Real(2.5) }]), "n") == Ok(Real(2.5))

## A byte column preserves its bytes.
expect Sqlite.Row.bytes(Sqlite.Row.from_columns([{ name: "b", value: Bytes([1, 2]) }]), "b") == Ok([1, 2])

## The row preserves its column names in order.
expect Sqlite.Row.names(Sqlite.Row.from_columns([{ name: "a", value: Integer(1) }, { name: "b", value: Integer(2) }])) == ["a", "b"]

## The row preserves its column values in order.
expect Sqlite.Row.values(Sqlite.Row.from_columns([{ name: "a", value: Integer(1) }])) == [Integer(1)]

## Open a connection with the service's authority and normalized props.
perform_open! : Host.SqliteOpenArgs => Try(Sqlite.Database, Sqlite.OpenError)
perform_open! = |args|
	match Host.sqlite_open!(args) {
		Ok(db) => Ok(Sqlite.Database.(db))
		Err(LimitExceedsMax(limit)) => Err(LimitExceedsMax(limit))
		Err(PathInvalid) => Err(PathInvalid)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(SqliteError(failure)) => Err(sqlite_err(failure))
		Err(TooManyConnections) => Err(TooManyConnections)
		Err(WorkerPoolFull) => Err(WorkerPoolFull)
	}
