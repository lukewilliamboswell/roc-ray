#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
}

import cli.Env
import cli.File
import cli.OsStr
import cli.Path
import src/DependencyArchive
import src/DependencyCache
import src/DependencyManifest
import src/Run

repository = "lukewilliamboswell/roc-ray"

name = "macos-interfaces"

target = "macos-sysroot"

identity = "${name}-${target}"

asset = "${identity}.tar"

Mode : [PrepareOnly, Publish]

Candidate : { archive : Path, lock : Path, source : Str, tag : Str }

## Prepare a consumer lock for the tested producer archive. Publishing needs
## an explicit flag and the source identity of the main dispatch that built it.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	usage = "usage: scripts/release_macos_interfaces.roc (--prepare-only | --publish) DIRECTORY TAG"
	match args {
		[flag] if flag == OsStr.from_str("--help") => Run.say!(usage).map_err(|_| Exit(1))
		[flag, path, tag] if flag == OsStr.from_str("--prepare-only") or flag == OsStr.from_str("--publish") => {
			mode = if (flag == OsStr.from_str("--publish")) Publish else PrepareOnly
			match run!(mode, Path.from_os_str(path), tag.display()) {
				Ok({}) => Ok({})
				Err(message) => Run.fail!({ message, code: 1 })
			}
		}
		_ => Run.fail!({ message: usage, code: 2 })
	}
}

run! : Mode, Path, Str => Try({}, Str)
run! = |mode, directory, tag| {
	candidate = prepare!(directory, tag)?
	match mode {
		PrepareOnly => Run.say!(candidate.lock.display()).map_err(Run.describe)
		Publish => publish!(candidate)
	}
}

prepare! : Path, Str => Try(Candidate, Str)
prepare! = |directory, tag| {
	event = environment!("GITHUB_EVENT_NAME")?
	ref = environment!("GITHUB_REF")?
	repo = environment!("GITHUB_REPOSITORY")?
	if event != "workflow_dispatch" or ref != "refs/heads/main" or repo != repository {
		return Err("macOS interface publication requires an explicit main dispatch")
	}
	source = environment!("GITHUB_SHA")?
	if !source_identity(source, tag) {
		return Err("invalid macOS interface release identity")
	}
	checkout = Run.capture!({ program: "git", args: ["rev-parse", "HEAD"] }) ? Run.describe
	if checkout.trim() != source {
		return Err("release checkout differs from tested source")
	}
	resolved = directory.canonicalize!() ? path_error
	archive = resolved.join(asset)
	bytes = read_archive!(archive)?
	digest = DependencyCache.sha256!(bytes)?
	locked = { name, target, sha256: digest, size: bytes.len() }
	checked = DependencyArchive.verify_contents!(bytes, locked)?
	# Keep the producer identity's sorted compact JSON, including metadata
	# fields that a newer producer adds beside the file inventory.
	canonical = Run.capture_input!({ program: "jq", args: ["-aSc", "del(.files)"] }, DependencyArchive.manifest(checked).to_utf8()) ? Run.describe
	fingerprint = DependencyCache.sha256!(canonical.trim_end().to_utf8())?
	entry = {
		name,
		target,
		repository,
		release: tag,
		asset,
		sha256: digest,
		size: locked.size,
		source_sha: source,
		source_ref: "refs/heads/main",
		signer_workflow: "${repository}/.github/workflows/macos-interface-dependencies.yml",
		input_fingerprint: fingerprint,
	}
	text = Json.to_str({ schema_version: 1.U64, artifacts: Dict.empty().insert(identity, entry) })
	_ = DependencyManifest.read_release(text, identity)?
	lock = resolved.join("dependencies.lock.json")
	write_atomically!(lock, "${text}\n")?
	Ok({ archive, lock, source, tag })
}

