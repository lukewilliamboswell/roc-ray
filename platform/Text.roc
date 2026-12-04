## Align and draw immediate text, or prepare it once to draw repeatedly without
## per-frame allocation.
##
## ```roc
## title = Text.Run.{ content: "Hello", font, size: 38 }.prepare!()?
## ```
##
## ```roc
## Text.Run.{ content: "Score", font, size: 24 }.draw!(frame, { position, color: Color.white, align: { vertical: Top, horizontal: Right } })
## ```
##
## ```roc
## model.title.draw!(frame, { position: { x: 400, y: 60 }, color: Color.white, align: { vertical: Top, horizontal: Center } })
## ```
##
## `Prepared.bounds` returns the measured size. `Placement.align` selects which
## point of those bounds its `position` identifies.
##
## Preparation is legal in `init!`, `update!`, and tasks, and refused in
## `render!`. Drawing requires `Draw.Frame` and is legal only in `render!`.
## Retain repeatedly drawn `Prepared` values in the model.
import Resource
import Color
import Draw
import Host
import Math
import Font as PlatformFont

Text := [].{

	## A host-owned font and immutable metric snapshot. This is the shared type
	## owned by the platform's `Font` module.
	Font : PlatformFont.Font

	## Which horizontal edge or centre of the text `position` names.
	HAlign : [Left, Center, Right]

	## Which vertical edge or centre of the text `position` names.
	VAlign : [Top, Middle, Bottom]

	## The point within the measured bounds that `position` names.
	Align : { vertical : VAlign, horizontal : HAlign }

	## Resource-free synthetic monospace font for pure layout tests.
	font_stub : Font
	font_stub = PlatformFont.stub

	## Everything a draw needs beyond the text itself: where to put it, what
	## colour to paint it, and which point of it `position` names.
	Placement := {
		position : Math.Vec2,
		color : Color.Rgba,
		align : Align ?? { vertical: Top, horizontal: Left },
	}

	## Text and its style, ready to draw or prepare. Constructing a run is pure.
	## Size and spacing use logical drawing units. For larger glyphs with
	## sharper edges, load the font at the size you plan to draw.
	Run := {
		content : Str,
		font : PlatformFont.Font,
		size : F32 ?? 20,
		spacing : F32 ?? Text.default_spacing,
	}.{

		## Measure this description from the font's immutable metric snapshot,
		## resolve `placement.align`, and draw it immediately.
		##
		## Legal in `render!` only. This is an alignment convenience for text
		## that does not need a retained `Prepared` resource; `frame.text!` is the
		## lower-level operation for callers that already resolved the origin.
		draw! : Run, Draw.Frame, Placement => {}
		draw! = |run, frame, placement| {
			measured = run.font.measure({ text: run.content, size: run.size, spacing: run.spacing })
			position = Text.origin_for(placement.position, measured, placement.align)
			frame.text!({
				position,
				text: run.content,
				size: run.size,
				spacing: run.spacing,
				color: placement.color,
				font: Loaded(run.font),
			})
		}

		## Cache immutable UTF-8 text, font and style, and measurement in the
		## host.
		##
		## Returns `FontUnavailable` if the font has no live host resource.
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		prepare! : Run => Try(Prepared, [FontUnavailable, ResourceLimit])
		prepare! = |run| {
			result = Host.text_prepare!({
				text: run.content,
				size: run.size,
				spacing: run.spacing,
				font: run.font.handle,
			})
			match result {
				# closed error union to open error union
				Ok(prepared_result) => Ok(
					Prepared.(
						{
							resource: prepared_result.prepared,
							measured: { width: prepared_result.width, height: prepared_result.height },
						},
					),
				)
				Err(ResourceLimit) => Err(ResourceLimit)
				Err(FontUnavailable) => Err(FontUnavailable)
			}
		}
	}

	## Host-owned immutable text. Its ARC handle retains any loaded font and its
	## cached native NUL-terminated bytes are reused by every draw.
	Prepared :: {
		resource : Resource.Prepared,
		measured : Math.Size,
	}.{

		## The size the host measured while preparing this text.
		##
		## Pure, and free: the measurement was taken once, at preparation. Use
		## it to size a panel around the text or to hit-test it, in `update!` as
		## readily as in `render!`.
		bounds : Prepared -> Math.Size
		bounds = |Prepared.(prepared)| prepared.measured

		## Draw this prepared text at a placement. Legal in `render!` only.
		draw! : Prepared, Draw.Frame, Placement => {}
		draw! = |Prepared.(prepared), _frame, placement| {
			position = Text.origin_for(placement.position, prepared.measured, placement.align)
			Host.draw_prepared_text!({ prepared: prepared.resource, position, color: placement.color })
		}

		## Resource-free prepared text for pure tests.
		##
		## Prepared text holds more than a handle: the host measured it once
		## while preparing it, and the value keeps that size. A stub has no
		## measurement to keep, so its `measured` bounds are zeroed -- `bounds()`
		## returns `{ width: 0, height: 0 }` and every alignment therefore
		## resolves to the placement point itself. Copy this value with the
		## bounds a test needs, the way the platform's
		## `Texture.stub` is copied with dimensions.
		##
		## The handle never resolves to a host resource, so drawing it is skipped
		## the way a released one is. Do not use it to test drawing, measurement,
		## or resource lifetime.
		stub : Prepared
		stub = Prepared.(
			{
				resource: Resource.Handle.stub({}),
				measured: { width: 0, height: 0 },
			},
		)
	}

	## The letter spacing a `Run` starts with, and what raylib's own text
	## drawing uses.
	default_spacing : F32
	default_spacing = Draw.default_spacing

	## How far the anchor named by an `Align` sits from the text's top-left
	## corner, for a text of this size. `origin_for` is what a draw uses; this
	## is the piece it is built from.
	align_offset : Math.Size, Align -> Math.Vec2
	align_offset = |size, align| {
		vertical = align.vertical
		horizontal = align.horizontal

		x = match horizontal {
			Left => 0
			Center => size.width * 0.5
			Right => size.width
		}

		y = match vertical {
			Top => 0
			Middle => size.height * 0.5
			Bottom => size.height
		}

		{ x, y }
	}

	## The top-left corner a text of this size must be drawn at for its `align`
	## anchor to land on `position`. Pure, so an app can compute the same box a draw
	## will occupy without drawing anything.
	origin_for : Math.Vec2, Math.Size, Align -> Math.Vec2
	origin_for = |position, size, align| {
		offset = Text.align_offset(size, align)
		{ x: position.x - offset.x, y: position.y - offset.y }
	}

}

