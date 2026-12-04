## Pure helpers for texture sprites and simple animations.
##
## Compute spritesheet source regions and animation in application state.
## Draw each chosen region with `frame.texture!` and `Region(rect)`.
import Math

Sprite := [].{

	## Frame index and elapsed-time state for a regular spritesheet animation.
	Animation : {
		frame : U64,
		frame_count : U64,
		fps : F32,
		elapsed : F32,
	}

	## Return a source rectangle for a regular grid spritesheet.
	sheet_frame : { frame_size : Math.Vec2, row : U64, col : U64 } -> Math.Rect
	sheet_frame = |config| {
		x: U64.to_f32(config.col) * config.frame_size.x,
		y: U64.to_f32(config.row) * config.frame_size.y,
		width: config.frame_size.x,
		height: config.frame_size.y,
	}

	## Create animation state at its first frame.
	animation : { frame_count : U64, fps : F32 } -> Animation
	animation = |config| {
		frame: 0,
		frame_count: config.frame_count,
		fps: config.fps,
		elapsed: 0,
	}

	## Advance animation state by elapsed seconds without allocating.
	step : Animation, F32 -> Animation
	step = |animation_state, dt| {
		if animation_state.frame_count <= 1 or animation_state.fps <= 0 {
			animation_state
		} else {
			period = 1 / animation_state.fps
			elapsed = animation_state.elapsed + dt
			if elapsed >= period {
				{
					..animation_state,
					frame: (animation_state.frame + 1) % animation_state.frame_count,
					elapsed: elapsed - period,
				}
			} else {
				{ ..animation_state, elapsed }
			}
		}
	}

	## Return the current frame's source rectangle for a spritesheet row.
	animation_source : Animation, { frame_size : Math.Vec2, row : U64 } -> Math.Rect
	animation_source = |animation_state, config| {
		frame = if (animation_state.frame_count == 0) 0 else animation_state.frame % animation_state.frame_count
		Sprite.sheet_frame({ frame_size: config.frame_size, row: config.row, col: frame })
	}

}

## A spritesheet cell is offset by its column and row.
expect Sprite.sheet_frame({ frame_size: { x: 16, y: 24 }, row: 2, col: 3 }) == Math.rect(48, 48, 16, 24)

## The animation advances after a frame period.
expect (Sprite.step(Sprite.animation({ frame_count: 4, fps: 10 }), 0.11)).frame == 1

## The animation selects the source cell in its row.
expect Sprite.animation_source(Sprite.animation({ frame_count: 4, fps: 10 }), { frame_size: { x: 16, y: 16 }, row: 2 }) == Math.rect(0, 32, 16, 16)
