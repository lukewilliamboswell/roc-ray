## The published examples suite and its compile and runtime contracts.
import ApiDocsRepr
import RocOptions

ExamplesArchive := [].{
	Case : [Skip({ name : Str, reason : Str }), Run(Expectations)]
	Expectations : { name : Str, args : List(Str), stdin : Str, stdout : Str, stderr : Str, exit_code : I32 }
	App : { path : Str, run : List(Str), build_args : List(Str), cases : List(Case) }
	Suite : { release : Str, dependency : Str, apps : List(App) }
	Output : [TimedOut, Exited({ code : I32, stdout : Str, stderr : Str })]
	Error : [MalformedSpec, ExpectedOneDependency, WrongBundle(Str)]
	Compile : { check : List(Str), build : List(Str) }

	## Decode only the fields used by the release gate.
	parse : Str, Str -> Try(Suite, Error)
	parse = |text, bundle| {
		raw : RawSuite
		raw = Json.parse(text) ? |_| MalformedSpec
		dependency = match raw.dependencies {
			[url] => url
			_ => return Err(ExpectedOneDependency)
		}
		if !dependency.ends_with("/${bundle}") {
			return Err(WrongBundle(dependency))
		}
		apps = raw.apps.map_try(decode_app)?
		Ok({ release: raw.release, dependency, apps })
	}

	## Scope workarounds to the original example path, deduplicating build flags
	## without changing their first occurrence.
	compile : App, { host : RocOptions.Host, version : Str, executable : Str, dependency : Str, local_url : Str } -> Compile
	compile = |example, { host, version, executable, dependency, local_url }| {
		replacement = ["--replace-dep", dependency, local_url]
		check = RocOptions.args(RocOptions.plan({ command: Check, source: example.path, host }), version)
		build = RocOptions.args(RocOptions.plan({ command: Build, source: example.path, host }), version)
		flags = build.concat(example.build_args).fold([], |unique, flag| if (unique.contains(flag)) unique else unique.append(flag))
		{
			check: ["check", example.path].concat(check).concat(replacement),
			build: ["build", example.path].concat(flags).concat(["--opt=dev", "--output=${executable}"]).concat(replacement),
		}
	}

	## A case runs its own command or the just-built executable directly.
	runtime : App, { executable : Str, suite : Str } -> List(Str)
	runtime = |example, { executable, suite }|
		if (example.run.is_empty()) [executable] else example.run.map(|arg| arg.replace_each("{executable}", executable).replace_each("{suite}", suite))

	## Compare exact decoded output and native return code independently.
	compare : Expectations, Output -> List(Str)
	compare = |expected, output| match output {
		TimedOut => ["timed out after ${case_timeout_seconds.to_str()} s"]
		Exited({ code, stdout, stderr }) => {
			status = if (code == expected.exit_code) [] else ["exit code ${code.to_str()}, expected ${expected.exit_code.to_str()}"]
			if stdout == expected.stdout and stderr == expected.stderr {
				return status
			}
			ranges = ApiDocsRepr.nonprinting({})
			status.concat(difference(ranges, { stream: "stdout", actual: stdout, expected: expected.stdout }))
				.concat(difference(ranges, { stream: "stderr", actual: stderr, expected: expected.stderr }))
		}
	}

	compile_timeout_seconds : U64
	compile_timeout_seconds = 300

	case_timeout_seconds : U64
	case_timeout_seconds = 10
}

RawSuite : { release : Str, dependencies : List(Str), apps : List(RawApp) }

RawApp : { path : Str, run : Try(List(Str), [Missing]), build_args : Try(List(Str), [Missing]), cases : List(RawCase) }

RawCase : {
	name : Str,
	skip : Try({ reason : Str }, [Missing]),
	args : Try(List(Str), [Missing]),
	stdin : Try(Str, [Missing]),
	stdout : Try(Str, [Missing]),
	stderr : Try(Str, [Missing]),
	exit_code : Try(I32, [Missing]),
}

decode_app : RawApp -> Try(ExamplesArchive.App, ExamplesArchive.Error)
decode_app = |example| {
	cases = example.cases.map_try(decode_case)?
	Ok({ path: example.path, cases, run: example.run ?? [], build_args: example.build_args ?? [] })
}

