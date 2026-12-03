## The native inputs expected in the Linux-only platform package.
import DependencyTar

WaylandBundle := [].{
	ArchiveError : [InvalidArchive(DependencyTar.ArchiveError), InvalidMainSource]
	Finding : [MissingMember(Str), ForbiddenTarget(Str), MissingLinuxTarget, ForbiddenMember(Str)]
	Compile : [Check, Build(Str)]

	## Inspect regular bundle members without extracting any files.
	inspect : List(U8) -> Try(List(Finding), ArchiveError)
	inspect = |archive| {
		members = DependencyTar.inventory(archive) ? InvalidArchive
		main_findings = match members.get("main.roc") {
			Ok({ offset, size }) => {
				source = Str.from_utf8(archive.drop_first(offset).take_first(size)) ? |_| InvalidMainSource
				check_main(source)
			}
			Err(_) => [MissingMember("main.roc")]
		}

		missing = linux_files.keep_if(|name| !members.contains(name)).map(|name| MissingMember(name))
		forbidden = members.keys()
			.keep_if(is_forbidden_member)
			.sort_with(by_name)
			.map(|name| ForbiddenMember(name))
		Ok(main_findings.concat(missing).concat(forbidden))
	}

	## Describe the exact archive member or target token that violated the profile.
	describe : Finding -> Str
	describe = |finding| match finding {
		MissingMember(name) => "Wayland bundle is missing ${name}"
		ForbiddenTarget(token) => "Wayland main.roc unexpectedly contains ${token}"
		MissingLinuxTarget => "Wayland main.roc does not contain the expected Linux-only target"
		ForbiddenMember(name) => "Wayland bundle unexpectedly includes ${name}"
	}

	## Keep the native dev build on Linux and the type-check on other hosts.
	compile_args : Compile, Str -> List(Str)
	compile_args = |compilation, filename| {
		command = match compilation {
			Build(opt) => ["build", "--opt=${opt}"]
			Check => ["check"]
		}
		command.concat([filename, "--max-transitive-mb=512"])
	}
}

linux_files = ["Scrt1.o", "crti.o", "crtn.o", "libhost.a", "libraylib.a", "libmsf_gif.a", "libvpx.a", "libsqlite3.a", "libm.so", "libc.so"]
	.map(|name| "targets/x64v1glibc/${name}")

# The package root is committed by hand and is checked for exact linker order.
linux_target = "x64v1glibc: { inputs: [\"Scrt1.o\", \"crti.o\", \"libhost.a\", \"libraylib.a\", \"libmsf_gif.a\", \"libvpx.a\", \"libsqlite3.a\", \"libm.so\", app, \"libc.so\", \"crtn.o\"] }"

check_main : Str -> List(WaylandBundle.Finding)
check_main = |source| {
	forbidden = ["x64mac:", "arm64mac:", "x64win:", "libX11.so"]
		.keep_if(|token| source.contains(token))
		.map(|token| ForbiddenTarget(token))
	if (source.contains(linux_target)) forbidden else forbidden.append(MissingLinuxTarget)
}

is_forbidden_member : Str -> Bool
is_forbidden_member = |name|
	name == "targets/x64v1glibc/libX11.so"
		or ["targets/x64mac/", "targets/arm64mac/", "targets/x64win/", "targets/macos-sysroot/"]
			.any(|target| name.starts_with(target))

by_name : Str, Str -> [Before, Same, After]
by_name = |left, right| by_bytes(left.to_utf8(), right.to_utf8())

by_bytes : List(U8), List(U8) -> [Before, Same, After]
by_bytes = |left, right|
	match (left, right) {
		([], []) => Same
		([], _) => Before
		(_, []) => After
		([a, .. as rest_a], [b, .. as rest_b]) =>
			if (a < b) Before else if (a > b) After else by_bytes(rest_a, rest_b)
	}

fixture_members = linux_files.map(|name| { name, bytes: [] })

fixture : List(DependencyTar.Member) -> Try(List(WaylandBundle.Finding), [Packing(DependencyTar.Error), Inspecting(WaylandBundle.ArchiveError)])
fixture = |members| {
	archive = DependencyTar.pack(members) ? Packing
	WaylandBundle.inspect(archive).map_err(|error| Inspecting(error))
}

## A regular archive with every required native input passes.
expect fixture(fixture_members.append({ name: "main.roc", bytes: linux_target.to_utf8() })) == Ok([])

## A missing root and a missing linker input are named in the report.
expect fixture(fixture_members.drop_first(1)) == Ok([MissingMember("main.roc"), MissingMember("targets/x64v1glibc/Scrt1.o")])

## Each target token and the exact Linux linker order are checked independently.
expect check_main("arm64mac: x64mac: x64win: libX11.so")
	== [ForbiddenTarget("x64mac:"), ForbiddenTarget("arm64mac:"), ForbiddenTarget("x64win:"), ForbiddenTarget("libX11.so"), MissingLinuxTarget]

## The inventory refuses foreign target members and the Linux X11 stub.
expect {
	names = [
		"targets/arm64mac/libhost.a",
		"targets/macos-sysroot/usr/lib/libSystem.tbd",
		"targets/x64mac/libhost.a",
		"targets/x64v1glibc/libX11.so",
		"targets/x64win/host.lib",
	]
	members = fixture_members.append({ name: "main.roc", bytes: linux_target.to_utf8() })
		.concat(names.map(|name| { name, bytes: [] }))
	fixture(members) == Ok(names.map(|name| ForbiddenMember(name)))
}

## Malformed tar and invalid UTF-8 in the root cannot pass the inventory.
expect {
	{
		bad_tar: WaylandBundle.inspect([0]),
		bad_root: fixture(fixture_members.append({ name: "main.roc", bytes: [0xFF] })),
	} == { bad_tar: Err(InvalidArchive(InvalidHeader)), bad_root: Err(Inspecting(InvalidMainSource)) }
}

## Both compiler lanes keep the transitive package limit and only Linux gets --opt.
expect [Check, Build("dev"), Build("speed")].map(|mode| WaylandBundle.compile_args(mode, "main.roc"))
	== [
		["check", "main.roc", "--max-transitive-mb=512"],
		["build", "--opt=dev", "main.roc", "--max-transitive-mb=512"],
		["build", "--opt=speed", "main.roc", "--max-transitive-mb=512"],
	]
