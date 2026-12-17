## Validate startup configuration and prepare its private native transport.
import App
import Host
import Keys
import Mouse
import Permission
import Url

AppHostConfig : {
	title : Str,
	width : I32,
	height : I32,
	min_size : [Unconstrained, AtLeast(App.Dimensions)],
	frame_pacing : App.FramePacing,
	resizing : [Fixed, Resizable],
	display : [Windowed, Fullscreen],
	antialiasing : [NoAntialiasing, PreferMsaa4x],
	cursor_mode : Mouse.CursorMode,
	exit_key : [NoExitKey, ExitKey(I32)],
	close_request : App.CloseRequest,
	visibility : [Visible, Hidden],
	output_dir : Str,
	default_font : [BuiltIn, FontFile({ path : Str, size : I32 })],
	app_id : [NoAppId, AppId(Str)],
	permissions : List(Host.PermissionDeclaration),
}

AppConfig := [].{

	## Validated values handed to the host before it opens the window.
	HostConfig : AppHostConfig

	## Refuse malformed configuration without repairing the application value.
	to_host : App.Config -> Try(HostConfig, App.ConfigError)
	to_host = |cfg| {
		if (cfg.title.contains("\u(0)")) return Err(InvalidTitle(cfg.title))
		if (!has_positive_size(cfg.size)) return Err(InvalidSize(cfg.size))
		match cfg.min_size {
			AtLeast(size) if !has_positive_size(size) => return Err(InvalidMinimumSize(size))
			_ => {}
		}
		match cfg.frame_pacing {
			Capped(fps) if fps <= 0 => return Err(InvalidFrameRate(fps))
			_ => {}
		}
		if (!is_safe_output_dir(cfg.output_dir)) return Err(InvalidOutputDirectory(cfg.output_dir))
		match cfg.default_font {
			FontFile(font) if !is_valid_font(font) => return Err(InvalidDefaultFont(font))
			_ => {}
		}
		exit_key = Keys.validate_exit_key(cfg.exit_key)?
		Ok({
			title: cfg.title,
			width: cfg.size.width,
			height: cfg.size.height,
			min_size: cfg.min_size,
			frame_pacing: cfg.frame_pacing,
			resizing: cfg.resizing,
			display: cfg.display,
			antialiasing: cfg.antialiasing,
			cursor_mode: cfg.cursor_mode,
			exit_key,
			close_request: cfg.close_request,
			visibility: cfg.visibility,
			output_dir: cfg.output_dir,
			default_font: cfg.default_font,
			app_id: match cfg.app_id {
				NoAppId => NoAppId
				AppId(id) => AppId(id.to_str())
			},
			permissions: cfg.permissions.map(permission_for_host),
		})
	}
}

has_positive_size : App.Dimensions -> Bool
has_positive_size = |size| size.width > 0 and size.height > 0

## The host capture buffer holds at most 1024 bytes, as in `src/capture.zig`.
is_safe_output_dir : Str -> Bool
is_safe_output_dir = |value| {
	components = value.replace_each("\\", "/").split_on("/")
	value == "."
		or (value.count_utf8_bytes() <= 1024
			and !value.starts_with("/")
			and !value.starts_with("\\")
			and !value.starts_with("~")
			and !value.contains(":")
			and !value.contains("\u(0)")
			and components.all(|component| component != "..")
			and components.any(|component| component != "" and component != "."))
}

is_valid_font : { path : Str, size : I32 } -> Bool
is_valid_font = |font|
	font.size > 0
		and !font.path.contains("\\")
		and !font.path.contains(":")
		and !font.path.contains("\u(0)")
		and font.path.split_on("/").all(|component| component != "" and component != "." and component != "..")

