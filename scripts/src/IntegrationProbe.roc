## The small integration probes and the host behavior each one demonstrates.
IntegrationProbe := [].{
	Probe : [Capabilities, CliArgs, TaskDelivery, TaskCap, FileWrite, Designation, CloseRequest, Udp, Tcp, VirtualKeys, Subprocess, SQLite, PcmStream]
	Lane : [
		CapabilityCases,
		CloseCases,
		DesignatedFiles,
		Datagrams,
		TcpStreams,
		Single({ cwd : [Checkout, Stage], frames : U64, extra : List(Str) }),
		Privacy({ frames : U64, name : Str, sentinel : Str }),
	]
	Plan : { name : Str, heading : Str, label : Str, lane : Lane }

	probes : List(Probe)
	probes = [Capabilities, CliArgs, TaskDelivery, TaskCap, FileWrite, Designation, CloseRequest, Udp, Tcp, VirtualKeys, Subprocess, SQLite, PcmStream]

	plan : Probe -> Plan
	plan = |probe|
		match probe {
			Capabilities => { name: "capabilities", heading: "capability probe", label: "capability", lane: CapabilityCases }
			CliArgs => { name: "cli_args", heading: "CLI argument integration probe", label: "CLI argument", lane: Single({ cwd: Checkout, frames: 3, extra: ["--cli-args-config", "--headless"] }) }
			TaskDelivery => { name: "task_delivery", heading: "task delivery probe", label: "task delivery", lane: Single({ cwd: Checkout, frames: 200, extra: [] }) }
			TaskCap => { name: "task_cap", heading: "task cap probe", label: "task cap", lane: Single({ cwd: Checkout, frames: 400, extra: [] }) }
			FileWrite => { name: "file_write", heading: "file write probe", label: "file write", lane: Privacy({ frames: 200, name: "file", sentinel: "roc-ray file write probe\nsecond line\né✓\n" }) }
			Designation => { name: "designation", heading: "designation probe", label: "designation", lane: DesignatedFiles }
			CloseRequest => { name: "close_request", heading: "close request probe", label: "close request", lane: CloseCases }
			Udp => { name: "udp", heading: "UDP socket probe", label: "udp", lane: Datagrams }
			Tcp => { name: "tcp", heading: "TCP stream probe", label: "tcp", lane: TcpStreams }
			VirtualKeys => { name: "virtual_keys", heading: "virtual keyboard probe", label: "virtual keys", lane: Privacy({ frames: 8, name: "input", sentinel: "INPUT_PAYLOAD_SECRET_178" }) }
			Subprocess => { name: "cmd", heading: "subprocess probe", label: "cmd", lane: Privacy({ frames: 400, name: "cmd", sentinel: "roc-ray-cmd-probe" }) }
			PcmStream => { name: "pcm_stream", heading: "PCM stream probe", label: "PCM stream", lane: Single({ cwd: Stage, frames: 4, extra: [] }) }
			SQLite => { name: "sqlite", heading: "sqlite probe", label: "sqlite", lane: Privacy({ frames: 200, name: "sqlite", sentinel: "row one\nsecond lineé✓" }) }
		}

	select : List(Str) -> Try(List(Probe), Str)
	select = |names| {
		for name in names {
			if !probes.any(|probe| plan(probe).name == name) {
				return Err("unknown integration probe: ${name}")
			}
		}
		Ok(if (names.is_empty()) probes else probes.keep_if(|probe| names.contains(plan(probe).name)))
	}

	headless : U64, List(Str) -> List(Str)
	headless = |frames, args| ["--host-headless", "--host-headless-frames=${frames.to_str()}"].concat(args)

	## Keep the repository's documented assertions for each undeclared facility.
	undeclared : List((Str, List(Str)))
	undeclared = [
		("http", ["declares no permission", "HttpOrigin"]),
		("udp", ["declares no permission", "UdpBind"]),
		("tcp", ["declares no permission", "TcpListen"]),
		("command", ["declares no permission", "Command"]),
		("env", ["declares no permission", "EnvVar"]),
		("clipboard-read", ["declares no permission", "ClipboardRead"]),
		("clipboard-write", ["declares no permission", "ClipboardWrite"]),
		("files", ["declares no permission", "WorkingDirectory"]),
		("app-id", ["no app id", "AppId"]),
	]

	startup_refusals : List((Str, Str))
	startup_refusals = [("invalid-directory", "InvalidDirectory"), ("escaping-output", "InvalidOutputDirectory"), ("invalid-size", "InvalidSize")]
}

## A subset runs in repository order and never repeats a probe.
expect IntegrationProbe.select(["sqlite", "task_cap", "task_cap", "cli_args"]) == Ok([CliArgs, TaskCap, SQLite])

## A misspelled selection cannot silently turn into an empty run.
expect IntegrationProbe.select(["udp", "sql"]) == Err("unknown integration probe: sql")

## Application arguments follow the headless switches without reinterpretation.
expect IntegrationProbe.headless(3, ["--cli-args-config", "--headless"]) == ["--host-headless", "--host-headless-frames=3", "--cli-args-config", "--headless"]
