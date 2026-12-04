## Stage one application's modules and compile-time embeds into private scratch.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	}

import cli.Env
import cli.IOErr
import cli.Path
import cli.System
import AppEmbed
import Tutorial

AppStage := [].{
	Platform : [Source(Path), Bundle(Str)]
	Error : [
		PathFailed({ path : Path, cause : IOErr }),
		CopyFailed({ source : Path, destination : Path, cause : IOErr }),
		InvalidFilename(Path),
		InvalidDirectory(Path),
		DestinationExists(Path),
		OverlappingDestination(Path),
		MissingEmbed({ importer : Path, relative : Str }),
		ExternalEmbed({ importer : Path, relative : Str, source : Path }),
		MissingPlatformReference(Path),
		UnrelativePlatform(Path),
		InvalidPlatformReference,
		TemporaryDirectoryFailed(IOErr),
	]

	## Publish only a complete stage to a fresh destination. Resolve the source
	## and destination before creating scratch so a stage cannot copy itself.
	stage! : { entry : Path, destination : Path, profile : Platform } => Try(Path, Error)
	stage! = |{ entry, destination, profile }| {
		entry_path = entry.absolute!() ? path_error
		source = parent(entry_path)?
		source_root = source.canonicalize!() ? path_error
		destination_path = destination.absolute!() ? path_error
		target = prospective!(destination_path)?
		if within(source_root, target.path) or within(target.path, source_root) {
			return Err(OverlappingDestination(target.path))
		}
		require_new!(destination_path)?
		require_new!(target.path)?
		ref = platform_reference!(profile, target.path)?
		host = match System.target!().os() {
			Windows(_) => Windows
			_ => Unix
		}
		entry_name = filename(entry_path)?
		parent_target = parent(target.path)?
		host_dir = prospective!(parent_target)?
		candidate = Env.create_temp_dir_in!(host_dir.ancestor, "rr-app-stage-") ? |TempDirErr(cause)| TemporaryDirectoryFailed(cause)

		result = prepare_and_publish!({
			source,
			source_root,
			candidate,
			target: target.path,
			entry: entry_path,
			entry_name,
			ref,
			host,
		})
		match result {
			Ok(path) => Ok(path)
			Err(error) => {
				# The caller also owns the enclosing scratch directory.
				candidate.delete_all!() ? path_error
				Err(error)
			}
		}
	}

	describe : Error -> Str
	describe = |error| match error {
		PathFailed({ path, cause }) => "${path.display()}: ${cause.to_str()}"
		CopyFailed({ source, destination, cause }) => "copy ${source.display()} to ${destination.display()}: ${cause.to_str()}"
		InvalidFilename(path) => "cannot read the filename of ${path.display()}"
		InvalidDirectory(path) => "${path.display()} has no parent directory"
		DestinationExists(path) => "application staging destination already exists: ${path.display()}"
		OverlappingDestination(path) => "application staging destination overlaps the source: ${path.display()}"
		MissingEmbed({ importer, relative }) => "${importer.display()} embeds ${relative}, which does not exist"
		ExternalEmbed({ importer, relative, source }) => "${importer.display()} embeds ${relative}, which is outside ${source.display()}"
		MissingPlatformReference(path) => "no platform reference to rewrite in ${path.display()}"
		UnrelativePlatform(path) => "cannot make a relative platform reference to ${path.display()}"
		InvalidPlatformReference => "platform reference cannot be written as a quoted Roc string"
		TemporaryDirectoryFailed(cause) => "could not create application staging directory: ${cause.to_str()}"
	}
}

Host : [Unix, Windows]

Stage : { source_root : Path, destination : Path, original : Path, host : Host }

