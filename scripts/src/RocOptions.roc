## Command-line options for reproduced compiler failures in the example suite.
## The plan lets a caller skip querying the compiler for ordinary commands.
RocOptions := [].{
	Command : [Check, Build, Test]
	Host : [IntelMac, Windows, Other]

	Plan : [UseDefaults, CheckVersion(Rule)]
	Rule : [PlatformRootTests, TopDownCheck, TopDownBuild, TopDownTest, November18Tests]

	## Select a rule from the operation, repository path, and host running Roc.
	plan : { command : Command, source : Str, host : Host } -> Plan
	plan = |{ command, source, host }| {
		normalized = if (host == Windows) Str.replace_each(source, "\\", "/") else source
		parts = normalized.split_on("/").keep_if(|part| part != "" and part != ".")
		{ file, directory } = match parts {
			[.., parent, basename] => { file: basename, directory: parent }
			[basename] => { file: basename, directory: "" }
			[] => { file: "", directory: "" }
		}
		name = if (file == "main.roc") directory else file.drop_suffix(".roc")

		match (command, name) {
			(Test, _) if directory == "platform" and (file == "main.roc" or file == "main-wayland.roc") => CheckVersion(PlatformRootTests)
			(Check, "top_down") => CheckVersion(TopDownCheck)
			(Build, "top_down") => CheckVersion(TopDownBuild)
			(Test, "top_down") => CheckVersion(TopDownTest)
			(Test, "Devices") | (Test, "roc-doom-e1m1") => CheckVersion(November18Tests)
			(Test, _) if is_affected_host_test({ host, directory, name }) => CheckVersion(November18Tests)
			_ => UseDefaults
		}
	}

	## Resolve the rule using the full text printed by `roc version`.
	args : Plan, Str -> List(Str)
	args = |option_plan, version_text| {
		version = version_text.trim()
		november18 = version == "Roc compiler version nightly-2026-11-18-a520eed"
		top_down_nightly = november18 or (
			[
				"Roc compiler version nightly-2026-11-23-b5c77fc",
				"Roc compiler version nightly-2026-11-24-ff5e544",
				"Roc compiler version nightly-2026-11-25-d5a4f1e",
			].contains(version)
		)

		match option_plan {
			UseDefaults => []
			CheckVersion(PlatformRootTests) =>
				if (
					[
						"Roc compiler version nightly-2026-11-27-f79ae91",
						"Roc compiler version nightly-2026-11-30-67e986d",
					].contains(version)
				) ["--no-cache"] else []
			CheckVersion(TopDownCheck) => if (top_down_nightly) ["--no-cache"] else []
			CheckVersion(TopDownBuild) =>
				if (top_down_nightly or version == "Roc compiler version 0.1.0") ["--specialize=yes"] else []
			CheckVersion(TopDownTest) => if (top_down_nightly) ["--specialize=yes"] else []
			CheckVersion(November18Tests) => if (november18) ["--no-cache"] else []
		}
	}
}

is_affected_host_test : { host : RocOptions.Host, directory : Str, name : Str } -> Bool
is_affected_host_test = |{ host, directory, name }|
	match host {
		IntelMac => ["pong", "snake", "sqlite_scores"].contains(name)
		Windows => directory == "tutorial" and ["primer", "smallest", "step1", "step2", "step3", "step4", "step5", "step6"].contains(name)
		Other => Bool.False
	}

november18 = "Roc compiler version nightly-2026-11-18-a520eed"

november24 = "Roc compiler version nightly-2026-11-24-ff5e544"

release = "Roc compiler version 0.1.0"

## Ordinary work needs no compiler-version query.
expect RocOptions.plan({ command: Build, source: "examples/camera/main.roc", host: Other }) == UseDefaults

## Cache failures on the two platform roots are scoped to tests and two nightlies.
expect {
	plan = RocOptions.plan({ command: Test, source: "platform/main-wayland.roc", host: Other })
	[november18, "Roc compiler version nightly-2026-11-27-f79ae91", "Roc compiler version nightly-2026-11-30-67e986d", release].map(|version| RocOptions.args(plan, version))
		== [[], ["--no-cache"], ["--no-cache"], []]
}

## Spark Run's check workaround is scoped to the affected nightlies.
expect {
	plan = RocOptions.plan({ command: Check, source: "examples/top_down/main.roc", host: Other })
	[november18, november24, release].map(|version| RocOptions.args(plan, version)) == [["--no-cache"], ["--no-cache"], []]
}

## Spark Run specializes released builds while preserving the normal released test path.
expect {
	[Build, Test].map(|command| RocOptions.args(RocOptions.plan({ command, source: "examples/top_down/main.roc", host: Other }), release))
		== [["--specialize=yes"], []]
}

## Both native Spark Run commands specialize with affected nightlies.
expect {
	[Build, Test].map(|command| RocOptions.args(RocOptions.plan({ command, source: "examples/top_down/main.roc", host: Other }), november24))
		== [["--specialize=yes"], ["--specialize=yes"]]
}

## Only the original affected nightly changes Devices and Doom testing.
expect {
	["platform/Devices.roc", "examples/roc-doom-e1m1/main.roc"].map(
		|source| {
			plan = RocOptions.plan({ command: Test, source, host: Other })
			[november18, november24].map(|version| RocOptions.args(plan, version))
		},
	) == [[["--no-cache"], []], [["--no-cache"], []]]
}

## The test allocation workaround applies to three examples on Intel macOS.
expect {
	["pong", "snake", "sqlite_scores"].map(
		|app_name| {
			source = "examples/${app_name}/main.roc"
			[IntelMac, Other].map(|host| RocOptions.args(RocOptions.plan({ command: Test, source, host }), november18))
		},
	) == [[["--no-cache"], []], [["--no-cache"], []], [["--no-cache"], []]]
}

## Windows tutorial checks preserve their cache while affected tests opt out.
expect {
	[Check, Test].map(|command| RocOptions.args(RocOptions.plan({ command, source: "docs\\tutorial\\step6.roc", host: Windows }), november18))
		== [[], ["--no-cache"]]
}
