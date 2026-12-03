## Encode the pinned asset format's ordered, two-space-indented JSON.
DoomWadJson := [].{
	Value := Str

	render : Value -> Str
	render = |Value.(value)| "${value}\n"

	object : List((Str, Value)) -> Value
	object = |fields| {
		rows = fields.map(|(key, Value.(value))| "${Json.to_str(key)}: ${value}")
		Value.(group("{", "}", rows))
	}

	array : List(Value) -> Value
	array = |items| Value.(group("[", "]", items.map(|Value.(value)| value)))

	text : Str -> Value
	text = |value| Value.(Json.to_str(value))

	number : Str -> Value
	number = |value| Value.(value)

	boolean : Bool -> Value
	boolean = |value| Value.(if (value) "true" else "false")

	null = Value.("null")
}

group : Str, Str, List(Str) -> Str
group = |open, close, entries| {
	if entries.is_empty() {
		return open.concat(close)
	}
	rows = entries.map(|entry| "  ${entry.replace_each("\n", "\n  ")}")
	"${open}\n${Str.join_with(rows, ",\n")}\n${close}"
}

## Preserve explicit field order and indentation, including empty containers.
expect DoomWadJson.render(
	DoomWadJson.object([
		("b", DoomWadJson.array([DoomWadJson.object([]), DoomWadJson.null])),
		("a", DoomWadJson.text("quoted \"value\"")),
	]),
) == "{\n  \"b\": [\n    {},\n    null\n  ],\n  \"a\": \"quoted \\\"value\\\"\"\n}\n"
