## Replacing a whole release metadata file keeps previous output intact on failure.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	}

import cli.Env
import cli.File
import cli.Path

ReleaseFile := [].{
	write! : Path, Str => Try({}, Str)
	write! = |path, text| {
		output = path.absolute!() ? path_error
		parent = output.parent() ? |_| "release file needs a parent directory: ${path.display()}"
		parent.create_all!() ? path_error
		scratch = Env.create_temp_dir_in!(parent, ".release-file-") ? |TempDirErr(cause)| cause.to_str()
		result = write_pending!(scratch.join("pending"), output, text)
		match (result, scratch.delete_all!()) {
			(Ok({}), Ok({})) => Ok({})
			(Err(message), Ok({})) => Err(message)
			(Ok({}), Err(error)) => Err(path_error(error))
			(Err(message), Err(error)) => Err("${message}\n${path_error(error)}")
		}
	}

	## GitHub's output file already has a runner-owned parent directory.
	append! : Path, Str => Try({}, Str)
	append! = |path, text|
		File.with_writer!(path, Append, {}, |writer| writer.write_bytes!(text.to_utf8())).map_err(
			|error|
				match error {
					PathErr(cause, failed_path) => path_error(PathErr(cause, failed_path))
					FileErr(cause) => "${path.display()}: ${cause.to_str()}"
				},
		)
}

write_pending! : Path, Path, Str => Try({}, Str)
write_pending! = |pending, output, text| {
	pending.write_utf8!(text) ? path_error
	Path.rename!(pending, output).map_err(path_error)
}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"
