## Discover quoted embed paths in the same order as the staging driver.
AppEmbed := [].{
	paths : Str -> List(Str)
	paths = |text| collect(text, [])
}

collect : Str, List(Str) -> List(Str)
collect = |remaining, found| {
	value = remaining.trim_start()
	after_import = value.drop_prefix("import")
	remainder = after_import.trim_start()
	if after_import != value and remainder != after_import and remainder.starts_with("\"") {
		match remainder.drop_prefix("\"").split_first("\"") {
			Ok({ before, after }) if !before.is_empty() => return next_line(after, found.append(before))
			_ => {}
		}
	}
	next_line(remaining, found)
}

next_line : Str, List(Str) -> List(Str)
next_line = |remaining, found| match remaining.split_first("\n") {
	Ok({ after, .. }) => collect(after, found)
	Err(_) => found
}

## Only anchored quoted imports are collected, including line breaks between tokens.
expect AppEmbed.paths(
	"# import \"comment.png\"\nimport Module\n \timport\n \"images/one.png\" as picture\n"
		.concat("other = \"import wrong\"\n\n import \"嵌入.txt\" as text\n"),
) == ["images/one.png", "嵌入.txt"]

## Empty, unclosed, and unseparated paths are refused by the scanner.
expect [
	AppEmbed.paths("import \"\"\nimport \"valid.bin\""),
	AppEmbed.paths("import \"unclosed.bin"),
	AppEmbed.paths("import\"unseparated.bin\""),
] == [["valid.bin"], [], []]

## Quoted newlines and multiple imports preserve the legacy non-overlapping match.
expect AppEmbed.paths("import \"multi\nline.bin\" import \"same-line.bin\"\nimport \"next.bin\"") == ["multi\nline.bin", "next.bin"]