prepare_and_publish! : {
	source : Path,
	source_root : Path,
	candidate : Path,
	target : Path,
	entry : Path,
	entry_name : Path,
	ref : Str,
	host : Host,
} => Try(Path, AppStage.Error)
prepare_and_publish! = |{ source, source_root, candidate, target, entry, entry_name, ref, host }| {
	stage = { source_root, destination: candidate, original: source, host }
	copy_modules!(source, candidate, stage)?
	staged_entry = join_component(candidate, entry_name)
	text = staged_entry.read_utf8!() ? path_error
	rewritten = Tutorial.rewrite({ source: text, platform_ref: ref }) ? |_| MissingPlatformReference(entry)
	write_source!(staged_entry, rewritten, host)?
	target_parent = parent(target)?
	target_parent.create_all!() ? path_error
	require_new!(target)?
	candidate.rename!(target) ? path_error
	Ok(join_component(target, entry_name))
}

copy_modules! : Path, Path, Stage => Try({}, AppStage.Error)
copy_modules! = |directory, destination, stage| {
	children = directory.list!() ? path_error
	for child in children.sort_with(by_path) {
		name = filename(child)?
		target = join_component(destination, name)
		if is_module(name.display(), stage.host) {
			# pathlib's rglob yields a matching entry even if it is a directory.
			raw = child.read_utf8!() ? path_error
			text = normalize_newlines(raw)
			target_parent = parent(target)?
			target_parent.create_all!() ? path_error
			write_source!(target, text, stage.host)?
			copy_embeds!(child, text, stage)?
		}
		kind = child.type!() ? path_error
		if kind == IsDir {
			copy_modules!(child, target, stage)?
		}
	}
	Ok({})
}

is_module : Str, Host -> Bool
is_module = |name, host|
	if host == Windows {
		name.to_utf8().map(|byte| if (byte >= 'A' and byte <= 'Z') byte + 32 else byte).ends_with(".roc".to_utf8())
	} else {
		name.ends_with(".roc")
	}

copy_embeds! : Path, Str, Stage => Try({}, AppStage.Error)
copy_embeds! = |importer, text, stage| {
	module_directory = parent(importer)?
	for relative in AppEmbed.paths(text) {
		absolute = embed_path!(module_directory, relative, stage.host)?
		location = prospective!(absolute)?
		if !within(stage.source_root, location.path) {
			return Err(ExternalEmbed({ importer, relative, source: stage.original }))
		}
		real = absolute.canonicalize!() ? |error| match error {
			PathErr(NotFound, _) | PathErr(NotADirectory, _) => MissingEmbed({ importer, relative })
			_ => path_error(error)
		}
		regular = real.is_file!() ? path_error
		if !regular {
			return Err(MissingEmbed({ importer, relative }))
		}
		# Preserve Python's canonical destination even for a symlinked embed.
		subpath = descendants(stage.source_root, real)?
		target = subpath.fold(stage.destination, join_component)
		target_parent = parent(target)?
		target_parent.create_all!() ? path_error
		real.copy!(target) ? |CopyErr({ source, destination, error, .. })| CopyFailed({ source, destination, cause: error })
	}
	Ok({})
}

embed_path! : Path, Str, Host => Try(Path, AppStage.Error)
embed_path! = |directory, relative, host| {
	if rooted(relative, host) {
		return Ok(Path.utf8(relative))
	}
	if host == Unix {
		return Ok(directory.join(relative))
	}
	# A verbatim Windows path takes neither forward slashes nor dot components.
	var $path = directory
	for component in relative.replace_each("\\", "/").split_on("/") {
		match component {
			"" | "." => {}
			".." => {
				# Follow links before moving up, including across a missing suffix.
				resolved = prospective!($path)?
				$path = resolved.path.parent() ?? resolved.path
			}
			_ => {
				$path = join_component($path, Path.windows(component))
			}
		}
	}
	Ok($path)
}

rooted : Str, Host -> Bool
rooted = |path, host| {
	if path.starts_with("/") {
		return Bool.True
	}
	match host {
		Unix => Bool.False
		Windows => path.starts_with("\\") or match path.to_utf8() {
			[_, ':', ..] => Bool.True
			_ => Bool.False
		}
	}
}

