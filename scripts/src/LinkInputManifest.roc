## Validate the reviewed linker-input lock and its archive inventories.
LinkInputManifest := [].{
	Source : { repository : Str, sha : Str, ref : Str, workflow : Str, input_fingerprint : Str }
	Asset : { asset : Str, sha256 : Str, size : U64 }
	Lock : { release : Str, manifest_sha256 : Str, source : Source, assets : Dict(Str, Asset) }
	FileRecord : { sha256 : Str, size : U64 }

	repository : Str
	repository = "lukewilliamboswell/roc-ray"

	workflow : Str
	workflow = "${repository}/.github/workflows/link-inputs.yml"

	kind : Str
	kind = "roc-ray-link-inputs"

	release_manifest_name : Str
	release_manifest_name = "build-input-release.json"

	profile_manifest_name : Str
	profile_manifest_name = "link-inputs.json"

	max_archive_bytes : U64
	max_archive_bytes = 268435456

	max_manifest_bytes : U64
	max_manifest_bytes = 1048576

	## Validate the full lock, including every asset and the producing workflow.
	read_lock : Str, List(Str) -> Try(Lock, Str)
	read_lock = |json, profiles| {
		unsupported = "unsupported linker-input lock"
		fields = parse_document(json, unsupported)?
		if !exact_fields(fields, ["schema_version", "kind", "repository", "release", "manifest", "source", "targets"])
			or number(fields, "schema_version") != Ok(1)
			or text(fields, "kind") != kind
			or text(fields, "repository") != repository
			{
				return Err(unsupported)
			}

		identity_error = "invalid linker-input release identity"
		release = text(fields, "release")
		prefix = "link-inputs-sha256-"
		manifest_sha256 = release.drop_prefix(prefix)
		manifest = object(fields, "manifest") ? |_| identity_error
		if !release.starts_with(prefix) or !lower_hex(manifest_sha256, 64)
			or !exact_fields(manifest, ["asset", "sha256"])
			or text(manifest, "asset") != release_manifest_name or text(manifest, "sha256") != manifest_sha256
			{
				return Err(identity_error)
			}
		source = read_source(fields, Published)?
		assets = read_assets(fields, "targets", profiles)?
		Ok({ release, manifest_sha256, source, assets })
	}

	## Read an unpublished candidate only for an explicitly selected installation.
	read_candidate : Str, Str, List(Str) -> Try(Lock, Str)
	read_candidate = |json, digest, profiles| {
		invalid = "unsupported linker-input candidate manifest"
		fields = parse_document(json, invalid)?
		if number(fields, "schema_version") != Ok(1) or text(fields, "kind") != kind {
			return Err(invalid)
		}
		source = read_source(fields, Candidate)?
		assets = read_assets(fields, "assets", profiles)?
		Ok({ release: "link-inputs-sha256-${digest}", manifest_sha256: digest, source, assets })
	}

	## Visit archive assets in the profile-name order used for attestations.
	ordered_assets : Lock -> List(Asset)
	ordered_assets = |lock|
		lock.assets.to_list().sort_with(|(left, _), (right, _)| by_name(left, right)).map(|(_, asset)| asset)

	## Check that the content-addressed release manifest agrees with the lock.
	check_release : Str, Lock -> Try({}, Str)
	check_release = |json, lock| {
		error = "release manifest differs from link-inputs.lock.json"
		fields = parse_document(json, error)?
		source = read_source(fields, Published) ? |_| error
		profiles = lock.assets.to_list().map(|(name, _)| name)
		assets = read_assets(fields, "assets", profiles) ? |_| error
		if source == lock.source and assets == lock.assets {
			Ok({})
		} else {
			Err(error)
		}
	}

	## Check a profile's embedded identity and exact allowlisted member records.
	read_profile : Str, { profile : Str, target : Str, fingerprint : Str }, Dict(Str, { offset : U64, size : U64 }), Set(Str) -> Try(Dict(Str, FileRecord), Str)
	read_profile = |json, expected, members, allowlist| {
		bad_identity = "archive manifest does not identify the locked ${expected.profile} profile"
		fields = parse_document(json, bad_identity)?
		if number(fields, "schema_version") != Ok(1) or text(fields, "kind") != kind
			or text(fields, "profile") != expected.profile or text(fields, "target") != expected.target
			or text(fields, "input_fingerprint") != expected.fingerprint
			{
				return Err(bad_identity)
			}
		bad_inventory = "archive manifest inventory differs from its members"
		files = object(fields, "files") ? |_| bad_inventory
		names = files.to_list().map(|(name, _)| name)
		if files.len() + 1 != members.len() or names.any(|name| name == profile_manifest_name or !members.contains(name)) {
			return Err(bad_inventory)
		}

		missing = List.from_iter(allowlist.iter()).keep_if(|name| !files.contains(name)).sort_with(by_name)
		undeclared = names.keep_if(|name| !allowlist.contains(name)).sort_with(by_name)
		if !missing.is_empty() or !undeclared.is_empty() {
			return Err("${expected.profile} archive does not match the platform header: missing ${show_names(missing)}, undeclared ${show_names(undeclared)}")
		}

		var $records = Dict.empty()
		for name in names.sort_with(by_name) {
			error = "invalid inventory record: ${name}"
			record = object(files, name) ? |_| error
			size = number(record, "size") ? |_| error
			member = members.get(name) ? |_| bad_inventory
			if size != member.size or !exact_fields(record, ["sha256", "size"]) {
				return Err(error)
			}
			$records = $records.insert(name, { size, sha256: text(record, "sha256") })
		}
		Ok($records)
	}

	## Display an archive path in a validation message.
	quote_name : Str -> Str
	quote_name = |name| "'${name.replace_each("\\", "\\\\").replace_each("'", "\\'")}'"
}

