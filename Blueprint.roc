# Development environment and tasks for RocRay, realised by roc-blueprint.
#
#     blueprint run check        # pins, the scripts and the lints: what runs once, on one machine
#     blueprint run pins         # no compiler pin outside scripts/
#     blueprint run glue         # compare the committed host ABI with what `roc` generates
#     blueprint run glue-update  # regenerate the committed host ABI
#     blueprint run test         # build every host, then check, test, build and run every example
#     blueprint run docs         # render the manual (HTML, PDF, Markdown) into .docs-out/
#     blueprint shell            # the development environment
#     blueprint update           # refresh Blueprint.lock
#
# `roc-stable` is the numbered Roc release that runs the scripts under
# scripts/. The platform, examples and tests use the latest nightly as `roc`:
# `blueprint update roc` pins the newest one in Blueprint.lock.
app [config] { pf: platform "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.16.0-rc.1/J4bTpte9atfSdwYSwaoYaECwZNcTEDoUh81tEP9KbPsj.tar.zst" }

import pf.Recipes
import pf.Config
import pf.System

# Numbered Roc release used for scripts and release-bundle compatibility checks.
roc_release_version = "0.1.0"

models_node : System -> Config.Download
models_node = |system| {
	archive = match system {
		"x86_64-linux" => "node-v24.23.0-linux-x64"
		"aarch64-darwin" => "node-v24.23.0-darwin-arm64"
		_ => return Unavailable
	}
	Archive("https://nodejs.org/dist/v24.23.0/${archive}.tar.gz", TarGz, "${archive}/bin/node")
}

models_java : System -> Config.Download
models_java = |system| {
	version = "21.0.13.1+2"
	match system {
		"x86_64-linux" => Archive("https://github.com/adoptium/temurin21-binaries/releases/download/jdk-${version}/OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz", TarGz, "jdk-${version}/bin/java")
		"aarch64-darwin" => Archive("https://github.com/adoptium/temurin21-binaries/releases/download/jdk-${version}/OpenJDK21U-jdk_aarch64_mac_hotspot_21.0.13.1_2.tar.gz", TarGz, "jdk-${version}/Contents/Home/bin/java")
		_ => Unavailable
	}
}

dev_tools = ["nix#python3", "nix#zstd", "nix#curl", "nix#binutils", "nix#sqlite", "nix#libarchive", "nix#perl"]

models_tools = Programs([Fetch("node", models_node), Fetch("java", models_java)])

