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
import src/Run

Version : { full : Str, base : Str, prerelease : Bool }

Request : { mode : [DryRun, Dispatch], version : Version, docs : Version, synthetic : Bool }

Options : { request : Request, repository : Str }

## Validate the release request before any build. The only writes append the
## admitted version and its flags to the runner's output and environment files.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	usage = "usage: validate-release-request --dry-run true|false [--release-version VERSION] [--docs-version VERSION] [--repo OWNER/REPO]"
	match parse(args.map(OsStr.display)) {
		Err(Help) => Run.say!(usage).map_err(|_| Exit(1))
		Err(Invalid(message)) => Run.fail!({ message: "error: ${message}", code: 1 })
		Ok(options) => match execute!(options) {
			Ok({}) => Ok({})
			Err(message) => Run.fail!({ message: "error: ${message}", code: 1 })
		}
	}
}

parse : List(Str) -> Try(Options, ReleaseDocs.OptionError)
parse = |args| {
	flags = ReleaseDocs.options(args, ["--dry-run", "--release-version", "--docs-version", "--repo"])?
	mode = match flags.get("--dry-run") ?? "false" {
		"true" => DryRun
		"false" => Dispatch
		_ => return Err(Invalid("--dry-run must be true or false"))
	}
	request = make_request(mode, flags.get("--release-version") ?? "", flags.get("--docs-version") ?? "") ? Invalid
	Ok({ request, repository: flags.get("--repo") ?? "" })
}

make_request : [DryRun, Dispatch], Str, Str -> Try(Request, Str)
make_request = |mode, supplied, docs_version| {
	synthetic = mode == DryRun and supplied.is_empty()
	if mode == Dispatch and supplied.is_empty() {
		return Err("A release version is required for publication")
	}
	version = parse_version(if (synthetic) "999.999.999" else supplied)?
	docs = if (docs_version.is_empty()) version else parse_version(docs_version)?
	Ok({ mode, version, docs, synthetic })
}

parse_version : Str -> Try(Version, Str)
parse_version = |full| {
	message = "release version must be semver X.Y.Z with optional prerelease, without a leading v or build metadata: ${quote(full)}"
	(base, suffix) = match full.split_first("-") {
		Ok({ before, after }) => (before, Ok(after))
		Err(_) => (full, Err(NoPrerelease))
	}
	match base.split_on(".") {
		[major, minor, patch] if [major, minor, patch].all(version_number) => {}
		_ => return Err(message)
	}
	prerelease = match suffix {
		Err(NoPrerelease) => Bool.False
		Ok(value) if value.split_on(".").all(prerelease_identifier) => Bool.True
		Ok(_) => return Err(message)
	}
	if base == "0.0.0" {
		return Err("release version 0.0.0 is reserved and cannot be published")
	}
	Ok({ full, base, prerelease })
}

version_number : Str -> Bool
version_number = |part| digits(part) and (part == "0" or !part.starts_with("0"))

prerelease_identifier : Str -> Bool
prerelease_identifier = |part| {
	bytes = part.to_utf8()
	!bytes.is_empty() and bytes.all(|byte| digit(byte) or ascii_letter(byte) or byte == '-') and (!digits(part) or version_number(part))
}

digits : Str -> Bool
digits = |value| !value.is_empty() and value.to_utf8().all(digit)

digit : U8 -> Bool
digit = |byte| byte >= '0' and byte <= '9'

