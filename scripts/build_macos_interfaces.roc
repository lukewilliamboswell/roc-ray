#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Env
import cli.File
import cli.OsStr
import cli.Path
import src/ArchivePath
import src/DependencyTar
import src/MacosInterfaceCatalog
import src/MacosInterfaces
import src/Run

Destination : [ArchiveDir(Path), Tree(Path), ArchiveBoundTree({ archives : Path, output : Path })]

Payload : { catalog_digest : Str, files : List(DependencyTar.Member), interface_count : U64 }

archive_name = "macos-interfaces-macos-sysroot.tar"

origin = "project-generated-macos-interfaces"

## Build the reviewed macOS interface payload without accessing an SDK.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	usage = "usage: scripts/build_macos_interfaces.roc (--output DIR | --tree DIRECTORY | --archives DIR --output DIRECTORY)"
	match parse(args) {
		Ok(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Ok(Build(destination)) =>
			match build!(destination) {
				Ok(message) => Run.say!(message).map_err(|_| Exit(1))
				Err(message) => Run.fail!({ message, code: 1 })
			}
		Err(Usage) => Run.fail!({ message: usage, code: 2 })
	}
}

parse : List(OsStr) -> Try([Help, Build(Destination)], [Usage])
parse = |args|
	match args {
		[archive_flag, archives, output_flag, output] if archive_flag == OsStr.from_str("--archives") and output_flag == OsStr.from_str("--output") =>
			Ok(Build(ArchiveBoundTree({ archives: Path.from_os_str(archives), output: Path.from_os_str(output) })))
		[output_flag, output, archive_flag, archives] if output_flag == OsStr.from_str("--output") and archive_flag == OsStr.from_str("--archives") =>
			Ok(Build(ArchiveBoundTree({ archives: Path.from_os_str(archives), output: Path.from_os_str(output) })))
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

build! : Destination => Try(Str, Str)
build! = |destination| {
	program = Env.program_name!() ? |_| "could not locate the macOS interface generator"
	entry = Path.from_os_str(program).canonicalize!() ? path_error
	directory = entry.parent() ? |_| "could not locate the generator's source directory"
	root = directory.parent() ? |_| "could not locate the source tree"
	inputs = ArchivePath.join(root, "dependencies/macos-interfaces")
	archives = match destination {
		ArchiveBoundTree(options) => Ok(options.archives)
		_ => Err(NoArchives)
	}
	payload = load!({ entry, inputs }, archives)?
	match destination {
		ArchiveDir(output) => write_archive!(payload, output).map_ok(Path.display)
		Tree(path) => write_tree!(payload.files, path).map_ok(Path.display)
		ArchiveBoundTree({ output, .. }) => {
			_ = write_tree!(payload.files, output)?
			Ok("{\"files\": ${payload.interface_count.to_str()}, \"origin\": \"${origin}\"}")
		}
	}
}

load! : { entry : Path, inputs : Path }, Try(Path, [NoArchives]) => Try(Payload, Str)
load! = |{ entry, inputs }, archives| {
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
	manifest = {
		schema_version: 1.U64,
		origin,
		target: MacosInterfaces.target,
		catalog_sha256: catalog_digest,
		generator_sha256: generator_digest,
		provenance_sha256: provenance_digest,
		files_sha256: $files_sha256,
	}
	manifest_json = match archives {
		Ok(path) => {
			host_archives_sha256 = archive_hashes!(path)?
			Json.to_str({
				schema_version: manifest.schema_version,
				origin: manifest.origin,
				target: manifest.target,
				catalog_sha256: manifest.catalog_sha256,
				generator_sha256: manifest.generator_sha256,
				provenance_sha256: manifest.provenance_sha256,
				files_sha256: manifest.files_sha256,
				host_archives_sha256,
			})
		}
		Err(NoArchives) => Json.to_str(manifest)
	}
	Ok({
		catalog_digest,
		interface_count: interfaces.len(),
		files: $members.concat([
			{ name: "interfaces.json", bytes: catalog },
			{ name: "PROVENANCE.md", bytes: provenance },
			{ name: "manifest.json", bytes: "${manifest_json}\n".to_utf8() },
		]),
	})
}

archive_hashes! : Path => Try(Dict(Str, Str), Str)
archive_hashes! = |directory| {
	var $identities = Dict.empty()
	for name in ["libhost.a", "libraylib.a", "libmsf_gif.a", "libvpx.a", "libsqlite3.a"] {
		path = directory.join(name)
		if path.type!() != Ok(IsFile) {
			return Err("missing or invalid macOS host archive: ${path.display()}")
		}
		bytes = path.read_bytes!() ? path_error
		digest = sha256!(bytes)?
		$identities = $identities.insert(name, digest)
	}
	Ok($identities)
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
		file = ArchivePath.join(pending, member.name)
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
