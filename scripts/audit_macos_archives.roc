#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Env
import cli.OsStr
import cli.Path
import src/MacosArchiveAudit
import src/MacosInterfaceCatalog
import src/Run

Options : {
	archives : List(Path),
	reader : Try(Str, [Missing]),
	output : Try(Path, [Missing]),
	catalog : Try(Path, [Missing]),
	verify_closure : Bool,
}

usage : Str
usage = "usage: scripts/audit_macos_archives.roc --llvm-nm TOOL [--output FILE] [--catalog FILE] [--verify-closure] libhost.a libraylib.a libmsf_gif.a libvpx.a libsqlite3.a"

## Inventory external references in macOS archives without reading an SDK.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments| {
	match parse_options(arguments.map(OsStr.display)) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(BadArguments(message)) => Run.fail!({ message: "${usage}\n${message}", code: 2 })
		Ok(options) => {
			match audit!(options) {
				Ok({}) => Ok({})
				Err(BadInputs(message)) => Run.fail!({ message: "${usage}\n${message}", code: 2 })
				Err(AuditFailed(message)) => Run.fail!({ message, code: 1 })
			}
		}
	}
}

parse_options : List(Str) -> Try(Options, [Help, BadArguments(Str)])
parse_options = |arguments| {
	args = match arguments {
		["--", .. as rest] => rest
		_ => arguments
	}
	defaults : Options
	defaults = { archives: [], reader: Err(Missing), output: Err(Missing), catalog: Err(Missing), verify_closure: False }
	var $options = defaults
	var $remaining = args
	while !$remaining.is_empty() {
		match $remaining {
			[help, ..] if help == "--help" or help == "-h" => return Err(Help)
			["--verify-closure", .. as rest] => {
				$options = { ..$options, verify_closure: True }
				$remaining = rest
			}
			["--", .. as rest] => {
				$options = { ..$options, archives: $options.archives.concat(rest.map(Path.utf8)) }
				$remaining = []
			}
			[argument, .. as rest] => {
				if !argument.starts_with("-") {
					$options = { ..$options, archives: $options.archives.append(Path.utf8(argument)) }
					$remaining = rest
				} else {
					value = match argument.split_first("=") {
						Ok({ before, after }) => { flag: before, value: after, remaining: rest }
						Err(NotFound) => match rest {
							[next, .. as tail] if !next.starts_with("-") => { flag: argument, value: next, remaining: tail }
							_ => return Err(BadArguments("expected a value for ${argument}"))
						}
					}
					$options = match value.flag {
						"--llvm-nm" => { ..$options, reader: Ok(value.value) }
						"--output" => { ..$options, output: Ok(Path.utf8(value.value)) }
						"--catalog" => { ..$options, catalog: Ok(Path.utf8(value.value)) }
						_ => return Err(BadArguments("unrecognized argument: ${argument}"))
					}
					$remaining = value.remaining
				}
			}
			[] => {}
		}
	}
	if $options.reader.is_err() {
		return Err(BadArguments("--llvm-nm is required"))
	}
	if $options.archives.is_empty() {
		return Err(BadArguments("archives are required"))
	}
	Ok($options)
}

audit! : Options => Try({}, [BadInputs(Str), AuditFailed(Str)])
audit! = |options| {
	reader = options.reader ? |_| BadInputs("--llvm-nm is required")
	var $archives = []
	var $resolved = Set.empty()
	for input in options.archives {
		archive = resolve_archive!(input) ? AuditFailed
		location = archive.display()
		if $resolved.contains(location) {
			return Err(BadInputs("duplicate archive inputs"))
		}
		$resolved = $resolved.insert(location)
		name = archive.filename() ? |_| BadInputs("archives must be the complete ordered RocRay macOS input set")
		$archives = $archives.append({ location, name: name.display() })
	}
	if $archives.map(|archive| archive.name) != MacosArchiveAudit.archive_names {
		return Err(BadInputs("archives must be the complete ordered RocRay macOS input set"))
	}
	version = Run.capture!({ program: reader, args: ["--version"] }) ? |cause| AuditFailed(Run.describe(cause))
	var $inspected = []
	for archive in $archives {
		inspection = inspect!(reader, archive) ? AuditFailed
		$inspected = $inspected.append(inspection)
	}
	report = MacosArchiveAudit.report(version.trim(), $inspected)
	json = if options.verify_closure {
		catalog = catalog_symbols!(options.catalog) ? AuditFailed
		classification = MacosArchiveAudit.classify(report.external_symbols, catalog) ? AuditFailed
		Str.concat(Json.to_str(report).drop_suffix("}"), ",\"classification\": ${Json.to_str(classification)}}")
	} else {
		Json.to_str(report)
	}
	match options.output {
		Ok(path) => path.write_utf8!("${json}\n") ? |PathErr(cause, _)| AuditFailed(path_diagnostic(path, cause.to_str()))
		Err(Missing) => Run.say!(json) ? |cause| AuditFailed(Run.describe(cause))
	}
	Ok({})
}

resolve_archive! : Path => Try(Path, Str)
resolve_archive! = |input|
	match input.canonicalize!() {
		Ok(path) => Ok(path)
		Err(PathErr(NotFound, _)) => input.absolute!().map_err(|PathErr(cause, _)| path_diagnostic(input, cause.to_str()))
		Err(PathErr(cause, _)) => Err(path_diagnostic(input, cause.to_str()))
	}

inspect! : Str, { location : Str, name : Str } => Try(MacosArchiveAudit.Inspection, Str)
inspect! = |reader, archive| {
	before = sha256!(archive.location)?
	result = Run.capture_streams!({
		program: reader,
		args: ["--format=posix", "--print-file-name", "--extern-only", "--no-demangle", archive.location],
	}) ? Run.describe
	after = sha256!(archive.location)?
	if before != after {
		return Err("archive changed during inspection: ${archive.location}")
	}
	stderr = Str.from_utf8(result.stderr) ? |_| "llvm-nm stderr is not UTF-8"
	MacosArchiveAudit.inspect({ name: archive.name, path: archive.location, sha256: before, stdout: result.stdout, stderr })
}

sha256! : Str => Try(Str, Str)
sha256! = |archive| {
	output = Run.capture!({ program: "sha256sum", args: ["--", archive] }) ? Run.describe
	match output.split_on(" ").first() {
		Ok(raw) => {
			hash = raw.drop_prefix("\\")
			if (hash.to_utf8().len() == 64) Ok(hash) else Err("could not read SHA-256 digest of ${archive}")
		}
		Err(_) => Err("could not read SHA-256 digest of ${archive}")
	}
}

catalog_symbols! : Try(Path, [Missing]) => Try(Set(Str), Str)
catalog_symbols! = |specified| {
	path = match specified {
		Ok(selected) => selected
		Err(Missing) => default_catalog!()?
	}
	text = path.read_utf8!() ? |PathErr(cause, _)| path_diagnostic(path, cause.to_str())
	MacosInterfaceCatalog.symbols(text)
}

default_catalog! : () => Try(Path, Str)
default_catalog! = || {
	error = "could not locate the reviewed macOS interface catalog. Pass --catalog FILE."
	program = Env.program_name!() ? |_| error
	source = Path.from_os_str(program).canonicalize!() ? |_| error
	directory = source.parent() ? |_| error
	root = directory.parent() ? |_| error
	Ok(root.join("dependencies/macos-interfaces/interfaces.json"))
}

path_diagnostic : Path, Str -> Str
path_diagnostic = |path, cause| "${path.display()}: ${cause}"
