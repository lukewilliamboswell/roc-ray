#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import cli.Stdout
import src/ReleaseNotes
import src/Run

Failure : [
	UnreadableNotes(Str),
	UnknownScriptPath,
	InvalidClassification,
	ConversionError(Str),
	HelperFailed({ phase : Str, cause : Cmd.Err }),
	HelperInterrupted(Str),
	HelperSignaled({ phase : Str, signal : I32 }),
]

## Convert the manual's authored notes to the GitHub release format.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args|
	match args {
		[file] => {
			path = Path.from_os_str(file)
			match convert!(path) {
				Ok(markdown) => Stdout.write!(markdown).map_err(|_| Exit(1))
				Err(ConversionError(message)) => Run.fail!({ message: "error: ${file.display()}: ${message}", code: 1 })
				Err(error) => Run.fail!({ message: "error: ${describe(error)}", code: 1 })
			}
		}
		_ => Run.fail!({ message: "usage: scripts/release_notes_markdown.roc NOTES.adoc", code: 2 })
	}

convert! : Path => Try(Str, Failure)
convert! = |path| {
	source = path.read_utf8!() ? |PathErr(cause, _)| UnreadableNotes("${path.display()}: ${cause.to_str()}")
	script = Env.program_name!() ? |_| UnknownScriptPath
	parent = Path.from_os_str(script).parent().map_err(|_| UnknownScriptPath)?
	helper = parent.join("src").join("release_notes_inline.pl")
	marked = run!({ helper, phase: "classify", json: Json.to_str(source) })?
	lines = classify(marked, [])?
	draft = ReleaseNotes.plan(lines)
	replacements =
		if draft.inline.is_empty() {
			[]
		} else {
			run!({ helper, phase: "inline", json: Json.to_str(draft.inline) })?
		}
	ReleaseNotes.render(draft, replacements).map_err(
		|error|
			match error {
				BadLine({ number, detail }) => ConversionError("line ${number.to_str()}: ${detail}")
				InvalidInlineOutput => InvalidClassification
			},
	)
}

classify : List(Str), List(ReleaseNotes.SourceLine) -> Try(List(ReleaseNotes.SourceLine), Failure)
classify = |fields, lines|
	match fields {
		[] => Ok(lines)
		[label, text, quoted, .. as rest] => {
			kind : ReleaseNotes.Kind
			kind = match label {
				"plain" => Plain
				"anchor" => Anchor
				"source" => SourceBlock
				"table" => Table
				"table-header" => TableWithHeader
				_ => return Err(InvalidClassification)
			}
			classify(rest, lines.append({ text, kind, quoted }))
		}
		_ => Err(InvalidClassification)
	}

run! : { helper : Path, phase : Str, json : Str } => Try(List(Str), Failure)
run! = |{ helper, phase, json }|
	match Cmd.new("perl").args([helper.to_os_str(), OsStr.from_str(phase)]).stdin(Bytes(json.to_utf8())).output_limit(NoLimit).run!() {
		Err(CmdErr(cause)) => Err(HelperFailed({ phase, cause }))
		Err(Interrupted) => Err(HelperInterrupted(phase))
		Ok(output) =>
			match output.status {
				Exited(0) => fields(output.stdout_bytes, [])
				Exited(_) => Err(ConversionError(Str.from_utf8_lossy(output.stderr_bytes).trim_end()))
				Signaled(signal) => Err(HelperSignaled({ phase, signal }))
			}
	}

fields : List(U8), List(Str) -> Try(List(Str), Failure)
fields = |bytes, found|
	match bytes {
		[] => Ok(found)
		[a, b, c, d, .. as rest] => {
			length = [a, b, c, d].fold(0.U64, |size, byte| 256 * size + byte.to_u64())
			if rest.len() < length {
				return Err(InvalidClassification)
			}
			text = Str.from_utf8(rest.take_first(length)).map_err(|_| InvalidClassification)?
			fields(rest.drop_first(length), found.append(text))
		}
		_ => Err(InvalidClassification)
	}

## A field can carry an embedded NUL, and an empty field remains present.
expect fields([0, 0, 0, 3, 'a', 0, 'b', 0, 0, 0, 0], []) == Ok(["a\u(0)b", ""])

## A field with incomplete payload data is invalid.
expect fields([0, 0, 0, 2, 'a'], []) == Err(InvalidClassification)

describe : Failure -> Str
describe = |error|
	match error {
		UnreadableNotes(message) | ConversionError(message) => message
		UnknownScriptPath => "Could not locate the release-notes inline helper."
		InvalidClassification => "The release-notes inline helper returned invalid data."
		HelperFailed({ phase, cause }) => "Could not run release-notes ${phase}. ${cause.to_str()}"
		HelperInterrupted(phase) => "Release-notes ${phase} was interrupted."
		HelperSignaled({ phase, signal }) => "Release-notes ${phase} terminated with signal ${signal.to_str()}."
	}

## Invalid lexical responses cannot change the document's line numbering.
expect classify(["source"], []) == Err(InvalidClassification)
