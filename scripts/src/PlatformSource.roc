## Assemble the source fallback used when a local platform bundle is unavailable.
## The locked platform dependency also lets this module's expects run alone.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	}

import cli.File
import cli.IOErr
import cli.Path
import cli.System

PlatformSource := [].{
	Interfaces : [FromTargets, Override(Path)]

	Error : [
		PathError({ path : Path, cause : IOErr }),
		FileCopyFailed({ operation : Str, source : Path, destination : Path, error : IOErr }),
		InvalidFilename(Path),
		InvalidInterfaces(Path),
		TargetLinkCycle(Path),
		OverlappingTargets({ source : Path, destination : Path }),
	]

	## Copy the Roc modules and stage the native inputs in their original layout.
	stage! : { root : Path, destination : Path, interfaces : Interfaces } => Try({}, Error)
	stage! = |{ root, destination, interfaces }| {
		absolute_root = root.absolute!() ? path_error
		source_dir = absolute_root.join("platform")
		destination.create_all!() ? path_error
		copy_modules!({ source: source_dir, destination }, PlatformRoot, KeepEntrypoints)?
		input_dir = source_dir.join("targets")
		staged = destination.join("targets")
		mode = match System.target!().os() {
			Windows(_) => CopyTargets
			_ => LinkTargets
		}
		match interfaces {
			FromTargets => {
				present = exists_following_links!(staged)?
				if !present {
					stage_target!(input_dir, staged, Directory, mode)?
				}
				Ok({})
			}
			Override(candidate) => stage_targets!({ input_dir, staged, candidate, mode })
		}
	}

	## A release archive installs exactly one profile as main.roc.
	copy_shared_modules! : { source : Path, destination : Path } => Try({}, Error)
	copy_shared_modules! = |paths| copy_modules!(paths, PlatformRoot, OmitEntrypoints)

	## Stream native target files into a fresh physical tree, following links.
	copy_targets! : Path, Path => Try({}, Error)
	copy_targets! = |source, destination| {
		parent = destination.parent() ? |_| InvalidFilename(destination)
		directory = parent.canonicalize!() ? path_error
		name = filename(destination)?
		copy_target_tree!(source, directory.join(name), [])
	}

	describe : Error -> Str
	describe = |error|
		match error {
			PathError({ path, cause }) => "${path.display()}: ${cause.to_str()}"
			FileCopyFailed({ operation, source, destination, error: cause }) =>
				"${operation} ${source.display()} to ${destination.display()}: ${cause.to_str()}"
			InvalidFilename(path) => "cannot read a platform filename at ${path.display()}"
			InvalidInterfaces(path) => "invalid macOS interface tree: ${path.display()}"
			TargetLinkCycle(path) => "symbolic link cycle in platform targets at ${path.display()}"
			OverlappingTargets({ source, destination }) => "platform target source ${source.display()} overlaps destination ${destination.display()}"
		}
}

TreeLevel : [PlatformRoot, Subdirectory]

ModuleEntry : [Skip, WalkDirectory, CopyModule]

TargetStage : [LinkTargets, CopyTargets]

entry_for_modules : { name : Str, kind : [IsFile, IsDir, IsSymLink, IsOther], level : TreeLevel } -> ModuleEntry
entry_for_modules = |{ name, kind, level }|
	match kind {
		IsDir if level == PlatformRoot and name == "targets" => Skip
		IsDir => WalkDirectory
		_ if name.ends_with(".roc") => CopyModule
		_ => Skip
	}

copy_modules! : { source : Path, destination : Path }, TreeLevel, [KeepEntrypoints, OmitEntrypoints] => Try({}, PlatformSource.Error)
copy_modules! = |{ source, destination }, level, entries| {
	children = source.list!() ? path_error
	for child in children {
		name = filename(child)?
		if !(entries == OmitEntrypoints and level == PlatformRoot and ["main.roc", "main-wayland.roc"].contains(name)) {
			kind = child.type!() ? path_error
			match entry_for_modules({ name, kind, level }) {
				Skip => {}
				WalkDirectory => copy_modules!({ source: child, destination: destination.join(name) }, Subdirectory, entries)?
				CopyModule => {
					destination.create_all!() ? path_error
					body = child.read_bytes!() ? path_error
					destination.join(name).write_bytes!(body) ? path_error
				}
			}
		}
	}
	Ok({})
}

stage_targets! : { input_dir : Path, staged : Path, candidate : Path, mode : TargetStage } => Try({}, PlatformSource.Error)
stage_targets! = |{ input_dir, staged, candidate, mode }| {
	absolute = candidate.absolute!() ? path_error
	resolved = resolve_interface_location!(absolute)?
	system_library = resolved.join("usr").join("lib").join("libSystem.tbd")
	path = system_library.canonicalize!() ? |_| InvalidInterfaces(resolved)
	is_file = path.is_file!() ? path_error
	if (!is_file) return Err(InvalidInterfaces(resolved))

	staged.create_dir!() ? path_error
	children = input_dir.list!() ? path_error
	for entry in children {
		name = filename(entry)?
		source = interface_source({ name, entry, override: resolved })
		kind = target_kind!(source)?
		stage_target!(source, staged.join(name), kind, mode)?
	}
	Ok({})
}