platform_reference! : AppStage.Platform, Path => Try(Str, AppStage.Error)
platform_reference! = |profile, destination| {
	ref = match profile {
		Bundle(url) => url
		Source(file) => {
			resolved = file.canonicalize!() ? path_error
			relative_reference(destination, resolved, 0)?
		}
	}
	if ref.is_empty() or ref.contains("\"") or ref.contains("\n") or ref.contains("\r") {
		return Err(InvalidPlatformReference)
	}
	Ok(ref)
}

relative_reference : Path, Path, U64 -> Try(Str, AppStage.Error)
relative_reference = |from, to, steps| {
	if within(from, to) {
		names = descendants(from, to)?
		prefix = Str.repeat("../", steps)
		suffix = Str.join_with(names.map(Path.display), "/")
		Ok("${prefix}${suffix}")
	} else {
		up = from.parent() ? |_| UnrelativePlatform(to)
		relative_reference(up, to, steps + 1)
	}
}

prospective! : Path => Try({ path : Path, ancestor : Path }, AppStage.Error)
prospective! = |path| prospective_link!(path, 0)

prospective_link! : Path, U64 => Try({ path : Path, ancestor : Path }, AppStage.Error)
prospective_link! = |path, links| {
	match path.canonicalize!() {
		Ok(existing) => Ok({ path: existing, ancestor: existing })
		Err(PathErr(NotFound, _)) | Err(PathErr(NotADirectory, _)) => {
			trimmed = trim_tail(path)
			if trimmed != path {
				return prospective_link!(trimmed, links)
			}
			# Resolve a dangling link too, so a missing target across the
			# application boundary is still reported as an escape.
			match path.read_link!() {
				Ok(link) if links < 40 => {
					up = parent(path)?
					host = match System.target!().os() {
						Windows(_) => Windows
						_ => Unix
					}
					target = if (rooted(link.display(), host)) link else join_component(up, link)
					return prospective_link!(target, links + 1)
				}
				_ => {}
			}
			up = parent(path)?
			resolved = prospective_link!(up, links)?
			# Path.filename deliberately rejects a trailing '..'. It is a
			# path component here, so remove it after resolving its parent.
			component = path_leaf(path)
			if component.display() == ".." {
				resolved_up = resolved.path.parent() ?? resolved.path
				return Ok({ path: resolved_up, ancestor: resolved.ancestor })
			}
			Ok({ path: join_component(resolved.path, component), ancestor: resolved.ancestor })
		}
		Err(error) => Err(path_error(error))
	}
}

within : Path, Path -> Bool
within = |root, path| {
	chain : List(Path)
	chain = path.ancestors().collect()
	chain.contains(root)
}

descendants : Path, Path -> Try(List(Path), AppStage.Error)
descendants = |root, path| {
	if root == path {
		return Ok([])
	}
	name = filename(path)?
	up = parent(path)?
	before = descendants(root, up)?
	Ok(before.append(name))
}

join_component : Path, Path -> Path
join_component = |base, part| match (base.to_raw(), part.to_raw()) {
	(UnixBytes(bytes), UnixBytes(suffix)) => {
		prefix = if (bytes.last() == Ok('/')) bytes else bytes.append('/')
		Path.from_raw(UnixBytes(prefix.concat(suffix)))
	}
	(WindowsU16s(units), WindowsU16s(suffix)) => {
		prefix = if (units.last() == Ok('\\')) units else units.append('\\')
		Path.from_raw(WindowsU16s(prefix.concat(suffix)))
	}
	_ => base.join(part.display())
}

write_source! : Path, Str, Host => Try({}, AppStage.Error)
write_source! = |path, source, host| {
	body = if (host == Windows) source.replace_each("\n", "\r\n") else source
	path.write_utf8!(body).map_err(path_error)
}

normalize_newlines : Str -> Str
normalize_newlines = |text| text.replace_each("\r\n", "\n").replace_each("\r", "\n")

require_new! : Path => Try({}, AppStage.Error)
require_new! = |path| match path.type!() {
	Ok(_) => Err(DestinationExists(path))
	Err(PathErr(NotFound, _)) => Ok({})
	Err(error) => Err(path_error(error))
}

