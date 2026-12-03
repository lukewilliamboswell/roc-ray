## The committed source identity and platform inventory of each linker profile.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	}

import cli.Path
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
		prefix = ["-C", directory]
		suffix = ["--"].concat(producer_paths)
		diff = Run.capture_bytes!({ program: "git", args: prefix.concat(["diff", "--quiet", "HEAD"]).concat(suffix) })
		match diff {
			Ok(_) => {}
			Err(CommandFailed({ code: 1, .. })) => return Err(dirty_source)
			Err(cause) => return Err(Run.describe(cause))
		}
		untracked = Run.capture_bytes!({ program: "git", args: prefix.concat(["ls-files", "--others", "--exclude-standard", "-z"]).concat(suffix) }) ? Run.describe
		if !untracked.is_empty() {
			return Err(dirty_source)
		}
		tree = Run.capture_bytes!({ program: "git", args: prefix.concat(["ls-tree", "-r", "-z", "--full-tree", "HEAD"]).concat(suffix) }) ? Run.describe
		if tree.is_empty() {
			return Err("linker-input source inventory is empty")
		}
		DependencyCache.sha256!(tree)
	}

	## The exact regular members allowed in an archive, excluding its manifest.
	inventory! : Path, Profile => Try(Set(Str), Str)
	inventory! = |root, profile| {
		header = header_path(profile)
		path = root.join(header)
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

# Keep in step with SOURCE_PATHS in the producer. Every one of these paths,
# including the producer's own Python and workflow, contributes Git records.
producer_paths : List(Str)
producer_paths = [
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