ascii_letter : U8 -> Bool
ascii_letter = |byte| (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z')

quote : Str -> Str
quote = |text| ApiDocsRepr.prefix(ApiDocsRepr.nonprinting({}), { text, limit: text.to_utf8().len() })

get_env! : Str => Try(Str, Str)
get_env! = |name|
	match Env.var_str!(OsStr.from_str(name)) {
		Ok(value) => Ok(value)
		Err(VarNotFound(_)) => Ok("")
		Err(_) => Err("${name} must contain UTF-8 text")
	}

execute! : Options => Try({}, Str)
execute! = |{ request, repository }| {
	if request.mode == Dispatch and get_env!("GITHUB_REF_TYPE")? != "branch" {
		return Err("Release workflow must be run from a branch, normally main.")
	}
	if request.synthetic {
		Run.say!("Skipping tag/release availability check for synthetic dry-run version ${request.version.full}.") ? Run.describe
	} else {
		repo = if (repository.is_empty()) get_env!("GITHUB_REPOSITORY")? else repository
		check_availability!(repo, request.version.full)?
	}
	paths = { output: get_env!("GITHUB_OUTPUT")?, env: get_env!("GITHUB_ENV")? }
	content = metadata(request)
	if !paths.output.is_empty() {
		ReleaseFile.append!(Path.utf8(paths.output), content.output)?
	}
	if !paths.env.is_empty() {
		ReleaseFile.append!(Path.utf8(paths.env), content.env)?
	}
	Ok({})
}

metadata : Request -> { output : Str, env : Str }
metadata = |request| {
	{ version, docs, .. } = request
	dry_run = if (request.mode == DryRun) "true" else "false"
	prerelease = if (version.prerelease) "true" else "false"
	{
		output: "release_version=${version.full}\ndocs_version=${docs.full}\nrelease_base_version=${version.base}\nis_dry_run=${dry_run}\nis_prerelease=${prerelease}\n",
		env: "RELEASE_VERSION=${version.full}\nRELEASE_BASE_VERSION=${version.base}\nIS_PRERELEASE=${prerelease}\nDOCS_VERSION=${docs.full}\n",
	}
}

check_availability! : Str, Str => Try({}, Str)
check_availability! = |repository, version| {
	if !valid_repository(repository) {
		return Err("GITHUB_REPOSITORY or --repo must be set to owner/name")
	}
	tag = "refs/tags/${version}"
	quoted = quote(version)
	local = run_check!("git", ["rev-parse", "-q", "--verify", tag])?
	match local.status {
		Exited(0) => return Err("git tag ${quoted} already exists locally")
		Exited(1) => {}
		_ => return Err("could not check local tag ${quoted}: ${diagnostic(local)}")
	}
	remote = run_check!("git", ["ls-remote", "--exit-code", "--tags", "origin", tag])?
	match remote.status {
		Exited(0) => return Err("git tag ${quoted} already exists on origin")
		Exited(2) => {}
		_ => return Err("could not check remote tag ${quoted}: ${diagnostic(remote)}")
	}
	release = run_check!("gh", ["api", "repos/${repository}/releases/tags/${version}"])?
	match release.status {
		Exited(0) => Err("GitHub release ${quoted} already exists")
		Exited(_) if github_not_found(release) => {
			# The tag endpoint also returns 404 for an inaccessible repository.
			access = run_check!("gh", ["api", "repos/${repository}"])?
			match access.status {
				Exited(0) => Ok({})
				_ => Err("cannot access repository ${quote(repository)}; check the repository name and token permissions: ${diagnostic(access)}")
			}
		}
		_ => Err("could not check GitHub release ${quoted}: ${diagnostic(release)}")
	}
}

valid_repository : Str -> Bool
valid_repository = |repository|
	match repository.split_on("/") {
		[owner, name] =>
			!owner.is_empty() and owner.to_utf8().all(|byte| ascii_letter(byte) or digit(byte) or byte == '-') and
				!name.is_empty() and name != "." and name != ".." and name.to_utf8().all(|byte| ascii_letter(byte) or digit(byte) or byte == '-' or byte == '.' or byte == '_')
		_ => Bool.False
	}

run_check! : Str, List(Str) => Try(Cmd.Output, Str)
run_check! = |program, args| {
	command = { program, args }
	Cmd.new(OsStr.from_str(program)).args(args.map(OsStr.from_str)).run!().map_err(
		|error| match error {
			CmdErr(cause) => Run.describe(CouldNotRun(command, cause))
			Interrupted => Run.describe(CommandInterrupted(command))
		},
	)
}

diagnostic : Cmd.Output -> Str
diagnostic = |output| "${Str.from_utf8_lossy(output.stdout_bytes)}${Str.from_utf8_lossy(output.stderr_bytes)}".trim()

github_not_found : Cmd.Output -> Bool
github_not_found = |output| {
	stdout = Str.from_utf8_lossy(output.stdout_bytes)
	text_status : Try({ status : Str }, _)
	text_status = Json.parse(stdout)
	number_status : Try({ status : U64 }, _)
	number_status = Json.parse(stdout)
	text_status.map_ok(|value| value.status) == Ok("404") or
		number_status.map_ok(|value| value.status) == Ok(404) or
			Str.from_utf8_lossy(output.stderr_bytes).contains("HTTP 404")
}

## A pull request without a requested version keeps the legacy synthetic outputs.
expect {
	request = make_request(DryRun, "", "")?
	{ synthetic: request.synthetic, metadata: metadata(request) } == {
		synthetic: Bool.True,
		metadata: {
			output: "release_version=999.999.999\ndocs_version=999.999.999\nrelease_base_version=999.999.999\nis_dry_run=true\nis_prerelease=false\n",
			env: "RELEASE_VERSION=999.999.999\nRELEASE_BASE_VERSION=999.999.999\nIS_PRERELEASE=false\nDOCS_VERSION=999.999.999\n",
		},
	}
}

## A dispatched candidate preserves its complete version and separately reports its stable base.
expect {
	request = make_request(Dispatch, "0.14.0-rc.1", "0.14.0")?
	metadata(request) == {
		output: "release_version=0.14.0-rc.1\ndocs_version=0.14.0\nrelease_base_version=0.14.0\nis_dry_run=false\nis_prerelease=true\n",
		env: "RELEASE_VERSION=0.14.0-rc.1\nRELEASE_BASE_VERSION=0.14.0\nIS_PRERELEASE=true\nDOCS_VERSION=0.14.0\n",
	}
}

## A dispatch needs an explicit release version.
expect make_request(Dispatch, "", "") == Err("A release version is required for publication")

## Malformed versions and the reserved base fail before writing metadata.
expect ["1", "v0.14.0", "01.14.0", "0.0.0-rc.1", "0.14.0+", "0.14.0-", "0.14.0-rc.01", "0.14.0-rc..1", "0.14.0\n1.0.0"].all(|version| parse_version(version).is_err())

## The mode parser refuses unrecognized workflow booleans.
expect parse(["--dry-run", "yes"]) == Err(Invalid("--dry-run must be true or false"))
