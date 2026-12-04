## The committed source identity and platform inventory of each linker profile.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	}

import cli.Path
import ArchivePath
import DependencyCache
import DependencyTar
import Run

LinkInputSource := [].{
	Profile : [X64Mac, Arm64Mac, X11, Wayland, Windows]

	profiles : List(Profile)
	profiles = [X64Mac, Arm64Mac, X11, Wayland, Windows]

	parse_profile : Str -> Try(Profile, Str)
	parse_profile = |name|
		profiles.find_first(|profile| profile_name(profile) == name).map_err(|_| "unknown linker-input profile: ${name}")

	profile_name : Profile -> Str
	profile_name = |profile|
		match profile {
			X64Mac => "x64mac"
			Arm64Mac => "arm64mac"
			X11 => "x64v1glibc-x11"
			Wayland => "x64v1glibc-wayland"
			Windows => "x64win"
		}

	target : Profile -> Str
	target = |profile|
		match profile {
			X11 | Wayland => "x64v1glibc"
			_ => profile_name(profile)
		}

	## Hash the producer's committed Git tree records exactly as Git emits them.
	## Working-tree changes to any of those inputs prevent a valid fingerprint.
	fingerprint! : Path => Try(Str, Str)
	fingerprint! = |root| {
		directory = root.to_str() ? |_| "linker-input source path is not UTF-8"
		check_clean!(directory, [marker_path], Bool.True)?
		marker = committed_tree!(directory, [marker_path])?
		if marker.is_empty() {
			check_clean!(directory, legacy_paths, Bool.False)?
			tree = committed_tree!(directory, legacy_paths)?
			if tree.is_empty() {
				return Err("linker-input source inventory is empty")
			}
			return DependencyCache.sha256!(tree)
		}

		check_clean!(directory, [inventory_path], Bool.True)?
		format = committed_contents!(directory, marker_path)?
		if format != "${version_domain}\n" {
			return Err("invalid linker-input producer fingerprint marker")
		}
		paths = source_paths(committed_contents!(directory, inventory_path)?)?
		check_clean!(directory, paths, Bool.True)?
		tree = committed_tree!(directory, paths)?
		rows = tree.split_on(0).drop_last(1)
		if !rows.all(|row| regular_entry(row)) {
			return Err("linker-input producer inventory must contain regular Git blobs")
		}
		names = rows.map(bytes_after_tab)
		for path in paths {
			name = path.to_utf8()
			subpath = "${path}/".to_utf8()
			if !names.any(|tracked| tracked == name or tracked.take_first(subpath.len()) == subpath) {
				return Err("linker-input producer path is not tracked: ${path}")
			}
		}
		DependencyCache.sha256!(version_domain.to_utf8().append(0).concat(tree))
	}

	## The exact regular members allowed in an archive, excluding its manifest.
	inventory! : Path, Profile => Try(Set(Str), Str)
	inventory! = |root, profile| {
		header = header_path(profile)
		path = ArchivePath.join(root, header)
		source = path.read_utf8!() ? |PathErr(cause, _)| "${path.display()}: ${cause.to_str()}"
		native_target = target(profile)
		inputs = declared_inputs(source, native_target) ? |_| "${header} declares no ${native_target} inputs"
		paths = inputs.map(|name| "targets/${native_target}/${name}")
		licenses = ["licenses/LICENSE.libvpx", "licenses/PATENTS.libvpx", "licenses/AUTHORS.libvpx"]
		var $members = Set.empty()
		for name in paths.concat(licenses) {
			DependencyTar.validate_name(name) ? |_| "invalid linker-input path in ${header}: ${name}"
			$members = $members.insert(name)
		}
		Ok($members)
	}
}

# The historical fingerprint must match the already attested Python producer.
legacy_paths : List(Str)
legacy_paths = [
	"link_inputs.zig",
	"vendor/raylib",
	"vendor/msf_gif",
	"vendor/libvpx",
	"vendor/sqlite",
	"platform/targets/x64v1glibc/Scrt1.o",
	"platform/targets/x64v1glibc/crti.o",
	"platform/targets/x64v1glibc/crtn.o",
	"platform/targets/x64v1glibc/libc_stub.s",
	"platform/targets/x64v1glibc/libm_stub.s",
	"platform/targets/windows-def",
	"scripts/build_raylib_wayland.py",
	"scripts/link_input_release.py",
	".github/workflows/link-inputs.yml",
]

marker_path = "dependencies/link-inputs/fingerprint-v2"

inventory_path = "dependencies/link-inputs/producer-sources-v2.txt"

version_domain = "roc-ray-link-inputs-v2"

git! : Str, List(Str) => Try(List(U8), Run.Error)
git! = |directory, args| Run.capture_bytes!({ program: "git", args: ["-C", directory].concat(args) })

committed_tree! : Str, List(Str) => Try(List(U8), Str)
committed_tree! = |directory, paths|
	git!(directory, ["ls-tree", "-r", "-z", "--full-tree", "HEAD", "--"].concat(paths)).map_err(Run.describe)

committed_contents! : Str, Str => Try(Str, Str)
committed_contents! = |directory, path| {
	bytes = git!(directory, ["show", "HEAD:${path}"]) ? Run.describe
	Str.from_utf8(bytes).map_err(|_| "invalid linker-input producer file: ${path}")
}

check_clean! : Str, List(Str), Bool => Try({}, Str)
check_clean! = |directory, paths, include_ignored| {
	suffix = ["--"].concat(paths)
	match git!(directory, ["diff", "--quiet", "HEAD"].concat(suffix)) {
		Ok(_) => {}
		Err(CommandFailed({ code: 1, .. })) => return Err(dirty_source)
		Err(cause) => return Err(Run.describe(cause))
	}
	others = if (include_ignored) ["ls-files", "--others", "-z"] else ["ls-files", "--others", "--exclude-standard", "-z"]
	untracked = git!(directory, others.concat(suffix)) ? Run.describe
	if (untracked.is_empty()) Ok({}) else Err(dirty_source)
}

