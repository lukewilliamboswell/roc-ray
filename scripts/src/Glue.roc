## Build the check or update plan before performing any filesystem changes.
Glue := [].{
	Options : { action : [Check, Update], glue_source : [NightlyRelease, Checkout(Str)] }

	Invocation : { options : Options, mode : [Execute, DryRun] }

	Revision : [Commit(Str), CheckoutHead]

	Step : [
		Announce(Str),
		FetchNightly({ tag : Str, asset : Str }),
		ArchiveCheckout({ repo : Str, revision : Revision }),
		Generate,
		Format,
		Compare(Str),
		Replace,
	]

	committed : Str
	committed = "src/roc_platform_abi.zig"

	generated_path : Str -> Str
	generated_path = |work| "${work}/generated/roc_platform_abi.zig"

	parse : List(Str) -> Try(Invocation, [BadArguments])
	parse = |args| parse_flags(args, { options: { action: Check, glue_source: NightlyRelease }, mode: Execute })

	## A nightly's archive is associated with the compiler's embedded commit.
	## A release or source build can use a checkout supplied by the caller.
	plan : Options, Str -> Try(List(Step), [NightlySourceRequired(Str), InvalidNightlyVersion(Str)])
	plan = |options, version| {
		source = match options.glue_source {
			NightlyRelease => {
				{ tag, .. } = nightly(version) ? |_| NightlySourceRequired(version)
				FetchNightly({ tag, asset: source_asset(tag) })
			}
			Checkout(repo) => {
				revision = match nightly(version) {
					Ok({ commit, .. }) => Commit(commit)
					Err(NotANightly) =>
						if version_words(version).any(|word| word.starts_with("nightly-")) {
							return Err(InvalidNightlyVersion(version))
						} else {
							CheckoutHead
						}
				}
				ArchiveCheckout({ repo, revision })
			}
		}
		finish = match options.action {
			Check => Compare(version)
			Update => Replace
		}
		Ok([
			Announce("Compiler under test: ${version} (roc)"),
			source,
			Generate,
			Format,
			finish,
		])
	}

	describe_step : Step -> Str
	describe_step = |step| {
		work = "<temp>"
		generated = generated_path(work)
		match step {
			Announce(message) => message
			FetchNightly({ tag, asset }) => "Fetch and verify ${asset} from roc-lang/nightlies ${tag}, then extract src/glue into ${work}"
			ArchiveCheckout({ repo, revision }) => "Archive src/glue from ${repo} at ${revision_ref(revision)} into ${work}"
			Generate => "Generate ${generated} with roc glue using ${work}/src/glue/src/ZigGlue.roc"
			Format => "Format ${generated}"
			Compare(_) => "Compare ${generated} with ${committed}"
			Replace => "Replace ${committed} with ${generated}"
		}
	}

	revision_ref : Revision -> Str
	revision_ref = |revision|
		match revision {
			Commit(commit) => commit
			CheckoutHead => "HEAD"
		}

	## Read the release tag and source commit from the compiler version.
	nightly : Str -> Try({ tag : Str, commit : Str }, [NotANightly])
	nightly = |version_output| {
		match version_words(version_output).keep_oks(parse_nightly).first() {
			Ok(nightly_version) => Ok(nightly_version)
			Err(_) => Err(NotANightly)
		}
	}

	## The source archive a nightly release attaches. Its only top-level
	## directory has the same name without the extension.
	source_asset : Str -> Str
	source_asset = |tag| "roc_nightly-source-${tag.drop_prefix("nightly-")}.tar.gz"

	## GitHub writes the release digest as sha256:<lowercase hexadecimal>.
	sha256_of_digest : Str -> Try(Str, [NotSha256])
	sha256_of_digest = |digest| {
		text = digest.trim()
		hex = text.drop_prefix("sha256:")
		if (text.starts_with("sha256:") and is_sha256(hex)) Ok(hex) else Err(NotSha256)
	}

	## The first field of a sha256sum line is the lowercase hexadecimal digest.
	sha256_of_sum : Str -> Try(Str, [NotSha256])
	sha256_of_sum = |line|
		match Str.split_first(line.trim(), " ") {
			Ok({ before, .. }) if is_sha256(before) => Ok(before)
			_ => Err(NotSha256)
		}
}

parse_flags : List(Str), Glue.Invocation -> Try(Glue.Invocation, [BadArguments])
parse_flags = |args, invocation|
	match args {
		[] => Ok(invocation)
		["--", .. as rest] => parse_flags(rest, invocation)
		["--update", .. as rest] => parse_flags(rest, { ..invocation, options: { ..invocation.options, action: Update } })
		["--dry-run", .. as rest] => parse_flags(rest, { ..invocation, mode: DryRun })
		["--roc-repo", repo, .. as rest] if !repo.is_empty() and !repo.starts_with("--") =>
			parse_flags(rest, { ..invocation, options: { ..invocation.options, glue_source: Checkout(repo) } })
		_ => Err(BadArguments)
	}

version_words : Str -> List(Str)
version_words = |version| version.split_on("\n").join_map(|line| line.split_on(" ")).map(Str.trim)