# Keep the original native code units for paths, including Unix filenames
# that cannot be round-tripped through a display string.
filename : Path -> Try(Path, AppStage.Error)
filename = |path| match path.filename() {
	Ok(name) => Ok(name)
	Err(_) => {
		leaf = path_leaf(path)
		actual = leaf.display()
		if (actual.is_empty() or actual == "." or actual == "..") Err(InvalidFilename(path)) else Ok(leaf)
	}
}

path_leaf : Path -> Path
path_leaf = |path| match path.to_raw() {
	Utf8(text) => Path.utf8(Str.from_utf8_lossy(last_component(text.to_utf8(), ['/'])))
	UnixBytes(bytes) => Path.from_raw(UnixBytes(last_component(bytes, ['/'])))
	WindowsU16s(units) => Path.from_raw(WindowsU16s(last_component(units, ['/', '\\'])))
}

last_component : _
last_component = |units, separators| match units.find_last_index(|unit| separators.contains(unit)) {
	Ok(index) => units.drop_first(index + 1)
	Err(_) => units
}

trim_tail : Path -> Path
trim_tail = |path| match path.to_raw() {
	Utf8(text) => Path.utf8(Str.from_utf8_lossy(trim_units(text.to_utf8(), ['/'], '.')))
	UnixBytes(bytes) => Path.from_raw(UnixBytes(trim_units(bytes, ['/'], '.')))
	WindowsU16s(units) => Path.from_raw(WindowsU16s(trim_units(units, ['/', '\\'], '.')))
}

trim_units : _
trim_units = |units, separators, dot| match units {
	[.. as before, slash, end] if separators.contains(slash) and end == dot =>
		trim_units(before.append(slash), separators, dot)
	[.. as before, end] if !before.is_empty() and separators.contains(end) =>
		trim_units(before, separators, dot)
	_ => units
}

parent : Path -> Try(Path, AppStage.Error)
parent = |path| path.parent().map_err(|_| InvalidDirectory(path))

path_error : [PathErr(IOErr, Path)] -> AppStage.Error
path_error = |PathErr(cause, path)| PathFailed({ path, cause })

by_path : Path, Path -> [Before, Same, After]
by_path = |left, right| by_bytes(left.display().to_utf8(), right.display().to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right| match (left, right) {
	([], []) => Same
	([], _) => Before
	(_, []) => After
	([a, .. as left_rest], [b, .. as right_rest]) => if (a < b) Before else if (a > b) After else by_bytes(left_rest, right_rest)
}

## Source references work for both a shared staging directory and nested app directories.
expect {
	source = Path.utf8("/tmp/staged/platform-src/main.roc")
	{ sibling: relative_reference("/tmp/staged/app", source, 0), nested: relative_reference("/tmp/staged/examples/app", source, 0) }
		== { sibling: Ok("../platform-src/main.roc"), nested: Ok("../../platform-src/main.roc") }
}

## Native case matching follows pathlib on Windows and Unix.
expect [is_module("Other.ROC", Unix), is_module("Other.ROC", Windows), is_module("Other.roc", Unix), is_module("Other.rock", Windows)]
	== [Bool.False, Bool.True, Bool.True, Bool.False]

## POSIX paths stay distinct from Windows drive and rooted inputs.
expect [rooted("/absolute", Unix), rooted("one/two", Unix), rooted("C:\\app\\data", Windows), rooted("C:\\app\\data", Unix), rooted("\\rooted", Windows)]
	== [Bool.True, Bool.False, Bool.True, Bool.False, Bool.True]

## Trailing syntactic separators and dots do not rename an uncreated directory.
expect {
	[trim_tail(Path.unix("/tmp/new/./")), trim_tail(Path.unix("/tmp/new/.")), trim_tail(Path.unix("/"))]
		== [Path.unix("/tmp/new"), Path.unix("/tmp/new"), Path.unix("/")]
}

## Two literal dots at the end of a directory name remain part of its filename.
expect filename(Path.unix("/tmp/harmless..")) == Ok(Path.unix("harmless.."))