decode_case : RawCase -> Try(ExamplesArchive.Case, ExamplesArchive.Error)
decode_case = |item| {
	name = item.name
	match item.skip {
		Ok({ reason }) => Ok(Skip({ name, reason }))
		Err(Missing) => {
			args = item.args ? |_| MalformedSpec
			stdin = item.stdin ? |_| MalformedSpec
			stdout = item.stdout ? |_| MalformedSpec
			stderr = item.stderr ? |_| MalformedSpec
			exit_code = item.exit_code ? |_| MalformedSpec
			Ok(Run({ name, args, stdin, stdout, stderr, exit_code }))
		}
	}
}

difference : ApiDocsRepr.Nonprinting, { stream : Str, actual : Str, expected : Str } -> List(Str)
difference = |ranges, { stream, actual, expected }| {
	if actual == expected {
		return []
	}
	got = ApiDocsRepr.prefix(ranges, { text: actual, limit: actual.to_utf8().len() })
	wanted = ApiDocsRepr.prefix(ranges, { text: expected, limit: expected.to_utf8().len() })
	["${stream} was ${got}, expected ${wanted}"]
}

fixture = "{ \"schema_version\": 1, \"release\": \"0.14.0\", \"dependencies\": [\"https://example.test/default.tar.zst\"],\n    \"apps\": [{ \"path\": \"examples/top_down/main.roc\", \"cases\": [\n      { \"name\": \"skip-only\", \"skip\": { \"reason\": \"fixture\" } },\n      { \"name\": \"headless\", \"args\": [\"--flag\"], \"stdin\": \"a\", \"stdout\": \"b\", \"stderr\": \"\", \"exit_code\": -15 }\n    ] }] }"

## Published specs accept defaulted example options and skip-only cases.
expect {
	parsed = ExamplesArchive.parse(fixture, "default.tar.zst")?
	{
		dependency: parsed.dependency,
		apps: parsed.apps,
	} == {
		dependency: "https://example.test/default.tar.zst",
		apps: [
			{
				path: "examples/top_down/main.roc",
				run: [],
				build_args: [],
				cases: [Skip({ name: "skip-only", reason: "fixture" }), Run({ name: "headless", args: ["--flag"], stdin: "a", stdout: "b", stderr: "", exit_code: -15 })],
			},
		],
	}
}

## Bundle admission rejects unrelated filenames and multiple dependencies.
expect {
	evidence = "https://example.test/default.tar.zst"
	{
		wrong: ExamplesArchive.parse(fixture, "wayland.tar.zst"),
		multiple: ExamplesArchive.parse(fixture.replace_each("[\"${evidence}\"]", "[\"${evidence}\", \"${evidence}\"]"), "default.tar.zst"),
		malformed: ExamplesArchive.parse("{}", "default.tar.zst"),
	} == { wrong: Err(WrongBundle(evidence)), multiple: Err(ExpectedOneDependency), malformed: Err(MalformedSpec) }
}

## Checks and builds keep the exact override ordering and deduplicate specialization.
expect {
	example = { path: "examples/top_down/main.roc", run: [], build_args: ["--specialize=yes", "--extra", "--extra"], cases: [] }
	ExamplesArchive.compile(example, { host: Other, version: "Roc compiler version nightly-2026-11-24-ff5e544", executable: "binary", dependency: "public", local_url: "loopback" })
		== {
			check: ["check", example.path, "--no-cache", "--replace-dep", "public", "loopback"],
			build: ["build", example.path, "--specialize=yes", "--extra", "--opt=dev", "--output=binary", "--replace-dep", "public", "loopback"],
		}
}

## Runtime templates substitute executable and suite paths without shell splitting.
expect {
	example = { path: "example", run: ["python3", "{suite}/smoke.py", "{executable}"], build_args: [], cases: [] }
	ExamplesArchive.runtime(example, { executable: "/tmp/binary name", suite: "/tmp/suite name" }) == ["python3", "/tmp/suite name/smoke.py", "/tmp/binary name"]
}

## Case comparisons retain timeout, failure ordering, CRLF and stderr spelling.
expect {
	expected = { name: "a", args: [], stdin: "", stdout: "hello\r\n", stderr: "", exit_code: 3 }
	{
		timeout: ExamplesArchive.compare(expected, TimedOut),
		mismatch: ExamplesArchive.compare(expected, Exited({ code: -15, stdout: "hello\n", stderr: "err" })),
		match_output: ExamplesArchive.compare(expected, Exited({ code: 3, stdout: "hello\r\n", stderr: "" })),
	} == {
		timeout: ["timed out after 10 s"],
		mismatch: ["exit code -15, expected 3", "stdout was 'hello\\n', expected 'hello\\r\\n'", "stderr was 'err', expected ''"],
		match_output: [],
	}
}
