## Command policy and source staging for the tutorial checker.
import RocOptions

Tutorial := [].{
	Command : { program : Str, args : List(Str), cwd : Str, output : [NoBuildOutput, BuildOutput(Str)] }

	Source : { name : Str, path : Str }

	Invocation : [Check(Str), Help, Staged({ compiler : Str, scratch : Str, platform_ref : Str, names : List(Str) })]

	parse : List(Str) -> Try(Invocation, [BadArguments])
	parse = |args|
		parse_cli(
			match args {
				["--", .. as rest] => rest
				_ => args
			},
		)

	## The files the manual includes directly, checked in their original context.
	source_commands : Source, { compiler : Str, root : Str } -> List(Command)
	source_commands = |source, { compiler, root }| [
		{ program: compiler, args: ["fmt", "--check", source.path], cwd: root, output: NoBuildOutput },
		{ program: compiler, args: ["check", source.path], cwd: root, output: NoBuildOutput },
	]

	test_plan : Source, RocOptions.Host -> RocOptions.Plan
	test_plan = |source, host| RocOptions.plan({ command: Test, source: source.path, host })

	## Retain the bounded dependency allowance for locally built platform bundles.
	staged_commands : { directory : Str, build : { cwd : Str, source : Str }, executable : Str }, { compiler : Str, flags : List(Str), root : Str } -> List(Command)
	staged_commands = |staged, { compiler, flags, root }| [
		{ program: compiler, args: ["test"].concat(flags).append("main.roc").append(package_limit), cwd: staged.directory, output: NoBuildOutput },
		{ program: compiler, args: ["build", staged.build.source, "--output=${staged.executable}", package_limit], cwd: staged.build.cwd, output: BuildOutput(staged.executable) },
		{ program: staged.executable, args: ["--host-headless", "--host-headless-frames=60"], cwd: root, output: NoBuildOutput },
	]

	## Rewrite only the first platform reference. The original file is untouched.
	rewrite : { source : Str, platform_ref : Str } -> Try(Str, [MissingPlatformReference])
	rewrite = |{ source, platform_ref }| replace_platform(normalize_newlines(source), platform_ref.replace_each("\\", "/"))

	## Captured subprocess output is reported in stdout, then stderr order.
	failure_lines : { stdout : Str, stderr : Str } -> List(Str)
	failure_lines = |{ stdout, stderr }| {
		combined = "${normalize_newlines(stdout)}${normalize_newlines(stderr)}".trim()
		if (combined.is_empty()) [] else combined.split_on("\n").map(|line| "    ${line}")
	}

	## Report an unmatched substring with the same quoting as the Python entry.
	filter_label : Str -> Str
	filter_label = |filter| {
		escaped = filter.replace_each("\\", "\\\\").replace_each("\t", "\\t").replace_each("\r", "\\r").replace_each("\n", "\\n")
		if filter.contains("'") and !filter.contains("\"") {
			"\"${escaped}\""
		} else {
			"'${escaped.replace_each("'", "\\'")}'"
		}
	}
}

package_limit = "--max-transitive-mb=512"

parse_cli : List(Str) -> Try(Tutorial.Invocation, [BadArguments])
parse_cli = |args|
	match args {
		[] => Ok(Check(""))
		["--help"] | ["-h"] => Ok(Help)
		["--staged", compiler, scratch, platform_ref, name, .. as rest] => {
			names = [name].concat(rest)
			if (names.all(is_tutorial_filename)) Ok(Staged({ compiler, scratch, platform_ref, names })) else Err(BadArguments)
		}
		[filter] if !filter.starts_with("-") => Ok(Check(filter))
		_ => Err(BadArguments)
	}

is_tutorial_filename : Str -> Bool
is_tutorial_filename = |name| name.ends_with(".roc") and !name.contains("/") and !name.contains("\\")

replace_platform : Str, Str -> Try(Str, [MissingPlatformReference])
replace_platform = |source, platform_ref| {
	{ before, after } = Str.split_first(source, "platform") ? |_| MissingPlatformReference
	rest = after.trim_start()
	if !rest.starts_with("\"") {
		suffix = replace_platform(after, platform_ref)?
		Ok("${before}platform${suffix}")
	} else {
		{ after: suffix, .. } = Str.split_first(rest.drop_prefix("\""), "\"") ? |_| MissingPlatformReference
		Ok("${before}platform \"${platform_ref}\"${suffix}")
	}
}

