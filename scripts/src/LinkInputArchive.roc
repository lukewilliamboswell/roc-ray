## Admit locked release assets and profile archives from their exact bytes.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	}

import cli.Path
import DependencyCache
import DependencyTar
import LinkInputManifest
import LinkInputSource

LinkInputArchive := [].{
	Checked := { bytes : List(U8), members : DependencyTar.Inventory, inventory : Set(Str) }

	## A lock is usable only while its producer inputs match the checkout.
	check_fingerprint : LinkInputManifest.Lock, Str -> Try({}, Str)
	check_fingerprint = |lock, current| {
		if current == lock.source.input_fingerprint {
			Ok({})
		} else {
			Err("link-inputs.lock.json is stale: the linker-input recipes or vendored inputs changed since its release was produced. Publish a new release from this branch (dependencies/link-inputs/README.md); an ordinary build never rebuilds linker inputs.")
		}
	}

	## Verify the release manifest digest and its exact source and asset records.
	verify_release! : Path, LinkInputManifest.Lock => Try({}, Str)
	verify_release! = |path, lock| {
		asset = LinkInputManifest.release_manifest_name
		invalid = "${asset} differs from its locked size or SHA-256"
		if path.is_file!() != Ok(True) {
			return Err(invalid)
		}
		size = path.size_in_bytes!() ? |_| invalid
		if size == 0 or size > LinkInputManifest.max_manifest_bytes {
			return Err(invalid)
		}
		bytes = read_asset!(path, asset, { size, sha256: lock.manifest_sha256 })?
		json = Str.from_utf8(bytes) ? |_| "invalid linker-input release manifest"
		LinkInputManifest.check_release(json, lock)
	}

	## Verify the archive and every member against the locked profile and the header.
	## The lock's producer fingerprint must have been checked before admission.
	verify_profile! : Path, Path, LinkInputSource.Profile, LinkInputManifest.Lock => Try(Checked, Str)
	verify_profile! = |root, path, profile, lock| {
		name = LinkInputSource.profile_name(profile)
		asset = lock.assets.get(name) ? |_| "linker-input lock must select every profile exactly once"
		bytes = read_asset!(path, asset.asset, { size: asset.size, sha256: asset.sha256 })?
		admit_profile!(root, bytes, profile, lock.source.input_fingerprint)
	}

	## Inspect each admitted payload, excluding the embedded transport manifest.
	files : Checked -> List((Str, List(U8)))
	files = |archive|
		archive.members.to_list()
			.keep_if(|(name, _)| archive.inventory.contains(name))
			.map(|(name, member)| (name, member_bytes(archive.bytes, member)))

	member_count : Checked -> U64
	member_count = |archive| archive.inventory.len()
}

admit_profile! : Path, List(U8), LinkInputSource.Profile, Str => Try(LinkInputArchive.Checked, Str)
admit_profile! = |root, bytes, profile, fingerprint| {
	limits = { max_members: 256, max_bytes: LinkInputManifest.max_archive_bytes }
	members = DependencyTar.inventory_with_limits(bytes, limits) ? describe_archive_error
	manifest = match members.get(LinkInputManifest.profile_manifest_name) {
		Ok(member) if member.size <= LinkInputManifest.max_manifest_bytes => member
		_ => return Err("linker-input archive has no manifest")
	}
	name = LinkInputSource.profile_name(profile)
	target = LinkInputSource.target(profile)
	expected = { profile: name, target, fingerprint }
	json = Str.from_utf8(member_bytes(bytes, manifest)) ? |_| "archive manifest does not identify the locked ${name} profile"
	allowlist = LinkInputSource.inventory!(root, profile)?
	inventory = LinkInputManifest.read_profile(json, expected, members, allowlist)?
	for (file, record) in inventory.to_list() {
		member = members.get(file) ? |_| "archive manifest inventory differs from its members"
		digest = DependencyCache.sha256!(member_bytes(bytes, member))?
		if digest != record.sha256 {
			filename = file.split_on("/").last() ?? file
			return Err("${filename} differs from its locked size or SHA-256")
		}
	}
	Ok(LinkInputArchive.Checked.{ bytes, members, inventory: allowlist })
}

read_asset! : Path, Str, { size : U64, sha256 : Str } => Try(List(U8), Str)
read_asset! = |path, asset, locked| {
	result = DependencyCache.read_sized_verified!(path, locked)
	match result {
		Err("dependency archive differs from locked digest or size") => {
			name = path.filename().map_ok(Path.display) ?? asset
			Err("${name} differs from its locked size or SHA-256")
		}
		_ => result
	}
}

member_bytes : List(U8), DependencyTar.MemberLocation -> List(U8)
member_bytes = |bytes, member| bytes.drop_first(member.offset).take_first(member.size)

describe_archive_error : DependencyTar.AdmissionError -> Str
describe_archive_error = |error|
	match error {
		UnsafePath(name) => "unsafe or duplicate archive member: ${LinkInputManifest.quote_name(name)}"
		InvalidHeader => "invalid linker-input USTAR header"
		ExtractionLimits => "linker-input archive exceeds extraction limits"
	}