# The lock mixes dictionaries, strings and integers at each level. Preserve
# the field names so a typed decoder never silently accepts an unexpected key.
Document : Dict(Str, Field(Field(Field(Skipped))))

Field(item) := [Text(Str), Number(U64), Object(Dict(Str, item)), Other].{
	parser_for : _
	parser_for = |encoding| |state| {
		parse_text = Str.parser_for(encoding)
		parse_number = U64.parser_for(encoding)
		parse_dict = Dict.parser_for(encoding)
		match parse_text(state) {
			Ok({ value, rest }) => return Ok({ value: Text(value), rest })
			Err(_) => {}
		}
		match parse_number(state) {
			Ok({ value, rest }) => return Ok({ value: Number(value), rest })
			Err(_) => {}
		}
		match parse_dict(state) {
			Ok({ value, rest }) => return Ok({ value: Object(value), rest })
			Err(_) => {}
		}
		rest = encoding.skip_record_field(state)?
		Ok({ value: Other, rest })
	}
}

Skipped := [Skipped].{
	parser_for : _
	parser_for = |encoding| |state| {
		rest = encoding.skip_record_field(state)?
		Ok({ value: Skipped, rest })
	}
}

parse_document : Str, Str -> Try(Document, Str)
parse_document = |json, error| Json.parse(json).map_err(|_| error)

object : Dict(Str, Field(item)), Str -> Try(Dict(Str, item), [MissingObject])
object = |fields, name|
	match fields.get(name) {
		Ok(Object(value)) => Ok(value)
		_ => Err(MissingObject)
	}

number : Dict(Str, Field(item)), Str -> Try(U64, [MissingNumber])
number = |fields, name|
	match fields.get(name) {
		Ok(Number(value)) => Ok(value)
		_ => Err(MissingNumber)
	}

text : Dict(Str, Field(item)), Str -> Str
text = |fields, name|
	match fields.get(name) {
		Ok(Text(value)) => value
		_ => ""
	}

exact_fields : Dict(Str, item), List(Str) -> Bool
exact_fields = |fields, expected| fields.len() == expected.len() and expected.all(|name| fields.contains(name))

source_ref_valid : Str, [Published, Candidate] -> Bool
source_ref_valid = |ref, mode|
	if ref.starts_with("refs/heads/") {
		!ref.drop_prefix("refs/heads/").is_empty()
	} else {
		match (mode, ref.split_on("/")) {
			(Candidate, ["refs", "pull", pull_request, "merge"]) =>
				!pull_request.is_empty() and !pull_request.starts_with("0") and pull_request.to_utf8().all(|byte| byte >= 48 and byte <= 57)
			_ => False
		}
	}

