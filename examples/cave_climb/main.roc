## A platform game with a mirror-bouncing laser and a spring-like grapple.
## Move with A/D or the arrow keys, jump with Space, aim with the mouse, use the
## laser with the left button, grapple with the right button, and quit with
## Escape. It demonstrates tilemaps, collision and movement, cameras, sprites,
## and calculations for the two tools.
app [Model, program] {
	rr: platform "../../platform/main.roc",
}

import rr.App
import rr.Assets
import rr.Files
import rr.Camera
import rr.Color
import rr.Draw
import rr.Text
import rr.Devices
import rr.Math
import rr.Physics
import rr.Sprite
import rr.Tilemap
import rr.Trace
import Cave

GameState : Cave.GameState

LaserSegment : Cave.LaserSegment

LaserState : Cave.LaserState

LaserTrace : Cave.LaserTrace

HookProjectile : Cave.HookProjectile

HookLatch : Cave.HookLatch

HookState : Cave.HookState

Mirror : Cave.Mirror

MirrorHit : Cave.MirrorHit

LaserHit : Cave.LaserHit

ToolInput : Cave.ToolInput

Gem : Cave.Gem

Danger : Cave.Danger

Enemy : Cave.Enemy

Level : Cave.Level

Player : Cave.Player

World : Cave.World

## The Model is defined in the nearby `Cave` module and retained between
## updates. It groups loaded drawing resources with the level and changing
## world state so movement, tools, and rendering all use the same game state.
Model : Cave.Model

program = { init!, update!, render! }

screen_w = 800.F32

screen_h = 600.F32

## The map's name inside the asset store.
map_path : Files.RelativePath
map_path = "cave_climb.tmx"

player_width = 42.F32

player_height = 58.F32

half_player_w : F32
half_player_w = player_width * 0.5

half_player_h : F32
half_player_h = player_height * 0.5

move_speed = 315.F32

gravity = -2100.F32

jump_velocity = 920.F32

max_fall_speed = -980.F32

gem_radius = 34.F32

checkpoint_radius = 38.F32

goal_radius = 54.F32

laser_range = 780.F32

laser_step = 10.F32

laser_bounce_limit = 5.U64

laser_player_radius = 17.F32

laser_reflect_nudge = 12.F32

mirror_thickness = 9.F32

hook_launch_speed = 1040.F32

hook_max_range = 980.F32

hook_max_age = 1.35.F32

hook_collision_step = 9.F32

hook_spring_strength = 18.F32

hook_damping = 3.2.F32

hook_max_acceleration = 3200.F32

ground_control = 90.F32

air_control = 20.F32

ground_friction = 70.F32

air_drag = 0.35.F32

## Where the game's assets live, relative to the example directory it runs from.
## The config declares this directory, read-only, and nothing else on disk.
asset_root = "assets"

init! : App.Init(Model, _)
init! = App.init(
	{
		title: "RocRay Cave Climb",
		frame_pacing: Capped(120),
		permissions: [Directory({ path: asset_root, mode: ReadOnly })],
	},
	|io| {
		assets = Assets.open!(io.files().open_dir_read!(asset_root)?, IgnoreManifest)?
		tiles = Assets.load_texture!(assets, "kenney-platformer/spritesheet-tiles-default.png")?
		characters = Assets.load_texture!(assets, "kenney-platformer/spritesheet-characters-default.png")?
		enemies_texture = Assets.load_texture!(assets, "kenney-platformer/spritesheet-enemies-default.png")?
		background = Assets.load_texture!(assets, "kenney-platformer/background_color_hills.png")?
		source = Tilemap.load_tmx!(assets, map_path)?
		tilemap = Tilemap.build(
			source,
			{
				tilesets: [{ first_gid: 1, texture: tiles }],
				layer_roles: [
					{ name: "Platforms", role: Solid },
					{ name: "Hazards", role: Drawn },
				],
				object_roles: [
					{ key: "spawn", role: Spawn },
					{ key: "gem", role: Collectible },
					{ key: "hazard", role: Hazard },
					{ key: "checkpoint", role: Checkpoint },
					{ key: "goal", role: Goal },
				],
			},
		)?
		level = level_from_tilemap(tilemap)?
		Ok({ font: Draw.read_builtin_font!(), tiles, characters, enemies_texture, background, level, world: new_world(level) })
	},
)

new_world : Level -> World
new_world = |level| {
	player: Cave.Player.new(level.spawn),
	gems: level.gems,
	collected: 0,
	enemies: level.enemy_spawns,
	checkpoint: level.spawn,
	lives: 3,
	state: Playing,
	phase: 0,
	flash: 0,
	laser: Cave.LaserState.inactive,
	hook: HookIdle,
}

level_from_tilemap : Tilemap -> Try(Level, [InvalidMapProperty({ object_id : U64, name : Str })])
level_from_tilemap = |tilemap| {
	spawn = Cave.Space.map_to_world(object_role_center_or(tilemap, Spawn, { x: 160, y: 2520 }))
	goal = Cave.Space.map_to_world(object_role_center_or(tilemap, Goal, { x: 832, y: 260 }))

	Ok({
		tilemap,
		spawn,
		goal,
		gems: gems_from_tilemap(tilemap),
		hazards: hazards_from_tilemap(tilemap)?,
		mirrors: mirrors_from_tilemap(tilemap)?,
		enemy_spawns: enemies_from_tilemap(tilemap)?,
		checkpoints: checkpoints_from_tilemap(tilemap),
		bounds: tilemap.world_bounds(),
	})
}

object_role_center_or : Tilemap, Tilemap.ObjectRole, Math.Vec2 -> Math.Vec2
object_role_center_or = |tilemap, role, fallback|
	match tilemap.first_object(role) {
		Ok(object) => tilemap.object_world_center(object)
		Err(_) => fallback
	}

