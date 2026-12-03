#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import src/ApiDocsRepr
import src/ReleaseDocs
import src/ReleaseFile
import src/ReleaseLookup
import src/Run

ManifestKind : [RunnerMatrix, ReleaseProfiles]

Command : [Manifest(ManifestKind, { output : Path, default_bundle : Path, wayland_bundle : Path }), Locate({ output : Path, github_output : Str, provided : Str, repository : Str })]

## Write inputs for runner validation and profile assembly or resolve the prior default.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	usage = "usage: scripts/release_bundle_metadata.roc write-manifest|write-release-profiles --default-bundle FILE --wayland-bundle FILE --output JSON\n       scripts/release_bundle_metadata.roc resolve-previous --output-file FILE [--github-output FILE] [--repo OWNER/REPO] [--provided-url URL]"
	match parse(args.map(OsStr.display)) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(message)) => Run.fail!({ message: "${usage}\nerror: ${message}", code: 2 })
		Ok(command) =>
			match execute!(command) {
				Ok({}) => Ok({})
				Err(message) => Run.fail!({ message: "error: ${message}", code: 1 })
			}
	}
}

parse : List(Str) -> Try(Command, ReleaseDocs.OptionError)
parse = |args|
	match args {
		[verb, .. as flags] if verb == "write-manifest" or verb == "write-release-profiles" => {
			values = ReleaseDocs.options(flags, ["--default-bundle", "--wayland-bundle", "--output"])?
			default_bundle = to_path(ReleaseDocs.required(values, "--default-bundle")?)
			wayland_bundle = to_path(ReleaseDocs.required(values, "--wayland-bundle")?)
			output = to_path(ReleaseDocs.required(values, "--output")?)
			kind = if (verb == "write-manifest") RunnerMatrix else ReleaseProfiles
			Ok(Manifest(kind, { default_bundle, wayland_bundle, output }))
		}
		["resolve-previous", .. as flags] => {
			values = ReleaseDocs.options(flags, ["--provided-url", "--repo", "--output-file", "--github-output"])?
			output = to_path(ReleaseDocs.required(values, "--output-file")?)
			Ok(Locate({ output, provided: values.get("--provided-url") ?? "", repository: values.get("--repo") ?? "", github_output: values.get("--github-output") ?? "" }))
		}
		["--help", ..] | ["-h", ..] => Err(Help)
		_ => Err(Invalid("expected write-manifest, write-release-profiles or resolve-previous"))
	}

to_path : Str -> Path
to_path = |text| Path.utf8(ReleaseDocs.display_path(text))

execute! : Command => Try({}, Str)
execute! = |command|
	match command {
		Manifest(kind, { default_bundle, wayland_bundle, output }) => {
			validate_bundle!(default_bundle, "default bundle")?
			validate_bundle!(wayland_bundle, "Wayland bundle")?
			if default_bundle == wayland_bundle {
				return Err("default and Wayland bundle paths must be different")
			}
			content = match kind {
				RunnerMatrix => Json.to_str([
					{ name: "default", path: default_bundle.display(), test_os: ["ubuntu-latest", "macos-15-intel", "macos-latest", "windows-latest"] },
					{ name: "wayland", path: wayland_bundle.display(), test_os: ["ubuntu-latest"] },
				])
				ReleaseProfiles => release_profiles(default_bundle.display(), wayland_bundle.display())
			}
			json = Run.capture_input!({ program: "jq", args: ["-aS", "--indent", "2", "."] }, content.to_utf8()) ? Run.describe
			ReleaseFile.write!(output, json)
		}
		Locate({ output, github_output, provided, repository }) => {
			url = previous_url!(provided.trim(), repository)?
			ReleaseFile.write!(output, "${url}\n")?
			if github_output.is_empty() {
				Ok({})
			} else {
				ReleaseFile.append!(to_path(github_output), "previous_url=${url}\n")
			}
		}
	}

release_profiles : Str, Str -> Str
release_profiles = |default, wayland| Json.to_str({
	schema_version: 1.U64,
	profiles: [
		{ source: "platform/main.roc", archive: default, prefix: "default" },
		{ source: "platform/main-wayland.roc", archive: wayland, prefix: "wayland" },
	],
})

validate_bundle! : Path, Str => Try({}, Str)
validate_bundle! = |path, label| {
	missing = "${label} is missing: ${path.display()}"
	resolved = path.canonicalize!() ? |_| missing
	if resolved.type!() != Ok(IsFile) {
		return Err(missing)
	}
	if !path.display().ends_with(".tar.zst") {
		return Err("${label} must be a .tar.zst file: ${path.display()}")
	}
	Ok({})
}

previous_url! : Str, Str => Try(Str, Str)
previous_url! = |override, configured_repo| {
	if !override.is_empty() {
		return ReleaseLookup.require_url(override).map_err(explain)
	}
	repository = if configured_repo.is_empty() {
		match Env.var_str!("GITHUB_REPOSITORY") {
			Ok(value) => value
			Err(VarNotFound(_)) => ""
			Err(_) => return Err("GITHUB_REPOSITORY must contain UTF-8 text")
		}
	} else {
		configured_repo
	}
	if repository.is_empty() {
		return Err("repo is required")
	}
	args = ["api", "--paginate", "--slurp", "repos/${repository}/releases?per_page=100"].map(OsStr.from_str)
	output = Cmd.new("gh").args(args).run!() ? describe_command_error
	stdout = Str.from_utf8_lossy(output.stdout_bytes)
	stderr = Str.from_utf8_lossy(output.stderr_bytes)
	match output.status {
		Exited(0) => ReleaseLookup.prior_default(stdout).map_err(explain)
		_ if stderr.contains("HTTP 404") => Ok("")
		_ => Err("${stdout}${stderr}".trim())
	}
}

describe_command_error = |error|
	match error {
		CmdErr(cause) => cause.to_str()
		Interrupted => "GitHub release lookup was interrupted"
	}

explain : ReleaseLookup.Error -> Str
explain = |error|
	match error {
		InvalidListing => "invalid GitHub release listing"
		MultipleDefaults => "latest release has multiple default bundle assets"
		AmbiguousAssets => "latest release has multiple bundle assets but no default bundle URL in release notes"
		InvalidUrl(url) => {
			quoted = ApiDocsRepr.prefix(ApiDocsRepr.nonprinting({}), { text: url, limit: url.to_utf8().len() })
			"invalid previous release URL: ${quoted}"
		}
	}

## Manifest generation needs both bundle paths before reading either file.
expect parse(["write-manifest", "--default-bundle", "default-a.tar.zst", "--output", "out.json"]) == Err(Invalid("--wayland-bundle is required"))

## Assembly uses the default root first and keeps the Wayland root and archive separate.
expect {
	profiles : { schema_version : U64, profiles : List({ source : Str, archive : Str, prefix : Str }) }
	profiles = Json.parse(release_profiles("default-a.tar.zst", "wayland-b.tar.zst"))?
	profiles == {
		schema_version: 1,
		profiles: [
			{ source: "platform/main.roc", archive: "default-a.tar.zst", prefix: "default" },
			{ source: "platform/main-wayland.roc", archive: "wayland-b.tar.zst", prefix: "wayland" },
		],
	}
}
