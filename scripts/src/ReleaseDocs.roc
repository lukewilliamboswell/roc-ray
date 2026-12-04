## Validate, copy and name the built documentation for distribution.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	}

import cli.Path

ReleaseDocs := [].{
	Inputs : { manual : Path, api : Path }
	OptionError : [Help, Invalid(Str)]

	## Require the two entry pages and reserve the combined tree's api/ path.
	sources! : Inputs => Try(Inputs, Str)
	sources! = |inputs| {
		manual = indexed_source!(inputs.manual, "manual")?
		api = indexed_source!(inputs.api, "API reference")?
		if manual.join("api").exists!() ? path_error {
			Err("the manual already has an api/ directory")
		} else {
			Ok({ manual, api })
		}
	}

	## Copy the manual at the root and the API reference under api/.
	copy! : Inputs, Path => Try({}, Str)
	copy! = |{ manual, api }, output| {
		Path.copy_dir!(manual, output) ? copy_error
		Path.copy_dir!(api, output.join("api")).map_err(copy_error)
	}

	## Resolve existing parent aliases before checking output overlap.
	output! : Path, Str => Try(Path, Str)
	output! = |path, label| resolve_output!(path.absolute!() ? path_error, label, Output)

	## Compare resolved paths using parent boundaries.
	within : Path, Path -> Bool
	within = |path, ancestor|
		if path == ancestor {
			True
		} else {
			match path.parent() {
				Ok(parent) => within(parent, ancestor)
				Err(NoParent) => False
			}
		}

	## The two release documentation tasks use the same long-flag syntax.
	options : List(Str), List(Str) -> Try(Dict(Str, Str), OptionError)
	options = |arguments, names| read_options(arguments, names, Dict.empty())

	required : Dict(Str, Str), Str -> Try(Str, [Help, Invalid(Str)])
	required = |values, name| values.get(name).map_err(|_| Invalid("${name} is required"))

	# Match the displayed pathlib spelling for POSIX paths: keep meaningful ".."
	# steps, omit separators and ".", and retain the POSIX double-slash root.
	display_path : Str -> Str
	display_path = |text| {
		prefix =
			if text.starts_with("//") and !text.starts_with("///") {
				"//"
			} else if text.starts_with("/") {
				"/"
			} else {
				""
			}
		components = text.split_on("/").keep_if(|part| !part.is_empty() and part != ".")
		path = "${prefix}${Str.join_with(components, "/")}"
		if (path.is_empty()) "." else path
	}
}

read_options : List(Str), List(Str), Dict(Str, Str) -> Try(Dict(Str, Str), [Help, Invalid(Str)])
read_options = |arguments, allowed, values|
	match arguments {
		[] => Ok(values)
		["-h", ..] | ["--help", ..] => Err(Help)
		[argument, .. as rest] =>
			match argument.split_first("=") {
				Ok({ before, after }) if allowed.contains(before) => read_options(rest, allowed, values.insert(before, after))
				_ if !allowed.contains(argument) => Err(Invalid("unrecognized argument: ${argument}"))
				_ =>
					match rest {
						[value, .. as remaining] if !value.starts_with("-") => read_options(remaining, allowed, values.insert(argument, value))
						_ => Err(Invalid("${argument} needs a value"))
					}
			}
	}

indexed_source! : Path, Str => Try(Path, Str)
indexed_source! = |source, label| {
	missing = "no ${label} index.html under ${source.display()}"
	index = match source.join("index.html").canonicalize!() {
		Ok(file) => file
		Err(PathErr(NotFound, _)) | Err(PathErr(NotADirectory, _)) => return Err(missing)
		Err(error) => return Err(path_error(error))
	}
	if !(index.is_file!() ? path_error) {
		return Err(missing)
	}
	source.canonicalize!().map_err(path_error)
}

# Resolve existing prefixes before comparing ancestors. Refuse a symlink at
# the output itself even if it is dangling. A new output can have missing
# parent directories, which are created after the overlap check.
resolve_output! : Path, Str, [Output, Parent] => Try(Path, Str)
resolve_output! = |path, label, role|
	match path.type!() {
		Ok(IsDir) => path.canonicalize!().map_err(path_error)
		Ok(IsSymLink) if role == Parent => {
			resolved = path.canonicalize!() ? path_error
			if resolved.is_dir!() ? path_error {
				Ok(resolved)
			} else {
				Err("${label} output parent must be a directory: ${path.display()}")
			}
		}
		Ok(_) => Err("${label} output must be a directory: ${path.display()}")
		Err(PathErr(NotFound, _)) => {
			parent = path.parent() ? |_| "could not resolve ${label} output: ${path.display()}"
			component = path.filename() ? |_| "could not resolve ${label} output: ${path.display()}"
			name = component.to_str() ? |_| "${label} output must be UTF-8 text: ${path.display()}"
			absolute_parent = resolve_output!(parent, label, Parent)?
			Ok(absolute_parent.join(name))
		}
		Err(error) => Err(path_error(error))
	}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

copy_error = |CopyErr(detail)| "could not copy ${detail.source.display()} to ${detail.destination.display()}: ${detail.error.to_str()}"

## A valued flag without its argument is rejected by both tasks.
expect ReleaseDocs.options(["--manual", "--api=docs"], ["--manual", "--api"])
	== Err(Invalid("--manual needs a value"))