## Defaults produce the documented startup values.
expect {
	host = AppConfig.to_host({})?
	actual =
		\\title: ${Str.inspect(host.title)}
		\\width: ${Str.inspect(host.width)}
		\\height: ${Str.inspect(host.height)}
		\\minimum: ${Str.inspect(host.min_size)}
		\\frame pacing: ${Str.inspect(host.frame_pacing)}
		\\resizing: ${Str.inspect(host.resizing)}
		\\display: ${Str.inspect(host.display)}
		\\antialiasing: ${Str.inspect(host.antialiasing)}
		\\cursor: ${Str.inspect(host.cursor_mode)}
		\\exit key: ${Str.inspect(host.exit_key)}
		\\close request: ${Str.inspect(host.close_request)}
		\\visibility: ${Str.inspect(host.visibility)}
		\\output directory: ${Str.inspect(host.output_dir)}
		\\font: ${Str.inspect(host.default_font)}
		\\app id: ${Str.inspect(host.app_id)}
		\\permissions: ${Str.inspect(host.permissions)}
	expected =
		\\title: "RocRay"
		\\width: 800
		\\height: 600
		\\minimum: Unconstrained
		\\frame pacing: Capped(240)
		\\resizing: Fixed
		\\display: Windowed
		\\antialiasing: NoAntialiasing
		\\cursor: Visible
		\\exit key: ExitKey(256)
		\\close request: Exit
		\\visibility: Visible
		\\output directory: "."
		\\font: BuiltIn
		\\app id: NoAppId
		\\permissions: []
	actual == expected
}

## VSync crosses the boundary as a tag.
expect {
	host = AppConfig.to_host({ frame_pacing: VSync })?
	host.frame_pacing == VSync
}

## Uncapped crosses the boundary as a tag.
expect {
	host = AppConfig.to_host({ frame_pacing: Uncapped })?
	host.frame_pacing == Uncapped
}

## A positive frame cap crosses with its value.
expect {
	host = AppConfig.to_host({ frame_pacing: Capped(120) })?
	host.frame_pacing == Capped(120)
}

## Explicit window choices and minimum dimensions stay distinct.
expect {
	host = AppConfig.to_host({
		min_size: AtLeast({ width: 320, height: 240 }),
		resizing: Resizable,
		display: Fullscreen,
		antialiasing: PreferMsaa4x,
		cursor_mode: Locked,
		close_request: Deliver,
		visibility: Hidden,
	})?
	actual =
		\\minimum matches: ${Str.inspect(host.min_size == AtLeast({ width: 320, height: 240 }))}
		\\resizing: ${Str.inspect(host.resizing)}
		\\display: ${Str.inspect(host.display)}
		\\antialiasing: ${Str.inspect(host.antialiasing)}
		\\cursor: ${Str.inspect(host.cursor_mode)}
		\\close: ${Str.inspect(host.close_request)}
		\\visibility: ${Str.inspect(host.visibility)}
	expected =
		\\minimum matches: True
		\\resizing: Resizable
		\\display: Fullscreen
		\\antialiasing: PreferMsaa4x
		\\cursor: Locked
		\\close: Deliver
		\\visibility: Hidden
	actual == expected
}

## A disabled exit key crosses as a tag.
expect {
	host = AppConfig.to_host({ exit_key: NoExitKey })?
	host.exit_key == NoExitKey
}

## App identifiers cross with their validated spelling.
expect {
	host = AppConfig.to_host({ app_id: AppId("dev.example.game") })?
	host.app_id == AppId("dev.example.game")
}

## A title with a NUL is refused rather than truncated.
expect {
	title = "A\u(0)B"
	AppConfig.to_host(
		{ title: title },
	).map_ok(|_| {}) == Err(InvalidTitle(title))
}

## Invalid initial dimensions are reported with their original values.
expect {
	size = { width: 0, height: -5 }
	AppConfig.to_host(
		{ size: size },
	).map_ok(|_| {}) == Err(InvalidSize(size))
}

## A zero minimum dimension cannot stand for an unconstrained axis.
expect {
	size = { width: 640, height: 0 }
	AppConfig.to_host({ min_size: AtLeast(size) }).map_ok(|_| {}) == Err(InvalidMinimumSize(size))
}

## A zero frame cap is refused rather than changed to Uncapped.
expect AppConfig.to_host({ frame_pacing: Capped(0) }).map_ok(|_| {}) == Err(InvalidFrameRate(0))

## A negative frame cap is also refused.
expect AppConfig.to_host({ frame_pacing: Capped(-5) }).map_ok(|_| {}) == Err(InvalidFrameRate(-5))

## A raw zero cannot stand for a disabled exit key.
expect {
	key = Keys.from_code(0) ?? crash "expected an unnamed key"
	AppConfig.to_host({ exit_key: ExitKey(key) }).map_ok(|_| {}) == Err(InvalidExitKey(0))
}