gems_from_tilemap : Tilemap -> List(Gem)
gems_from_tilemap = |tilemap| {
	var $gems = []
	for object in tilemap.objects_with_role(Collectible) {
		$gems = List.append($gems, { id: object.id, pos: Cave.Space.map_to_world(tilemap.object_world_center(object)), taken: Bool.False })
	}
	$gems
}

hazards_from_tilemap : Tilemap -> Try(List(Danger), [InvalidMapProperty({ object_id : U64, name : Str })])
hazards_from_tilemap = |tilemap| {
	var $hazards = []
	for object in tilemap.objects_with_role(Hazard) {
		$hazards = List.append(
			$hazards,
			{
				pos: Cave.Space.map_to_world(tilemap.object_world_center(object)),
				radius: numeric_property(tilemap, object, "radius", 30)?,
			},
		)
	}
	Ok($hazards)
}

mirrors_from_tilemap : Tilemap -> Try(List(Mirror), [InvalidMapProperty({ object_id : U64, name : Str })])
mirrors_from_tilemap = |tilemap| {
	var $mirrors = []
	for object in tilemap.objects_typed("mirror") {
		center = tilemap.object_world_center(object)
		length = numeric_property(tilemap, object, "length", F32.max(F32.max(object.width, object.height), 88))?
		$mirrors = List.append(
			$mirrors,
			{
				id: object.id,
				pos: Cave.Space.map_to_world(center),
				length,
				base_turn: numeric_property(tilemap, object, "turn", object.rotation / 360)?,
				spin: numeric_property(tilemap, object, "spin", 0.22)?,
			},
		)
	}
	Ok(if (List.len($mirrors) == 0) default_mirrors else $mirrors)
}

enemies_from_tilemap : Tilemap -> Try(List(Enemy), [InvalidMapProperty({ object_id : U64, name : Str })])
enemies_from_tilemap = |tilemap| {
	var $enemies = []
	for object in tilemap.objects_typed("enemy") {
		$enemies = List.append(
			$enemies,
			{
				id: object.id,
				pos: Cave.Space.map_to_world(tilemap.object_world_center(object)),
				radius: numeric_property(tilemap, object, "radius", 28)?,
				alive: Bool.True,
			},
		)
	}
	Ok(if (List.len($enemies) == 0) default_enemies else $enemies)
}

## Read an optional authored number, rejecting a property of another type.
numeric_property : Tilemap, Tilemap.Object, Str, F32 -> Try(F32, [InvalidMapProperty({ object_id : U64, name : Str })])
numeric_property = |tilemap, object, name, fallback|
	match tilemap.object_property(object, name) {
		Ok(Number(value)) => Ok(value)
		Ok(Integer(value)) => Ok(I64.to_f32(value))
		Ok(_) => Err(InvalidMapProperty({ object_id: object.id, name }))
		Err(NotFound) => Ok(fallback)
	}

default_mirrors : List(Mirror)
default_mirrors = [
	{ id: 900, pos: Cave.Space.map_to_world({ x: 365, y: 2295 }), length: 118, base_turn: 0.08, spin: 0.18 },
	{ id: 901, pos: Cave.Space.map_to_world({ x: 600, y: 1880 }), length: 104, base_turn: 0.32, spin: -0.16 },
	{ id: 902, pos: Cave.Space.map_to_world({ x: 700, y: 1240 }), length: 108, base_turn: 0.16, spin: 0.22 },
]

default_enemies : List(Enemy)
default_enemies = [
	{ id: 920, pos: Cave.Space.map_to_world({ x: 705, y: 2260 }), radius: 24, alive: Bool.True },
	{ id: 921, pos: Cave.Space.map_to_world({ x: 760, y: 1370 }), radius: 24, alive: Bool.True },
	{ id: 922, pos: Cave.Space.map_to_world({ x: 570, y: 820 }), radius: 24, alive: Bool.True },
]

checkpoints_from_tilemap : Tilemap -> List(Physics.Point)
checkpoints_from_tilemap = |tilemap| {
	var $checkpoints = []
	for object in tilemap.objects_with_role(Checkpoint) {
		$checkpoints = List.append($checkpoints, Cave.Space.map_to_world(tilemap.object_world_center(object)))
	}
	$checkpoints
}

axis : Bool, Bool -> F32
axis = |negative, positive| if (negative) -1 else if (positive) 1 else 0

input_axis : Devices.Snapshot -> F32
input_axis = |input| {
	left = input.is_key_down(KeyLeft) or input.is_key_down(KeyA)
	right = input.is_key_down(KeyRight) or input.is_key_down(KeyD)
	axis(left, right)
}

physics_distance : Physics.Point, Physics.Point -> F32
physics_distance = |a, b| a.distance(b)

tick_timer : F32, F32 -> F32
tick_timer = |timer, dt| if (timer <= dt) 0 else timer - dt

wrap_unit : F32 -> F32
wrap_unit = |value| if (value >= 1) value - 1 else if (value < 0) value + 1 else value

ping_pong : F32 -> F32
ping_pong = |phase| if (phase < 0.5) phase * 2 else (1 - phase) * 2

screen_to_map : Camera.Camera2D, Math.Vec2 -> Math.Vec2
screen_to_map = |camera, screen| camera.screen_to_world(screen)

tool_input : Devices.Snapshot, Camera.Camera2D -> ToolInput
tool_input = |input, camera| {
	aim = Cave.Space.map_to_world(screen_to_map(camera, { x: input.mouse.x, y: input.mouse.y }))
	{
		aim,
		laser_down: input.mouse.is_button_down(Left),
		hook_down: input.mouse.is_button_down(Right),
		hook_pressed: input.mouse.is_button_pressed(Right),
	}
}

player_rect_at : Physics.Point -> Math.Rect
player_rect_at = |pos| {
	map_pos = Cave.Space.world_to_map(pos)
	Math.rect(map_pos.x - half_player_w, map_pos.y - half_player_h, player_width, player_height)
}

solid_probe : Level, Physics.Point -> Bool
solid_probe = |level, point|
	match level.tilemap.tile_at_world(Cave.Space.world_to_map(point)) {
		Solid => True
		Open | OutOfBounds => False
	}

