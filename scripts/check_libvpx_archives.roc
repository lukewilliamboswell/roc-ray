#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.OsStr
import cli.Path
import src/LibvpxSymbols
import src/Run

## Check that every built libvpx archive defines all the encoder symbols its
## members reference and that the vendored source tree contains no assembly.
## Run from the repository root or pass `--root DIRECTORY`.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	options = match args {
		[separator, .. as rest] if separator == OsStr.from_str("--") => rest
		_ => args
	}
	root = match options {
		[] => Path.utf8(".")
		[option, path] if option == OsStr.from_str("--root") => Path.from_os_str(path)
		_ => return Run.fail!({ message: "usage: scripts/check_libvpx_archives.roc [--root DIRECTORY]", code: 2 })
	}
	location = match Path.absolute!(root) {
		Ok(path) => path
		Err(PathErr(cause, _)) => return Run.fail!({ message: "could not make ${root.display()} absolute. ${cause.to_str()}", code: 1 })
	}
	var $failures = assembly_failures!(location.join("vendor/libvpx"), "vendor/libvpx")
	for relative in archives {
		match check_archive!(location.join(relative), relative) {
			Ok(message) => {
				match Run.say!(message) {
					Ok({}) => {}
					Err(cause) => return Run.fail!({ message: Run.describe(cause), code: 1 })
				}
			}
			Err(problem) => {
				$failures = $failures.append(problem)
			}
		}
	}
	if $failures.is_empty() {
		Ok({})
	} else {
		Run.fail!({ message: Str.join_with($failures.map(|problem| "FAIL ${problem}"), "\n"), code: 1 })
	}
}

archives : List(Str)
archives = [
	"platform/targets/x64v1glibc/libvpx.a",
	"platform/targets/x64mac/libvpx.a",
	"platform/targets/arm64mac/libvpx.a",
	"platform/targets/x64win/vpx.lib",
]

# GNU nm reads ELF and COFF but rejects Mach-O. Try LLVM first and accept an
# archive only when the same reader can list both definitions and references.
readers : List(Str)
readers = [
	"llvm-nm",
	"llvm-nm-21",
	"llvm-nm-20",
	"llvm-nm-19",
	"llvm-nm-18",
	"llvm-nm-17",
	"llvm-nm-16",
	"llvm-nm-15",
	"llvm-nm-14",
	"llvm-nm-13",
	"nm",
]

assembly_failures! : Path, Str => List(Str)
assembly_failures! = |directory, relative| {
	entries = match Path.list!(directory) {
		Ok(found) => found
		Err(_) => return []
	}
	var $failures = []
	var $subdirectories = []
	for entry in entries {
		match entry.filename() {
			Ok(name) => {
				path = "${relative}/${name.display()}"
				match Path.type!(entry) {
					Ok(IsDir) => {
						$subdirectories = $subdirectories.append((entry, path))
					}
					_ if is_assembly(name.display()) and !is_directory_link!(entry) => {
						$failures = $failures.append("assembly source in vendored libvpx: ${path}")
					}
					_ => {}
				}
			}
			Err(_) => {}
		}
	}
	for (subdirectory, path) in $subdirectories {
		$failures = $failures.concat(assembly_failures!(subdirectory, path))
	}
	$failures
}

is_assembly : Str -> Bool
is_assembly = |name| name.ends_with(".asm") or name.ends_with(".S") or name.ends_with(".s")

is_directory_link! : Path => Bool
is_directory_link! = |entry|
	match Path.canonicalize!(entry) {
		Ok(target) => Path.is_dir!(target) == Ok(True)
		Err(_) => False
	}

check_archive! : Path, Str => Try(Str, Str)
check_archive! = |archive, relative| {
	if Path.canonicalize!(archive).is_err() {
		return Err("${relative}: not built -- run `zig build` first")
	}
	for reader in readers {
		match read_symbols!(reader, archive.display(), "--defined-only") {
			Ok(defined) => {
				match read_symbols!(reader, archive.display(), "--undefined-only") {
					Ok(undefined) => return LibvpxSymbols.check(relative, defined, undefined)
					Err(Unreadable) => {}
				}
			}
			Err(Unreadable) => {}
		}
	}
	Err("${relative}: no available nm could read it (tried ${Str.join_with(readers, ", ")})")
}

read_symbols! : Str, Str, Str => Try(Set(Str), [Unreadable])
read_symbols! = |reader, archive, flag| {
	output = Run.capture_streams!({ program: reader, args: ["-A", flag, archive] }) ? |_| Unreadable
	if Str.from_utf8_lossy(output.stderr).contains("file format not recognized") {
		Err(Unreadable)
	} else {
		Ok(LibvpxSymbols.parse(output.stdout))
	}
}
