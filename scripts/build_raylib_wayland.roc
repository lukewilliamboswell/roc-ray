#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import src/Run

revision = "dbc56a87da87d973a9c5baa4e7438a9d20121d28"

source_url = "https://codeload.github.com/raysan5/raylib/tar.gz/${revision}"

source_sha256 = "81b06ce7c19cf3b634b0271c23c361ba6ad8bf45fb8b036abbfeb4260ec1e126"

source_root = "raylib-${revision}"

usage = "Usage: build_raylib_wayland.roc [--source-archive PINNED_TAR] OUTPUT_ARCHIVE"

host_error = "Build the Wayland raylib archive on x86_64 Linux."

Options : { source : [Download, Archive(OsStr)], output : OsStr }

## Build the Raylib archive used by the Linux x86-64 Wayland linker inputs.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	options = match parse(args) {
		Ok(parsed) => parsed
		Err(message) => return Run.fail!({ message, code: 2 })
	}
	match run!(options) {
		Ok({}) => Ok({})
		Err(message) => Run.fail!({ message, code: 1 })
	}
}

parse : List(OsStr) -> Try(Options, Str)
parse = |args| match args {
	[separator, .. as rest] if separator == "--" => parse(rest)
	[output] if output != "--source-archive" and output != "" => Ok({ source: Download, output })
	[flag, archive, output] if flag == "--source-archive" and archive != "" and output != "" => Ok({ source: Archive(archive), output })
	_ => Err(usage)
}

run! : Options => Try({}, Str)
run! = |options| {
	host = Run.capture!({ program: "uname", args: ["-sm"] }) ? |_| host_error
	if host.trim() != "Linux x86_64" {
		return Err(host_error)
	}
	scratch = Env.create_temp_dir_with_prefix!("rocray-raylib-") ? |TempDirErr(error)| error.to_str()
	built = build!(options, scratch)
	cleaned = scratch.delete_all!().map_err(|PathErr(error, location)| "${location.display()}: ${error.to_str()}")
	built?
	cleaned
}

build! : Options, Path => Try({}, Str)
build! = |options, scratch| {
	work = scratch.to_os_str().to_str_try() ? |_| "Raylib build temporary directory must have a UTF-8 path"
	archive = scratch.join("raylib.tar.gz").display()
	fetch!(options.source, archive)?
	checksum = Run.capture!({ program: "sha256sum", args: ["--zero", "--", archive] }) ? Run.describe
	{ before: digest, .. } = checksum.split_first(" ") ? |_| "Could not read Raylib source SHA-256"
	if digest != source_sha256 {
		return Err("Raylib source SHA-256 mismatch: expected ${source_sha256}, got ${digest}")
	}
	extract!(archive, work)?

	source = scratch.join(source_root).display()
	build_dir = scratch.join("build").display()
	library_dir = scratch.join("library").display()
	execute!(
		"cmake",
		[
			"-S",
			source,
			"-B",
			build_dir,
			"-DCMAKE_BUILD_TYPE=Release",
			"-DCMAKE_ARCHIVE_OUTPUT_DIRECTORY=${library_dir}",
			"-DCMAKE_C_FLAGS=-ffile-prefix-map=${work}=.",
			"-DPLATFORM=Desktop",
			"-DBUILD_EXAMPLES=OFF",
			"-DBUILD_SHARED_LIBS=OFF",
			"-DUSE_EXTERNAL_GLFW=OFF",
			"-DGLFW_BUILD_WAYLAND=ON",
			"-DGLFW_BUILD_X11=OFF",
			"-DWITH_PIC=ON",
		],
	)?
	execute!("cmake", ["--build", build_dir, "--config", "Release", "--target", "raylib"])?
	copy!(scratch.join("library").join("libraylib.a").to_os_str(), options.output)
}

fetch! : [Download, Archive(OsStr)], Str => Try({}, Str)
fetch! = |source, archive| match source {
	Download => execute!("curl", ["--disable", "--fail", "--location", "--silent", "--show-error", "--proto", "=https", "--proto-redir", "=https", "--output", archive, "--", source_url])
	Archive(path) => copy!(path, OsStr.from_str(archive))
}

copy! : OsStr, OsStr => Try({}, Str)
copy! = |source, output| {
	# Copy to the exact platform path, including non-UTF-8 Unix filenames.
	match Cmd.new("cp").args(["--no-target-directory", "--", source, output]).stdout(Inherit).stderr(Inherit).run!() {
		Ok({ status: Exited(0), .. }) => Ok({})
		Ok(_) => Err("Could not copy ${source.display()} to ${output.display()}")
		Err(CmdErr(error)) => Err("Could not run cp: ${error.to_str()}")
		Err(Interrupted) => Err("Copy interrupted")
	}
}

