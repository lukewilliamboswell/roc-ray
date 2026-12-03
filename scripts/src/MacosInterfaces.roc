## Render project-authored TBD v4 interfaces without using SDK content.
MacosInterfaces := [].{
	target : Str
	target = "x86_64-macos+arm64-macos"

	## Use lexical byte order for observed and generated linker names.
	by_name : Str, Str -> [Before, Same, After]
	by_name = |left, right| by_bytes(left.to_utf8(), right.to_utf8())

	render : { install_name : Str, reexports : List(Str), symbols : List(Str) } -> Str
	render = |{ install_name, reexports, symbols }| {
		target_list = "[ x86_64-macos, arm64-macos ]"
		lines = ["--- !tapi-tbd", "tbd-version: 4", "targets: ${target_list}", "install-name: '${install_name}'"]
		libraries = if reexports.is_empty() {
			[]
		} else {
			["reexported-libraries:", "  - targets: ${target_list}", "    libraries:"].concat(items(reexports))
		}
		exports = if symbols.is_empty() {
			[]
		} else {
			["exports:", "  - targets: ${target_list}", "    symbols:"].concat(items(symbols))
		}
		Str.join_with(lines.concat(libraries).concat(exports).concat(["...", ""]), "\n")
	}
}

items : List(Str) -> List(Str)
items = |names| names.sort_with(MacosInterfaces.by_name).map(|name| "      - '${name}'")

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as xs], [y, .. as ys]) => if (x < y) Before else if (x > y) After else by_bytes(xs, ys)
	}

## Empty export and reexport sections are omitted.
expect MacosInterfaces.render({ install_name: "/usr/lib/libSystem.B.dylib", reexports: [], symbols: [] })
	== "--- !tapi-tbd\ntbd-version: 4\ntargets: [ x86_64-macos, arm64-macos ]\ninstall-name: '/usr/lib/libSystem.B.dylib'\n...\n"

## Reexports and symbols have independent lexical ordering.
expect {
	result = MacosInterfaces.render({ install_name: "/usr/lib/libSystem.B.dylib", reexports: ["/usr/lib/z", "/usr/lib/a"], symbols: ["_z", "$a"] })
	result.split_on("\n").drop_first(4) == [
		"reexported-libraries:",
		"  - targets: [ x86_64-macos, arm64-macos ]",
		"    libraries:",
		"      - '/usr/lib/a'",
		"      - '/usr/lib/z'",
		"exports:",
		"  - targets: [ x86_64-macos, arm64-macos ]",
		"    symbols:",
		"      - '$a'",
		"      - '_z'",
		"...",
		"",
	]
}
