## Compiler argument and executable artifact contracts for staged example checks.
import RocOptions

CompilerLanes := [].{
	Command : [Check, Test, Build(Str)]

	## The package budget applies to staged applications in every compiler lane.
	arguments : Command, List(Str), Str, List(Str) -> List(Str)
	arguments = |command, flags, filename, limits| {
		prefix = match command {
			Check => ["check"]
			Test => ["test"]
			Build(opt) => ["build", "--opt=${opt}"]
		}
		prefix.concat(flags).append(filename).concat(limits)
	}

	example_limits : List(Str)
	example_limits = ["--max-transitive-mb=512"]

	executable_name : Str, RocOptions.Host -> Str
	executable_name = |filename, host| {
		stem = filename.drop_suffix(".roc")
		if (host == Windows) "${stem}.exe" else stem
	}

	## Compare the ELF header and dynamic flags and reject text relocations.
	pie : Str -> Try({}, [NotPie, TextRelocations])
	pie = |output| {
		lines = output.split_on("\n")
		dynamic = lines.any(
			|line|
				match line.split_first("Type:") {
					Ok({ after, .. }) => words(after).first() == Ok("DYN")
					Err(NotFound) => False
				},
		)
		flag = lines.any(
			|line|
				match line.split_first("(FLAGS_1)") {
					Ok({ after, .. }) => words(after).contains("PIE")
					Err(NotFound) => False
				},
		)
		if !dynamic or !flag {
			Err(NotPie)
		} else if output.contains("TEXTREL") {
			Err(TextRelocations)
		} else {
			Ok({})
		}
	}

	## Find undefined C23 aliases, including versioned names followed by an index.
	glibc_238_symbols : Str -> List(Str)
	glibc_238_symbols = |output| {
		var $found = Set.empty()
		for line in output.split_on("\n") {
			fields = words(line)
			if fields.get(6) == Ok("UND") {
				match fields.get(7) {
					Ok(name) if name.starts_with("__isoc23_") => {
						$found = $found.insert(name)
					}
					_ => {}
				}
			}
		}
		List.from_iter($found.iter()).sort_with(by_name)
	}

	by_name : Str, Str -> [Before, Same, After]
	by_name = |left, right| by_bytes(left.to_utf8(), right.to_utf8())
}

words : Str -> List(Str)
words = |line| line.replace_each("\t", " ").trim().split_on(" ").keep_if(|word| !word.is_empty())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([a, .. as rest_left], [b, .. as rest_right]) => if (a < b) Before else if (a > b) After else by_bytes(rest_left, rest_right)
	}

## The selected backend precedes the workaround and the staged entrypoint.
expect {
	host = Windows
	plan = RocOptions.plan({ command: Build, source: "examples\\top_down\\main.roc", host })
	flags = RocOptions.args(plan, "Roc compiler version 0.1.0")
	{
		args: CompilerLanes.arguments(Build("speed"), flags, "main.roc", CompilerLanes.example_limits),
		executable: CompilerLanes.executable_name("main.roc", host),
	} == {
		args: ["build", "--opt=speed", "--specialize=yes", "main.roc", "--max-transitive-mb=512"],
		executable: "main.exe",
	}
}

## A dynamic executable needs the PIE flag as well as the DYN header type.
expect {
	valid = "  Type: DYN (Position-Independent Executable file)\n  0x6ffffffb (FLAGS_1) Flags: NOW PIE\n"
	[valid, "  Type: DYN (Shared object file)\n", "${valid}  (TEXTREL) 0x0\n"].map(CompilerLanes.pie)
		== [Ok({}), Err(NotPie), Err(TextRelocations)]
}

## Only undefined C23 names matter, and the version index is not the symbol.
expect CompilerLanes.glibc_238_symbols(
	" 1: 0000 0 FUNC GLOBAL DEFAULT UND __isoc23_strtoul@GLIBC_2.38 (2)\n 2: 0000 0 FUNC GLOBAL DEFAULT UND __isoc23_strtol\n 3: 0400 0 FUNC GLOBAL DEFAULT 11 __isoc23_resolved\n 4: 0000 0 FUNC GLOBAL DEFAULT UND memcpy\n 5: 0000 0 FUNC GLOBAL DEFAULT UND __isoc23_strtol\n",
) == ["__isoc23_strtol", "__isoc23_strtoul@GLIBC_2.38"]