player_hits_solid : Level, Physics.Point, F32 -> Bool
player_hits_solid = |level, pos, bottom_inset| {
	coords = pos.coords()
	left = coords.x - half_player_w + 4
	right = coords.x + half_player_w - 4
	top = coords.y + half_player_h - 4
	bottom = coords.y - half_player_h + bottom_inset

	solid_probe(level, Physics.point(left, top, 0))
		or solid_probe(level, Physics.point(right, top, 0))
		or solid_probe(level, Physics.point(left, bottom, 0))
		or solid_probe(level, Physics.point(right, bottom, 0))
}

MoveYResult : {
	pos : Physics.Point,
	velocity_y : F32,
	grounded : Bool,
}

move_x : Level, Physics.Point, F32 -> Physics.Point
move_x = |level, pos, dx| {
	candidate = pos.add(Physics.vector(dx, 0, 0))
	if (player_hits_solid(level, candidate, 2)) pos else candidate
}

move_y : Level, Physics.Point, F32, F32 -> MoveYResult
move_y = |level, pos, dy, velocity_y| {
	candidate = pos.add(Physics.vector(0, dy, 0))
	if player_hits_solid(level, candidate, 0) {
		{ pos, velocity_y: 0, grounded: velocity_y < 0 }
	} else {
		{ pos: candidate, velocity_y, grounded: Bool.False }
	}
}

direction_to : Physics.Point, Physics.Point, F32 -> Physics.Vector
direction_to = |origin, target, fallback_facing| {
	offset = target.sub(origin)
	if offset.length() == 0 {
		Physics.vector(fallback_facing, 0.18, 0).normalize()
	} else {
		offset.normalize()
	}
}

point_along : Physics.Point, Physics.Vector, F32 -> Physics.Point
point_along = |origin, direction, distance| origin.add(direction.scale(distance))

solid_hit_along : Level, Physics.Point, Physics.Vector, F32, F32 -> Try(Physics.Point, [NoHit])
solid_hit_along = |level, origin, direction, max_distance, step| solid_hit_at(level, origin, direction, max_distance, step, step)

solid_hit_at : Level, Physics.Point, Physics.Vector, F32, F32, F32 -> Try(Physics.Point, [NoHit])
solid_hit_at = |level, origin, direction, max_distance, step, distance| {
	if distance >= max_distance {
		end = point_along(origin, direction, max_distance)
		if (solid_probe(level, end)) Ok(end) else Err(NoHit)
	} else {
		probe = point_along(origin, direction, distance)
		if solid_probe(level, probe) {
			Ok(probe)
		} else {
			solid_hit_at(level, origin, direction, max_distance, step, distance + step)
		}
	}
}

mirror_hit_at : List(Mirror), F32, Physics.Point -> Try(MirrorHit, [NoHit])
mirror_hit_at = |mirrors, phase, point| {
	var $hit = Err(NoHit)
	for mirror in mirrors {
		match $hit {
			Ok(_) => {}
			Err(_) => {
				segment = mirror.segment(phase)
				if segment.distance_to(point) <= mirror_thickness {
					$hit = Ok({ point, normal: mirror.normal(phase) })
				}
			}
		}
	}
	$hit
}

enemy_hit_at : List(Enemy), Physics.Point -> Try({ point : Physics.Point, id : U64 }, [NoHit])
enemy_hit_at = |enemies, point| {
	var $hit = Err(NoHit)
	for enemy in enemies {
		match $hit {
			Ok(_) => {}
			Err(_) => if enemy.is_hit_at(point) {
				$hit = Ok({ point, id: enemy.id })
			}
		}
	}
	$hit
}

laser_probe_hit : Level, List(Enemy), Player, Physics.Point, F32, Bool -> LaserHit
laser_probe_hit = |level, enemies, player, probe, phase, can_hit_player| {
	if can_hit_player and physics_distance(player.pos, probe) <= laser_player_radius {
		HitPlayer(probe)
	} else {
		match enemy_hit_at(enemies, probe) {
			Ok(hit) => HitEnemy(hit)
			Err(_) =>
				match mirror_hit_at(level.mirrors, phase, probe) {
					Ok(hit) => HitMirror(hit)
					Err(_) => if (solid_probe(level, probe)) HitSolid(probe) else HitNone(probe)
				}
		}
	}
}

cast_laser : Level, List(Enemy), Player, Physics.Point, Physics.Vector, F32, F32, Bool, F32 -> LaserHit
cast_laser = |level, enemies, player, origin, direction, phase, remaining, can_hit_player, distance| {
	if distance >= remaining {
		HitNone(point_along(origin, direction, remaining))
	} else {
		probe = point_along(origin, direction, distance)
		hit = laser_probe_hit(level, enemies, player, probe, phase, can_hit_player)
		match hit {
			HitNone(_) => cast_laser(level, enemies, player, origin, direction, phase, remaining, can_hit_player, distance + laser_step)
			_ => hit
		}
	}
}

laser_trace_from : Level, List(Enemy), Player, Physics.Point, Physics.Vector, F32, F32, U64, Bool, List(LaserSegment), List(U64), Bool -> LaserTrace
laser_trace_from = |level, enemies, player, origin, direction, phase, remaining, bounces, can_hit_player, segments, killed, hit_player| {
	if remaining <= 0 {
		{ segments, killed, hit_player }
	} else {
		match cast_laser(level, enemies, player, origin, direction, phase, remaining, can_hit_player, laser_step) {
			HitNone(end) => { segments: List.append(segments, { start: origin, end }), killed, hit_player }
			HitSolid(end) => { segments: List.append(segments, { start: origin, end }), killed, hit_player }
			HitEnemy(hit) => { segments: List.append(segments, { start: origin, end: hit.point }), killed: List.append(killed, hit.id), hit_player }
			HitPlayer(end) => { segments: List.append(segments, { start: origin, end }), killed, hit_player: Bool.True }
			HitMirror(hit) => {
				next_segments = List.append(segments, { start: origin, end: hit.point })
				remaining_after_hit = remaining - physics_distance(origin, hit.point)
				reflected = direction.reflect(hit.normal).normalize()

				if bounces >= laser_bounce_limit or remaining_after_hit <= laser_reflect_nudge or reflected.length() == 0 {
					{ segments: next_segments, killed, hit_player }
				} else {
					next_origin = point_along(hit.point, reflected, laser_reflect_nudge)
					laser_trace_from(level, enemies, player, next_origin, reflected, phase, remaining_after_hit - laser_reflect_nudge, bounces + 1, Bool.True, next_segments, killed, hit_player)
				}
			}
		}
	}
}

