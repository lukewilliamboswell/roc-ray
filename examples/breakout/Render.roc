## Breakout drawing derived from loaded assets and the resulting world.
import rr.Color
import rr.Draw
import rr.Math
import rr.Text
import GameAssets
import Ball
import Bricks
import Game
import Court

Render := [].{

	## Draws one complete Breakout presentation frame from the resulting world.
	draw! : Draw.Frame, { assets : GameAssets, world : Game.World, elapsed : F32, hint : [ShowHint, HideHint] } => Try({}, [ScopeLimit])
	draw! = |frame, { assets, world, elapsed, hint }| {
		frame.clear!(field_bottom)
		draw_background!(frame)
		draw_hud!(frame, { assets, world, hint })
		draw_bricks!(frame, world.bricks)
		draw_glow!(frame, world)?
		draw_bodies!(frame, world)
		draw_state_overlay!(frame, { assets, world, elapsed })
		Ok({})
	}
}

## Paints the dark vertical gradient behind the cabinet.
draw_background! : Draw.Frame => {}
draw_background! = |frame|
	frame.rectangle_gradient_v!({ x: 0, y: 0, width: Court.width, height: Court.height, color_top: field_top, color_bottom: field_bottom })

## Draws additive neon halos behind the paddle and ball.
draw_glow! : Draw.Frame, Game.World => Try({}, [ScopeLimit])
draw_glow! = |frame, world|
	frame.with_blend_mode!(
		Draw.additive_blend,
		|glow_frame| {
			glow_frame.circle_gradient!({ center: world.paddle.rect().center(), radius: 90, color_inner: Color.with_alpha(paddle_neon, 95), color_outer: Color.with_alpha(paddle_neon, 0) })
			glow_frame.circle_gradient!({ center: world.ball.pos, radius: 46, color_inner: Color.with_alpha(ball_neon, 95), color_outer: Color.with_alpha(ball_neon, 0) })
			Ok({})
		},
	)

## Draws one colored brick with a bright top-edge sheen.
draw_brick! : Draw.Frame, Bricks.Brick => {}
draw_brick! = |frame, brick| {
	frame.rounded_rectangle!({ x: brick.rect.x, y: brick.rect.y, width: brick.rect.width, height: brick.rect.height, radius: 0.28, segments: 6, style: Draw.filled(Color.with_alpha(brick.color, 235)) })
	frame.rectangle!({ x: brick.rect.x + 5, y: brick.rect.y + 3, width: brick.rect.width - 10, height: 3, style: Draw.filled(Color.with_alpha(Color.white, 110)) })
}

## Draws every brick still remaining in the wall.
draw_bricks! : Draw.Frame, List(Bricks.Brick) => {}
draw_bricks! = |frame, bricks|
	for brick in bricks {
		draw_brick!(frame, brick)
	}

## Draws the solid paddle and ball over their glows.
draw_bodies! : Draw.Frame, Game.World => {}
draw_bodies! = |frame, world| {
	paddle = world.paddle.rect()
	frame.rounded_rectangle!({ x: paddle.x, y: paddle.y, width: paddle.width, height: paddle.height, radius: 0.5, segments: 8, style: Draw.filled(paddle_neon) })
	frame.rectangle!({ x: paddle.x + 8, y: paddle.y + 3, width: paddle.width - 16, height: 3, style: Draw.filled(Color.with_alpha(Color.white, 150)) })
	frame.circle!({ center: world.ball.pos, radius: Ball.radius, style: Draw.filled(ball_neon) })
	frame.circle!({ center: { x: world.ball.pos.x - 2, y: world.ball.pos.y - 2 }, radius: Ball.radius * 0.4, style: Draw.filled(Color.with_alpha(Color.white, 210)) })
}

## Draws the title, score, lives, boundary, controls hint, and optional FPS.
draw_hud! : Draw.Frame, { assets : GameAssets, world : Game.World, hint : [ShowHint, HideHint] } => {}
draw_hud! = |frame, { assets, world, hint }| {
	assets.title.draw!(frame, { position: { x: 44, y: 22 }, color: paddle_neon })
	frame.text!({ position: { x: 330, y: 26 }, text: "SCORE ${U64.to_str(world.score)}", size: 22, spacing: Draw.default_spacing, color: hud_color, font: Loaded(assets.font) })
	frame.text!({ position: { x: 560, y: 26 }, text: "LIVES ${U64.to_str(world.lives)}", size: 22, spacing: Draw.default_spacing, color: hud_color, font: Loaded(assets.font) })
	if (hint == HideHint) {} else frame.fps!({ position: { x: 730, y: 28 }, size: 18, color: hint_color })
	frame.line!({ start: { x: 44, y: Court.hud_line }, end: { x: Court.width - 44, y: Court.hud_line }, stroke: Draw.stroke(Color.from_hex_rgb(0x2a3566), 2) })
	assets.hint.draw!(frame, { position: { x: Court.width / 2, y: Court.height - 20 }, color: hint_color, align: { vertical: Middle, horizontal: Center } })
}

## Pulses waiting-screen text between translucent and opaque.
prompt_alpha : F32 -> U8
prompt_alpha = |elapsed| F32.to_u8_wrap(150 + 105 * (0.5 + 0.5 * F32.sin(elapsed * 3.4)))

## Draws the launch prompt or the appropriate finished-match banner.
draw_state_overlay! : Draw.Frame, { assets : GameAssets, world : Game.World, elapsed : F32 } => {}
draw_state_overlay! = |frame, { assets, world, elapsed }|
	match world.state {
		Ready => assets.launch_line.draw!(frame, { position: { x: Court.width * 0.5, y: 350 }, color: Color.with_alpha(hud_color, prompt_alpha(elapsed)), align: { vertical: Middle, horizontal: Center } })
		Playing => {}
		Won => draw_banner!(frame, { assets, line: assets.won_line, accent: Color.from_hex_rgb(0x4ce0b3), elapsed })
		GameOver => draw_banner!(frame, { assets, line: assets.over_line, accent: Color.from_hex_rgb(0xff4f7d), elapsed })
	}

## Draws a won or game-over panel with its restart prompt.
draw_banner! : Draw.Frame, { assets : GameAssets, line : Text.Prepared, accent : Color.Rgba, elapsed : F32 } => {}
draw_banner! = |frame, { assets, line, accent, elapsed }| {
	frame.rounded_rectangle!({ x: 190, y: 276, width: 420, height: 124, radius: 0.14, segments: 8, style: Draw.filled_and_outlined({ fill: Color.with_alpha(field_bottom, 232), outline: Color.with_alpha(accent, 120), thickness: 2 }) })
	line.draw!(frame, { position: { x: Court.width * 0.5, y: 318 }, color: accent, align: { vertical: Middle, horizontal: Center } })
	assets.restart_line.draw!(frame, { position: { x: Court.width * 0.5, y: 362 }, color: Color.with_alpha(hint_color, prompt_alpha(elapsed)), align: { vertical: Middle, horizontal: Center } })
}

field_top = Color.from_hex_rgb(0x161d3c)

field_bottom = Color.from_hex_rgb(0x05070f)

paddle_neon = Color.from_hex_rgb(0x38e8ff)

ball_neon = Color.from_hex_rgb(0xffe08a)

hud_color = Color.from_hex_rgb(0xd7e3ff)

hint_color = Color.from_hex_rgb(0x6d7aa8)
