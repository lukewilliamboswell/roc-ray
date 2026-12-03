## Materialize a verified regular-file inventory in a private directory.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	}

import cli.File
import cli.IOErr
import cli.Path
import cli.System

DependencyTree := [].{

	## The caller owns the private staging parent and publishes on success.
	write! : Path, List((Str, List(U8))) => Try({}, Str)
	write! = |pending, files| {
		is_windows = match System.target!().os() {
			Windows(_) => True
			_ => False
		}
		directories = plan_directories(files.map(|(name, _)| name), is_windows)?
		pending.create_dir!() ? path_error
		for name in directories {
			# Each distinct lexical parent must use a distinct filesystem entry.
			member_path(pending, name).create_dir!() ? path_error
		}
		for (name, body) in files {
			path = member_path(pending, name)
			File.with_writer!(path, RequireNew, {}, |writer| writer.write_bytes!(body)) ? |error|
				match error {
					PathErr(cause, failed_path) => path_error(PathErr(cause, failed_path))
					FileErr(cause) => "${path.display()}: ${cause.to_str()}"
				}
		}
		Ok({})
	}
}

# Verbatim Windows paths require native separators even inside member names.
member_path : Path, Str -> Path
member_path = |base, name|
	name.split_on("/").fold(base, |parent, component| parent.join(component))

path_error : [PathErr(IOErr, Path)] -> Str
path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

# The USTAR inventory has already rejected traversal, empty components,
# backslashes and duplicate names. A file may not also be a parent directory.
plan_directories : List(Str), Bool -> Try(List(Str), Str)
plan_directories = |names, is_windows| {
	files = names.fold(Set.empty(), |seen, path| seen.insert(path))
	var $known = Set.empty()
	var $directories = []
	for name in names {
		parts = name.split_on("/")
		if is_windows and !parts.all(valid_windows_component) {
			return Err("unsafe dependency archive member on Windows: ${name}")
		}
		var $prefix = ""
		for component in parts.take_first(parts.len() - 1) {
			$prefix = if ($prefix.is_empty()) component else "${$prefix}/${component}"
			if files.contains($prefix) {
				return Err("dependency archive file overlaps a directory: ${$prefix}")
			}
			if !$known.contains($prefix) {
				$known = $known.insert($prefix)
				$directories = $directories.append($prefix)
			}
		}
	}
	Ok($directories)
}

valid_windows_component : Str -> Bool
valid_windows_component = |name| {
	if name.ends_with(" ") or name.ends_with(".") or name.to_utf8().any(|byte| byte < ' ' or [':', '<', '>', '"', '|', '?', '*'].contains(byte)) {
		return False
	}
	stem = (name.split_on(".").first() ?? "").trim()
	upper = Str.from_utf8_lossy(stem.to_utf8().map(|byte| if (byte >= 'a' and byte <= 'z') byte - 32 else byte))
	if ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(upper) {
		return False
	}
	port = if (upper.starts_with("COM")) upper.drop_prefix("COM") else upper.drop_prefix("LPT")
	port == upper or !["1", "2", "3", "4", "5", "6", "7", "8", "9", "¹", "²", "³"].contains(port)
}

## Each lexical parent is created once, ahead of all of its descendants.
expect plan_directories(["targets/test/one/a", "dependency.json", "targets/test/b", "targets/test/one/c"], False)
	== Ok(["targets", "targets/test", "targets/test/one"])

## A member cannot serve as both a regular file and the parent of another member.
expect plan_directories(["targets/test/a/b", "targets/test/a", "dependency.json"], False)
	== Err("dependency archive file overlaps a directory: targets/test/a")

## Windows device components and alternate streams cannot name regular output files.
expect ["CON.log", "lpt².txt", "streams:alternate", "trailing. ", "Space.txt"].map(valid_windows_component)
	== [False, False, False, False, True]

## Archive components use native separators when appended to a verbatim Windows path.
expect member_path(Path.windows("\\\\?\\C:\\stage"), "System/Library/libSystem.tbd").display()
	== "\\\\?\\C:\\stage\\System\\Library\\libSystem.tbd"
