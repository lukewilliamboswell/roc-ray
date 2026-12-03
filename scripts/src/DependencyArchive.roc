## Check the manifest and regular members in an authenticated dependency archive.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	}

import DependencyCache
import DependencyManifest
import DependencyTar

DependencyArchive := [].{
	Checked := { bytes : List(U8), members : Dict(Str, MemberLocation), manifest_text : Str }

	## Validate the manifest identity, inventory, sizes, and per-file digests.
	## The caller supplies the archive bytes already checked against its lock.
	verify_contents! : List(U8), DependencyManifest.Locked => Try(Checked, Str)
	verify_contents! = |bytes, entry| {
		members = DependencyTar.inventory(bytes) ? describe_archive_error
		manifest_location = match members.get("dependency.json") {
			Ok(member) if member.size <= 1048576 => member
			_ => return Err("missing or oversized dependency manifest")
		}
		manifest_text = Str.from_utf8(member_bytes(bytes, manifest_location)) ? |_| "invalid dependency manifest"
		inventory = DependencyManifest.read_manifest(manifest_text, entry, members)?
		for (name, file) in inventory.to_list() {
			member = members.get(name) ? |_| "dependency file inventory differs from archive"
			digest = DependencyCache.sha256!(member_bytes(bytes, member))?
			if digest != file.sha256 {
				return Err("dependency file digest mismatch")
			}
		}
		Ok(Checked.{ bytes, members, manifest_text })
	}

	## The exact UTF-8 content of the verified dependency.json member.
	manifest : Checked -> Str
	manifest = |archive| archive.manifest_text

	## Every regular member name, including dependency.json.
	names : Checked -> List(Str)
	names = |archive| archive.members.to_list().map(|(name, _)| name)

	## Read output files from the same bytes used for the digest checks.
	files : Checked -> List((Str, List(U8)))
	files = |archive|
		archive.members.to_list().map(|(name, location)| (name, member_bytes(archive.bytes, location)))
}

MemberLocation : { offset : U64, size : U64 }

member_bytes : List(U8), MemberLocation -> List(U8)
member_bytes = |bytes, { offset, size }| bytes.drop_first(offset).take_first(size)

describe_archive_error : DependencyTar.ArchiveError -> Str
describe_archive_error = |error|
	match error {
		UnsafeMember => "unsafe or duplicate dependency archive member"
		InvalidHeader => "invalid dependency archive header"
		ExtractionLimits => "dependency archive exceeds extraction limits"
	}