advance_laser : Level, Player, List(Enemy), ToolInput, F32 -> LaserTrace
advance_laser = |level, player, enemies, input, phase| {
	if input.laser_down {
		direction = direction_to(player.pos, input.aim, player.facing)
		laser_trace_from(level, enemies, player, player.pos, direction, phase, laser_range, 0, Bool.False, [], [], Bool.False)
	} else {
		{ segments: [], killed: [], hit_player: Bool.False }
	}
}

laser_state_from_trace : ToolInput, LaserTrace -> LaserState
laser_state_from_trace = |input, trace| {
	active: input.laser_down,
	segments: trace.segments,
}

kill_laser_enemies : List(Enemy), List(U64) -> List(Enemy)
kill_laser_enemies = |enemies, killed|
	if List.len(killed) == 0 {
		enemies
	} else {
		List.map(
			enemies,
			|enemy| {
				dead = enemy.alive and List.contains(killed, enemy.id)
				{ ..enemy, alive: enemy.alive and !(dead) }
			},
		)
	}

launch_hook : Player, Physics.Point -> HookState
launch_hook = |player, aim| {
	direction = direction_to(player.pos, aim, player.facing)
	HookFlying({
		pos: player.pos,
		velocity: player.velocity.add(direction.scale(hook_launch_speed)),
		age: 0,
	})
}

solid_hit_between : Level, Physics.Point, Physics.Point -> Try(Physics.Point, [NoHit])
solid_hit_between = |level, from, to| {
	offset = to.sub(from)
	distance = offset.length()
	if distance == 0 {
		if (solid_probe(level, to)) Ok(to) else Err(NoHit)
	} else {
		solid_hit_along(level, from, offset.scale(1 / distance), distance, hook_collision_step)
	}
}

advance_hook_projectile : Level, Player, HookProjectile, F32 -> HookState
advance_hook_projectile = |level, player, hook, dt| {
	accelerated = Physics.body(hook.pos, hook.velocity).apply_acceleration(Physics.vector(0, gravity, 0), dt)
	next_pos = hook.pos.add(accelerated.velocity.scale(dt))
	next_age = hook.age + dt
	too_far = physics_distance(player.pos, next_pos) > hook_max_range
	expired = next_age > hook_max_age

	if too_far or expired {
		HookIdle
	} else {
		match solid_hit_between(level, hook.pos, next_pos) {
			Ok(anchor) => HookLatched({ anchor, rest_length: physics_distance(player.pos, anchor) })
			Err(_) => HookFlying({ pos: next_pos, velocity: accelerated.velocity, age: next_age })
		}
	}
}

advance_hook : Level, Player, HookState, ToolInput, F32 -> HookState
advance_hook = |level, player, hook, input, dt| {
	if !(input.hook_down) {
		HookIdle
	} else {
		match hook {
			HookIdle => if (input.hook_pressed) launch_hook(player, input.aim) else HookIdle
			HookFlying(projectile) => advance_hook_projectile(level, player, projectile, dt)
			HookLatched(latch) => HookLatched(latch)
		}
	}
}

hook_acceleration : HookState, Player -> Physics.Vector
hook_acceleration = |hook, player| {
	match hook {
		HookLatched(latch) => {
			offset = latch.anchor.sub(player.pos)
			distance = offset.length()
			stretch = distance - latch.rest_length
			if distance == 0 or stretch <= 0 {
				Physics.zero
			} else {
				direction = offset.scale(1 / distance)
				velocity_along = player.velocity.dot(direction)
				pull = Math.clamp(stretch * hook_spring_strength - velocity_along * hook_damping, { min: 0, max: hook_max_acceleration })
				direction.scale(pull)
			}
		}
		_ => Physics.zero
	}
}

steered_x_velocity : F32, F32, Bool, F32 -> F32
steered_x_velocity = |velocity_x, move_axis, grounded, dt| {
	if move_axis != 0 {
		target = move_axis * move_speed
		rate = if (grounded) ground_control else air_control
		Math.lerp({ from: velocity_x, to: target, amount: Math.clamp01(rate * dt) })
	} else if grounded {
		Math.lerp({ from: velocity_x, to: 0, amount: Math.clamp01(ground_friction * dt) })
	} else {
		Math.lerp({ from: velocity_x, to: 0, amount: Math.clamp01(air_drag * dt) })
	}
}

CollectResult : {
	gems : List(Gem),
	taken : U64,
}

collect_gems : List(Gem), Physics.Point -> CollectResult
collect_gems = |gems, player_pos| {
	var $taken = 0
	for item in gems {
		gem : Gem
		gem = item
		hit = gem.is_available_at(player_pos, gem_radius)
		if hit {
			$taken = $taken + 1
		}
	}

	if $taken == 0 {
		{ gems, taken: 0 }
	} else {
		next = List.map(
			gems,
			|item| {
				gem : Gem
				gem = item
				hit = gem.is_available_at(player_pos, gem_radius)
				{ ..gem, taken: gem.taken or hit }
			},
		)
		{ gems: next, taken: $taken }
	}
}

checkpoint_hit : List(Physics.Point), Physics.Point -> Try(Physics.Point, [NoCheckpoint])
checkpoint_hit = |checkpoints, player_pos| {
	var $hit = Err(NoCheckpoint)
	for checkpoint in checkpoints {
		if physics_distance(checkpoint, player_pos) <= checkpoint_radius {
			$hit = Ok(checkpoint)
		}
	}
	$hit
}

