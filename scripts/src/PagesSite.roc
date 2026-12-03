## The compatibility pages shipped with the assembled GitHub Pages site.
PagesSite := [].{
	manual_redirect : Str
	manual_redirect =
		Str.join_with(
			[
				"<!doctype html>",
				"<meta charset=\"utf-8\">",
				"<title>RocRay manual</title>",
				"<meta http-equiv=\"refresh\" content=\"0; url=../\">",
				"<link rel=\"canonical\" href=\"../\">",
				"<p>The manual has moved to <a href=\"../\">the site's front page</a>.</p>",
				"",
			],
			"\n",
		)

	not_found_page : Str -> Str
	not_found_page = |repo| {
		root = site_root(repo)
		Str.join_with(
			[
				"<!doctype html>",
				"<html lang=\"en\">",
				"<head>",
				"<meta charset=\"utf-8\">",
				"<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">",
				"<title>Page not found · RocRay</title>",
				"<style>",
				"body { font-family: system-ui, sans-serif; max-width: 40rem; margin: 4rem auto; padding: 0 1rem; line-height: 1.5; color: #1f231e; background: #fafaf7; }",
				"@media (prefers-color-scheme: dark) { body { color: #e6e8e3; background: #1b1d1a; } a { color: #8fb8e8; } }",
				"</style>",
				"</head>",
				"<body>",
				"<h1>Page not found</h1>",
				"<p>This site shows the documentation for the current RocRay release only:",
				"the <a href=\"${root}\">manual</a> and the <a href=\"${root}api/\">API reference</a>.</p>",
				"<p>The documentation for an earlier release is attached to that release on the",
				"<a href=\"https://github.com/${repo}/releases\">releases page</a>, as a PDF and as",
				"zipped static sites.</p>",
				"</body>",
				"</html>",
				"",
			],
			"\n",
		)
	}
}

site_root : Str -> Str
site_root = |repo|
	match repo.split_first("/") {
		Ok({ before: owner, after: name }) => "https://${owner}.github.io/${name}/"
		Err(_) => "https://${repo}.github.io//"
	}

## Links use the owner and project of the repository being released.
expect site_root("contributor/docs-preview") == "https://contributor.github.io/docs-preview/"

## Repository splitting retains the first slash semantics of the release helper.
expect site_root("owner/doc/project") == "https://owner.github.io/doc/project/"

## The old manual location redirects to the assembled site root.
expect Str.contains(PagesSite.manual_redirect, "content=\"0; url=../\"")
