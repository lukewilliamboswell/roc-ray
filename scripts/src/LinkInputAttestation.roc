## Verify GitHub build provenance for the content-addressed linker release.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
		http: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
	}

import cli.Path
import LinkInputArchive
import LinkInputFetch
import LinkInputInstall
import LinkInputManifest
import Run

LinkInputAttestation := [].{

	## Check the complete local subject set before asking GitHub for provenance.
	verify! : { root : Path, lock : Path, cache : Path } => Try({}, Str)
	verify! = |{ root, lock: lock_path, cache: directory }| {
		cache = directory.absolute!() ? |PathErr(cause, _)| "${directory.display()}: ${cause.to_str()}"
		lock = LinkInputInstall.read_lock!(root, lock_path)?
		manifest = LinkInputFetch.manifest!(cache, lock)?
		LinkInputArchive.verify_release!(manifest, lock)?
		var $subjects = [manifest]
		for asset in LinkInputManifest.ordered_assets(lock) {
			path = LinkInputFetch.archive!(cache, lock, asset)?
			$subjects = $subjects.append(path)
		}
		for path in $subjects {
			subject = path.to_str() ? |_| "linker-input attestation subject path is not UTF-8"
			command = { program: "gh", args: arguments(subject, lock.source) }
			Run.succeed!(command) ? Run.describe
		}
		Ok({})
	}
}

arguments : Str, LinkInputManifest.Source -> List(Str)
arguments = |subject, source| [
	"attestation",
	"verify",
	subject,
	"--repo",
	source.repository,
	"--signer-workflow",
	source.workflow,
	"--source-digest",
	source.sha,
	"--source-ref",
	source.ref,
]

## Every attestation command binds the archived file to its locked provenance.
expect arguments(
	"archive.tar",
	{
		repository: "owner/source",
		workflow: "owner/source/.github/workflows/build.yml",
		sha: "locked-source",
		ref: "refs/heads/main",
		input_fingerprint: "fingerprint",
	},
) == [
	"attestation",
	"verify",
	"archive.tar",
	"--repo",
	"owner/source",
	"--signer-workflow",
	"owner/source/.github/workflows/build.yml",
	"--source-digest",
	"locked-source",
	"--source-ref",
	"refs/heads/main",
]