touches_hazard : List(Danger), Physics.Point -> Bool
touches_hazard = |hazards, player_pos| {
	var $hit = Bool.False
	for hazard in hazards {
		if hazard.touches(player_pos, half_player_w) {
			$hit = Bool.True
		}
	}
	$hit
}

goal_reached : Level, World -> Bool
goal_reached = |level, world| {
	world.collected == List.len(level.gems) and physics_distance(world.player.pos, level.goal) <= goal_radius
}

damage_player : World, Physics.Point -> World
damage_player = |world, respawn| {
	next_lives = if (world.lives > 0) world.lives - 1 else 0
	{
		..world,
		player: { ..Cave.Player.new(respawn), invuln: 1.4 },
		lives: next_lives,
		flash: 0.32,
		state: if (next_lives == 0) GameOver else Playing,
		laser: Cave.LaserState.inactive,
		hook: HookIdle,
	}
}

advance_player : Level, Player, F32, Bool, Physics.Vector, F32 -> Player
advance_player = |level, player, move_axis, jump_pressed, extra_acceleration, dt| {
	jumping = jump_pressed and player.grounded
	current_velocity = player.velocity.components()
	extra = extra_acceleration.components()
	accelerated = Physics.body(player.pos, player.velocity).apply_acceleration(Physics.vector(extra.x, gravity + extra.y, extra.z), dt)
	accelerated_velocity = accelerated.velocity.components()
	velocity_y = if (jumping) jump_velocity else Math.clamp(accelerated_velocity.y, { min: max_fall_speed, max: jump_velocity })
	velocity_x = steered_x_velocity(accelerated_velocity.x, move_axis, player.grounded, dt)
	after_x = move_x(level, player.pos, velocity_x * dt)
	after_y = move_y(level, after_x, velocity_y * dt, velocity_y)
	moving = move_axis != 0

	{
		..player,
		pos: after_y.pos,
		velocity: Physics.vector(velocity_x, after_y.velocity_y, current_velocity.z),
		grounded: after_y.grounded,
		facing: if (moving) move_axis else player.facing,
		animation: if (moving) Sprite.step(player.animation, dt) else player.animation,
		invuln: tick_timer(player.invuln, dt),
	}
}

advance_world : Level, World, F32, Bool, ToolInput, F32 -> World
advance_world = |level, world, move_axis, jump_pressed, input, dt| {
	held_hook = if (input.hook_down) world.hook else HookIdle
	player = advance_player(level, world.player, move_axis, jump_pressed, hook_acceleration(held_hook, world.player), dt)
	hook = advance_hook(level, player, held_hook, input, dt)
	phase = wrap_unit(world.phase + dt * 0.55)
	laser_trace = advance_laser(level, player, world.enemies, input, phase)
	laser = laser_state_from_trace(input, laser_trace)
	enemies = kill_laser_enemies(world.enemies, laser_trace.killed)
	collect = collect_gems(world.gems, player.pos)
	collected = world.collected + collect.taken
	checkpoint = match checkpoint_hit(level.checkpoints, player.pos) {
		Ok(point) => point
		Err(_) => world.checkpoint
	}
	base = {
		..world,
		player,
		gems: collect.gems,
		enemies,
		collected,
		checkpoint,
		phase,
		flash: tick_timer(world.flash, dt),
		laser,
		hook,
	}

	if goal_reached(level, base) {
		{ ..base, state: Won, laser: Cave.LaserState.inactive, hook: HookIdle }
	} else if player.invuln <= 0 and (laser_trace.hit_player or touches_hazard(level.hazards, player.pos) or (Cave.Space.world_to_map(player.pos)).y > level.bounds.bottom() + 96) {
		damage_player(base, checkpoint)
	} else {
		base
	}
}

Msg : []

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64), NonFiniteCamera, ZeroZoom])
update! = |model, input, _io| {
	devices = input.devices
	# Seconds since the previous cycle, clamped so a stall (dragging the
	# window, a breakpoint) cannot carry the player through a platform.
	dt = Math.clamp(input.time.elapsed_seconds, { min: 0, max: 0.25 })

	restart = devices.is_key_pressed(KeySpace)
	camera = camera_for(model.level, model.world.player.pos)?
	tools = tool_input(devices, camera)
	update_zone = Trace.begin!("advance cave world")
	next_world = match model.world.state {
		Playing => advance_world(
			model.level,
			model.world,
			input_axis(devices),
			devices.is_key_pressed(KeySpace) or devices.is_key_pressed(KeyUp) or devices.is_key_pressed(KeyW),
			tools,
			dt,
		)
		Won => if (restart) new_world(model.level) else model.world
		GameOver => if (restart) new_world(model.level) else model.world
	}
	Trace.end!(update_zone)

	Ok({ ..model, world: next_world })
}

## The camera follows the player, so it is a pure function of the model and is
## derived here rather than stored.
render! : Model, Draw.Frame => Try({}, [Exit(I64), NonFiniteCamera, ScopeLimit, ZeroZoom])
render! = |model, frame| {
	camera = camera_for(model.level, model.world.player.pos)?
	viewport = camera.viewport({ x: screen_w, y: screen_h })

	frame.clear!(Color.from_hex_rgb(0x101820))
	frame.with_camera!(
		camera,
		|world_frame| {
			draw_world!(world_frame, model.level, model.background, model.tiles, model.characters, model.enemies_texture, model.world, viewport)
			Ok({})
		},
	)?
	hud_zone = Trace.begin!("draw cave HUD")
	draw_hud!(frame, model.level, model.world, model.font)
	Trace.end!(hud_zone)

	Ok({})
}