## Keep the same absolute diagnostic for a not-yet-created interface tree.
## Resolve the existing ancestors even when the final directory is missing.
resolve_interface_location! : Path => Try(Path, PlatformSource.Error)
resolve_interface_location! = |path|
	match path.canonicalize!() {
		Ok(resolved) => Ok(resolved)
		Err(PathErr(NotFound, _)) => match path.parent() {
			Ok(parent) => {
				resolved = resolve_interface_location!(parent)?
				name = filename(path)?
				Ok(resolved.join(name))
			}
			Err(NoParent) => Ok(path)
		}
		Err(_) => Err(InvalidInterfaces(path))
	}

interface_source : { name : Str, entry : Path, override : Path } -> Path
interface_source = |{ name, entry, override }| if (name == "macos-sysroot") override else entry

exists_following_links! : Path => Try(Bool, PlatformSource.Error)
exists_following_links! = |path|
	match path.canonicalize!() {
		Ok(_) => Ok(Bool.True)
		Err(PathErr(NotFound, _)) => Ok(Bool.False)
		Err(error) => Err(path_error(error))
	}

target_kind! : Path => Try([File, Directory], PlatformSource.Error)
target_kind! = |path|
	match path.canonicalize!() {
		Ok(resolved) => {
			is_directory = resolved.is_dir!() ? path_error
			Ok(if (is_directory) Directory else File)
		}
		Err(PathErr(NotFound, _)) => Ok(File)
		Err(error) => Err(path_error(error))
	}

link_or_copy! : Path, Path, [File, Directory] => Try({}, PlatformSource.Error)
link_or_copy! = |source, destination, kind|
	match source.symlink!(destination, kind) {
		Ok({}) => Ok({})
		Err(_) => {
			# Windows runners without symlink privileges need the same input
			# contents copied into the same relative target directory.
			copied = match kind {
				Directory => source.copy_dir!(destination)
				File => source.copy!(destination)
			}
			match copied {
				Ok({}) => Ok({})
				Err(CopyErr(error)) => Err(FileCopyFailed(error))
			}
		}
	}

stage_target! : Path, Path, [File, Directory], TargetStage => Try({}, PlatformSource.Error)
stage_target! = |source, destination, kind, mode| match mode {
	LinkTargets => link_or_copy!(source, destination, kind)
	CopyTargets => {
		# Windows can report that it created a link that the compiler cannot
		# traverse. Stage an ordinary tree and stream the original file bytes.
		PlatformSource.copy_targets!(source, destination)
	}
}

copy_target_tree! : Path, Path, List(Path) => Try({}, PlatformSource.Error)
copy_target_tree! = |source, destination, ancestors| {
	resolved = source.canonicalize!() ? path_error
	if ancestors.contains(resolved) {
		return Err(TargetLinkCycle(source))
	}
	if within(resolved, destination) or within(destination, resolved) {
		return Err(OverlappingTargets({ source: resolved, destination }))
	}
	match (resolved.type!() ? path_error) {
		IsDir => {
			destination.create_dir!() ? path_error
			parents = ancestors.append(resolved)
			for child in (resolved.list!() ? path_error) {
				name = filename(child)?
				copy_target_tree!(child, destination.join(name), parents)?
			}
			Ok({})
		}
		IsFile => {
			reader = File.open_reader!(resolved) ? path_error
			File.with_writer!(destination, RequireNew, {}, |writer| writer.write_stream!(reader.chunks()))
				.map_err(
					|error| match error {
						PathErr(cause, path) => path_error(PathErr(cause, path))
						FileErr(cause) => PathError({ path: destination, cause })
						SourceErr(FileErr(cause)) => PathError({ path: resolved, cause })
					},
				)
		}
		_ => Err(PathError({ path: source, cause: Unsupported }))
	}
}

within : Path, Path -> Bool
within = |root, path| {
	if root == path {
		return Bool.True
	}
	match path.parent() {
		Ok(parent) if parent != path => within(root, parent)
		_ => Bool.False
	}
}

filename : Path -> Try(Str, PlatformSource.Error)
filename = |path| {
	name = path.filename() ? |_| InvalidFilename(path)
	name.to_str().map_err(|_| InvalidFilename(path))
}

path_error : [PathErr(IOErr, Path)] -> PlatformSource.Error
path_error = |PathErr(cause, path)| PathError({ path, cause })

## Native inputs are staged separately from source modules.
expect entry_for_modules({ name: "targets", kind: IsDir, level: PlatformRoot }) == Skip

## A nested ordinary directory is searched for modules.
expect entry_for_modules({ name: "targets", kind: IsDir, level: Subdirectory }) == WalkDirectory

## Source files and symlinked modules are read, while unrelated files are skipped.
expect [
	entry_for_modules({ name: "main.roc", kind: IsFile, level: PlatformRoot }),
	entry_for_modules({ name: "Inner.roc", kind: IsSymLink, level: Subdirectory }),
	entry_for_modules({ name: "notes.md", kind: IsFile, level: Subdirectory }),
	entry_for_modules({ name: "more", kind: IsSymLink, level: Subdirectory }),
] == [CopyModule, CopyModule, Skip, Skip]

## The override changes only the macOS interfaces and leaves other profiles intact.
expect [
	interface_source({ name: "macos-sysroot", entry: "/repo/platform/targets/macos-sysroot", override: "/pinned/interfaces" }),
	interface_source({ name: "arm64mac", entry: "/repo/platform/targets/arm64mac", override: "/pinned/interfaces" }),
] == ["/pinned/interfaces", "/repo/platform/targets/arm64mac"]
