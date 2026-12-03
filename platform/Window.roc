## Sampled window state and window-management effects.
##
## The size here is the logical drawing size: it matches mouse coordinates and
## raylib drawing units, and on a HiDPI display it is smaller than the actual
## framebuffer in pixels. `scale!` is the factor between the two, and it is what
## makes the resolution of a `Capture` explainable: a capture is taken from the
## framebuffer, so a `960 x 640` window on a display with a scale of `2` records
## `1920 x 1280` pixels.
##
## `suggest_*` effects request geometry that the window manager may alter or
## decline; a later `Snapshot` is authoritative. `set_*` effects change state
## controlled by the host.
import Host
import Resource

Window := [].{

	## The window's logical drawing size, whether it has keyboard focus,
	## whether it is minimized, and whether the user asked it to close.
	##
	## `size` is in the same logical units as mouse positions and every drawing
	## call, not in framebuffer pixels; multiply by `Window.scale!` for those.
	## A minimized window still runs the frame loop, so an app that should idle
	## while minimized has to check this. These three are state samples: the
	## latest value when the cycle began.
	##
	## `close_requested` is an interval event. It is `Bool.True` on the one
	## cycle after the user clicked the window's close button (or the system
	## asked the app to quit), and only when the app chose
	## `close_request: Deliver`; under the default `Exit` the
	## host closes the window itself and `update!` never sees the request.
	## Several requests between two cycles arrive as one, and a request is
	## never lost: the next input includes it. The exit key is separate -- it
	## closes the app directly -- so set `exit_key: NoExitKey` as well if
	## the app must see every way out.
	Snapshot : {
		size : { width : I32, height : I32 },
		focused : Bool,
		minimized : Bool,
		close_requested : Bool,
	}

	## Logical window dimensions.
	Size : { width : I32, height : I32 }

	## Suggest a new logical window size to the window manager.
	##
	## Non-positive dimensions return `InvalidSize` with the submitted size.
	## `NotSupported` means the host cannot accept a resize request. Observe
	## the dimensions that the window manager chose through a later snapshot.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	suggest_size! : Size => Try({}, [InvalidSize(Size), NotSupported])
	suggest_size! = |size| {
		if (size.width <= 0 or size.height <= 0) return Err(InvalidSize(size))
		match Host.window_suggest_size!(size) {
			Ok({}) => Ok({})
			Err(NotSupported) => Err(NotSupported)
		}
	}

	## An unconstrained axis or a positive minimum in logical pixels.
	MinimumDimension : Host.WindowMinimumDimension

	## The minimum size can constrain the two axes independently.
	MinimumSize : Host.WindowMinimumSize

	## Suggest the smallest size the window can be dragged down to.
	##
	## A minimum applies to a resizable window. Use `Unconstrained` to leave
	## an axis open. A non-positive `AtLeast` returns `InvalidMinimumSize`
	## with the request. `NotSupported` means there is no window manager.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	suggest_min_size! : MinimumSize => Try({}, [InvalidMinimumSize(MinimumSize), NotSupported])
	suggest_min_size! = |size| {
		if (!is_valid_minimum(size.width) or !is_valid_minimum(size.height)) return Err(InvalidMinimumSize(size))
		match Host.window_suggest_min_size!(size) {
			Ok({}) => Ok({})
			Err(NotSupported) => Err(NotSupported)
		}
	}

	## Why the clipboard held no text for `read_clipboard!`.
	##
	## `Unavailable` is an empty clipboard, non-text content, or a backend that
	## refused. `TooLarge` is content past what the host will copy into a `Str`,
	## and `Busy` is another process holding the clipboard.
	ClipboardReadError : [PermissionDenied, Unavailable, TooLarge, Busy]

	## Why a clipboard write was refused. `TooLarge` means the headless clipboard
	## cannot hold the text. `Unavailable` means the host could not prepare it
	## for the windowing backend.
	ClipboardWriteError : [PermissionDenied, TooLarge, Unavailable]

	## An uncapped presentation rate or a cap in frames per second.
	FrameCap : Host.WindowFrameCap

	## Set the host's presentation rate cap.
	##
	## A non-positive cap returns `InvalidFrameRate` with the requested rate.
	## `Uncapped` removes the cap. VSync is chosen at startup.
	## `NotSupported` means the host has no presentation backend.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	set_target_fps! : FrameCap => Try({}, [InvalidFrameRate(I32), NotSupported])
	set_target_fps! = |request| {
		match request {
			Capped(fps) if fps <= 0 => return Err(InvalidFrameRate(fps))
			_ => {}
		}
		match Host.window_set_target_fps!(request) {
			Ok({}) => Ok({})
			Err(NotSupported) => Err(NotSupported)
		}
	}

	## How many framebuffer pixels one logical unit is, per axis.
	##
	## Legal in any callback, `render!` included. Reading a factor the backend
	## already holds costs nothing and allocates nothing.
	##
	## `1` on an ordinary display and `2` on a doubled HiDPI one; the two axes can
	## differ. Multiply a `Snapshot` size or the drawing surface size by this to get the
	## pixel resolution a `Capture` records at.
	scale! : () => { x : F32, y : F32 }
	scale! = || Host.window_scale_dpi!()

	## One display the windowing backend can currently see.
	##
	## `index` is the argument `suggest_monitor!` takes. `size` and
	## `refresh_hz` describe the video mode the monitor is running now, not what
	## it is capable of, and `position` is its top-left corner in the same
	## virtual-desktop coordinates `suggest_position!` uses -- so
	## `suggest_position!(monitor.position)` puts the window in the corner of
	## that monitor.
	Monitor : {
		index : I32,
		name : Str,
		size : { width : I32, height : I32 },
		position : { x : I32, y : I32 },
		refresh_hz : I32,
	}

	## Every display the windowing backend can currently see.
	##
	## The list is as long as the operating system's monitor count, and that
	## count is the bound: the host asks for it, builds exactly that many
	## entries, and never retains any of them. Monitors come and go while an
	## app runs, so a result describes the moment it was taken; ask again
	## rather than caching one for the life of the process.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	monitors! : () => List(Monitor)
	monitors! = || List.map(Host.window_monitors!(), monitor_from_host)

	## Suggest where the window's top-left corner should sit, in
	## virtual-desktop coordinates.
	##
	## The window manager controls the resulting geometry, and a position
	## outside every monitor may be adjusted or ignored. Pair it with
	## `monitors!` to place a window on a chosen display.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	suggest_position! : { x : I32, y : I32 } => {}
	suggest_position! = |position| Host.window_suggest_position!(position)

	## Suggest which monitor the window should move to, by `Monitor.index`.
	##
	## An index outside the connected set is ignored: which monitors exist can
	## change between reading `monitors!` and acting on one, so a stale index is
	## an ordinary race rather than a fault to report.
	##
	## Legal in `init!`, `update!`, and tasks; refused in `render!`.
	suggest_monitor! : I32 => {}
	suggest_monitor! = |index| Host.window_suggest_monitor!(index)

	## Opaque clipboard authority supplied by App.Io. Reads need
	## `ClipboardRead` and writes need `ClipboardWrite`.
	Clipboard :: Resource.Authority.{

		## Private platform construction; no application can manufacture the argument.
		for_host : Resource.Authority -> Clipboard
		for_host = |authority| Clipboard.(authority)

		## Read the system clipboard as text.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`. The windowing
		## backend only responds on the thread that owns the window.
		##
		## The native host scans and copies at most 64 KiB of text, plus one byte
		## to check the terminator. Oversized text returns `TooLarge`. This
		## bounds the host's scan and copy after the backend supplies the text.
		read_text! : Clipboard => Try(Str, ClipboardReadError)
		read_text! = |Clipboard.(authority)| perform_read_clipboard!(authority)

		## Replace the system clipboard contents. The headless clipboard holds
		## up to 4 KiB of UTF-8 text; a larger write returns `TooLarge` without
		## changing its contents.
		##
		## On a windowed host, success means the text was passed to the windowing
		## backend. Read the current contents with `Window.Clipboard.read_text!`.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		set_text! : Clipboard, Str => Try({}, ClipboardWriteError)
		set_text! = |Clipboard.(authority), text| perform_set_clipboard_text!(authority, text)

	}

}

