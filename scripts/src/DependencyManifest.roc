## Parse a reviewed dependency lock and match the embedded inventory against
## the regular archive members. Archive and member bytes are hashed by the caller.
DependencyManifest := [].{
	Locked : { name : Str, target : Str, size : U64, sha256 : Str }
	Release : { identity : Str, locked : Locked, repository : Str, release : Str, asset : Str, signer_workflow : Str, source_sha : Str, source_ref : Str }
	FileRecord : { size : U64, sha256 : Str }

	## Select one dependency only after validating every entry in the lock.
	read_lock : Str, Str -> Try(Locked, Str)
	read_lock = |text, identity| read_release(text, identity).map_ok(|entry| entry.locked)

	## Select the reviewed download and provenance record for one dependency.
	read_release : Str, Str -> Try(Release, Str)
	read_release = |text, identity| {
		entries = read_entries(text)?
		entries.find_first(|candidate| candidate.identity == identity).map_err(|_| "dependency artifact is absent from the lock")
	}

	## Validate the whole lock before any archive is fetched or attested.
	read_entries : Str -> Try(List(Release), Str)
	read_entries = |text| {
		decoded : Try(Dict(Str, LockField), _)
		decoded = Json.parse(text)
		fields = decoded ? |_| "unsupported dependency lock"
		match fields.get("schema_version") {
			Ok(Version(1)) if fields.len() == 2 => {}
			_ => return Err("unsupported dependency lock")
		}
		artifacts = match fields.get("artifacts") {
			Ok(Artifacts(entries)) if !entries.is_empty() => entries
			_ => return Err("dependency lock must contain artifacts")
		}
		var $releases = []
		for (key, entry_fields) in artifacts.to_list() {
			entry = validate_entry(key, entry_fields)?
			$releases = $releases.append(entry)
		}
		Ok($releases)
	}

	## The embedded manifest may include producer metadata in addition to the
	## identity and inventory. Every file record has exactly a size and digest.
	read_manifest : Str, Locked, Dict(Str, { offset : U64, size : U64 }) -> Try(Dict(Str, FileRecord), Str)
	read_manifest = |text, entry, members| {
		decoded : Try(
			{
				schema_version : U64,
				name : Str,
				target : Str,
				files : Try(Dict(Str, Dict(Str, Field)), [Missing]),
			},
			_,
		)
		decoded = Json.parse(text)
		manifest = decoded ? |_| "invalid dependency manifest"
		if manifest.schema_version != 1 or manifest.name != entry.name or manifest.target != entry.target {
			return Err("dependency manifest identity mismatch")
		}
		files = manifest.files ? |_| "dependency file inventory differs from archive"
		if files.len() + 1 != members.len() or files.to_list().any(|(name, _)| name == "dependency.json" or !members.contains(name)) {
			return Err("dependency file inventory differs from archive")
		}

		prefix = Str.join_with(["targets", entry.target, ""], "/")
		var $records = Dict.empty()
		for (name, record) in files.to_list() {
			member = members.get(name) ? |_| "dependency file inventory differs from archive"
			invalid = "invalid dependency file record"
			size = number(record, "size", invalid)?
			sha256 = string(record, "sha256", invalid)?
			if !name.starts_with(prefix) or record.len() != 2 or size != member.size or !valid_sha256(sha256) {
				return Err(invalid)
			}
			$records = $records.insert(name, { size, sha256 })
		}
		Ok($records)
	}

	## A SHA-256 digest in the canonical form used by the lock and cache path.
	valid_sha256 : Str -> Bool
	valid_sha256 = |text| is_hex(text, 64)

	## The maximum archive length allowed by the lock.
	max_archive_bytes : U64
	max_archive_bytes = 67108864
}

LockField := [Version(U64), Artifacts(Dict(Str, Dict(Str, Field)))].{
	parser_for : _
	parser_for = |encoding| |input| {
		parse_version = U64.parser_for(encoding)
		match parse_version(input) {
			Ok({ value, rest }) => Ok({ value: Version(value), rest })
			Err(_) => {
				parse_artifacts = Dict.parser_for(encoding)
				parsed = parse_artifacts(input)?
				Ok({ value: Artifacts(parsed.value), rest: parsed.rest })
			}
		}
	}
}

Field := [Text(Str), Number(U64), Boolean].{
	parser_for : _
	parser_for = |encoding| |input| {
		parse_text = Str.parser_for(encoding)
		match parse_text(input) {
			Ok({ value, rest }) => Ok({ value: Text(value), rest })
			Err(_) => {
				parse_number = U64.parser_for(encoding)
				match parse_number(input) {
					Ok({ value, rest }) => Ok({ value: Number(value), rest })
					Err(_) => {
						parse_bool = Bool.parser_for(encoding)
						parsed = parse_bool(input)?
						Ok({ value: Boolean, rest: parsed.rest })
					}
				}
			}
		}
	}
}