camera_for : Level, Physics.Point -> Try(Camera.Camera2D, [NonFiniteCamera, ZeroZoom])
camera_for = |level, target| {
	map_target = Cave.Space.world_to_map(target)
	zoom = 0.96
	half_w = screen_w * 0.5 / zoom
	half_h = screen_h * 0.5 / zoom
	clamped = {
		x: Math.clamp(map_target.x, { min: half_w, max: level.bounds.right() - half_w }),
		y: Math.clamp(map_target.y, { min: half_h, max: level.bounds.bottom() - half_h }),
	}
	Camera.follow(clamped, { screen: { x: screen_w, y: screen_h }, zoom })
}

draw_world! : Draw.Frame, Level, Draw.Texture, Draw.Texture, Draw.Texture, Draw.Texture, World, Math.Rect => {}
draw_world! = |frame, level, background, tiles, characters, enemies_texture, world, viewport| {
	frame.rectangle_gradient_v!({ x: level.bounds.x, y: level.bounds.y, width: level.bounds.width, height: level.bounds.height, color_top: Color.from_hex_rgb(0x27394a), color_bottom: Color.from_hex_rgb(0x141820) })
	frame.texture!({ texture: background, placement: Into(level.bounds), tint: Color.with_alpha(Color.white, 130) })
	tilemap_zone = Trace.begin!("draw cave tilemap")
	level.tilemap.draw!(frame, { within: View(viewport) })
	Trace.end!(tilemap_zone)
	actors_zone = Trace.begin!("draw cave actors")
	landmarks_zone = Trace.begin!("draw cave landmarks")
	draw_checkpoints!(frame, tiles, level, world)
	draw_goal!(frame, tiles, level, world)
	Trace.end!(landmarks_zone)
	gems_zone = Trace.begin!("draw cave gems and hazards")
	draw_gems!(frame, tiles, world.gems, world.phase, viewport)
	draw_hazard_marks!(frame, tiles, level.hazards, world.phase, viewport)
	Trace.end!(gems_zone)
	obstacles_zone = Trace.begin!("draw cave mirrors and enemies")
	draw_mirrors!(frame, level.mirrors, world.phase, viewport)
	draw_enemies!(frame, enemies_texture, world.enemies, world.phase, viewport)
	Trace.end!(obstacles_zone)
	tools_zone = Trace.begin!("draw cave tools and player")
	draw_tools!(frame, world)
	draw_player!(frame, characters, world.player)
	Trace.end!(tools_zone)
	Trace.end!(actors_zone)
}

gem_source : Math.Rect
gem_source = Math.rect(896, 320, 64, 64)

saw_source : Math.Rect
saw_source = Math.rect(640, 896, 64, 64)

goal_source : Math.Rect
goal_source = Math.rect(896, 768, 64, 64)

checkpoint_source : Math.Rect
checkpoint_source = Math.rect(896, 448, 64, 64)

enemy_fly_a_source : Math.Rect
enemy_fly_a_source = Math.rect(320, 256, 64, 64)

enemy_fly_b_source : Math.Rect
enemy_fly_b_source = Math.rect(320, 192, 64, 64)

player_idle_source : Math.Rect
player_idle_source = Math.rect(384, 768, 128, 128)

player_jump_source : Math.Rect
player_jump_source = Math.rect(384, 640, 128, 128)

player_walk_a_source : Math.Rect
player_walk_a_source = Math.rect(384, 512, 128, 128)

player_walk_b_source : Math.Rect
player_walk_b_source = Math.rect(384, 384, 128, 128)

draw_tile_sprite! : Draw.Frame, Draw.Texture, Math.Rect, Math.Vec2, F32, F32 => {}
draw_tile_sprite! = |frame, texture, source, pos, scale, rotation|
	frame.texture!({ texture: texture, source: Region(source), placement: At(pos), scale: { x: scale, y: scale }, origin: Center, rotation })

draw_gems! : Draw.Frame, Draw.Texture, List(Gem), F32, Math.Rect => {}
draw_gems! = |frame, tiles, gems, phase, viewport| {
	for gem in gems {
		if !(gem.taken) {
			pos = Cave.Space.world_to_map(gem.pos)
			pulse = 0.86 + ping_pong(wrap_unit(phase + U64.to_f32(gem.id) * 0.07)) * 0.12
			radius = 42 * pulse
			if Math.Circle.{ center: pos, radius }.overlaps_rect(viewport) {
				frame.circle_gradient!({ center: pos, radius, color_inner: Color.with_alpha(Color.from_hex_rgb(0x55c7ff), 80), color_outer: Color.with_alpha(Color.from_hex_rgb(0x55c7ff), 0) })
				draw_tile_sprite!(frame, tiles, gem_source, pos, 0.72 * pulse, phase * 60)
			}
		}
	}
}

draw_hazard_marks! : Draw.Frame, Draw.Texture, List(Danger), F32, Math.Rect => {}
draw_hazard_marks! = |frame, tiles, hazards, phase, viewport| {
	for hazard in hazards {
		pos = Cave.Space.world_to_map(hazard.pos)
		radius = hazard.radius * 1.8
		if Math.Circle.{ center: pos, radius }.overlaps_rect(viewport) {
			frame.circle_gradient!({ center: pos, radius, color_inner: Color.with_alpha(Color.from_hex_rgb(0xf94144), 60), color_outer: Color.with_alpha(Color.from_hex_rgb(0xf94144), 0) })
			draw_tile_sprite!(frame, tiles, saw_source, pos, 0.78, phase * 260)
		}
	}
}

draw_checkpoints! : Draw.Frame, Draw.Texture, Level, World => {}
draw_checkpoints! = |frame, tiles, level, world| {
	for checkpoint in level.checkpoints {
		checkpoint_pos = Cave.Space.world_to_map(checkpoint)
		reached = checkpoint_pos.y >= (Cave.Space.world_to_map(world.checkpoint)).y
		tint = if (reached) Color.white else Color.with_alpha(Color.white, 120)
		sprite : Draw.TextureDraw
		sprite = { texture: tiles, source: Region(checkpoint_source), placement: At(checkpoint_pos), scale: { x: 0.74, y: 0.74 }, origin: Center, tint }
		frame.texture!(sprite)
	}
}

