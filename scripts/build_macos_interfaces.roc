#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Env
import cli.File
import cli.OsStr
import cli.Path
import src/DependencyTar
import src/MacosInterfaceCatalog
import src/MacosInterfaces
import src/Run

Destination : [ArchiveDir(Path), Tree(Path)]

Payload : { catalog_digest : Str, files : List(DependencyTar.Member) }

archive_name = "macos-interfaces-macos-sysroot.tar"

## Build the reviewed macOS interface payload without accessing an SDK.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	usage = "usage: scripts/build_macos_interfaces.roc (--output DIR | --tree DIRECTORY)"
	match parse(args) {
		Ok(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Ok(Build(destination)) =>
			match build!(destination) {
				Ok(path) => Run.say!(path.display()).map_err(|_| Exit(1))
				Err(message) => Run.fail!({ message, code: 1 })
			}
		Err(Usage) => Run.fail!({ message: usage, code: 2 })
	}
}

parse : List(OsStr) -> Try([Help, Build(Destination)], [Usage])
parse = |args|
	match args {
		[flag, path] if flag == OsStr.from_str("--output") => Ok(Build(ArchiveDir(Path.from_os_str(path))))
		[flag, path] if flag == OsStr.from_str("--tree") => Ok(Build(Tree(Path.from_os_str(path))))
		[flag] if flag == OsStr.from_str("--help") or flag == OsStr.from_str("-h") => Ok(Help)
		[flag] =>
			match flag.display().split_first("=") {
				Ok({ before: "--output", after }) => Ok(Build(ArchiveDir(Path.utf8(after))))
				Ok({ before: "--tree", after }) => Ok(Build(Tree(Path.utf8(after))))
				_ => Err(Usage)
			}
		_ => Err(Usage)
	}

build! : Destination => Try(Path, Str)
build! = |destination| {
	program = Env.program_name!() ? |_| "could not locate the macOS interface generator"
	entry = Path.from_os_str(program).canonicalize!() ? path_error
	directory = entry.parent() ? |_| "could not locate the generator's source directory"
	root = directory.parent() ? |_| "could not locate the source tree"
	inputs = root.join("dependencies/macos-interfaces")
	payload = load!({ entry, inputs })?
	match destination {
		ArchiveDir(output) => write_archive!(payload, output)
		Tree(path) => write_tree!(payload.files, path)
	}
}

load! : { entry : Path, inputs : Path } => Try(Payload, Str)
load! = |{ entry, inputs }| {
	catalog = inputs.join("interfaces.json").read_bytes!() ? path_error
	provenance = inputs.join("PROVENANCE.md").read_bytes!() ? path_error
	generator = entry.read_bytes!() ? path_error
	text = Str.from_utf8(catalog) ? |_| "macOS interface catalog must be UTF-8"
	interfaces = MacosInterfaceCatalog.read(text)?
	var $members = []
	var $files_sha256 = Dict.empty()
	for library in interfaces {
		name = library.path
		DependencyTar.validate_name("targets/macos-sysroot/${name}") ? |_| "invalid macOS interface archive path: ${name}"
		bytes = MacosInterfaces.render({ install_name: library.install_name, reexports: library.reexports, symbols: library.symbols }).to_utf8()
		digest = sha256!(bytes)?
		$files_sha256 = $files_sha256.insert(name, digest)
		$members = $members.append({ name, bytes })
	}
	catalog_digest = sha256!(catalog)?
	generator_digest = sha256!(generator)?
	provenance_digest = sha256!(provenance)?
	manifest = Json.to_str({
		schema_version: 1.U64,
		origin: "project-generated-macos-interfaces",
		target: MacosInterfaces.target,
		catalog_sha256: catalog_digest,
		generator_sha256: generator_digest,
		provenance_sha256: provenance_digest,
		files_sha256: $files_sha256,
	})
	Ok({
		catalog_digest,
		files: $members.concat([
			{ name: "interfaces.json", bytes: catalog },
			{ name: "PROVENANCE.md", bytes: provenance },
			{ name: "manifest.json", bytes: "${manifest}\n".to_utf8() },
		]),
	})
}

