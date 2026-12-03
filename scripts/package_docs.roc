#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import src/ReleaseDocs
import src/Run

Options : { sources : ReleaseDocs.Inputs, pdf : Path, output : Path, tag : Str }

## Package the built manual and API reference as a ZIP and a separate PDF.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	usage = "usage: scripts/package_docs.roc --manual DIR --api DIR --pdf FILE [--release-version TAG] [--output-dir DIR]"
	match parse(args.map(OsStr.display)) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(reason)) => Run.fail!({ message: "${usage}\nerror: ${reason}", code: 2 })
		Ok(options) =>
			match package!(options) {
				Ok({ zip, pdf }) => Run.say!("${zip}\n${pdf}").map_err(|_| Exit(1))
				Err(reason) => Run.fail!({ message: "error: ${reason}", code: 1 })
			}
	}
}

parse : List(Str) -> Try(Options, ReleaseDocs.OptionError)
parse = |args| {
	values = ReleaseDocs.options(args, ["--release-version", "--manual", "--api", "--pdf", "--output-dir"])?
	manual = ReleaseDocs.required(values, "--manual")?
	api = ReleaseDocs.required(values, "--api")?
	pdf = ReleaseDocs.required(values, "--pdf")?
	Ok({
		sources: { manual: as_path(manual), api: as_path(api) },
		pdf: as_path(pdf),
		output: as_path(values.get("--output-dir") ?? ".release"),
		tag: values.get("--release-version") ?? "",
	})
}

as_path : Str -> Path
as_path = |text| Path.utf8(ReleaseDocs.display_path(text))

package! : Options => Try({ zip : Str, pdf : Str }, Str)
package! = |options| {
	tag = version!(options.tag)?
	stem = "roc-ray-docs-${tag}"
	zip_name = "${stem}.zip"
	pdf_name = "roc-ray-${tag}.pdf"
	pdf = check_pdf!(options.pdf)?
	inputs = ReleaseDocs.sources!(options.sources)?
	output = ReleaseDocs.output!(options.output, "documentation asset")?
	if ReleaseDocs.within(output, inputs.manual) or ReleaseDocs.within(output, inputs.api) {
		return Err("documentation asset output overlaps an input: ${options.output.display()}")
	}
	zip_output = output.join(zip_name)
	pdf_output = output.join(pdf_name)
	if pdf == pdf_output {
		return Err("manual PDF and output are the same file: ${pdf.display()}")
	}
	check_asset!(zip_output)?
	check_asset!(pdf_output)?
	output.create_all!() ? path_error
	scratch = Env.create_temp_dir_in!(output, ".rr-docs-") ? |TempDirErr(cause)| "could not stage documentation: ${cause.to_str()}"
	result = write!({ inputs, scratch, stem, zip_output, pdf, pdf_output })
	match (result, scratch.delete_all!()) {
		(Ok({}), Ok({})) => Ok({ zip: options.output.join(zip_name).display(), pdf: options.output.join(pdf_name).display() })
		(Err(reason), Ok({})) => Err(reason)
		(Ok({}), Err(error)) => Err(path_error(error))
		(Err(reason), Err(error)) => Err("${reason}\n${path_error(error)}")
	}
}

version! : Str => Try(Str, Str)
version! = |provided| {
	tag = if provided.is_empty() {
		match Env.var_str!("RELEASE_VERSION") {
			Ok(value) => value
			Err(VarNotFound(_)) => ""
			Err(_) => return Err("RELEASE_VERSION must contain UTF-8 text")
		}
	} else {
		provided
	}
	if valid_tag(tag) {
		Ok(tag)
	} else {
		Err("a valid release version is required, got ${Json.to_str(tag)}")
	}
}

valid_tag : Str -> Bool
valid_tag = |tag| !tag.trim().is_empty() and !tag.contains("/") and !tag.contains("\\")