validate_entry : Str, Dict(Str, Field) -> Try(DependencyManifest.Release, Str)
validate_entry = |identity, fields| {
	invalid = "invalid dependency lock entry"
	required = ["name", "target", "repository", "release", "asset", "sha256", "size", "source_sha", "source_ref", "signer_workflow", "input_fingerprint"]
	if !is_identifier(identity) or fields.len() != required.len() or !required.all(|key| fields.contains(key)) {
		return Err(invalid)
	}
	for field in ["name", "target", "release", "asset"] {
		error = Str.concat("invalid dependency ", field)
		value = string(fields, field, error)?
		if !is_identifier(value) {
			return Err(error)
		}
	}
	name = string(fields, "name", invalid)?
	target = string(fields, "target", invalid)?
	release = string(fields, "release", invalid)?
	asset = string(fields, "asset", invalid)?
	repository = string(fields, "repository", "invalid dependency repository")?
	match repository.split_on("/") {
		[owner, project] if repository_segment(owner) and repository_segment(project) => {}
		_ => return Err("invalid dependency repository")
	}
	digest_error = "invalid dependency digest"
	sha256 = string(fields, "sha256", digest_error)?
	fingerprint = string(fields, "input_fingerprint", digest_error)?
	if !DependencyManifest.valid_sha256(sha256) or !DependencyManifest.valid_sha256(fingerprint) {
		return Err(digest_error)
	}
	source_error = "invalid dependency source commit"
	source_sha = string(fields, "source_sha", source_error)?
	if !is_hex(source_sha, 40) {
		return Err(source_error)
	}
	size_error = "invalid dependency archive size"
	size = number(fields, "size", size_error)?
	if size == 0 or size > DependencyManifest.max_archive_bytes {
		return Err(size_error)
	}
	ref_error = "dependency provenance must identify trusted main"
	source_ref = string(fields, "source_ref", ref_error)?
	if source_ref != "refs/heads/main" {
		return Err(ref_error)
	}
	workflow_error = "invalid dependency signer workflow"
	workflow = string(fields, "signer_workflow", workflow_error)?
	if !workflow.starts_with(Str.concat(repository, "/.github/workflows/")) {
		return Err(workflow_error)
	}
	Ok({ identity, locked: { name, target, sha256, size }, repository, release, asset, signer_workflow: workflow, source_sha, source_ref })
}

string : Dict(Str, Field), Str, Str -> Try(Str, Str)
string = |fields, key, error|
	match fields.get(key) {
		Ok(Text(text)) => Ok(text)
		_ => Err(error)
	}

number : Dict(Str, Field), Str, Str -> Try(U64, Str)
number = |fields, key, error|
	match fields.get(key) {
		Ok(Number(value)) => Ok(value)
		_ => Err(error)
	}

is_identifier : Str -> Bool
is_identifier = |text|
	match text.to_utf8() {
		[head, ..] => alphanumeric(head) and repository_segment(text)
		[] => False
	}

repository_segment : Str -> Bool
repository_segment = |text|
	!text.is_empty() and text != "." and text != ".." and text.to_utf8().all(|byte| alphanumeric(byte) or byte == '.' or byte == '-' or byte == '_')

alphanumeric : U8 -> Bool
alphanumeric = |byte| (byte >= 'A' and byte <= 'Z') or (byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9')

is_hex : Str, U64 -> Bool
is_hex = |text, count| {
	bytes = text.to_utf8()
	bytes.len() == count and bytes.all(|byte| (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))
}

## An archive file inventory must exclude the manifest itself.
expect {
	entry = { name: "tests", target: "fixture", size: 10240, sha256: "" }
	record = Dict.empty().insert("dependency.json", { offset: 512, size: 300 })
	result = DependencyManifest.read_manifest("{\"schema_version\":1,\"name\":\"tests\",\"target\":\"fixture\",\"files\":{\"dependency.json\":{\"size\":300,\"sha256\":\"\"}}}", entry, record)
	match result {
		Err("dependency file inventory differs from archive") => True
		_ => False
	}
}

## Even a sole reviewed target may not have additional lock fields.
expect DependencyManifest.read_lock("{\"schema_version\":1,\"artifacts\":{},\"unexpected\":1}", "fixture")
	== Err("unsupported dependency lock")

## A manifest file record rejects a valid digest and size alongside extra fields.
expect {
	name = "targets/fixture/archive.a"
	entry = { name: "tests", target: "fixture", size: 10240, sha256: "" }
	members = Dict.empty().insert("dependency.json", { offset: 512, size: 300 }).insert(name, { offset: 1536, size: 1 })
	text = Json.to_str({
		schema_version: 1.U64,
		name: entry.name,
		target: entry.target,
		files: Dict.empty().insert(name, { size: 1.U64, sha256: Str.repeat("a", 64), extra: "unreviewed" }),
	})
	match DependencyManifest.read_manifest(text, entry, members) {
		Err("invalid dependency file record") => True
		_ => False
	}
}

## A repository locator cannot normalize away either of its path segments.
expect [".", "..", "owner", "roc-ray"].map(repository_segment) == [False, False, True, True]
