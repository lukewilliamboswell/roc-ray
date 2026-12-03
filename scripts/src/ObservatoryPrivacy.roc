package [] { cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst" }

import cli.Path
import ObservatoryCapture

## Check a stopped capture for caller-supplied privacy sentinels.
ObservatoryPrivacy := [].{

	## Return sorted, distinct matches from raw bytes or SQLite TEXT cells.
	## SQLite evaluates text matches in its own encoding. No cell contents
	## enter the command output or report, except a supplied sentinel.
	leaks! : Path, List(List(U8)) => Try(List(Str), ObservatoryCapture.Error)
	leaks! = |path, sentinels| {
		raw = path.read_bytes!() ? |PathErr(cause, failed)| Failed("could not read ${failed.display()}: ${cause.to_str()}")
		tables : List({ name : Str })
		tables = ObservatoryCapture.query_finalized!(path, "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name", Json.parse)?
		var $found = Set.empty()
		var $pending = []
		for bytes in sentinels {
			if contains_bytes(raw, bytes) {
				$found = $found.insert(Str.from_utf8_lossy(bytes))
			} else {
				match Str.from_utf8(bytes) {
					Ok(text) => {
						$pending = $pending.append(text)
					}
					Err(_) => {}
				}
			}
		}
		for table in tables {
			if $pending.is_empty() {
				break
			}
			columns : List({ name : Str })
			columns = ObservatoryCapture.query_finalized!(
				path,
				"SELECT name FROM pragma_table_info(${literal(table.name)}) WHERE instr(upper(type), 'TEXT') > 0",
				Json.parse,
			)?
			if !columns.is_empty() {
				matches = matches!(path, table.name, columns.map(|col| col.name), $pending)?
				for sentinel in matches {
					$found = $found.insert(sentinel)
				}
				$pending = $pending.keep_if(|sentinel| !$found.contains(sentinel))
			}
		}
		Ok($found.to_list().sort_with(|a, b| order_bytes(a.to_utf8(), b.to_utf8())))
	}
}

contains_bytes : List(U8), List(U8) -> Bool
contains_bytes = |bytes, needle|
	if bytes.starts_with(needle) {
		True
	} else if bytes.len() <= needle.len() {
		False
	} else {
		contains_bytes(bytes.drop_first(1), needle)
	}

matches! : Path, Str, List(Str), List(Str) => Try(List(Str), ObservatoryCapture.Error)
matches! = |path, table, columns, sentinels| {
	var $statements = []
	var $index = 0.U64
	for text in sentinels {
		value = literal(text)
		predicates = columns.map(
			|column| {
				name = identifier(column)
				"(typeof(${name}) = 'text' AND instr(${name}, ${value}) > 0)"
			},
		)
		where_clause = Str.join_with(predicates, " OR ")
		check = "SELECT ${$index.to_str()} AS position WHERE EXISTS(SELECT 1 FROM ${identifier(table)} WHERE ${where_clause})"
		$statements = $statements.append(check)
		$index = $index + 1
	}
	rows : List({ position : U64 })
	rows = ObservatoryCapture.query_finalized!(path, Str.join_with($statements, " UNION ALL "), Json.parse)?
	rows.map_try(|row| sentinels.get(row.position).map_err(|_| Failed("invalid sentinel position from SQLite")))
}

identifier : Str -> Str
identifier = |name| "\"${name.replace_each("\"", "\"\"")}\""

literal : Str -> Str
literal = |text| {
	# SQLite accepts NUL in expressions via char(0), but not in SQL text.
	fragments = text.split_on("\u(0)").map(|part| "'${part.replace_each("'", "''")}'")
	"(${Str.join_with(fragments, " || char(0) || ")})"
}

order_bytes : List(U8), List(U8) -> [Before, Same, After]
order_bytes = |a, b|
	match (a, b) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as xs], [y, .. as ys]) => if (x < y) Before else if (x > y) After else order_bytes(xs, ys)
	}

## Read a binary sentinel as bytes even if the surrounding file is invalid UTF-8.
expect contains_bytes([0xFF, 0xA0, 0x41, 0x42, 0x00], [0x41, 0x42]) and !contains_bytes([0x41], [0x41, 0x42])

## Keep SQLite identifiers and text values in their respective quoting rules.
expect identifier("odd\"name") == "\"odd\"\"name\"" and literal("a'b\u(0)ç") == "('a''b' || char(0) || 'ç')"