execute! : Str, List(Str) => Try({}, Str)
execute! = |program, args| Run.succeed!({ program, args }).map_err(Run.describe)

extract! : Str, Str => Try({}, Str)
extract! = |archive, scratch| {
	# The pinned Git archive contains a global PAX comment, directories and files.
	# Reject unsafe paths and all other member types before extracting its bytes.
	listing = Run.capture!({
		program: "env",
		args: ["--unset=TAR_OPTIONS", "--unset=GZIP", "LC_ALL=C", "tar", "--list", "--verbose", "--numeric-owner", "--quoting-style=escape", "--full-time", "--utc", "--gzip", "--file", archive],
	}) ? Run.describe
	validate_listing(listing)?
	execute!(
		"sh",
		[
			"-c",
			"unset TAR_OPTIONS GZIP; umask go-w; exec tar \"$@\"",
			"tar",
			"--extract",
			"--gzip",
			"--file",
			archive,
			"--directory",
			scratch,
			"--no-same-owner",
			"--no-same-permissions",
		],
	)
}

validate_listing : Str -> Try({}, Str)
validate_listing = |listing| {
	var $names = Set.empty()
	for line in listing.trim_end().split_on("\n") {
		name = member_name(line)?
		if $names.contains(name) {
			return Err("Duplicate Raylib archive member: ${name}")
		}
		$names = $names.insert(name)
	}
	if !$names.contains(source_root) {
		return Err("Raylib archive is missing its source root")
	}
	Ok({})
}

member_name : Str -> Try(Str, Str)
member_name = |line| {
	fields = line.split_on(" ").keep_if(|field| !field.is_empty())
	match fields {
		[mode, _, _, _, _, path] if mode == "-rw-rw-r--" or mode == "-rwxrwxr-x" or mode == "drwxrwxr-x" => {
			name = if (mode == "drwxrwxr-x") path.drop_suffix("/") else path
			within_root = (mode == "drwxrwxr-x" and name == source_root) or name.starts_with("${source_root}/")
			if within_root and name.split_on("/").all(safe_component) {
				Ok(name)
			} else {
				Err("Unsafe Raylib archive path: ${path}")
			}
		}
		_ => Err("Unexpected Raylib archive member: ${line}")
	}
}

safe_component : Str -> Bool
safe_component = |name| {
	!name.is_empty() and name != "." and name != ".." and name.to_utf8().all(
		|byte| (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or (byte >= '0' and byte <= '9') or ['+', '-', '.', '_'].contains(byte),
	)
}

## Both entry points use the same pinned digest.
expect parse(["result.a"]) == Ok({ source: Download, output: "result.a" })

## A retained archive remains an explicit local input.
expect parse(["--", "--source-archive", "fixture.tar.gz", "result.a"]) == Ok({ source: Archive("fixture.tar.gz"), output: "result.a" })

## Unix output paths retain the exact raw filename.
expect parse([OsStr.unix_bytes([97, 255])]) == Ok({ source: Download, output: OsStr.unix_bytes([97, 255]) })

## An incomplete invocation is refused before tools run.
expect parse(["--source-archive", "fixture.tar.gz"]) == Err(usage)

## A normal archived source file remains below the expected root.
expect member_name("-rw-rw-r-- 0/0 20 2026-04-24 12:30:00 ${source_root}/src/path+.c") == Ok("${source_root}/src/path+.c")

## A member cannot traverse out of the fixed source root.
expect member_name("-rw-rw-r-- 0/0 20 2026-04-24 12:30:00 ${source_root}/../outside") == Err("Unsafe Raylib archive path: ${source_root}/../outside")

## Link entries are refused before extraction.
expect member_name("lrwxrwxrwx 0/0 0 2026-04-24 12:30:00 ${source_root}/link -> /out") == Err("Unexpected Raylib archive member: lrwxrwxrwx 0/0 0 2026-04-24 12:30:00 ${source_root}/link -> /out")

## An archive must contain the pinned source root.
expect validate_listing("-rw-rw-r-- 0/0 20 2026-04-24 12:30:00 ${source_root}/main.c") == Err("Raylib archive is missing its source root")

## An archive refuses aliases and duplicate members.
expect validate_listing("drwxrwxr-x 0/0 0 2026-04-24 12:30:00 ${source_root}/\ndrwxrwxr-x 0/0 0 2026-04-24 12:30:00 ${source_root}/") == Err("Duplicate Raylib archive member: ${source_root}")
