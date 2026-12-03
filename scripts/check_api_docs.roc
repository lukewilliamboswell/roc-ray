#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout
import src/ApiDocsContracts
import src/ApiDocsVisibility

## Inspect an already-generated, polished API site and print one JSON report.
## Each field has a list of the existing Python checker's diagnostic strings.
## The report contains `receivers`, `phase_sentences` and `visibility`.
## Exit status 0 means the report was read successfully. Validation messages
## are data for the caller, and input or I/O errors fail the command.
##
##     scripts/check_api_docs.roc .docs-api/VERSION
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	match args.map(OsStr.display).keep_if(|arg| arg != "--") {
		[root] =>
			match report!(Path.utf8(root)) {
				Ok(report) => Stdout.line!(Json.to_str(report)).map_err(|_| Exit(1))
				Err(Failed(reason)) => {
					_ = Stderr.line!("error: ${reason}")
					Err(Exit(1))
				}
			}
		_ => {
			_ = Stderr.line!("usage: scripts/check_api_docs.roc VERSION_ROOT")
			Err(Exit(2))
		}
	}
}

Report : { receivers : List(Str), phase_sentences : List(Str), visibility : List(Str) }

Failure : [Failed(Str)]

report! : Path => Try(Report, Failure)
report! = |root| {
	index = read!(root.join("index.html"))?
	pages = pages!(root)?
	for name in ApiDocsContracts.receiver_modules {
		if !pages.any(|page| page.module_name == name) {
			return Err(Failed("could not read ${root.join(name).join("index.html").display()}: missing module page"))
		}
	}
	app_page = pages.find_first(|page| page.module_name == "App") ? |_| Failed("missing App module")
	ordered = pages.sort_with(|a, b| by_bytes(a.module_name.to_utf8(), b.module_name.to_utf8()))
	Ok({
		receivers: ApiDocsContracts.receivers(pages),
		phase_sentences: ApiDocsContracts.phase_sentences(ordered),
		visibility: ApiDocsVisibility.check({ app_page: app_page.source, platform_pages: pages.map(|page| page.source).prepend(index) }),
	})
}

pages! : Path => Try(List(ApiDocsContracts.Page), Failure)
pages! = |root| {
	entries = Path.list!(root) ? |PathErr(cause, _)| Failed("could not list ${root.display()}: ${cause.to_str()}")
	var $pages = []
	for path in entries {
		page = path.join("index.html")
		exists = match Path.canonicalize!(page) {
			Ok(canonical) => Path.is_file!(canonical) ? |PathErr(cause, _)| Failed("could not inspect ${page.display()}: ${cause.to_str()}")
			Err(PathErr(NotFound, _)) | Err(PathErr(NotADirectory, _)) => False
			Err(PathErr(cause, _)) => return Err(Failed("could not inspect ${page.display()}: ${cause.to_str()}"))
		}
		if exists {
			name = path.filename() ? |_| Failed("could not read the directory name of ${path.display()}")
			source = read!(page)?
			$pages = $pages.append({ module_name: name.display(), source })
		}
	}
	Ok($pages)
}

read! : Path => Try(Str, Failure)
read! = |path|
	Path.read_utf8!(path).map_err(|PathErr(cause, _)| Failed("could not read ${path.display()}: ${cause.to_str()}"))

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |a, b|
	match (a, b) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as xs], [y, .. as ys]) => if (x < y) Before else if (x > y) After else by_bytes(xs, ys)
	}