## A raw key beyond the snapshot range is refused.
expect Keys.from_code(1000) == Err(InvalidKeyCode(1000))

## A capture directory cannot escape its working directory.
expect AppConfig.to_host({ output_dir: "../outside" }).map_ok(|_| {}) == Err(InvalidOutputDirectory("../outside"))

## The working directory has one explicit spelling.
expect AppConfig.to_host({ output_dir: "" }).map_ok(|_| {}) == Err(InvalidOutputDirectory(""))

## A spelling consisting of only dots and separators is refused.
expect AppConfig.to_host({ output_dir: "./" }).map_ok(|_| {}) == Err(InvalidOutputDirectory("./"))

## A nested capture directory keeps its relative spelling.
expect {
	host = AppConfig.to_host({ output_dir: "./captures/" })?
	host.output_dir == "./captures/"
}

## A default font file needs a relative path and a positive size.
expect {
	font = { path: "assets/body.ttf", size: 0 }
	AppConfig.to_host({ default_font: FontFile(font) }).map_ok(|_| {}) == Err(InvalidDefaultFont(font))
}

## A default font file cannot escape the working directory.
expect {
	font = { path: "assets/../body.ttf", size: 20 }
	AppConfig.to_host({ default_font: FontFile(font) }).map_ok(|_| {}) == Err(InvalidDefaultFont(font))
}

## One declaration as the host validates it: the same tag, with an
## `HttpOrigin` reduced to the origin the host checks against.
permission_for_host : Permission -> Host.PermissionDeclaration
permission_for_host = |permission|
	match permission {
		HttpOrigin(url) => HttpOrigin(url.origin())
		HttpAny => HttpAny
		UdpBind(port) => UdpBind(port)
		UdpPeer(peer) => UdpPeer(peer)
		UdpLoopback => UdpLoopback
		UdpAny => UdpAny
		TcpConnect(target) => TcpConnect(target)
		TcpListen(port) => TcpListen(port)
		TcpLoopback => TcpLoopback
		TcpAny => TcpAny
		Command(program) => Command(program)
		CommandAny => CommandAny
		EnvVar(name) => EnvVar(name)
		EnvAny => EnvAny
		ClipboardRead => ClipboardRead
		ClipboardWrite => ClipboardWrite
		WorkingDirectory(mode) => WorkingDirectory(mode)
		Directory(directory) => Directory(directory)
		FilesAny(mode) => FilesAny(mode)
	}

## A simple HTTP origin reaches the host unchanged.
expect permission_for_host(HttpOrigin("https://api.example.com")) == HttpOrigin("https://api.example.com")

## The HTTP grant retains its origin and discards request data.
expect permission_for_host(HttpOrigin("http://Example.test:8080/data.json?q=1")) == HttpOrigin("http://example.test:8080")

## A bracketed IPv6 grant omits the scheme's default port.
expect permission_for_host(HttpOrigin("https://[::1]:443/example?query#fragment"))
	== HttpOrigin("https://[0:0:0:0:0:0:0:1]")

## A bracketed IPv6 grant retains a non-default port.
expect permission_for_host(HttpOrigin("http://[::1]:8080/example"))
	== HttpOrigin("http://[0:0:0:0:0:0:0:1]:8080")

## A UDP peer permission retains the address and port.
expect permission_for_host(UdpPeer({ address: "127.0.0.1", port: 9000 })) == UdpPeer({ address: "127.0.0.1", port: 9000 })

## A TCP connect permission retains the host and port.
expect permission_for_host(TcpConnect({ host: "lobby.example.com", port: 7000 })) == TcpConnect({ host: "lobby.example.com", port: 7000 })

## TCP listen, loopback, and any permissions cross unchanged.
expect [
	permission_for_host(TcpListen(7001)),
	permission_for_host(TcpLoopback),
	permission_for_host(TcpAny),
] == [TcpListen(7001), TcpLoopback, TcpAny]

## A directory grant retains its path and access mode.
expect permission_for_host(Directory({ path: "/srv/data", mode: ReadWrite })) == Directory({ path: "/srv/data", mode: ReadWrite })