normalize_newlines : Str -> Str
normalize_newlines = |text| text.replace_each("\r\n", "\n").replace_each("\r", "\n")

## No filter selects every tutorial, and a Roc CLI separator can precede it.
expect Tutorial.parse(["--"]) == Ok(Check(""))

## A positional filter is applied to the real filenames.
expect Tutorial.parse(["step3"]) == Ok(Check("step3"))

## A misspelt flag is a usage error.
expect Tutorial.parse(["--unknown"]) == Err(BadArguments)

## Check and format see the original tutorial file from the repository root.
expect Tutorial.source_commands({ name: "step3.roc", path: "/project/docs/tutorial/step3.roc" }, { compiler: "test-roc", root: "/project" }) == [
	{ program: "test-roc", args: ["fmt", "--check", "/project/docs/tutorial/step3.roc"], cwd: "/project", output: NoBuildOutput },
	{ program: "test-roc", args: ["check", "/project/docs/tutorial/step3.roc"], cwd: "/project", output: NoBuildOutput },
]

## Only the affected Windows tutorial tests add the compiler workaround.
expect {
	source = { name: "step3.roc", path: "C:\\project\\docs\\tutorial\\step3.roc" }
	plan = Tutorial.test_plan(source, Windows)
	["Roc compiler version nightly-2026-11-18-a520eed", "Roc compiler version 0.1.0"].map(|version| RocOptions.args(plan, version))
		== [["--no-cache"], []]
}

## Tests run beside staged main.roc. The build uses its chosen cwd and smoke keeps the repository cwd.
expect Tutorial.staged_commands(
	{ directory: "/scratch/step3", build: { cwd: "/scratch", source: "step3/main.roc" }, executable: "/scratch/step3/main.exe" },
	{ compiler: "test-roc", flags: ["--no-cache"], root: "/project" },
) == [
	{ program: "test-roc", args: ["test", "--no-cache", "main.roc", "--max-transitive-mb=512"], cwd: "/scratch/step3", output: NoBuildOutput },
	{ program: "test-roc", args: ["build", "step3/main.roc", "--output=/scratch/step3/main.exe", "--max-transitive-mb=512"], cwd: "/scratch", output: BuildOutput("/scratch/step3/main.exe") },
	{ program: "/scratch/step3/main.exe", args: ["--host-headless", "--host-headless-frames=60"], cwd: "/project", output: NoBuildOutput },
]

## A staged source can point at a served bundle without rewriting the body.
expect Tutorial.rewrite({
	source: "app [Model, program] { rr: platform \"../../platform/main.roc\" }\nbody = \"platform\"",
	platform_ref: "http://127.0.0.1/bundle.tar.zst",
}) == Ok("app [Model, program] { rr: platform \"http://127.0.0.1/bundle.tar.zst\" }\nbody = \"platform\"")

## The legacy stager also rewrites a platform quote with no separating space.
expect Tutorial.rewrite({ source: "app [] { pf: platform\"old\" }", platform_ref: "new" })
	== Ok("app [] { pf: platform \"new\" }")

## A fallback source path remains relative and uses forward slashes on Windows.
expect Tutorial.rewrite({ source: "my_platform_unused\nplatform\t\"old\"", platform_ref: "..\\..\\platform-src\\main.roc" })
	== Ok("my_platform_unused\nplatform \"../../platform-src/main.roc\"")

## A missing platform reference cannot silently test the original dependency.
expect Tutorial.rewrite({ source: "app [] {}", platform_ref: "other.roc" }) == Err(MissingPlatformReference)

## A failed command preserves the combined diagnostics and normalizes Windows newlines.
expect Tutorial.failure_lines({ stdout: "  one\r\n", stderr: "two\r\n\r\nthree\n" })
	== ["    one", "    two", "    ", "    three"]

## A failed command can have no diagnostic output.
expect Tutorial.failure_lines({ stdout: "", stderr: "" }) == []

## An unmatched filter with an apostrophe is quoted without losing it.
expect Tutorial.filter_label("step'7") == "\"step'7\""

## The staging supervisor passes only tutorial filenames.
expect Tutorial.parse(["--staged", "roc", "/tmp/scratch", "../../platform-src/main.roc", "../step1.roc"]) == Err(BadArguments)

## Platform-reference rewriting reads native text line endings as newlines.
expect Tutorial.rewrite({ source: "app [] { pf: platform \"old\" }\r\nnext\r", platform_ref: "new" })
	== Ok("app [] { pf: platform \"new\" }\nnext\n")