check_pdf! : Path => Try(Path, Str)
check_pdf! = |pdf| {
	missing = "no manual PDF at ${pdf.display()}"
	resolved = pdf.canonicalize!() ? |_| missing
	if !(resolved.is_file!() ? path_error) or (resolved.size_in_bytes!() ? path_error) == 0 {
		Err(missing)
	} else {
		Ok(resolved)
	}
}

check_asset! : Path => Try({}, Str)
check_asset! = |path|
	match path.type!() {
		Ok(IsFile) | Err(PathErr(NotFound, _)) => Ok({})
		Ok(_) => Err("documentation asset must be a regular file: ${path.display()}")
		Err(error) => Err(path_error(error))
	}

write! : { inputs : ReleaseDocs.Inputs, scratch : Path, stem : Str, zip_output : Path, pdf : Path, pdf_output : Path } => Try({}, Str)
write! = |{ inputs, scratch, stem, zip_output, pdf, pdf_output }| {
	ReleaseDocs.copy!(inputs, scratch.join(stem))?
	names = member_names!(scratch, stem)?
	pending_zip = scratch.join("docs.zip")
	pending_pdf = scratch.join("manual.pdf")
	zip!({ scratch, pending_zip }, names.sort_with(|left, right| by_components(left.split_on("/"), right.split_on("/"))))?
	pdf.copy!(pending_pdf) ? |CopyErr(detail)| "could not copy ${detail.source.display()}: ${detail.error.to_str()}"
	Path.rename!(pending_zip, zip_output) ? path_error
	Path.rename!(pending_pdf, pdf_output).map_err(path_error)
}

member_names! : Path, Str => Try(List(Str), Str)
member_names! = |scratch, relative| {
	var $names = []
	for child in scratch.join(relative).list!() ? path_error {
		filename = child.filename() ? |_| "documentation entry has no filename: ${child.display()}"
		name = filename.to_str() ? |_| "documentation filename must be UTF-8: ${child.display()}"
		member = "${relative}/${name}"
		match child.type!() ? path_error {
			IsFile => {
				$names = $names.append(member)
			}
			IsDir => {
				$names = $names.concat(member_names!(scratch, member)?)
			}
			_ => return Err("documentation entry must be a regular file or directory: ${child.display()}")
		}
	}
	Ok($names)
}

zip! : { scratch : Path, pending_zip : Path }, List(Str) => Try({}, Str)
zip! = |options, members| {
	# NUL delimiters pass file names verbatim, including embedded newlines.
	listing = Str.join_with(members.append(""), "\u(0)")
	args = ["-c", "--format=zip", "--options", "zip:hdrcharset=UTF-8", "--no-recursion", "-f"].map(OsStr.from_str)
		.append(options.pending_zip.to_os_str())
		.concat(["--null", "-T", "-"].map(OsStr.from_str))
	match Cmd.new("bsdtar").args(args).cwd(options.scratch).stdin(Bytes(listing.to_utf8())).stdout(Inherit).stderr(Inherit).run!() {
		Ok(result) if result.status == Exited(0) => Ok({})
		_ => Err("bsdtar failed while packaging the documentation")
	}
}

by_components : List(Str), List(Str) -> [Before, Same, After]
by_components = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as xs], [y, .. as ys]) =>
			match by_bytes(x.to_utf8(), y.to_utf8()) {
				Same => by_components(xs, ys)
				order => order
			}
	}

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as xs], [y, .. as ys]) => if (x < y) Before else if (x > y) After else by_bytes(xs, ys)
	}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## Release tags are a component of both output names.
expect {
	{ valid: valid_tag("0.14.0"), blank: valid_tag(" \t"), slash: valid_tag("../../other"), backslash: valid_tag("a\\b") }
		== { valid: True, blank: False, slash: False, backslash: False }
}

## Compare path components before moving to the following component.
expect by_components(["foo", "nested"], ["foo-short"]) == Before