publish! : Candidate => Try({}, Str)
publish! = |candidate| {
	{ archive, lock, source, tag } = candidate
	directory = archive.parent() ? |_| "release archive needs a parent directory"
	matching = Run.capture!({ program: "gh", args: ["api", "repos/${repository}/git/matching-refs/tags/${tag}"] }) ? Run.describe
	parsed : Try(List({ ref : Str }), _)
	parsed = Json.parse(matching)
	refs = parsed ? |_| "invalid GitHub tag listing"
	if refs.any(|item| item.ref == "refs/tags/${tag}") {
		return Err("release tag already exists; published inputs are immutable")
	}
	notes = directory.join("release-notes.md")
	write_atomically!(notes, release_notes(source))?
	Run.succeed!({
		program: "gh",
		args: ["release", "create", tag, archive.display(), lock.display(), "--repo", repository, "--target", source, "--latest=false", "--draft", "--title", "macOS linker interfaces ${tag}", "--notes-file", notes.display()],
	}) ? Run.describe
	view = Run.capture!({ program: "gh", args: ["release", "view", tag, "--repo", repository, "--json", "isDraft,targetCommitish,tagName,assets"] }) ? Run.describe
	draft : Try({ isDraft : Bool, targetCommitish : Str, tagName : Str, assets : List({ name : Str }) }, _)
	draft = Json.parse(view)
	written = draft ? |_| "invalid GitHub draft release data"
	assets = written.assets.fold(Set.empty(), |names, item| names.insert(item.name))
	expected = Set.empty().insert(asset).insert("dependencies.lock.json")
	if written.tagName != tag or !written.isDraft or written.targetCommitish != source or assets != expected {
		return Err("draft release identity or asset set differs from tested candidate")
	}
	Run.succeed!({ program: "gh", args: ["release", "edit", tag, "--repo", repository, "--draft=false", "--latest=false"] }).map_err(Run.describe)
}

release_notes : Str -> Str
release_notes = |source| "Project-authored macOS linker interfaces generated and tested from RocRay commit `${source}`. The archive contains its reviewed catalog, provenance statement, generator identity, and exact file hashes. GitHub build provenance binds the archive digest to the producer workflow. Adopt the attached lock in a separate review.\n"

environment! : Str => Try(Str, Str)
environment! = |key| match Env.var_str!(OsStr.from_str(key)) {
	Ok(value) => Ok(value)
	Err(VarNotFound(_)) => Ok("")
	Err(_) => Err("${key} must contain UTF-8 text")
}

source_identity : Str, Str -> Bool
source_identity = |source, tag| {
	commit = source.to_utf8()
	if commit.len() != 40 or !commit.all(|c| digit(c) or (c >= 'a' and c <= 'f')) {
		return False
	}
	prefix = "deps-macos-interfaces-"
	if !tag.starts_with(prefix) {
		return False
	}
	match tag.drop_prefix(prefix).to_utf8() {
		[first, .. as rest] => digit(first) and rest.all(|c| digit(c) or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '-' or c == '.')
		[] => False
	}
}

digit : U8 -> Bool
digit = |byte| byte >= '0' and byte <= '9'

read_archive! : Path => Try(List(U8), Str)
read_archive! = |archive| {
	invalid = "missing, oversized or non-regular macOS interface archive"
	if archive.type!() != Ok(IsFile) {
		return Err(invalid)
	}
	size = archive.size_in_bytes!() ? path_error
	if size == 0 or size > DependencyManifest.max_archive_bytes {
		return Err(invalid)
	}
	reader = File.open_reader!(archive) ? |_| invalid
	bytes = reader.read_exactly!(size) ? |_| invalid
	match reader.read_up_to!(1) {
		Err(EndOfInput) => Ok(bytes)
		_ => Err(invalid)
	}
}

write_atomically! : Path, Str => Try({}, Str)
write_atomically! = |path, text| {
	parent = path.parent() ? |_| "release file needs a parent directory: ${path.display()}"
	scratch = Env.create_temp_dir_in!(parent, ".macos-release-") ? |TempDirErr(cause)| cause.to_str()
	pending = scratch.join("pending")
	result = publish_file!(pending, path, text)
	match (result, scratch.delete_all!()) {
		(Ok({}), Ok({})) => Ok({})
		(Err(message), Ok({})) => Err(message)
		(Ok({}), Err(error)) => Err(path_error(error))
		(Err(message), Err(error)) => Err("${message}\n${path_error(error)}")
	}
}

publish_file! : Path, Path, Str => Try({}, Str)
publish_file! = |pending, path, text| {
	pending.write_utf8!(text) ? path_error
	Path.rename!(pending, path).map_err(path_error)
}

path_error = |PathErr(cause, path)| "${path.display()}: ${cause.to_str()}"

## Only the established dependency release spelling and a full main SHA pass.
expect {
	commit = Str.repeat("a", 40)
	{
		valid: source_identity(commit, "deps-macos-interfaces-0.14.1-RC2"),
		short: source_identity("abc", "deps-macos-interfaces-1"),
		empty: source_identity(commit, "deps-macos-interfaces-"),
		wrong_initial: source_identity(commit, "deps-macos-interfaces-a"),
		wrong_character: source_identity(commit, "deps-macos-interfaces-1/path"),
	} == { valid: True, short: False, empty: False, wrong_initial: False, wrong_character: False }
}
