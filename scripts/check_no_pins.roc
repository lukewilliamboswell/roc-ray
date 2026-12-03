#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.IOErr
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout
import src/Pins

## Fail when anything outside `scripts/` names a Roc compiler. Run from the
## repository root.
##
## The platform, its examples and its tests carry no `roc` header field and are
## tested with the latest nightly; the repository has no `.roc-version` and no
## `.github/roc-nightly.json`. Every script under `scripts/` runs on
## `roc-stable`, the nightly `Blueprint.roc` fetches: its first line is the
## `roc-stable` shebang, and a `roc` field, where a script has one, names that
## same nightly.
##
## It reads the files Git tracks or would add, and runs no compiler.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	if !args.is_empty() {
		_ = Stderr.line!("usage: scripts/check_no_pins.roc")
		return Err(Exit(2))
	}
	match run!({}) {
		Ok({}) => Ok({})
		Err(error) => {
			message = match error {
				ScriptFailed => return Err(Exit(1))
				OutputNotUtf8(program) => "${program} wrote invalid UTF-8 to stdout"
				FileLookupFailed(path, cause) => "could not inspect ${path}: ${cause.to_str()}"
				NotARegularFile(path) => "expected a regular file at ${path}"
			}
			_ = Stderr.line!("error: ${message}")
			Err(Exit(1))
		}
	}
}

run! : {} => Try({}, [ScriptFailed, OutputNotUtf8(Str), FileLookupFailed(Str, IOErr), NotARegularFile(Str)])
run! = |{}| {
	stable = match Pins.stable_tag(read!("Blueprint.roc")?) {
		Ok(tag) => tag
		Err(NoStableCompiler) => return fail!("Blueprint.roc does not fetch roc-stable with Recipes.roc_nightly(\"<tag>\")")
	}

	listing = capture!("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard"])?
	paths = listing.split_on("\u(0)").keep_if(|path| !path.is_empty())

	var $problems = []
	var $checked = 0.U64
	for path in paths {
		retired_pin = Pins.is_retired_pin_file(path)
		if retired_pin or path.ends_with(".roc") {
			match look_up_file!(path)? {
				DeletedInWorkingTree => {}
				Present if retired_pin => {
					$problems = $problems.append("${path}: the platform and its applications use the latest nightly; remove this file")
				}
				Present => {
					source = read!(path)?
					$checked = $checked + 1
					if Pins.may_pin(path) {
						match Pins.roc_pin(source) {
							Ok(tag) if tag != stable => {
								$problems = $problems.append("${path}: names roc \"${tag}\", but Blueprint.roc runs the scripts on roc-stable ${stable}")
							}
							Err(MalformedPin) => {
								$problems = $problems.append("${path}: the roc header field must be one quoted nightly tag")
							}
							_ => {}
						}
						if Pins.is_script(path) and !Pins.has_stable_shebang(source) {
							$problems = $problems.append("${path}: a script must start with #!/usr/bin/env roc-stable")
						}
					} else {
						match Pins.roc_pin(source) {
							Err(NoPin) => {}
							_ => {
								$problems = $problems.append("${path}: only scripts/ names a compiler; remove the roc header field")
							}
						}
					}
				}
			}
		}
	}

	if !$problems.is_empty() {
		return fail!("compiler pins:\n  ${Str.join_with($problems, "\n  ")}")
	}
	say!("PASS ${$checked.to_str()} Roc files: only scripts/ names a compiler, and the scripts run on roc-stable ${stable}")
}

# A path Git lists can be deleted in the working tree and not yet staged.
look_up_file! : Str => Try([Present, DeletedInWorkingTree], [FileLookupFailed(Str, IOErr), NotARegularFile(Str)])
look_up_file! = |path| file_lookup(path, Path.type!(Path.unix(path)))

file_lookup : Str, Try([IsFile, IsDir, IsSymLink, IsOther], [PathErr(IOErr, Path)]) -> Try([Present, DeletedInWorkingTree], [FileLookupFailed(Str, IOErr), NotARegularFile(Str)])
file_lookup = |path, result|
	match result {
		Ok(IsFile) => Ok(Present)
		Ok(_) => Err(NotARegularFile(path))
		Err(PathErr(NotFound, _)) => Ok(DeletedInWorkingTree)
		Err(PathErr(cause, _)) => Err(FileLookupFailed(path, cause))
	}

## A regular Git-listed source must be checked.
expect file_lookup("source.roc", Ok(IsFile)) == Ok(Present)

## A missing worktree file can still appear in the Git index.
expect file_lookup("source.roc", Err(PathErr(NotFound, Path.unix("source.roc")))) == Ok(DeletedInWorkingTree)

## An inaccessible source fails with the underlying lookup error.
expect file_lookup("source.roc", Err(PathErr(PermissionDenied, Path.unix("source.roc")))) == Err(FileLookupFailed("source.roc", PermissionDenied))

## A Git-listed source replaced by a symlink is not treated as deleted.
expect file_lookup("source.roc", Ok(IsSymLink)) == Err(NotARegularFile("source.roc"))

read! : Str => Try(Str, [ScriptFailed])
read! = |path|
	match Path.read_utf8!(Path.unix(path)) {
		Ok(text) => Ok(text)
		Err(_) => fail!("could not read ${path}")
	}

say! : Str => Try({}, [ScriptFailed])
say! = |message|
	match Stdout.line!(message) {
		Ok({}) => Ok({})
		Err(_) => Err(ScriptFailed)
	}

fail! : Str => Try(_, [ScriptFailed])
fail! = |message| {
	_ = Stderr.line!("error: ${message}")
	Err(ScriptFailed)
}

## The standard output of a program that must exit 0.
capture! : Str, List(Str) => Try(Str, [ScriptFailed, OutputNotUtf8(Str)])
capture! = |program, args|
	match Cmd.run!(OsStr.from_str(program), args.map(OsStr.from_str)) {
		Ok(output) =>
			match output.status {
				Exited(0) => decode_stdout(program, output.stdout_bytes)
				_ => fail!("${program} ${Str.join_with(args, " ")} failed: ${Str.from_utf8_lossy(output.stderr_bytes)}")
			}
		Err(_) => fail!("could not run ${program}")
	}

decode_stdout : Str, List(U8) -> Try(Str, [OutputNotUtf8(Str)])
decode_stdout = |program, bytes| Str.from_utf8(bytes).map_err(|_| OutputNotUtf8(program))

## Git path separators and valid non-ASCII names survive decoding.
expect decode_stdout("git", "café.roc\u(0)".to_utf8()) == Ok("café.roc\u(0)")

## An invalid Git path byte is reported with the program that wrote it.
expect decode_stdout("git", [0xFF, 0]) == Err(OutputNotUtf8("git"))