read_source : Document, [Published, Candidate] -> Try(LinkInputManifest.Source, Str)
read_source = |fields, mode| {
	error = "invalid linker-input source identity"
	source = object(fields, "source") ? |_| error
	sha = text(source, "sha")
	ref = text(source, "ref")
	input_fingerprint = text(source, "input_fingerprint")
	repository = text(source, "repository")
	workflow = text(source, "workflow")
	if !exact_fields(source, ["repository", "sha", "ref", "workflow", "input_fingerprint"])
		or repository != LinkInputManifest.repository or workflow != LinkInputManifest.workflow
		or !lower_hex(sha, 40) or !lower_hex(input_fingerprint, 64) or !source_ref_valid(ref, mode)
		{
			return Err(error)
		}
	Ok({ repository, sha, ref, workflow, input_fingerprint })
}

read_assets : Document, Str, List(Str) -> Try(Dict(Str, LinkInputManifest.Asset), Str)
read_assets = |fields, name, profiles| {
	identity_error = "linker-input lock must select every profile exactly once"
	records = object(fields, name) ? |_| identity_error
	if !exact_fields(records, profiles) {
		return Err(identity_error)
	}

	var $assets = Dict.empty()
	for profile in profiles {
		error = "invalid linker-input record for ${profile}"
		record = object(records, profile) ? |_| error
		asset = text(record, "asset")
		sha256 = text(record, "sha256")
		size = number(record, "size") ? |_| error
		if !exact_fields(record, ["asset", "sha256", "size"]) or asset != "link-inputs-${profile}.tar"
			or !lower_hex(sha256, 64) or size == 0 or size > LinkInputManifest.max_archive_bytes
			{
				return Err(error)
			}
		$assets = $assets.insert(profile, { asset, sha256, size })
	}
	Ok($assets)
}

lower_hex : Str, U64 -> Bool
lower_hex = |value, count| {
	bytes = value.to_utf8()
	bytes.len() == count and bytes.all(|byte| (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))
}

show_names : List(Str) -> Str
show_names = |names| "[${Str.join_with(names.map(LinkInputManifest.quote_name), ", ")}]"

by_name : Str, Str -> [Before, Same, After]
by_name = |left, right| by_bytes(left.to_utf8(), right.to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([a, .. as rest_l], [b, .. as rest_r]) => if (a < b) Before else if (a > b) After else by_bytes(rest_l, rest_r)
	}

## A complete embedded manifest still cannot add files outside the profile allowlist.
expect {
	json = "{\"schema_version\":1,\"kind\":\"roc-ray-link-inputs\",\"profile\":\"x64mac\",\"target\":\"x64mac\",\"input_fingerprint\":\"fingerprint\",\"files\":{\"targets/x64mac/extra.a\":{\"size\":1,\"sha256\":\"abc\"}}}"
	members = Dict.from_list([("link-inputs.json", { offset: 512, size: 201 }), ("targets/x64mac/extra.a", { offset: 1536, size: 1 })])
	expected = { profile: "x64mac", target: "x64mac", fingerprint: "fingerprint" }
	LinkInputManifest.read_profile(json, expected, members, Set.empty().insert("targets/x64mac/libvpx.a"))
		== Err("x64mac archive does not match the platform header: missing ['targets/x64mac/libvpx.a'], undeclared ['targets/x64mac/extra.a']")
}

## The linker lock admits exactly 256 MiB and rejects one byte above it.
expect {
	fields = |size| Dict.from_list([
		(
			"targets",
			Object(
				Dict.from_list([
					(
						"x64mac",
						Object(
							Dict.from_list([
								("asset", Text("link-inputs-x64mac.tar")),
								("sha256", Text(Str.repeat("a", 64))),
								("size", Number(size)),
							]),
						),
					),
				]),
			),
		),
	])
	byte_limit = 268435456.U64
	at_limit = read_assets(fields(byte_limit), "targets", ["x64mac"])?
	asset = at_limit.get("x64mac")?
	asset.size == byte_limit and read_assets(fields(byte_limit + 1), "targets", ["x64mac"]) == Err("invalid linker-input record for x64mac")
}

## The GitHub test merge ref belongs only to unpublished PR validation.
expect {
	source_ref_valid("refs/heads/local", Published)
		and source_ref_valid("refs/heads/local", Candidate)
		and source_ref_valid("refs/pull/296/merge", Candidate)
		and !source_ref_valid("refs/pull/296/merge", Published)
		and !source_ref_valid("refs/pull/296/head", Candidate)
		and !source_ref_valid("refs/pull/0296/merge", Candidate)
		and !source_ref_valid("refs/pull/29z6/merge", Candidate)
		and !source_ref_valid("refs/heads/", Candidate)
}