parse_nightly : Str -> Try({ tag : Str, commit : Str }, [NotANightly])
parse_nightly = |tag|
	match tag.split_on("-") {
		["nightly", year, month, day, commit]
		if is_date_part(year, 4) and is_date_part(month, 2) and is_date_part(day, 2)
			and !commit.is_empty() and commit.to_utf8().all(is_hex_digit) => Ok({ tag, commit })
		_ => Err(NotANightly)
	}

is_date_part : Str, U64 -> Bool
is_date_part = |text, width| text.count_utf8_bytes() == width and text.to_utf8().all(|byte| byte >= '0' and byte <= '9')

is_sha256 : Str -> Bool
is_sha256 = |text| text.count_utf8_bytes() == 64 and text.to_utf8().all(is_hex_digit)

is_hex_digit : U8 -> Bool
is_hex_digit = |byte| (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f')

## A nightly version supplies both the artifact tag and its Git commit.
expect Glue.nightly("Roc compiler version nightly-2026-10-09-258ab27\n") == Ok({ tag: "nightly-2026-10-09-258ab27", commit: "258ab27" })

## A debug compiler does not name a published nightly.
expect Glue.nightly("Roc compiler version debug-b759efd1") == Err(NotANightly)

## A malformed nightly tag has no source revision.
expect Glue.nightly("nightly-build") == Err(NotANightly)

## A nightly tag requires a nonempty commit.
expect Glue.nightly("Roc compiler version nightly-2026-10-09-") == Err(NotANightly)

## An empty version cannot name an archive.
expect Glue.nightly("") == Err(NotANightly)

## The archive name includes the date and commit.
expect Glue.source_asset("nightly-2026-10-09-258ab27") == "roc_nightly-source-2026-10-09-258ab27.tar.gz"

checksum : Str
checksum = "a3407158152293bd1bf7183655374502d8da5f06192aa930ed8d240a979d2679"

## A release digest supplies exactly the lowercase hexadecimal sum.
expect Glue.sha256_of_digest("sha256:${checksum}\n") == Ok(checksum)

## A digest for another algorithm cannot verify the archive.
expect Glue.sha256_of_digest("sha512:a3") == Err(NotSha256)

## A missing digest cannot verify the archive.
expect Glue.sha256_of_digest("") == Err(NotSha256)

## The generated checksum line is parsed before comparing it to release metadata.
expect Glue.sha256_of_sum("${checksum}  file.tar.gz\n") == Ok(checksum)

## A failed checksum tool that emits no digest is not treated as a mismatch.
expect Glue.sha256_of_sum("") == Err(NotSha256)

## The default checks the released nightly archive without updating the ABI.
expect Glue.parse([]) == Ok({ options: { action: Check, glue_source: NightlyRelease }, mode: Execute })

## A dry run can preview an update using the named checkout.
expect Glue.parse(["--", "--update", "--roc-repo", "../roc", "--dry-run"])
	== Ok({ options: { action: Update, glue_source: Checkout("../roc") }, mode: DryRun })

## A missing checkout path after --roc-repo is invalid.
expect Glue.parse(["--roc-repo"]) == Err(BadArguments)

## A flag cannot be used as a checkout path.
expect Glue.parse(["--roc-repo", "--update"]) == Err(BadArguments)

## An unknown flag is rejected.
expect Glue.parse(["--unknown"]) == Err(BadArguments)

## A published nightly check fetches the archive before comparing the generated ABI.
expect {
	version = "Roc compiler version nightly-2026-10-09-258ab27"
	steps = Glue.plan({ action: Check, glue_source: NightlyRelease }, version)?
	steps == [
		Announce("Compiler under test: ${version} (roc)"),
		FetchNightly({ tag: "nightly-2026-10-09-258ab27", asset: "roc_nightly-source-2026-10-09-258ab27.tar.gz" }),
		Generate,
		Format,
		Compare(version),
	]
}

## A checkout update archives the compiler’s exact commit and finishes with a replacement.
expect {
	steps = Glue.plan(
		{ action: Update, glue_source: Checkout("../roc") },
		"Roc compiler version nightly-2026-10-09-258ab27",
	)?
	{ source: steps.get(1), final: steps.last() }
		== { source: Ok(ArchiveCheckout({ repo: "../roc", revision: Commit("258ab27") })), final: Ok(Replace) }
}

## A release compiler can deliberately name the head of a checkout.
expect {
	steps = Glue.plan({ action: Check, glue_source: Checkout("../roc") }, "Roc compiler version 0.1.0")?
	steps.get(1) == Ok(ArchiveCheckout({ repo: "../roc", revision: CheckoutHead }))
}

## A numbered release needs a checkout when the caller has not supplied one.
expect Glue.plan({ action: Check, glue_source: NightlyRelease }, "Roc compiler version 0.1.0")
	== Err(NightlySourceRequired("Roc compiler version 0.1.0"))

## A malformed nightly never selects the checkout's HEAD.
expect Glue.plan({ action: Check, glue_source: Checkout("../roc") }, "Roc compiler version nightly-2026-10-09-")
	== Err(InvalidNightlyVersion("Roc compiler version nightly-2026-10-09-"))
