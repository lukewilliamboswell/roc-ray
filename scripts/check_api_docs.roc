#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout
import src/ApiDocsReport

## Validate API documentation after the compiler output has been polished.
## Run from the repository root.
##
##     scripts/check_api_docs.roc .docs-api/VERSION
##     scripts/check_api_docs.roc --validate .docs-api/VERSION
##     scripts/check_api_docs.roc --validate /tmp/preview --label "preview build"
##
## The default prints a JSON report and exits successfully even if it contains
## findings. The validation command prints the existing Python checker's
## diagnostics in order and exits with status 1 when any check finds a problem.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	match args.map(OsStr.display).keep_if(|arg| arg != "--") {
		["--validate", root, "--label", label] => validate!(Path.utf8(root), label)
		["--validate", root] => validate!(Path.utf8(root), root)
		[root] if !root.starts_with("--") =>
			match ApiDocsReport.report!(Path.utf8(root)) {
				Ok(report) => Stdout.line!(Json.to_str(report)).map_err(|_| Exit(1))
				Err(Failed(reason)) => {
					_ = Stderr.line!("error: ${reason}")
					Err(Exit(1))
				}
			}
		_ => {
			_ = Stderr.line!("usage: scripts/check_api_docs.roc VERSION_ROOT | --validate VERSION_ROOT [--label LABEL]")
			Err(Exit(2))
		}
	}
}

validate! : Path, Str => Try({}, [Exit(I32)])
validate! = |root, label| {
	report = ApiDocsReport.report!(root) ? |Failed(reason)| {
		_ = Stderr.line!("ERROR: ${reason}")
		Exit(1)
	}
	problems = ApiDocsReport.problems(report)
	if problems.is_empty() {
		Stdout.line!(ApiDocsReport.success(label)).map_err(|_| Exit(1))
	} else {
		_ = Stderr.line!(ApiDocsReport.failure(label, problems))
		Err(Exit(1))
	}
}
