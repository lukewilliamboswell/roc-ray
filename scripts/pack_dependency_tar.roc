#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Env
import cli.IOErr
import cli.OsStr
import cli.Path
import src/DependencyTar
import src/Run

Failure : [
	BadMember(DependencyTar.Error),
	UnreadableMember(Str),
	MissingOutputParent(Path),
	PathFailure({ cause : IOErr, path : Path }),
	TempDirFailure(IOErr),
	CleanupFailure({ cause : IOErr, path : Path, after : [Published, WriteFailed(Str)] }),
]

## Pack an explicit inventory of regular files, including its prepared
## manifest. The finished archive is owner-only and linked into place without replacement.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |arguments|
	match arguments {
		[root, output, first, .. as rest] => {
			case_paths = { root: Path.from_os_str(root), output: Path.from_os_str(output) }
			match pack!(case_paths, [first].concat(rest).map(OsStr.display)) {
				Ok({}) => Ok({})
				Err(error) => Run.fail!({ message: describe(error), code: 1 })
			}
		}
		_ => Run.fail!({ message: "Usage: scripts/pack_dependency_tar.roc SOURCE_DIR OUTPUT MEMBER [MEMBER ...]", code: 2 })
	}

pack! : { root : Path, output : Path }, List(Str) => Try({}, Failure)
pack! = |{ root, output }, names| {
	source_root = root.canonicalize!() ? path_failure
	var $members = []
	for name in names {
		DependencyTar.validate_name(name).map_err(|cause| BadMember(cause))?
		source = source_root.join(name)
		resolved = source.canonicalize!() ? path_failure
		if !is_below({ root: source_root.display(), source: resolved.display() }) or !(source.is_file!() ? path_failure) {
			return Err(UnreadableMember(name))
		}
		bytes = resolved.read_bytes!() ? path_failure
		$members = $members.append({ name, bytes })
	}
	archive = DependencyTar.pack($members).map_err(|cause| BadMember(cause))?
	destination = output.absolute!() ? path_failure
	parent = destination.parent().map_err(|_| MissingOutputParent(output))?
	parent.create_all!() ? path_failure
	staging = Env.create_temp_dir_in!(parent, ".dependency-tar") ? |TempDirErr(cause)| TempDirFailure(cause)
	pending = staging.join("archive.tar")
	result = write_and_link!({ archive, pending, destination })
	match (result, staging.delete_all!()) {
		(Ok({}), Ok(_)) => Ok({})
		(Err(error), Ok(_)) => Err(error)
		(Ok({}), Err(PathErr(cause, path))) => Err(CleanupFailure({ cause, path, after: Published }))
		(Err(error), Err(PathErr(cause, path))) => Err(CleanupFailure({ cause, path, after: WriteFailed(describe(error)) }))
	}
}

write_and_link! : { archive : List(U8), pending : Path, destination : Path } => Try({}, Failure)
write_and_link! = |{ archive, pending, destination }| {
	pending.write_bytes!(archive) ? path_failure
	pending.set_permissions!(OwnerOnly) ? path_failure
	match pending.hard_link!(destination) {
		Ok({}) => Ok({})
		Err(PathErr(cause, _)) => Err(PathFailure({ cause, path: destination }))
	}
}

is_below : { root : Str, source : Str } -> Bool
is_below = |{ root, source }| {
	prefix = if (root.ends_with("/")) root else "${root}/"
	source.starts_with(prefix) and source != root
}

path_failure : [PathErr(IOErr, Path)] -> Failure
path_failure = |PathErr(cause, path)| PathFailure({ cause, path })

describe : Failure -> Str
describe = |error|
	match error {
		BadMember(InvalidMemberName(name)) => "Unsafe archive member name ${name}."
		BadMember(DuplicateMember(name)) => "Duplicate archive member ${name}."
		BadMember(MemberNameTooLong(name)) => "Archive member name ${name} exceeds the USTAR fields."
		BadMember(MemberTooLarge(name)) => "Archive member ${name} exceeds the USTAR size field."
		UnreadableMember(name) => "Archive member ${name} must be a regular file beneath the source directory."
		MissingOutputParent(path) => "Output ${path.display()} needs a parent directory."
		PathFailure({ cause, path }) => "${path.display()}: ${cause.to_str()}"
		TempDirFailure(cause) => "Could not create a temporary archive directory. ${cause.to_str()}"
		CleanupFailure({ cause, path, after }) => {
			prefix = match after {
				Published => "The archive was created."
				WriteFailed(message) => message
			}
			"${prefix} Could not remove ${path.display()}. ${cause.to_str()}"
		}
	}

## A neighboring path with a similar name is outside the source directory.
expect !is_below({ root: "/build/inputs", source: "/build/inputs-other/archive" })

## The filesystem root can contain an input file.
expect is_below({ root: "/", source: "/archive" })