config = [
	Name("roc-ray"),
	# Windows runs the compilers only: every Nix tool is scoped to a Unix system.
	Systems(["x86_64-linux", "aarch64-darwin", "x86_64-darwin", "x86_64-windows"]),
	Packages("nix", From(NixPackages("github:NixOS/nixpkgs/nixos-unstable"))),
	Environment(
		"script-runtime",
		[
			Programs([Fetch("roc-stable", Recipes.roc_release(roc_release_version))]),
			# Every bundle the scripts depend on, including dependencies of
			# dependencies: `roc-stable deps scripts/check_glue.roc` lists them.
			RocPackages([
				"https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
				"https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
			]),
		],
	),
	# The two compilers every job uses: the pinned latest nightly as `roc` and
	# the numbered release as `roc-stable`, with the scripts' packages.
	Environment("compiler", [Extend("script-runtime"), Programs([FetchLatest("roc", Recipes.roc_latest_nightly)])]),
	Environment("scripts", [Extend("compiler"), Expect(["git", "gh"])]),
	Environment(
		"dev",
		[
			Extend("scripts"),
			# The exact Zig release that builds the host and its linker inputs;
			# build.zig.zon names the same version.
			Programs([
				Fetch(
					"zig",
					|system|
						match system {
							"x86_64-linux" => Mirrored(Archive("https://pkg.hexops.org/zig/zig-x86_64-linux-0.17.1.tar.xz", TarXz, "zig-x86_64-linux-0.17.1/zig"), ["https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz"])
							"aarch64-darwin" => Archive("https://ziglang.org/download/0.17.1/zig-aarch64-macos-0.17.1.tar.xz", TarXz, "zig-aarch64-macos-0.17.1/zig")
							_ => Unavailable
						},
				),
			]),
			ToolsFor("x86_64-linux", dev_tools),
			ToolsFor("aarch64-darwin", dev_tools),
			ToolsFor("x86_64-darwin", dev_tools),
		],
	),
	# The shared documentation renderer from roc-automation. Blueprint.lock
	# records each system's digest, and the bytes are checked before every use.
	Environment(
		"docs",
		[
			Programs([
				Fetch(
					"roc-docs",
					|system| match system {
						"x86_64-darwin" => Unavailable
						_ => Recipes.file("https://github.com/lukewilliamboswell/roc-automation/releases/download/tools-0.14.0/roc-docs-{system}")(system)
					},
				),
			]),
			Expect(["sh", "realpath"]),
		],
	),
	Environment(
		"models",
		[
			models_tools,
			Expect(["sh"]),
		],
	),
	Environment("check", [Extend("dev"), models_tools, Expect(["sh"])]),
	Environment("observatory", [Extend("scripts"), Expect(["sqlite3"])]),
	Environment("test-probes", [Extend("observatory"), Expect(["python3"])]),
	Environment("observatory-bench", [Extend("observatory"), Expect(["uname"])]),
	Environment("release-notes", [Extend("scripts"), Expect(["perl"])]),
	Environment("release-metadata", [Extend("scripts"), Expect(["jq"])]),
	Environment(
		"release-package-profiles",
		[
			Programs([
				Fetch(
					"release-package",
					Recipes.file("https://github.com/lukewilliamboswell/roc-automation/releases/download/tools-0.14.0/release-package-{system}"),
				),
			]),
			Extend("compiler"),
			Expect(["git", "gh", "tar", "zip", "sha256sum"]),
		],
	),
	Environment("tutorial-check", [Extend("scripts"), Expect(["python3"])]),
	Environment("wayland-check", [Extend("bundle-platform"), Expect(["zstd"])]),
	Environment("dependency-tools", [Extend("scripts"), Expect(["sha256sum"])]),
	Environment("dependency-archive", [Extend("script-runtime"), Expect(["sha256sum"])]),
	Environment("test-macos-interfaces", [Extend("dependency-archive"), Expect(["python3"])]),
	Environment("macos-interface-publisher", [Extend("script-runtime"), Expect(["git", "gh", "jq", "sha256sum"])]),
	Environment("bundle-platform", [Extend("dependency-tools"), Expect(["mv", "python3"])]),
	Environment("link-input-producer", [Extend("script-runtime"), Expect(["zig", "cmake", "curl", "sha256sum", "tar"])]),
	Environment("link-input-composer", [Extend("script-runtime"), Expect(["git", "jq", "sha256sum"])]),
	Environment("test-link-input-composer", [Extend("link-input-composer"), Expect(["python3"])]),
	Environment("release-examples", [Extend("scripts"), Expect(["python3"])]),
	Environment("doom-source-atlas", [Extend("dependency-tools"), Expect(["bsdtar", "python3"])]),
	Environment("sprite-and-sound-assets", [Extend("script-runtime"), Expect(["gzip"])]),
	Environment("asset-manifest", [Extend("script-runtime"), Expect(["python3", "sha256sum"])]),
	Environment("release-docs", [Extend("scripts"), Expect(["bsdtar"])]),
	Environment("docs-images", [Extend("script-runtime"), Expect(["sha256sum", "perl"])]),
	Environment("doom-visual", [Extend("dev"), Expect(["magick"])]),
	Environment("doom-wad", [Extend("scripts"), Expect(["bsdtar", "sha256sum", "python3"])]),
	Environment("profile-build", [Extend("scripts"), Expect(["bash", "env", "sed", "timeout"])]),
	Environment("roc-stable-path", [Extend("script-runtime"), Expect(["sh", "realpath"])]),
	Shell("default", [Use("dev")]),
	# What a CI job puts on PATH: `blueprint env compiler --github-path`.
	Shell("compiler", [Use("compiler")]),
	# Repository checks plus type-checking, tests and simulation for every model.
	Task("check", [Use("check"), Run(["sh", "-ec", "scripts/check_all.roc && sh models/check.sh check"])]),
	Task("models-check", [Use("models"), Run(["sh", "models/check.sh", "check"])]),
	Task("models-verify", [Use("models"), Run(["sh", "models/check.sh", "verify"])]),
	Task("models-traces", [Use("models"), Run(["sh", "models/check.sh", "traces"])]),
	Task(
		"test-example-runtime-roc",
		[
			Use("tutorial-check"),
			Run(["python3", "scripts/all_tests.py", "--roc-example-runtime", "--runtime-only", "--skip-platform-build", "--skip-integration-probes", "--skip-bundle-test"]),
		],
	),
	Task("test-roc-values", [Use("tutorial-check"), Run(["python3", "scripts/all_tests.py", "--roc-value-tests-only"])]),
	Task("run-example", [Use("tutorial-check"), Run(["python3", "scripts/run-example.py"])]),
	Task("test-roc-compiler-lanes", [Use("dev"), Run(["python3", "scripts/all_tests.py", "--roc-compiler-lanes-only"])]),
	Task("test-driver-roc", [Use("test-probes"), Run(["python3", "scripts/all_tests.py", "--roc-driver"])]),
	Task("test-doom-performance", [Use("scripts"), Run(["scripts/test_doom_performance.roc"])]),
	Task("test-doom-visual", [Use("doom-visual"), Run(["scripts/test_doom_visual.roc"])]),
	Task("render-doom-midi", [Use("scripts"), Run(["scripts/render_doom_midi.roc"])]),
	Task("extract-doom-wad", [Use("doom-wad"), Run(["scripts/extract_doom_wad.roc"])]),
	Task("check-examples-as-written", [Use("scripts"), Run(["scripts/check_examples_as_written.roc"])]),
	Task("audit-macos-archives", [Use("scripts"), Run(["scripts/audit_macos_archives.roc", "--"])]),
	Task("test-macos-archive-audit", [Use("script-runtime"), Run(["roc-stable", "test", "scripts/src/MacosArchiveAudit.roc"])]),
	Task("build-macos-interfaces", [Use("dependency-archive"), Run(["scripts/build_macos_interfaces.roc"])]),
	Task("test-macos-interfaces", [Use("test-macos-interfaces"), Run(["python3", "scripts/test_macos_interfaces.py"])]),
	Task("release-macos-interfaces", [Use("macos-interface-publisher"), Run(["scripts/release_macos_interfaces.roc"])]),
	Task("build-link-inputs", [Use("link-input-producer"), Run(["zig", "build", "link-inputs"])]),
	Task("test-wayland-raylib-builder", [Use("script-runtime"), Run(["roc-stable", "test", "scripts/build_raylib_wayland.roc"])]),
	Task("compose-link-input-release", [Use("link-input-composer"), Run(["scripts/link_input_release.roc"])]),
	Task("test-link-input-composer", [Use("test-link-input-composer"), Run(["python3", "scripts/test_link_input_producer.py"])]),
	Task("check-libvpx-archives", [Use("scripts"), Run(["scripts/check_libvpx_archives.roc", "--"])]),
	Task("check-wayland-bundle", [Use("wayland-check"), Run(["python3", "scripts/check_wayland_bundle.py"])]),
	Task("bundle-platform-roc", [Use("bundle-platform"), Run(["python3", "scripts/bundle_platform.py"])]),
	Task("test-examples-archive-roc", [Use("tutorial-check"), Run(["python3", "scripts/test_examples_archive.py"])]),
	Task("test-bundle-artifact-roc", [Use("tutorial-check"), Run(["python3", "scripts/test_bundle_artifact.py"])]),
	Task("inspect-wayland-bundle", [Use("wayland-check"), Run(["roc-stable", "scripts/check_wayland_bundle.roc", "--", "inspect"])]),
	Task("pins", [Use("scripts"), Run(["scripts/check_no_pins.roc"])]),
	Task("glue", [Use("dev"), Run(["scripts/check_glue.roc"])]),
	Task("glue-update", [Use("dev"), Run(["scripts/check_glue.roc", "--", "--update"])]),
	Task("test", [Use("dev"), Run(["zig", "build", "test"])]),
	# The manual, as the docs workflow builds it, for previewing locally.
	Task("docs", [Use("docs"), Run(["roc-docs", "build", "--workspace", ".", "--pdf-filename", "roc-ray.pdf", "--site-url", "https://lukewilliamboswell.github.io/roc-ray/", "--repository-url", "https://github.com/lukewilliamboswell/roc-ray"])]),
	# The verified renderer's path, which CI hands to actions/build-docs.
	Task("docs-renderer", [Use("docs"), Run(["sh", "-c", "realpath \"$(command -v roc-docs)\""])]),
	# Release host libraries carry no Zig debug allocator; run after a ReleaseFast build.
	Task("check-release-hosts", [Use("scripts"), Run(["scripts/check_release_hosts.roc"])]),
	# The tooling compiler, as release notes record it.
	Task("compiler-version", [Use("scripts"), Run(["roc-stable", "version"])]),
	# Resolved path of the Blueprint-managed numbered Roc release executable.
	Task("roc-stable-path", [Use("roc-stable-path"), Run(["sh", "-c", "realpath \"$(command -v roc-stable)\""])]),
	Task("analyze-observatory", [Use("observatory"), Run(["scripts/analyze_observatory.roc"])]),
	Task("probe-headless-observatory", [Use("observatory"), Run(["scripts/probe_headless_observatory.roc"])]),
	Task("probe-graphical-observatory", [Use("observatory"), Run(["scripts/probe_graphical_observatory.roc"])]),
	Task("inspect-msaa-capture", [Use("scripts"), Run(["scripts/inspect_msaa_capture.roc"])]),
	Task("check-msaa-capture-roc", [Use("tutorial-check"), Run(["python3", "scripts/check_msaa_capture.py", "--roc-verifier"])]),
	Task("test-integration-probes", [Use("test-probes"), Run(["python3", "scripts/check_integration_probes.py"])]),
	Task("test-http-model-probes", [Use("test-probes"), Run(["python3", "scripts/check_http_model_probes.py"])]),
	Task("benchmark-observatory", [Use("observatory-bench"), Run(["scripts/benchmark_observatory.roc"])]),
	Task("profile-example-allocations", [Use("scripts"), Run(["scripts/profile-example-allocations.roc"])]),
	Task("profile-roc-build", [Use("profile-build"), Run(["scripts/profile_roc_build.roc"])]),
	Task("install-link-inputs", [Use("dependency-tools"), Run(["scripts/install_link_inputs.roc", "--", "install"])]),
	Task("install-link-input-candidate", [Use("dependency-tools"), Run(["scripts/install_link_inputs.roc", "--", "install-candidate"])]),
	Task("verify-link-input-attestations", [Use("dependency-tools"), Run(["scripts/install_link_inputs.roc", "--", "verify-attestations"])]),
	Task("verify-link-inputs", [Use("dependency-tools"), Run(["scripts/verify_link_inputs.roc", "--"])]),
	Task("verify-dependency-archive", [Use("dependency-archive"), Run(["scripts/verify_dependency_archive.roc", "--"])]),
	Task("materialize-dependency-archive", [Use("dependency-tools"), Run(["scripts/verify_dependency_archive.roc", "--", "--materialize"])]),
	Task("prepare-dependencies", [Use("dependency-tools"), Run(["scripts/prepare_dependencies.roc"])]),
	Task("verify-release-attestations", [Use("dependency-tools"), Run(["scripts/verify_release_attestations.roc"])]),
	Task("pack-dependency-tar", [Use("scripts"), Run(["scripts/pack_dependency_tar.roc"])]),
	Task("check-tutorial", [Use("tutorial-check"), Run(["scripts/check_tutorial.roc"])]),
	Task("test-stage-app-roc", [Use("tutorial-check"), Run(["python3", "scripts/test_stage_app_roc.py"])]),
	Task("assemble-pages", [Use("scripts"), Run(["scripts/assemble_pages.roc"])]),
	Task("doom-source-atlas", [Use("doom-source-atlas"), Run(["scripts/doom_assets.roc", "--"])]),
	Task("generate-sprite-and-sound-assets", [Use("sprite-and-sound-assets"), Run(["scripts/generate_sprite_and_sound_assets.roc"])]),
	Task("asset-manifest", [Use("asset-manifest"), Run(["scripts/asset_manifest.roc"])]),
	Task("test-asset-manifest", [Use("asset-manifest"), Run(["python3", "scripts/test_asset_manifest.py"])]),
	Task("package-examples", [Use("release-examples"), Run(["scripts/package_examples.roc"])]),
	Task("package-docs", [Use("release-docs"), Run(["scripts/package_docs.roc"])]),
	Task("build-api-docs", [Use("script-runtime"), Run(["scripts/build_api_docs.roc"])]),
	Task("check-docs-images", [Use("docs-images"), Run(["scripts/prepare_docs_images.roc"])]),
	Task("report-api-doc-contracts", [Use("scripts"), Run(["scripts/check_api_docs.roc"])]),
	Task("render-release-notes", [Use("release-notes"), Run(["scripts/release_notes_markdown.roc"])]),
	Task("make-release-notes", [Use("release-notes"), Run(["scripts/make_release_notes.roc"])]),
	Task("write-bundle-manifest", [Use("release-metadata"), Run(["scripts/release_bundle_metadata.roc", "write-manifest"])]),
	Task("validate-release-request", [Use("scripts"), Run(["scripts/validate_release_request.roc"])]),
	Task("write-release-profile-manifest", [Use("release-metadata"), Run(["scripts/release_bundle_metadata.roc", "write-release-profiles"])]),
	Task("release-package-profiles", [Use("release-package-profiles"), Run(["release-package"])]),
	Task("resolve-previous-default-url", [Use("scripts"), Run(["scripts/release_bundle_metadata.roc", "resolve-previous"])]),
]