source_paths : Str -> Try(List(Str), Str)
source_paths = |source| {
	paths = source.replace_each("\r\n", "\n").drop_suffix("\n").split_on("\n")
	if paths != paths.sort_with(path_order) or Set.from_list(paths).len() != paths.len()
		or !paths.contains(marker_path) or !paths.contains(inventory_path) or !paths.all(valid_source_path) {
		Err("invalid linker-input producer source inventory")
	} else {
		Ok(paths)
	}
}

valid_source_path : Str -> Bool
valid_source_path = |path|
	path.to_utf8().all(|byte| (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or (byte >= '0' and byte <= '9') or ['.', '_', '/', '-'].contains(byte))
		and path.split_on("/").all(|component| component != "" and component != "." and component != "..")

path_order : Str, Str -> [Before, Same, After]
path_order = |left, right| compare_path_bytes(left.to_utf8(), right.to_utf8(), 0)

compare_path_bytes : List(U8), List(U8), U64 -> [Before, Same, After]
compare_path_bytes = |left, right, index|
	match (left.get(index), right.get(index)) {
		(Ok(a), Ok(b)) if a == b => compare_path_bytes(left, right, index + 1)
		(Ok(a), Ok(b)) => if (a < b) Before else After
		(Err(_), Err(_)) => Same
		(Err(_), _) => Before
		(_, Err(_)) => After
	}

regular_entry : List(U8) -> Bool
regular_entry = |row| {
	prefix = row.take_first(12)
	prefix == "100644 blob ".to_utf8() or prefix == "100755 blob ".to_utf8()
}

bytes_after_tab : List(U8) -> List(U8)
bytes_after_tab = |row| {
	index = List.find_first_index(row, |byte| byte == 9) ?? row.len()
	row.drop_first(index + 1)
}

dirty_source : Str
dirty_source = "linker-input producer inputs have uncommitted changes; commit them, then run the linker-input producer (see dependencies/link-inputs/README.md)"

header_path : LinkInputSource.Profile -> Str
header_path = |profile| if (profile == Wayland) "platform/main-wayland.roc" else "platform/main.roc"

declared_inputs : Str, Str -> Try(List(Str), [MissingInputs])
declared_inputs = |source, target| {
	lines = source.split_on("\n")
	start = List.find_first_index(lines, |line| field_name(line) == "targets") ? |_| MissingInputs
	remaining = lines.drop_first(start + 1)
	finish = List.find_first_index(remaining, |line| line.trim() == "}") ? |_| MissingInputs
	block = remaining.take_first(finish)
	row = block.find_first(|line| field_name(line) == target) ? |_| MissingInputs
	list = row.split_first("[") ? |_| MissingInputs
	entries = list.after.split_first("]") ? |_| MissingInputs
	prefix = list.before.split_first(":") ? |_| MissingInputs
	opener = prefix.after.trim().drop_prefix("{").trim()
	if !prefix.after.trim().starts_with("{") or field_name(opener) != "inputs" {
		return Err(MissingInputs)
	}
	var $inputs = []
	for token in entries.before.split_on(",") {
		value = token.trim()
		if value != "" and value != "app" {
			parsed : Try(Str, _)
			parsed = Json.parse(value)
			name = parsed ? |_| MissingInputs
			if name != "libhost.a" and name != "host.lib" {
				$inputs = $inputs.append(name)
			}
		}
	}
	Ok($inputs)
}

field_name : Str -> Str
field_name = |line|
	match line.split_first(":") {
		Ok({ before, .. }) => before.trim()
		Err(NotFound) => ""
	}

## Profile names keep X11 and Wayland distinct even though Roc shares a target.
expect {
	profiles = LinkInputSource.profiles
	{ names: profiles.map(LinkInputSource.profile_name), roc_targets: profiles.map(LinkInputSource.target) }
		== {
			names: ["x64mac", "arm64mac", "x64v1glibc-x11", "x64v1glibc-wayland", "x64win"],
			roc_targets: ["x64mac", "arm64mac", "x64v1glibc", "x64v1glibc", "x64win"],
		}
}

## The platform's own host archive and application object stay out of the release.
expect declared_inputs("targets: {\n x64mac: { inputs: [\"libhost.a\", \"libraylib.a\", app,] },\n}\n", "x64mac") == Ok(["libraylib.a"])

## A quoted string elsewhere in the source is not a linker declaration.
expect declared_inputs("targets: {\n x64mac: { inputs: [\"libhost.a\", app] },\n}\nx64win: { inputs: [\"gdi32.lib\"] }\n", "x64win")
	== Err(MissingInputs)

## Version two requires both control files and sorted workspace-relative paths.
expect source_paths("${marker_path}\n${inventory_path}\nscripts/link_input_release.roc\n") == Ok([marker_path, inventory_path, "scripts/link_input_release.roc"])

## A traversal, duplicate row or omission never selects a producer tree.
expect {
	report = {
		traversal: source_paths("../other\n${marker_path}\n${inventory_path}\n").is_err(),
		duplicate: source_paths("${marker_path}\n${marker_path}\n${inventory_path}\n").is_err(),
		missing: source_paths("${marker_path}\n").is_err(),
		reordered: source_paths("${inventory_path}\n${marker_path}\n").is_err(),
	}
	report == { traversal: Bool.True, duplicate: Bool.True, missing: Bool.True, reordered: Bool.True }
}
