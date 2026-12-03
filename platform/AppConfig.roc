## Internal host transport for validated startup configuration.
##
## `App` owns the application-facing `Config` and its methods. This module
## holds only the flattening to the native ABI record, and is deliberately
## omitted from the platform's `exposes` list so an app cannot import it.
##
## It reads a Config through `App`'s public methods rather than its fields:
## a `::` nominal is opaque outside the module that declares it.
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
	min_width : I32,
	min_height : I32,
	target_fps : I32,
	resizable : Bool,
	fullscreen : Bool,
	msaa : Bool,
	vsync : Bool,
	cursor_mode : U8,
	exit_key_code : I32,
	deliver_close_request : Bool,
	visible : Bool,
	output_dir : Str,
	default_font_path : Str,
	default_font_size : I32,
	app_id : Str,
	permissions : List(Host.PermissionDeclaration),
}

AppConfig := [].{

	## Flatten validated choices to the stable native ABI record. This is a
	## module function, not a Config method, and AppConfig is not exposed.
	HostConfig : AppHostConfig

	to_host : App.Config -> HostConfig
	to_host = |cfg| {
		pacing = host_pacing(cfg.frame_pacing())
		size = cfg.size()
		min_size = cfg.min_size()
		default_font = cfg.default_font()
		{
			title: cfg.title(),
			width: size.width,
			height: size.height,
			min_width: min_size.width,
			min_height: min_size.height,
			target_fps: pacing.target_fps,
			resizable: cfg.resizable(),
			fullscreen: cfg.fullscreen(),
			msaa: cfg.msaa(),
			vsync: pacing.vsync,
			cursor_mode: Mouse.cursor_mode_code(cfg.cursor_mode()),
			exit_key_code: Keys.exit_key_code(cfg.exit_key()),
			deliver_close_request: cfg.close_request() == Deliver,
			visible: cfg.visible(),
			output_dir: cfg.output_dir(),
			default_font_path: default_font.path,
			default_font_size: default_font.size,
			app_id: cfg.app_id(),
			permissions: cfg.permissions().map(permission_for_host),
		}
	}
}

host_pacing : App.FramePacing -> { target_fps : I32, vsync : Bool }
host_pacing = |value|
	match value {
		VSync => { target_fps: 0, vsync: Bool.True }
		Capped(fps) => { target_fps: fps, vsync: Bool.False }
		Uncapped => { target_fps: 0, vsync: Bool.False }
	}

## The startup title, size and pacing reach the host.
expect {
	cfg = App.default.with_title("Test").with_size({ width: 320, height: 240 })
	host = AppConfig.to_host(cfg)
	actual =
		\\title: ${Str.inspect(host.title)}
		\\width: ${Str.inspect(host.width)}
		\\height: ${Str.inspect(host.height)}
		\\target fps: ${Str.inspect(host.target_fps)}
		\\vsync: ${Str.inspect(host.vsync)}
		\\cursor mode: ${Str.inspect(host.cursor_mode)}
	expected =
		\\title: "Test"
		\\width: 320
		\\height: 240
		\\target fps: 240
		\\vsync: False
		\\cursor mode: 0
	actual == expected
}

## The locked cursor mode uses its native code.
expect AppConfig.to_host(App.default.with_cursor_mode(Locked)).cursor_mode == 2

## A capped frame rate changes only the host frame limit.
expect AppConfig.to_host(App.default.with_frame_pacing(Capped(120))) == { ..AppConfig.to_host(App.default), target_fps: 120 }

## Resizable and fullscreen requests survive startup conversion.
expect {
	host = AppConfig.to_host(App.default.with_resizable(Bool.True).with_fullscreen(Bool.True))
	actual =
		\\resizable: ${Str.inspect(host.resizable)}
		\\fullscreen: ${Str.inspect(host.fullscreen)}
	expected =
		\\resizable: True
		\\fullscreen: True
	actual == expected
}

## Multisampling defaults to disabled.
expect !(AppConfig.to_host(App.default).msaa)

## The host receives an explicit multisampling request.
expect AppConfig.to_host(App.default.with_msaa(Bool.True)).msaa

## Invalid startup dimensions currently use the default size.
expect AppConfig.to_host(App.default.with_size({ width: 0, height: -5 })) == AppConfig.to_host(App.default)

## A negative minimum height is unconstrained.
expect {
	host = AppConfig.to_host(App.default.with_min_size({ width: 640, height: -1 }))
	actual =
		\\minimum width: ${Str.inspect(host.min_width)}
		\\minimum height: ${Str.inspect(host.min_height)}
	expected =
		\\minimum width: 640
		\\minimum height: 0
	actual == expected
}

## Escape is the default exit key.
expect AppConfig.to_host(App.default).exit_key_code == 256

## A disabled exit key uses native code zero.
expect AppConfig.to_host(App.default.with_exit_key(NoExitKey)).exit_key_code == 0

## Key Q uses its native exit-key code.
expect AppConfig.to_host(App.default.with_exit_key(ExitKey(KeyQ))).exit_key_code == 81

## The default close request ends the application.
expect !(AppConfig.to_host(App.default).deliver_close_request)

## Explicit delivery makes close requests reach the application.
expect AppConfig.to_host(App.default.with_close_request(Deliver)).deliver_close_request

## The window starts visible by default.
expect AppConfig.to_host(App.default).visible

## An explicitly hidden window starts hidden.
expect !(AppConfig.to_host(App.default.with_visible(Bool.False)).visible)

## Capture output defaults to the current directory.
expect AppConfig.to_host(App.default).output_dir == "."

## A custom capture output directory reaches the host.
expect AppConfig.to_host(App.default.with_output_dir("captures")).output_dir == "captures"

## The configured default font path and size reach the host.
expect {
	host = AppConfig.to_host(App.default.with_default_font({ path: "assets/body.ttf", size: 32 }))
	actual =
		\\font path: ${Str.inspect(host.default_font_path)}
		\\font size: ${Str.inspect(host.default_font_size)}
	expected =
		\\font path: "assets/body.ttf"
		\\font size: 32
	actual == expected
}

## One declaration as the host validates it: the same tag, with an
## `HttpOrigin` reduced to the origin the host checks against.
permission_for_host : Permission -> Host.PermissionDeclaration
permission_for_host = |permission|
	match permission {
		HttpOrigin(url) => HttpOrigin(url.origin())
		HttpAny => HttpAny
		UdpBind(port) => UdpBind(port)
		UdpPeer(address, port) => UdpPeer({ address, port })
		UdpLoopback => UdpLoopback
		UdpAny => UdpAny
		Command(program) => Command(program)
		CommandAny => CommandAny
		EnvVar(name) => EnvVar(name)
		EnvAny => EnvAny
		ClipboardRead => ClipboardRead
		ClipboardWrite => ClipboardWrite
		WorkingDirectory(mode) => WorkingDirectory(mode)
		Directory(path, mode) => Directory({ path, mode })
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
expect permission_for_host(UdpPeer("127.0.0.1", 9000)) == UdpPeer({ address: "127.0.0.1", port: 9000 })

## A directory grant retains its path and access mode.
expect permission_for_host(Directory("/srv/data", ReadWrite)) == Directory({ path: "/srv/data", mode: ReadWrite })
