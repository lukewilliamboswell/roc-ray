## Spark Run rendering derived only from loaded assets, level data, and world state.
import rr.Camera
import rr.Color
import rr.Draw
import rr.Math
import rr.Sprite
import rr.Text
import Game
import GameAssets
import Hazard
import Level
import Player
import Spark

Render := [].{
	window : { width : I32, height : I32 }
	window = { width: 800, height: 600 }

	## Draws one complete Spark Run presentation frame from the resulting world.
	draw! : Draw.Frame, { assets : GameAssets, level : Level, world : Game.World } => Try({}, [NonFiniteCamera, ScopeLimit, ZeroZoom])
	draw! = |frame, { assets, level, world }| {
		camera = Camera.follow(shaken_target(world), { screen: { x: screen_width, y: screen_height }, zoom: 0.82 })?
		viewport = camera.viewport({ x: screen_width, y: screen_height })
		frame.clear!(Color.from_hex_rgb(0x071018))
		frame.with_camera!(
			camera,
			|world_frame| {
				draw_world!(world_frame, { level, characters: assets.characters, tiles: assets.tiles, world, viewport, font: assets.font })
				Ok({})
			},
		)?
		draw_hud!(frame, { level, world, font: assets.font })
		Ok({})
	}
}

screen_width = Render.window.width.to_f32()

screen_height = Render.window.height.to_f32()

## Wraps a visual animation phase into the unit interval.
wrap_unit : F32 -> F32
wrap_unit = |value| if (value >= 1) value - 1 else if (value < 0) value + 1 else value

## Maps a wrapped visual phase to a back-and-forth amount.
ping_pong : F32 -> F32
ping_pong = |phase| if (phase < 0.5) phase * 2 else (1 - phase) * 2

## Derives the camera target and deterministic screen shake from the world.
shaken_target : Game.World -> Math.Vec2
shaken_target = |world| {
	amount = world.shake
	x_phase = ping_pong(wrap_unit(world.phase * 9.7))
	y_phase = ping_pong(wrap_unit(world.phase * 13.1 + 0.31))
	{
		x: world.player.pos.x + (x_phase - 0.5) * amount,
		y: world.player.pos.y + (y_phase - 0.5) * amount,
	}
}

## Draws every camera-space arena layer in back-to-front order.
draw_world! : Draw.Frame, { level : Level, characters : Draw.Texture, tiles : Draw.Texture, world : Game.World, viewport : Math.Rect, font : Text.Font } => {}
draw_world! = |frame, { level, characters, tiles, world, viewport, font }| {
	frame.rectangle_gradient_v!({ x: level.bounds.x, y: level.bounds.y, width: level.bounds.width, height: level.bounds.height, color_top: Color.from_hex_rgb(0x173833), color_bottom: Color.from_hex_rgb(0x132821) })
	level.tilemap.draw!(frame, { within: View(viewport) })
	draw_hazard_lanes!(frame, { level, phase: world.phase })
	draw_props!(frame, { level, tiles, viewport })
	frame.rectangle!({ x: level.bounds.x, y: level.bounds.y, width: level.bounds.width, height: level.bounds.height, style: Draw.outlined(Color.with_alpha(Color.white, 90), 6) })

	draw_spawn!(frame, { level, font })
	draw_exit!(frame, { level, world, font })
	draw_obstacles!(frame, { level, tiles, viewport })
	draw_sparks!(frame, { tiles, sparks: world.sparks, phase: world.phase, viewport })
	draw_hazards!(frame, { level, characters, phase: world.phase, viewport })
	draw_burst!(frame, world)
	draw_player!(frame, { characters, player: world.player })
}

tile_columns = 27.U64

## Maps a semantic decoration tile to its spritesheet identifier.
tile_id : Level.Tile -> U64
tile_id = |tile|
	match tile {
		TileFloor => 1
		TileBlockA => 156
		TileBlockB => 157
		TileMarker => 158
		TileRockA => 181
		TilePlantA => 183
		TilePlantB => 184
		TileFlowerA => 213
		TileFlowerB => 214
		TileCrystalA => 237
		TileCrystalB => 238
		TileSparkA => 239
		TileSparkB => 240
	}