draw_goal! : Draw.Frame, Draw.Texture, Level, World => {}
draw_goal! = |frame, tiles, level, world| {
	ready = world.collected == List.len(level.gems)
	pos = Cave.Space.world_to_map(level.goal)
	color = if (ready) Color.from_hex_rgb(0x90be6d) else Color.from_hex_rgb(0xadb5bd)
	frame.circle_gradient!({ center: pos, radius: if (ready) 86 else 54, color_inner: Color.with_alpha(color, 95), color_outer: Color.with_alpha(color, 0) })
	draw_tile_sprite!(frame, tiles, goal_source, pos, if (ready) 1.0 else 0.82, 0)
}

draw_mirrors! : Draw.Frame, List(Mirror), F32, Math.Rect => {}
draw_mirrors! = |frame, mirrors, phase, viewport| {
	for mirror in mirrors {
		segment = mirror.segment(phase)
		start = Cave.Space.world_to_map(segment.start)
		end = Cave.Space.world_to_map(segment.end)
		center = Cave.Space.world_to_map(mirror.pos)
		glass = Color.from_hex_rgb(0xbaf2ff)
		edge = Color.from_hex_rgb(0x3a506b)
		bounds = Math.rect(F32.min(start.x, end.x) - 8, F32.min(start.y, end.y) - 8, F32.abs(end.x - start.x) + 16, F32.abs(end.y - start.y) + 16)
		if bounds.overlaps(viewport) {
			frame.line!({ start, end, stroke: Draw.stroke(Color.with_alpha(edge, 235), 15) })
			frame.line!({ start, end, stroke: Draw.stroke(Color.with_alpha(glass, 245), 8) })
			frame.line!({ start, end, stroke: Draw.stroke(Color.white, 2) })
			frame.circle!({ center: start, radius: 6, style: Draw.filled(edge) })
			frame.circle!({ center: end, radius: 6, style: Draw.filled(edge) })
			frame.circle!({ center, radius: 5, style: Draw.filled(Color.with_alpha(Color.white, 230)) })
		}
	}
}

enemy_source : Enemy, F32 -> Math.Rect
enemy_source = |enemy, phase| {
	flutter = wrap_unit(phase * 2 + U64.to_f32(enemy.id) * 0.11)
	if (flutter < 0.5) enemy_fly_a_source else enemy_fly_b_source
}

draw_enemies! : Draw.Frame, Draw.Texture, List(Enemy), F32, Math.Rect => {}
draw_enemies! = |frame, texture, enemies, phase, viewport| {
	for enemy in enemies {
		if enemy.alive {
			pos = Cave.Space.world_to_map(enemy.pos)
			pulse = 0.9 + ping_pong(wrap_unit(phase + U64.to_f32(enemy.id) * 0.09)) * 0.08
			radius = F32.max(enemy.radius + 3, 34 * pulse)
			if Math.Circle.{ center: pos, radius }.overlaps_rect(viewport) {
				frame.circle!({ center: pos, radius: enemy.radius + 3, style: Draw.outlined(Color.with_alpha(Color.from_hex_rgb(0xffba08), 150), 2) })
				draw_tile_sprite!(frame, texture, enemy_source(enemy, phase), pos, 0.72 * pulse, 0)
			}
		}
	}
}

draw_tools! : Draw.Frame, World => {}
draw_tools! = |frame, world| {
	draw_laser!(frame, world.laser)
	draw_hook!(frame, world.player, world.hook)
}

draw_laser! : Draw.Frame, LaserState => {}
draw_laser! = |frame, laser| {
	if laser.active {
		laser_color = Color.from_hex_rgb(0x72f7ff)
		for segment in laser.segments {
			start = Cave.Space.world_to_map(segment.start)
			end = Cave.Space.world_to_map(segment.end)
			frame.line!({ start, end, stroke: Draw.stroke(Color.with_alpha(laser_color, 85), 8) })
			frame.line!({ start, end, stroke: Draw.stroke(Color.white, 2) })
			frame.circle_gradient!({ center: end, radius: 18, color_inner: Color.with_alpha(laser_color, 160), color_outer: Color.with_alpha(laser_color, 0) })
		}
	}
}

draw_hook! : Draw.Frame, Player, HookState => {}
draw_hook! = |frame, player, hook| {
	start = Cave.Space.world_to_map(player.pos)
	match hook {
		HookIdle => {}
		HookFlying(projectile) => {
			end = Cave.Space.world_to_map(projectile.pos)
			cord = Color.from_hex_rgb(0xd7dee8)
			hook_color = Color.from_hex_rgb(0xffc857)
			frame.line!({ start, end, stroke: Draw.stroke(Color.with_alpha(cord, 190), 2) })
			frame.circle!({ center: end, radius: 7, style: Draw.filled(hook_color) })
			frame.circle!({ center: end, radius: 10, style: Draw.outlined(Color.with_alpha(hook_color, 135), 2) })
		}
		HookLatched(latch) => {
			end = Cave.Space.world_to_map(latch.anchor)
			cord = Color.from_hex_rgb(0xd7dee8)
			anchor_color = Color.from_hex_rgb(0xf9c74f)
			frame.line!({ start, end, stroke: Draw.stroke(Color.with_alpha(Color.black, 120), 5) })
			frame.line!({ start, end, stroke: Draw.stroke(cord, 3) })
			frame.circle_gradient!({ center: end, radius: 20, color_inner: Color.with_alpha(anchor_color, 150), color_outer: Color.with_alpha(anchor_color, 0) })
			frame.circle!({ center: end, radius: 6, style: Draw.filled(anchor_color) })
		}
	}
}

player_source : Player -> Math.Rect
player_source = |player| {
	velocity = player.velocity.components()
	if !(player.grounded) {
		player_jump_source
	} else if F32.abs(velocity.x) > 8 {
		if (player.animation.frame % 2 == 0) player_walk_a_source else player_walk_b_source
	} else {
		player_idle_source
	}
}