## A top-left anchor has no offset.
expect Text.align_offset({ width: 100, height: 40 }, { vertical: Top, horizontal: Left }) == Math.zero

## A bottom-right anchor is offset by the full width and height.
expect Text.align_offset({ width: 100, height: 40 }, { vertical: Bottom, horizontal: Right }) == { x: 100, y: 40 }

## Middle-center alignment uses half the measured width and height.
expect Text.align_offset({ width: 100, height: 40 }, { vertical: Middle, horizontal: Center }) == { x: 50, y: 20 }

default_run : Text.Run
default_run = { content: "Sample", font: PlatformFont.stub }

## Text runs default to twenty logical units of size.
expect default_run.size == 20

## Text runs default to the platform's built-in glyph spacing.
expect default_run.spacing == Text.default_spacing

default_placement : Text.Placement
default_placement = { position: { x: 0, y: 0 }, color: Color.white }

## Placement defaults to the top-left anchor.
expect default_placement.align == { vertical: Top, horizontal: Left }

## Prepared text keeps the size the host measured while preparing it, and the
## stub has no measurement to keep. Zeroed bounds are the honest result: they
## say the value was never measured rather than inventing a size for it.
expect Text.Prepared.stub.bounds() == { width: 0, height: 0 }

## With no bounds, every alignment resolves to the placement point itself, which
## is what makes drawing a stub harmless in a layout that does happen to run.
expect Text.origin_for({ x: 40, y: 12 }, Text.Prepared.stub.bounds(), { vertical: Middle, horizontal: Center }) == { x: 40, y: 12 }

## Bottom-right alignment also leaves the position unchanged for empty bounds.
expect Text.origin_for({ x: 40, y: 12 }, Text.Prepared.stub.bounds(), { vertical: Bottom, horizontal: Right }) == { x: 40, y: 12 }