## Returns the source rectangle for one decoration tile.
tile_source : Level.Tile -> Math.Rect
tile_source = |tile| {
	index = tile_id(tile) - 1
	Sprite.sheet_frame({ frame_size: { x: 64, y: 64 }, row: index // tile_columns, col: index % tile_columns })
}

## Builds a positioned tile sprite from the shared tile texture.
tile_sprite : { texture : Draw.Texture, tile : Level.Tile, position : Math.Vec2, scale : F32 } -> Draw.TextureDraw
tile_sprite = |{ texture: tiles, tile, position: pos, scale }|
	{ texture: tiles, source: Region(tile_source(tile)), placement: At(pos), scale: { x: scale, y: scale } }

## Draws one centered and rotated tile sprite.
draw_tile_centered! : Draw.Frame, { texture : Draw.Texture, tile : Level.Tile, position : Math.Vec2, scale : F32, rotation : F32 } => {}
draw_tile_centered! = |frame, { texture: tiles, tile, position: pos, scale, rotation }| frame.texture!({ ..tile_sprite({ texture: tiles, tile, position: pos, scale }), origin: Center, rotation })

## Draws the marked player spawn point.
draw_spawn! : Draw.Frame, { level : Level, font : Text.Font } => {}
draw_spawn! = |frame, { level, font }| {
	frame.circle_gradient!({ center: level.spawn, radius: 72, color_inner: Color.with_alpha(Color.from_hex_rgb(0x2a9d8f), 120), color_outer: Color.with_alpha(Color.from_hex_rgb(0x2a9d8f), 0) })
	frame.circle!({ center: level.spawn, radius: 42, style: Draw.filled_and_outlined({ fill: Color.from_hex_rgb(0x2a9d8f), outline: Color.white, thickness: 4 }) })
	Text.Run.{ content: "START", font, size: 18 }
		.draw!(frame, { position: { x: level.spawn.x, y: level.spawn.y + 63 }, color: Color.with_alpha(Color.white, 190), align: { vertical: Top, horizontal: Center } })
}

## Draws the locked or open exit and its label.
draw_exit! : Draw.Frame, { level : Level, world : Game.World, font : Text.Font } => {}
draw_exit! = |frame, { level, world, font }| {
	is_open = world.gate.is_open()
	color = if (is_open) Color.from_hex_rgb(0xf9c74f) else Color.from_hex_rgb(0x576066)
	halo = if (is_open) Color.with_alpha(color, 95) else Color.with_alpha(Color.black, 70)
	frame.circle_gradient!({ center: level.exit_center, radius: 82 + world.gate_flash * 28, color_inner: halo, color_outer: Color.with_alpha(color, 0) })
	frame.circle!({ center: level.exit_center, radius: level.exit_radius, style: Draw.filled_and_outlined({ fill: Color.with_alpha(color, 190), outline: Color.white, thickness: 4 }) })
	Text.Run.{ content: if (is_open) "EXIT OPEN" else "LOCKED EXIT", font, size: 19 }
		.draw!(frame, { position: { x: level.exit_center.x, y: level.exit_center.y + 74 }, color: Color.white, align: { vertical: Top, horizontal: Center } })
}

## Draws one solid obstacle and its decorative tile.
draw_obstacle! : Draw.Frame, { tiles : Draw.Texture, obstacle : Level.Obstacle } => {}
draw_obstacle! = |frame, { tiles, obstacle }| {
	rect = obstacle.rect
	frame.rounded_rectangle!({ x: rect.x, y: rect.y, width: rect.width, height: rect.height, radius: 14, segments: 8, style: Draw.filled_and_outlined({ fill: Color.with_alpha(Color.from_hex_rgb(0x23342d), 235), outline: Color.from_hex_rgb(0xa3b18a), thickness: 4 }) })
	draw_tile_centered!(frame, { texture: tiles, tile: obstacle.tile, position: obstacle.center(), scale: 1.25, rotation: obstacle.rotation })
}

## Draws visible solid obstacles inside the camera viewport.
draw_obstacles! : Draw.Frame, { level : Level, tiles : Draw.Texture, viewport : Math.Rect } => {}
draw_obstacles! = |frame, { level, tiles, viewport }| {
	for obstacle in level.obstacles {
		rect = obstacle.rect
		visual_bounds = Math.rect(rect.x - 48, rect.y - 48, rect.width + 96, rect.height + 96)
		if visual_bounds.overlaps(viewport) {
			draw_obstacle!(frame, { tiles, obstacle })
		}
	}
}

## Draws visible non-solid level decorations.
draw_props! : Draw.Frame, { level : Level, tiles : Draw.Texture, viewport : Math.Rect } => {}
draw_props! = |frame, { level, tiles, viewport }| {
	for decoration in level.decorations {
		if Math.Circle.{ center: decoration.pos, radius: 48 * decoration.scale }.overlaps_rect(viewport) {
			draw_tile_centered!(frame, { texture: tiles, tile: decoration.tile, position: decoration.pos, scale: decoration.scale, rotation: decoration.rotation })
		}
	}
}

## Draws one rotating collectible spark and its glow.
draw_spark! : Draw.Frame, { tiles : Draw.Texture, spark : Spark, phase : F32 } => {}
draw_spark! = |frame, { tiles, spark, phase }| {
	tile = if (spark.id % 2 == 0) TileSparkA else TileSparkB
	rotation = phase * 160 + U64.to_f32(spark.id) * 19
	pulse = 1 + ping_pong(wrap_unit(phase * 2 + U64.to_f32(spark.id) * 0.09)) * 0.1
	frame.circle_gradient!({ center: spark.pos, radius: Spark.radius * 2 * pulse, color_inner: Color.with_alpha(Color.from_hex_rgb(0xf9c74f), 55), color_outer: Color.with_alpha(Color.from_hex_rgb(0xf9c74f), 0) })
	frame.circle!({ center: spark.pos, radius: Spark.radius + 4 * pulse, style: Draw.outlined(Color.with_alpha(Color.white, 110), 3) })
	draw_tile_centered!(frame, { texture: tiles, tile, position: spark.pos, scale: 0.72 * pulse, rotation })
}

## Draws the collectible sparks visible in the camera viewport.
draw_sparks! : Draw.Frame, { tiles : Draw.Texture, sparks : List(Spark), phase : F32, viewport : Math.Rect } => {}
draw_sparks! = |frame, { tiles, sparks, phase, viewport }| {
	for spark in sparks {
		if Math.Circle.{ center: spark.pos, radius: Spark.radius * 2.2 }.overlaps_rect(viewport) {
			draw_spark!(frame, { tiles, spark, phase })
		}
	}
}

## Draws each hazard route and its moving glow.
draw_hazard_lanes! : Draw.Frame, { level : Level, phase : F32 } => {}
draw_hazard_lanes! = |frame, { level, phase }| {
	for hazard in level.hazards {
		pos = hazard.pos(phase)
		frame.line!({ start: hazard.lane_start(), end: hazard.lane_end(), stroke: Draw.stroke(Color.with_alpha(hazard.color, 48), 10) })
		frame.circle_gradient!({ center: pos, radius: hazard.radius * 1.9, color_inner: Color.with_alpha(hazard.color, 54), color_outer: Color.with_alpha(hazard.color, 0) })
	}
}

robot_source : Math.Rect
robot_source = Math.rect(458, 88, 33, 43)

## Draws one moving hazard robot and collision outline.
draw_hazard! : Draw.Frame, { characters : Draw.Texture, hazard : Hazard, phase : F32 } => {}
draw_hazard! = |frame, { characters, hazard, phase }| {
	pos = hazard.pos(phase)
	sprite : Draw.TextureDraw
	sprite = { texture: characters, source: Region(robot_source), placement: At(pos), scale: { x: 1.38, y: 1.38 }, origin: Center }

	frame.texture!(sprite)
	frame.circle!({ center: pos, radius: hazard.radius, style: Draw.outlined(Color.with_alpha(Color.white, 170), 3) })
}

## Draws moving hazards visible in the camera viewport.
draw_hazards! : Draw.Frame, { level : Level, characters : Draw.Texture, phase : F32, viewport : Math.Rect } => {}
draw_hazards! = |frame, { level, characters, phase, viewport }| {
	for hazard in level.hazards {
		pos = hazard.pos(phase)
		if Math.Circle.{ center: pos, radius: F32.max(hazard.radius + 3, 34) }.overlaps_rect(viewport) {
			draw_hazard!(frame, { characters, hazard, phase })
		}
	}
}

## Returns one of eight radial collection-burst directions.
burst_direction : U64 -> Math.Vec2
burst_direction = |index|
	match index % 8 {
		0 => { x: 1, y: 0 }
		1 => { x: 0.7, y: 0.7 }
		2 => { x: 0, y: 1 }
		3 => { x: -0.7, y: 0.7 }
		4 => { x: -1, y: 0 }
		5 => { x: -0.7, y: -0.7 }
		6 => { x: 0, y: -1 }
		_ => { x: 0.7, y: -0.7 }
	}

## Draws the active spark collection burst.
draw_burst! : Draw.Frame, Game.World => {}
draw_burst! = |frame, world| {
	if world.burst_timer > 0 {
		progress = 1 - world.burst_timer / Game.burst_duration
		for index in 0.U64..<6 {
			dir = burst_direction(index)
			pos = world.burst_pos.add(dir.scale(18 + progress * 58))
			size = 6 + ping_pong(wrap_unit(world.phase * 5 + U64.to_f32(index) * 0.11)) * 3
			frame.circle!({ center: pos, radius: size, style: Draw.filled(Color.with_alpha(Color.from_hex_rgb(0xf9c74f), if (world.burst_timer > 0.18) 135 else 70)) })
		}
	}
}

player_source : Math.Rect
player_source = Math.rect(0, 0, 52, 43)

## Draws the player sprite, dash glow, and collision outline.
draw_player! : Draw.Frame, { characters : Draw.Texture, player : Player } => {}
draw_player! = |frame, { characters, player }| {
	tint = if (player.invulnerability > 0) Color.with_alpha(Color.white, 150) else Color.white
	scale = if (player.is_dashing()) 1.3 else 1.22
	sprite : Draw.TextureDraw
	sprite = { texture: characters, source: Region(player_source), placement: At(player.pos), scale: { x: scale, y: scale }, origin: Center, rotation: player.rotation(), tint }

	frame.circle!({ center: { x: player.pos.x + 5, y: player.pos.y + 7 }, radius: Player.radius + 6, style: Draw.filled(Color.with_alpha(Color.black, 85)) })
	if player.is_dashing() {
		trail_center = player.pos.add(player.facing_direction().scale(-38))
		frame.circle_gradient!({ center: trail_center, radius: 44, color_inner: Color.with_alpha(Color.from_hex_rgb(0x43aa8b), 55), color_outer: Color.with_alpha(Color.from_hex_rgb(0x43aa8b), 0) })
		frame.circle_gradient!({ center: player.pos, radius: 54, color_inner: Color.with_alpha(Color.from_hex_rgb(0x43aa8b), 70), color_outer: Color.with_alpha(Color.from_hex_rgb(0x43aa8b), 0) })
	} else {
		{}
	}
	frame.texture!(sprite)
	frame.circle!({ center: player.pos, radius: Player.radius, style: Draw.outlined(Color.with_alpha(Color.white, 180), 2) })
}

## Draws a normalized rounded HUD progress bar.
draw_bar! : Draw.Frame, { x : F32, y : F32, width : F32, height : F32, amount : F32, color : Color.Rgba } => {}
draw_bar! = |frame, { x, y, width, height, amount, color }| {
	frame.rounded_rectangle!({ x, y, width, height, radius: 5, segments: 6, style: Draw.filled(Color.with_alpha(Color.black, 130)) })
	frame.rounded_rectangle!({ x, y, width: width * Math.clamp(amount, { min: 0, max: 1 }), height, radius: 5, segments: 6, style: Draw.filled(color) })
}

## Draws score, lives, dash charge, damage flash, and end state.
draw_hud! : Draw.Frame, { level : Level, world : Game.World, font : Text.Font } => {}
draw_hud! = |frame, { level, world, font }| {
	is_open = world.gate.is_open()

	frame.rectangle_gradient_v!({ x: 0, y: 0, width: screen_width, height: 76, color_top: Color.with_alpha(Color.black, 220), color_bottom: Color.with_alpha(Color.black, 125) })
	frame.text!({ position: { x: 22, y: 16 }, text: "Spark Run", size: 27, spacing: Draw.default_spacing, color: Color.white, font: Loaded(font) })
	frame.text!({ position: { x: 195, y: 18 }, text: "Sparks ${world.score.to_str()}/${level.spark_total.to_str()}", size: 20, spacing: Draw.default_spacing, color: Color.from_hex_rgb(0xf9c74f), font: Loaded(font) })
	frame.text!({ position: { x: 382, y: 18 }, text: "Lives ${world.lives.to_str()}", size: 20, spacing: Draw.default_spacing, color: Color.light_gray, font: Loaded(font) })
	frame.text!({ position: { x: 510, y: 18 }, text: if (is_open) "Gate open" else "Collect all sparks", size: 20, spacing: Draw.default_spacing, color: if (is_open) Color.from_hex_rgb(0x90be6d) else Color.light_gray, font: Loaded(font) })
	frame.fps!({ position: { x: 735, y: 20 }, size: 18, color: Color.gray })
	draw_bar!(frame, { x: 196, y: 48, width: 170, height: 9, amount: U64.to_f32(world.score) / U64.to_f32(level.spark_total), color: Color.from_hex_rgb(0xf9c74f) })
	draw_bar!(frame, { x: 510, y: 48, width: 120, height: 9, amount: world.player.dash_charge(), color: Color.from_hex_rgb(0x43aa8b) })
	frame.text!({ position: { x: 640, y: 43 }, text: if (world.player.is_dash_ready()) "SPACE dash" else "charging", size: 16, spacing: Draw.default_spacing, color: Color.light_gray, font: Loaded(font) })

	if world.flash > 0 {
		frame.rectangle!({ x: 0, y: 0, width: screen_width, height: screen_height, style: Draw.filled(Color.with_alpha(Color.red, if (world.flash > 0.45) 120 else 70)) })
	} else {
		{}
	}

	match world.state {
		Playing => {}
		Won => draw_modal!(frame, { font, title: "All sparks recovered", subtitle: "Press SPACE to run again", accent: Color.from_hex_rgb(0x43aa8b) })
		GameOver => draw_modal!(frame, { font, title: "Spark Run ended", subtitle: "Press SPACE to restart", accent: Color.from_hex_rgb(0xf94144) })
	}
}

## Draws a centered win or game-over modal.
draw_modal! : Draw.Frame, { font : Text.Font, title : Str, subtitle : Str, accent : Color.Rgba } => {}
draw_modal! = |frame, { font, title, subtitle, accent }| {
	frame.rectangle!({ x: 0, y: 0, width: screen_width, height: screen_height, style: Draw.filled(Color.with_alpha(Color.black, 120)) })
	frame.rounded_rectangle!({ x: 185, y: 226, width: 430, height: 152, radius: 8, segments: 8, style: Draw.filled_and_outlined({ fill: Color.with_alpha(Color.black, 230), outline: accent, thickness: 4 }) })
	Text.Run.{ content: title, font, size: 30 }.draw!(frame, { position: { x: screen_width * 0.5, y: 276 }, color: Color.white, align: { vertical: Middle, horizontal: Center } })
	Text.Run.{ content: subtitle, font, size: 21 }.draw!(frame, { position: { x: screen_width * 0.5, y: 326 }, color: Color.light_gray, align: { vertical: Middle, horizontal: Center } })
}