draw_player! : Draw.Frame, Draw.Texture, Player => {}
draw_player! = |frame, characters, player| {
	tint = if (player.invuln > 0) Color.with_alpha(Color.white, 145) else Color.white
	pos = Cave.Space.world_to_map(player.pos)
	frame.texture!({ texture: characters, source: Region(player_source(player)), placement: At(pos), scale: { x: 0.58, y: 0.58 }, origin: Center, tint })
	frame.rectangle!({ x: pos.x - half_player_w, y: pos.y - half_player_h, width: player_width, height: player_height, style: Draw.outlined(Color.with_alpha(Color.white, 90), 2) })
}

draw_hud! : Draw.Frame, Level, World, Text.Font => {}
draw_hud! = |frame, level, world, font| {
	frame.rectangle_gradient_v!({ x: 0, y: 0, width: screen_w, height: 76, color_top: Color.with_alpha(Color.black, 220), color_bottom: Color.with_alpha(Color.black, 110) })
	frame.text!({ position: { x: 22, y: 16 }, text: "Cave Climb", size: 27, spacing: Draw.default_spacing, color: Color.white, font: Loaded(font) })
	frame.text!({ position: { x: 220, y: 18 }, text: Str.concat("Gems ", Str.concat(U64.to_str(world.collected), Str.concat("/", U64.to_str(List.len(level.gems))))), size: 20, spacing: Draw.default_spacing, color: Color.from_hex_rgb(0x55c7ff), font: Loaded(font) })
	frame.text!({ position: { x: 380, y: 18 }, text: Str.concat("Lives ", U64.to_str(world.lives)), size: 20, spacing: Draw.default_spacing, color: Color.light_gray, font: Loaded(font) })
	frame.text!({ position: { x: 505, y: 18 }, text: if (world.collected == List.len(level.gems)) "Goal open" else "Collect every gem", size: 20, spacing: Draw.default_spacing, color: if (world.collected == List.len(level.gems)) Color.from_hex_rgb(0x90be6d) else Color.light_gray, font: Loaded(font) })
	frame.fps!({ position: { x: 735, y: 20 }, size: 18, color: Color.gray })

	if world.flash > 0 {
		frame.rectangle!({ x: 0, y: 0, width: screen_w, height: screen_h, style: Draw.filled(Color.with_alpha(Color.red, 80)) })
	}

	match world.state {
		Playing => {}
		Won => draw_modal!(frame, font, "Summit reached", "Press SPACE to climb again", Color.from_hex_rgb(0x90be6d))
		GameOver => draw_modal!(frame, font, "Climb failed", "Press SPACE to restart", Color.from_hex_rgb(0xf94144))
	}
}

draw_modal! : Draw.Frame, Text.Font, Str, Str, Color.Rgba => {}
draw_modal! = |frame, font, title, subtitle, accent| {
	frame.rectangle!({ x: 0, y: 0, width: screen_w, height: screen_h, style: Draw.filled(Color.with_alpha(Color.black, 125)) })
	frame.rounded_rectangle!({ x: 182, y: 226, width: 436, height: 152, radius: 8, segments: 8, style: Draw.filled_and_outlined({ fill: Color.with_alpha(Color.black, 232), outline: accent, thickness: 4 }) })
	Text.Run.{ content: title, font, size: 30 }.draw!(frame, { position: { x: screen_w * 0.5, y: 276 }, color: Color.white, align: { vertical: Middle, horizontal: Center } })
	Text.Run.{ content: subtitle, font, size: 21 }.draw!(frame, { position: { x: screen_w * 0.5, y: 326 }, color: Color.light_gray, align: { vertical: Middle, horizontal: Center } })
}

expect physics_distance(Physics.point_xy(0, 0), Physics.point_xy(3, 4)) == 5
expect Cave.Space.world_to_map(Cave.Space.map_to_world({ x: 10, y: 20 })) == { x: 10, y: 20 }
expect player_rect_at(Cave.Space.map_to_world({ x: 10, y: 20 })) == Math.rect(-11, -9, player_width, player_height)
expect tick_timer(0.1, 0.2) == 0
expect F32.abs(wrap_unit(1.2) - 0.2) < 0.0001

## The screen center maps to the following camera's target.
expect {
	camera = Camera.follow({ x: 100, y: 200 }, { screen: { x: screen_w, y: screen_h }, zoom: 2 })?
	screen_to_map(camera, { x: screen_w * 0.5, y: screen_h * 0.5 }) == { x: 100, y: 200 }
}
expect direction_to(Physics.point_xy(0, 0), Physics.point_xy(3, 4), 1).components() == { x: 0.6, y: 0.8, z: 0 }
expect steered_x_velocity(0, 1, Bool.True, 1) == move_speed
expect steered_x_velocity(20, 0, Bool.True, 1) == 0
expect {
	enemy = { id: 1, pos: Physics.origin, radius: 4, alive: Bool.True }
	match List.first(kill_laser_enemies([enemy], [1])) {
		Ok(result) => result.id == enemy.id and !(result.alive)
		Err(_) => Bool.False
	}
}
expect {
	enemy = { id: 1, pos: Physics.origin, radius: 4, alive: Bool.True }
	match List.first(kill_laser_enemies([enemy], [])) {
		Ok(result) => result.id == enemy.id and result.alive
		Err(_) => Bool.False
	}
}
expect {
	gem = { id: 1, pos: Physics.origin, taken: Bool.False }
	result = collect_gems([gem], Physics.point_xy(100, 100))
	match List.first(result.gems) {
		Ok(remaining) => result.taken == 0 and remaining.id == gem.id and !(remaining.taken)
		Err(_) => Bool.False
	}
}
expect {
	gem = { id: 1, pos: Physics.origin, taken: Bool.False }
	result = collect_gems([gem], Physics.origin)
	match List.first(result.gems) {
		Ok(collected) => result.taken == 1 and collected.id == gem.id and collected.taken
		Err(_) => Bool.False
	}
}
