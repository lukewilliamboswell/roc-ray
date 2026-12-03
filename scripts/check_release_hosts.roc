#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.IOErr
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout
import src/Hosts

## Reject release host libraries built with Zig's debug allocator. Run from the
## repository root after `zig build -Doptimize=ReleaseFast`: every target's
## host library must exist and contain none of the debug allocator's symbols.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |_args| {
	var $failures = 0
	for library in Hosts.libraries {
		match Path.read_bytes!(Path.unix(library)) {
			Err(PathErr(cause, _)) => {
				_ = Stderr.line!(describe_read_error(library, cause))
				$failures = $failures + 1
			}
			Ok(bytes) =>
				match Hosts.markers_in(bytes) {
					[] => {
						_ = Stdout.line!("Verified release host: ${library}")
					}
					markers => {
						_ = Stderr.line!("ERROR: ${library} contains debug allocator marker(s): ${Str.join_with(markers, ", ")}")
						$failures = $failures + 1
					}
				}
		}
	}
	if ($failures == 0) Ok({}) else Err(Exit(1))
}

describe_read_error : Str, IOErr -> Str
describe_read_error = |library, cause| "ERROR: could not read release host ${library}: ${cause.to_str()}"

## Reading a directory reports a wrong file type rather than a missing host.
expect describe_read_error("libhost.a", IsADirectory) == "ERROR: could not read release host libhost.a: expected a non-directory path, but found a directory"

## An inaccessible archive reports the permission failure.
expect describe_read_error("libhost.a", PermissionDenied) == "ERROR: could not read release host libhost.a: permission denied"