is_valid_minimum : Window.MinimumDimension -> Bool
is_valid_minimum = |dimension|
	match dimension {
		Unconstrained => Bool.True
		AtLeast(size) => size > 0
	}

## An unconstrained axis needs no numeric sentinel.
expect is_valid_minimum(Unconstrained)

## An axis can have a positive minimum.
expect is_valid_minimum(AtLeast(300))

## Zero is refused as an explicit minimum.
expect !is_valid_minimum(AtLeast(0))

## Group the host's flat monitor record into the shape applications read.
monitor_from_host : Host.WindowMonitorInfo -> Window.Monitor
monitor_from_host = |info| {
	index: info.index,
	name: info.name,
	size: { width: info.width, height: info.height },
	position: { x: info.x, y: info.y },
	refresh_hz: info.refresh_hz,
}

## A monitor keeps its logical size and position from the host.
expect {
	monitor = monitor_from_host({ index: 1, name: "HDMI-1", width: 2560, height: 1440, x: 1920, y: 0, refresh_hz: 144 })
	actual =
		\\width: ${I32.to_str(monitor.size.width)}
		\\height: ${I32.to_str(monitor.size.height)}
		\\x: ${I32.to_str(monitor.position.x)}
		\\y: ${I32.to_str(monitor.position.y)}
	expected =
		\\width: 2560
		\\height: 1440
		\\x: 1920
		\\y: 0
	actual == expected
}

## Private authority-taking implementations.
perform_read_clipboard! : Resource.Authority => Try(Str, Window.ClipboardReadError)
perform_read_clipboard! = |authority|
	match Host.window_read_clipboard!(authority) {
		# closed error union to open error union
		Ok(contents) => Ok(contents)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(Busy) => Err(Busy)
		Err(TooLarge) => Err(TooLarge)
		Err(Unavailable) => Err(Unavailable)
	}

perform_set_clipboard_text! : Resource.Authority, Str => Try({}, Window.ClipboardWriteError)
perform_set_clipboard_text! = |authority, text| match Host.window_set_clipboard_text!(authority, text) {
	Ok({}) => Ok({})
	Err(PermissionDenied) => Err(PermissionDenied)
	Err(TooLarge) => Err(TooLarge)
	Err(Unavailable) => Err(Unavailable)
}
