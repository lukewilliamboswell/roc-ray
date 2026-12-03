## Read and report the API site checks for the generator and report command.
package
	[]
	{
		cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	}

import cli.Path
import ApiDocsContracts
import ApiDocsEntities
import ApiDocsProse
import ApiDocsTopology
import ApiDocsVisibility

ApiDocsReport := [].{
	Report : {
		modules : List(Str),
		receivers : List(Str),
		links : List(Str),
		phase_sentences : List(Str),
		prose : List(Str),
		visibility : List(Str),
	}

	Failure : [Failed(Str)]

	report! : Path => Try(Report, Failure)
	report! = |root| {
		platform_source = read!(Path.utf8("platform/main.roc"))?
		declared = ApiDocsTopology.exposed_modules(platform_source) ? |_| Failed("could not find an exposes list in platform/main.roc")
		index_path = root.join("index.html")
		index_present = file_present!(index_path)?
		index = if (index_present) read!(index_path)? else ""
		pages = pages!(root)?
		for name in ApiDocsContracts.receiver_modules {
			if !pages.any(|page| page.module_name == name) {
				return Err(Failed("could not read ${root.join(name).join("index.html").display()}: missing module page"))
			}
		}
		app_page = pages.find_first(|page| page.module_name == "App") ? |_| Failed("missing App module")
		ordered = pages.sort_with(|a, b| by_bytes(a.module_name.to_utf8(), b.module_name.to_utf8()))
		Ok({
			modules: ApiDocsTopology.modules({ label: "platform", index_present, declared, present: pages.map(|page| page.module_name) }),
			receivers: ApiDocsContracts.receivers(pages),
			links: link_problems!(root, ordered)?,
			phase_sentences: ApiDocsContracts.phase_sentences(ordered),
			prose: ApiDocsProse.check(ordered),
			visibility: ApiDocsVisibility.check({ app_page: app_page.source, platform_pages: pages.map(|page| page.source).prepend(index) }),
		})
	}

	problems : Report -> List(Str)
	problems = |report| report.modules.concat(report.receivers).concat(report.links).concat(report.phase_sentences).concat(report.prose).concat(report.visibility)

	success : Str -> Str
	success = |label| "Docs built and validated: ${label}\n  platform -> ${label}"

	failure : Str, List(Str) -> Str
	failure = |label, findings| {
		lines = findings.map(|problem| "  - ${problem}")
		Str.join_with(lines.prepend("Docs validation failed for ${label}:"), "\n")
	}
}

pages! : Path => Try(List(ApiDocsContracts.Page), ApiDocsReport.Failure)
pages! = |root| {
	entries = Path.list!(root) ? |PathErr(cause, _)| Failed("could not list ${root.display()}: ${cause.to_str()}")
	var $pages = []
	for path in entries {
		page = path.join("index.html")
		exists = file_present!(page)?
		if exists {
			name = path.filename() ? |_| Failed("could not read the directory name of ${path.display()}")
			source = read!(page)?
			$pages = $pages.append({ module_name: name.display(), source })
		}
	}
	Ok($pages)
}

link_problems! : Path, List(ApiDocsContracts.Page) => Try(List(Str), ApiDocsReport.Failure)
link_problems! = |root, pages| {
	decoder = ApiDocsEntities.decoder({})
	var $problems = []
	for page in pages {
		module_dir = root.join(page.module_name)
		base = Path.canonicalize!(module_dir) ? |PathErr(cause, _)| Failed("could not resolve ${module_dir.display()}: ${cause.to_str()}")
		for link in ApiDocsTopology.local_links(decoder, page.source) {
			target = resolve!(base, { components: link.target.split_on("/"), followed: [] })?
			if !file_present!(target)? and !file_present!(target.join("index.html"))? {
				$problems = $problems.append("${page.module_name}: broken link ${link.raw}")
			}
		}
	}
	Ok($problems)
}

# Match a non-strict POSIX realpath. A missing component can precede a parent
# step, and a symlink must be resolved before interpreting the next step.
resolve! : Path, { components : List(Str), followed : List(Path) } => Try(Path, ApiDocsReport.Failure)
resolve! = |base, { components, followed }| {
	var $current = base
	for component in components {
		match component {
			"" | "." => {}
			".." => {
				$current = $current.parent() ?? $current
			}
			_ => {
				child = $current.join(component)
				match Path.type!(child) {
					Ok(IsSymLink) if !followed.contains(child) => {
						link = Path.read_link!(child) ? |PathErr(cause, _)| Failed("could not read link ${child.display()}: ${cause.to_str()}")
						destination = link.display()
						next_base = if (destination.starts_with("/")) Path.utf8("/") else $current
						$current = resolve!(next_base, { components: destination.split_on("/"), followed: followed.append(child) })?
					}
					Ok(_) | Err(PathErr(NotFound, _)) | Err(PathErr(NotADirectory, _)) => {
						$current = child
					}
					Err(PathErr(Other(message), _)) if is_symlink_loop(message) => {
						$current = child
					}
					Err(PathErr(cause, _)) => return Err(Failed("could not inspect ${child.display()}: ${cause.to_str()}"))
				}
			}
		}
	}
	Ok($current)
}

file_present! : Path => Try(Bool, ApiDocsReport.Failure)
file_present! = |path|
	match Path.canonicalize!(path) {
		Ok(canonical) => Path.is_file!(canonical).map_err(|PathErr(cause, _)| Failed("could not inspect ${path.display()}: ${cause.to_str()}"))
		Err(PathErr(NotFound, _)) | Err(PathErr(NotADirectory, _)) => Ok(False)
		Err(PathErr(Other(message), _)) if is_symlink_loop(message) => Ok(False)
		Err(PathErr(cause, _)) => Err(Failed("could not inspect ${path.display()}: ${cause.to_str()}"))
	}

# basic-cli currently exposes POSIX ELOOP as an Other error. Like pathlib's
# non-strict resolution, leave the loop unresolved so a later .. can escape it.
is_symlink_loop : Str -> Bool
is_symlink_loop = |message| message.starts_with("Too many levels of symbolic links")

read! : Path => Try(Str, ApiDocsReport.Failure)
read! = |path|
	Path.read_utf8!(path).map_err(|PathErr(cause, _)| Failed("could not read ${path.display()}: ${cause.to_str()}"))

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |a, b|
	match (a, b) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([x, .. as xs], [y, .. as ys]) => if (x < y) Before else if (x > y) After else by_bytes(xs, ys)
	}