write_archive! : Payload, Path => Try(Path, Str)
write_archive! = |payload, output| {
	var $inventory = Dict.empty()
	files = payload.files.map(|member| { ..member, name: "targets/macos-sysroot/${member.name}" })
	for member in files {
		digest = sha256!(member.bytes)?
		$inventory = $inventory.insert(member.name, { sha256: digest, size: member.bytes.len() })
	}
	manifest = Json.to_str({
		schema_version: 1.U64,
		name: "macos-interfaces",
		target: "macos-sysroot",
		catalog_sha256: payload.catalog_digest,
		files: $inventory,
	})
	bytes = DependencyTar.pack(files.append({ name: "dependency.json", bytes: "${manifest}\n".to_utf8() })) ? |_| "could not encode macOS interface archive"
	output.create_all!() ? path_error
	directory = output.canonicalize!() ? path_error
	archive = directory.join(archive_name)
	scratch = temp!(directory)?
	pending = scratch.join(archive_name)
	result = publish_archive!(pending, archive, bytes)
	finish!(scratch, result.map_ok(|_| archive))
}

publish_archive! : Path, Path, List(U8) => Try({}, Str)
publish_archive! = |pending, destination, data| {
	pending.write_bytes!(data) ? path_error
	pending.set_permissions!(OwnerOnly) ? path_error
	pending.hard_link!(destination).map_err(|PathErr(cause, _)| "${destination.display()}: ${cause.to_str()}")
}

write_tree! : List(DependencyTar.Member), Path => Try(Path, Str)
write_tree! = |files, output| {
	absolute = output.absolute!() ? path_error
	require_new_tree!(absolute)?
	parent = absolute.parent() ? |_| "interface tree destination needs a parent directory"
	parent.create_all!() ? path_error
	directory = parent.canonicalize!() ? path_error
	scratch = temp!(directory)?
	pending = scratch.join("macos-sysroot")
	result = publish_tree!(files, pending, absolute)
	finish!(scratch, result.map_ok(|_| absolute))
}

publish_tree! : List(DependencyTar.Member), Path, Path => Try({}, Str)
publish_tree! = |files, pending, destination| {
	pending.create_dir!() ? path_error
	for member in files {
		file = pending.join(member.name)
		parent = file.parent() ? |_| "interface file needs a parent directory: ${member.name}"
		parent.create_all!() ? path_error
		File.with_writer!(file, RequireNew, {}, |writer| writer.write_bytes!(member.bytes)) ? |error|
			match error {
				PathErr(cause, path) => path_error(PathErr(cause, path))
				FileErr(cause) => "${file.display()}: ${cause.to_str()}"
			}
	}
	require_new_tree!(destination)?
	Path.rename!(pending, destination).map_err(path_error)
}

require_new_tree! : Path => Try({}, Str)
require_new_tree! = |path|
	match path.type!() {
		Err(PathErr(NotFound, _)) => Ok({})
		Ok(_) => Err("interface tree destination already exists: ${path.display()}")
		Err(error) => Err(path_error(error))
	}

temp! : Path => Try(Path, Str)
temp! = |parent| Env.create_temp_dir_in!(parent, ".macos-interfaces-").map_err(|TempDirErr(cause)| "${parent.display()}: ${cause.to_str()}")

finish! : Path, Try(Path, Str) => Try(Path, Str)
finish! = |scratch, result|
	match (result, scratch.delete_all!()) {
		(Ok(path), Ok({})) => Ok(path)
		(Err(message), Ok({})) => Err(message)
		(Ok(_), Err(error)) => Err(path_error(error))
		(Err(message), Err(error)) => Err("${message}\n${path_error(error)}")
	}

sha256! : List(U8) => Try(Str, Str)
sha256! = |input| {
	output = Run.capture_input!({ program: "sha256sum", args: [] }, input) ? Run.describe
	match output.split_on(" ").first() {
		Ok(sum) if sum.to_utf8().len() == 64 => Ok(sum)
		_ => Err("could not read SHA-256 digest from sha256sum")
	}
}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## The producer accepts one output form per invocation.
expect parse(["--tree", "tree", "--output", "archive"].map(OsStr.from_str)) == Err(Usage)
