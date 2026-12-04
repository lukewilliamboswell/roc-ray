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

LaserState : Cave.LaserState

LaserTrace : Cave.LaserTrace

HookProjectile : Cave.HookProjectile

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

window_size : { width : I32, height : I32 }
window_size = { width: 800, height: 600 }

screen_width : F32
screen_width = I32.to_f32(window_size.width)

screen_height : F32
screen_height = I32.to_f32(window_size.height)

## The map's name inside the asset store.
map_path : Files.RelativePath
map_path = "cave_climb.tmx"

player_width = 42.F32

player_height = 58.F32

half_player_width : F32
half_player_width = player_width * 0.5

half_player_height : F32
half_player_height = player_height * 0.5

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
		size: window_size,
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
	laser: LaserOff,
	hook: HookIdle,
}

level_from_tilemap : Tilemap -> Try(Level, [InvalidMapProperty({ object_id : U64, property : MapProperty })])
level_from_tilemap = |tilemap| {
	spawn = Cave.Space.map_to_world(object_role_center_or(tilemap, { role: Spawn, fallback: { x: 160, y: 2520 } }))
	goal = Cave.Space.map_to_world(object_role_center_or(tilemap, { role: Goal, fallback: { x: 832, y: 260 } }))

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

object_role_center_or : Tilemap, { role : Tilemap.ObjectRole, fallback : Math.Vec2 } -> Math.Vec2
object_role_center_or = |tilemap, { role, fallback }|
	match tilemap.first_object(role) {
		Ok(object) => tilemap.object_world_center(object)
		Err(_) => fallback
	}

gems_from_tilemap : Tilemap -> List(Gem)
gems_from_tilemap = |tilemap|
	tilemap.objects_with_role(Collectible).map(
		|object| {
			id: object.id,
			position: Cave.Space.map_to_world(tilemap.object_world_center(object)),
			state: Available,
		},
	)

hazards_from_tilemap : Tilemap -> Try(List(Danger), [InvalidMapProperty({ object_id : U64, property : MapProperty })])
hazards_from_tilemap = |tilemap| {
	var $hazards = []
	for object in tilemap.objects_with_role(Hazard) {
		$hazards = List.append(
			$hazards,
			{
				position: Cave.Space.map_to_world(tilemap.object_world_center(object)),
				radius: numeric_property(tilemap, { object, property: Radius, default: 30 })?,
			},
		)
	}
	Ok($hazards)
}

mirrors_from_tilemap : Tilemap -> Try(List(Mirror), [InvalidMapProperty({ object_id : U64, property : MapProperty })])
mirrors_from_tilemap = |tilemap| {
	var $mirrors = []
	for object in tilemap.objects_typed("mirror") {
		center = tilemap.object_world_center(object)
		length = numeric_property(tilemap, { object, property: Length, default: F32.max(F32.max(object.width, object.height), 88) })?
		$mirrors = List.append(
			$mirrors,
			{
				id: object.id,
				position: Cave.Space.map_to_world(center),
				length,
				base_turn: numeric_property(tilemap, { object, property: Turn, default: object.rotation / 360 })?,
				spin: numeric_property(tilemap, { object, property: Spin, default: 0.22 })?,
			},
		)
	}
	Ok(if ($mirrors.is_empty()) default_mirrors else $mirrors)
}

enemies_from_tilemap : Tilemap -> Try(List(Enemy), [InvalidMapProperty({ object_id : U64, property : MapProperty })])
enemies_from_tilemap = |tilemap| {
	var $enemies = []
	for object in tilemap.objects_typed("enemy") {
		$enemies = List.append(
			$enemies,
			{
				id: object.id,
				position: Cave.Space.map_to_world(tilemap.object_world_center(object)),
				radius: numeric_property(tilemap, { object, property: Radius, default: 28 })?,
				state: Alive,
			},
		)
	}
	Ok(if ($enemies.is_empty()) default_enemies else $enemies)
}

MapProperty : [Radius, Length, Turn, Spin]

## Read an optional authored number, rejecting a property of another type.
numeric_property : Tilemap, { object : Tilemap.Object, property : MapProperty, default : F32 } -> Try(F32, [InvalidMapProperty({ object_id : U64, property : MapProperty })])
numeric_property = |tilemap, { object, property, default }| {
	name = match property {
		Radius => "radius"
		Length => "length"
		Turn => "turn"
		Spin => "spin"
	}
	map_number(tilemap.object_property(object, name), { object_id: object.id, property, default })
}

MapPropertyValue : [Text(Str), Integer(I64), Number(F32), Flag(Bool)]

map_number : Try(MapPropertyValue, [NotFound]), { object_id : U64, property : MapProperty, default : F32 } -> Try(F32, [InvalidMapProperty({ object_id : U64, property : MapProperty })])
map_number = |authored, { object_id, property, default }|
	match authored {
		Ok(Number(value)) => Ok(value)
		Ok(Integer(value)) => Ok(I64.to_f32(value))
		Ok(_) => Err(InvalidMapProperty({ object_id, property }))
		Err(NotFound) => Ok(default)
	}

default_mirrors : List(Mirror)
default_mirrors = [
	{ id: 900, position: Cave.Space.map_to_world({ x: 365, y: 2295 }), length: 118, base_turn: 0.08, spin: 0.18 },
	{ id: 901, position: Cave.Space.map_to_world({ x: 600, y: 1880 }), length: 104, base_turn: 0.32, spin: -0.16 },
	{ id: 902, position: Cave.Space.map_to_world({ x: 700, y: 1240 }), length: 108, base_turn: 0.16, spin: 0.22 },
]

default_enemies : List(Enemy)
default_enemies = [
	{ id: 920, position: Cave.Space.map_to_world({ x: 705, y: 2260 }), radius: 24, state: Alive },
	{ id: 921, position: Cave.Space.map_to_world({ x: 760, y: 1370 }), radius: 24, state: Alive },
	{ id: 922, position: Cave.Space.map_to_world({ x: 570, y: 820 }), radius: 24, state: Alive },
]

checkpoints_from_tilemap : Tilemap -> List(Physics.Point)
checkpoints_from_tilemap = |tilemap|
	tilemap.objects_with_role(Checkpoint).map(|object| Cave.Space.map_to_world(tilemap.object_world_center(object)))

axis : { left : Bool, right : Bool } -> F32
axis = |keys| if (keys.left) -1 else if (keys.right) 1 else 0

input_axis : Devices.Snapshot -> F32
input_axis = |input| {
	left = input.is_key_down(KeyLeft) or input.is_key_down(KeyA)
	right = input.is_key_down(KeyRight) or input.is_key_down(KeyD)
	axis({ left, right })
}

tick_timer : { remaining : F32, dt : F32 } -> F32
tick_timer = |timer| F32.max(0, timer.remaining - timer.dt)

wrap_unit : F32 -> F32
wrap_unit = |value| if (value >= 1) value - 1 else if (value < 0) value + 1 else value

ping_pong : F32 -> F32
ping_pong = |phase| if (phase < 0.5) phase * 2 else (1 - phase) * 2

tool_input : Devices.Snapshot, Camera.Camera2D -> ToolInput
tool_input = |input, camera| {
	aim = Cave.Space.map_to_world(camera.screen_to_world({ x: input.mouse.x, y: input.mouse.y }))
	{
		aim,
		laser: if (input.mouse.is_button_down(Left)) Fire else HoldFire,
		hook: if !input.mouse.is_button_down(Right) {
			Release
		} else if input.mouse.is_button_pressed(Right) {
			Launch
		} else {
			Hold
		},
	}
}

player_rect_at : Physics.Point -> Math.Rect
player_rect_at = |position| {
	map_position = Cave.Space.world_to_map(position)
	Math.rect(map_position.x - half_player_width, map_position.y - half_player_height, player_width, player_height)
}

is_solid_at : Tilemap, Physics.Point -> Bool
is_solid_at = |tilemap, point|
	match tilemap.tile_at_world(Cave.Space.world_to_map(point)) {
		Solid => True
		Open | OutOfBounds => False
	}

is_player_blocked : Level, { position : Physics.Point, bottom_inset : F32 } -> Bool
is_player_blocked = |level, probe| {
	coords = probe.position.coords()
	left = coords.x - half_player_width + 4
	right = coords.x + half_player_width - 4
	top = coords.y + half_player_height - 4
	bottom = coords.y - half_player_height + probe.bottom_inset

	is_solid_at(level.tilemap, Physics.point(left, top, 0))
		or is_solid_at(level.tilemap, Physics.point(right, top, 0))
		or is_solid_at(level.tilemap, Physics.point(left, bottom, 0))
		or is_solid_at(level.tilemap, Physics.point(right, bottom, 0))
}

MoveYResult : {
	position : Physics.Point,
	velocity_y : F32,
	contact : [Grounded, Airborne],
}

move_x : Level, { position : Physics.Point, delta : F32 } -> Physics.Point
move_x = |level, motion| {
	candidate = motion.position.add(Physics.vector(motion.delta, 0, 0))
	if (is_player_blocked(level, { position: candidate, bottom_inset: 2 })) motion.position else candidate
}

move_y : Level, { position : Physics.Point, delta : F32, speed : F32 } -> MoveYResult
move_y = |level, motion| {
	candidate = motion.position.add(Physics.vector(0, motion.delta, 0))
	if is_player_blocked(level, { position: candidate, bottom_inset: 0 }) {
		{ position: motion.position, velocity_y: 0, contact: if (motion.speed < 0) Grounded else Airborne }
	} else {
		{ position: candidate, velocity_y: motion.speed, contact: Airborne }
	}
}

direction_to : Physics.Point, { point : Physics.Point, facing : F32 } -> Physics.Vector
direction_to = |origin, target| {
	offset = target.point.sub(origin)
	if offset.length() == 0 {
		Physics.vector(target.facing, 0.18, 0).normalize()
	} else {
		offset.normalize()
	}
}

point_along : Ray, F32 -> Physics.Point
point_along = |ray, distance| ray.origin.add(ray.direction.scale(distance))

solid_hit_at : Level, { ray : Ray, step : F32, distance : F32 } -> Try(Physics.Point, [NoHit])
solid_hit_at = |level, sample| {
	point = point_along(sample.ray, F32.min(sample.distance, sample.ray.length))
	if is_solid_at(level.tilemap, point) {
		Ok(point)
	} else if sample.distance >= sample.ray.length {
		Err(NoHit)
	} else {
		solid_hit_at(level, { ..sample, distance: sample.distance + sample.step })
	}
}

mirror_hit_at : List(Mirror), { phase : F32, point : Physics.Point } -> Try(MirrorHit, [NoHit])
mirror_hit_at = |mirrors, probe| {
	mirror = mirrors.find_first(|item| item.segment(probe.phase).distance_to(probe.point) <= mirror_thickness) ? |_| NoHit
	Ok({ point: probe.point, normal: mirror.normal(probe.phase) })
}

enemy_hit_at : List(Enemy), Physics.Point -> Try({ point : Physics.Point, id : U64 }, [NoHit])
enemy_hit_at = |enemies, point| {
	enemy = enemies.find_first(|item| item.is_hit_at(point)) ? |_| NoHit
	Ok({ point, id: enemy.id })
}

LaserScene : {
	tilemap : Tilemap,
	mirrors : List(Mirror),
	enemies : List(Enemy),
	shooter : Physics.Point,
	phase : F32,
}

Ray : { origin : Physics.Point, direction : Physics.Vector, length : F32 }

LaserBeam : {
	ray : Ray,
	path : [Direct, Reflected(U64)],
	trace : LaserTrace,
}

empty_trace : LaserTrace
empty_trace = { segments: [], killed: [], shooter: Untouched }

laser_probe_hit : LaserScene, { point : Physics.Point, path : [Direct, Reflected(U64)] } -> LaserHit
laser_probe_hit = |scene, probe| {
	if probe.path != Direct and scene.shooter.distance(probe.point) <= laser_player_radius {
		HitPlayer(probe.point)
	} else {
		match enemy_hit_at(scene.enemies, probe.point) {
			Ok(hit) => HitEnemy(hit)
			Err(_) =>
				match mirror_hit_at(scene.mirrors, { phase: scene.phase, point: probe.point }) {
					Ok(hit) => HitMirror(hit)
					Err(_) => if (is_solid_at(scene.tilemap, probe.point)) HitSolid(probe.point) else HitNone(probe.point)
				}
		}
	}
}

cast_laser : LaserScene, { ray : Ray, path : [Direct, Reflected(U64)], distance : F32 } -> LaserHit
cast_laser = |scene, sample| {
	if sample.distance >= sample.ray.length {
		HitNone(point_along(sample.ray, sample.ray.length))
	} else {
		point = point_along(sample.ray, sample.distance)
		match laser_probe_hit(scene, { point, path: sample.path }) {
			HitNone(_) => cast_laser(scene, { ..sample, distance: sample.distance + laser_step })
			hit => hit
		}
	}
}

laser_trace_from : LaserScene, LaserBeam -> LaserTrace
laser_trace_from = |scene, beam| {
	if beam.ray.length <= 0 {
		return beam.trace
	}
	hit = cast_laser(scene, { ray: beam.ray, path: beam.path, distance: laser_step })
	end = match hit {
		HitNone(point) | HitSolid(point) | HitPlayer(point) => point
		HitEnemy(enemy) => enemy.point
		HitMirror(mirror) => mirror.point
	}
	trace = { ..beam.trace, segments: beam.trace.segments.append({ start: beam.ray.origin, end }) }

	match hit {
		HitNone(_) | HitSolid(_) => trace
		HitEnemy(enemy) => { ..trace, killed: trace.killed.append(enemy.id) }
		HitPlayer(_) => { ..trace, shooter: HitShooter }
		HitMirror(mirror) => {
			remaining = beam.ray.length - beam.ray.origin.distance(mirror.point)
			direction = beam.ray.direction.reflect(mirror.normal).normalize()
			bounces = match beam.path {
				Direct => 0
				Reflected(count) => count
			}
			if bounces >= laser_bounce_limit or remaining <= laser_reflect_nudge or direction.length() == 0 {
				trace
			} else {
				origin = mirror.point.add(direction.scale(laser_reflect_nudge))
				laser_trace_from(
					scene,
					{
						ray: { origin, direction, length: remaining - laser_reflect_nudge },
						path: Reflected(bounces + 1),
						trace,
					},
				)
			}
		}
	}
}

advance_laser : LaserScene, { aim : Physics.Point, facing : F32, command : [Fire, HoldFire] } -> LaserTrace
advance_laser = |scene, shot| {
	match shot.command {
		HoldFire => empty_trace
		Fire => {
			direction = direction_to(scene.shooter, { point: shot.aim, facing: shot.facing })
			laser_trace_from(scene, { ray: { origin: scene.shooter, direction, length: laser_range }, path: Direct, trace: empty_trace })
		}
	}
}

laser_state_from_trace : ToolInput, LaserTrace -> LaserState
laser_state_from_trace = |input, trace| {
	match input.laser {
		Fire => LaserOn(trace.segments)
		HoldFire => LaserOff
	}
}

kill_laser_enemies : List(Enemy), List(U64) -> List(Enemy)
kill_laser_enemies = |enemies, killed|
	if killed.is_empty() {
		enemies
	} else {
		enemies.map(|enemy| if (killed.contains(enemy.id)) { ..enemy, state: Defeated } else enemy)
	}

launch_hook : Player, Physics.Point -> HookState
launch_hook = |player, aim| {
	direction = direction_to(player.position, { point: aim, facing: player.facing })
	HookFlying({
		position: player.position,
		velocity: player.velocity.add(direction.scale(hook_launch_speed)),
		age: 0,
	})
}

solid_hit_between : Level, { from : Physics.Point, to : Physics.Point } -> Try(Physics.Point, [NoHit])
solid_hit_between = |level, { from, to }| {
	offset = to.sub(from)
	distance = offset.length()
	if distance == 0 {
		if (is_solid_at(level.tilemap, to)) Ok(to) else Err(NoHit)
	} else {
		solid_hit_at(level, { ray: { origin: from, direction: offset.scale(1 / distance), length: distance }, step: hook_collision_step, distance: hook_collision_step })
	}
}

advance_hook_projectile : Level, { player : Player, hook : HookProjectile, dt : F32 } -> HookState
advance_hook_projectile = |level, { player, hook, dt }| {
	accelerated = Physics.body(hook.position, hook.velocity).apply_acceleration(Physics.vector(0, gravity, 0), dt)
	next_position = hook.position.add(accelerated.velocity.scale(dt))
	next_age = hook.age + dt
	too_far = player.position.distance(next_position) > hook_max_range
	expired = next_age > hook_max_age

	if too_far or expired {
		HookIdle
	} else {
		match solid_hit_between(level, { from: hook.position, to: next_position }) {
			Ok(anchor) => HookLatched({ anchor, rest_length: player.position.distance(anchor) })
			Err(_) => HookFlying({ position: next_position, velocity: accelerated.velocity, age: next_age })
		}
	}
}

advance_hook : Level, { player : Player, hook : HookState, input : ToolInput, dt : F32 } -> HookState
advance_hook = |level, { player, hook, input, dt }| {
	if input.hook == Release {
		HookIdle
	} else {
		match hook {
			HookIdle => if (input.hook == Launch) launch_hook(player, input.aim) else HookIdle
			HookFlying(projectile) => advance_hook_projectile(level, { player, hook: projectile, dt })
			HookLatched(latch) => HookLatched(latch)
		}
	}
}

hook_acceleration : HookState, Player -> Physics.Vector
hook_acceleration = |hook, player| {
	match hook {
		HookLatched(latch) => {
			offset = latch.anchor.sub(player.position)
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

steered_x_velocity : { speed : F32, move_axis : F32, contact : [Grounded, Airborne], dt : F32 } -> F32
steered_x_velocity = |{ speed, move_axis, contact, dt }| {
	if move_axis != 0 {
		target = move_axis * move_speed
		rate = if (contact == Grounded) ground_control else air_control
		Math.lerp({ from: speed, to: target, amount: Math.clamp01(rate * dt) })
	} else if contact == Grounded {
		Math.lerp({ from: speed, to: 0, amount: Math.clamp01(ground_friction * dt) })
	} else {
		Math.lerp({ from: speed, to: 0, amount: Math.clamp01(air_drag * dt) })
	}
}

CollectResult : { gems : List(Gem), collected : U64 }

collect_gems : List(Gem), Physics.Point -> CollectResult
collect_gems = |gems, player_position|
	gems.fold(
		{ gems: [], collected: 0 },
		|result, gem| {
			if gem.is_available_at({ point: player_position, radius: gem_radius }) {
				{ gems: result.gems.append({ ..gem, state: Collected }), collected: result.collected + 1 }
			} else {
				{ ..result, gems: result.gems.append(gem) }
			}
		},
	)

checkpoint_hit : List(Physics.Point), Physics.Point -> Try(Physics.Point, [NoCheckpoint])
checkpoint_hit = |checkpoints, player_position| {
	point = checkpoints.find_last(|checkpoint| checkpoint.distance(player_position) <= checkpoint_radius) ? |_| NoCheckpoint
	Ok(point)
}

is_touching_hazard : List(Danger), Physics.Point -> Bool
is_touching_hazard = |hazards, player_position|
	hazards.any(|hazard| hazard.is_touching({ point: player_position, radius: half_player_width }))

has_reached_goal : Level, World -> Bool
has_reached_goal = |level, world| {
	world.collected == level.gems.len() and world.player.position.distance(level.goal) <= goal_radius
}

damage_player : World, Physics.Point -> World
damage_player = |world, respawn| {
	next_lives = if (world.lives > 0) world.lives - 1 else 0
	{
		..world,
		player: { ..Cave.Player.new(respawn), invulnerable_for: 1.4 },
		lives: next_lives,
		flash: 0.32,
		state: if (next_lives == 0) GameOver else Playing,
		laser: LaserOff,
		hook: HookIdle,
	}
}

advance_player : Level, { player : Player, movement : MovementInput, pull : Physics.Vector, dt : F32 } -> Player
advance_player = |level, { player, movement, pull, dt }| {
	jumping = movement.jump == Jump and player.contact == Grounded
	current_velocity = player.velocity.components()
	extra = pull.components()
	accelerated = Physics.body(player.position, player.velocity).apply_acceleration(Physics.vector(extra.x, gravity + extra.y, extra.z), dt)
	accelerated_velocity = accelerated.velocity.components()
	velocity_y = if (jumping) jump_velocity else Math.clamp(accelerated_velocity.y, { min: max_fall_speed, max: jump_velocity })
	velocity_x = steered_x_velocity({ speed: accelerated_velocity.x, move_axis: movement.axis, contact: player.contact, dt })
	after_x = move_x(level, { position: player.position, delta: velocity_x * dt })
	after_y = move_y(level, { position: after_x, delta: velocity_y * dt, speed: velocity_y })
	moving = movement.axis != 0

	{
		..player,
		position: after_y.position,
		velocity: Physics.vector(velocity_x, after_y.velocity_y, current_velocity.z),
		contact: after_y.contact,
		facing: if (moving) movement.axis else player.facing,
		animation: if (moving) Sprite.step(player.animation, dt) else player.animation,
		invulnerable_for: tick_timer({ remaining: player.invulnerable_for, dt: dt }),
	}
}

MovementInput : { axis : F32, jump : [Jump, KeepMoving] }

advance_world : Level, { world : World, movement : MovementInput, input : ToolInput, dt : F32 } -> World
advance_world = |level, { world, movement, input, dt }| {
	held_hook = if (input.hook == Release) HookIdle else world.hook
	pull = hook_acceleration(held_hook, world.player)
	player = advance_player(level, { player: world.player, movement, pull, dt })
	hook = advance_hook(level, { player, hook: held_hook, input, dt })
	phase = wrap_unit(world.phase + dt * 0.55)
	laser_trace = advance_laser(
		{ tilemap: level.tilemap, mirrors: level.mirrors, enemies: world.enemies, shooter: player.position, phase },
		{ aim: input.aim, facing: player.facing, command: input.laser },
	)
	laser = laser_state_from_trace(input, laser_trace)
	enemies = kill_laser_enemies(world.enemies, laser_trace.killed)
	collect = collect_gems(world.gems, player.position)
	collected = world.collected + collect.collected
	checkpoint = match checkpoint_hit(level.checkpoints, player.position) {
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
		flash: tick_timer({ remaining: world.flash, dt: dt }),
		laser,
		hook,
	}

	if has_reached_goal(level, base) {
		{ ..base, state: Won, laser: LaserOff, hook: HookIdle }
	} else if player.invulnerable_for <= 0 and (laser_trace.shooter == HitShooter or is_touching_hazard(level.hazards, player.position) or (Cave.Space.world_to_map(player.position)).y > level.bounds.bottom() + 96) {
		damage_player(base, checkpoint)
	} else {
		base
	}
}

Cycle : { world : World, movement : MovementInput, restart : [Restart, Wait], tools : ToolInput, dt : F32 }

cycle_for : { world : World, camera : Camera.Camera2D, input : App.Input(Msg) } -> Cycle
cycle_for = |{ world, camera, input }| {
	devices = input.devices
	space_pressed = devices.is_key_pressed(KeySpace)
	jump_pressed = space_pressed or devices.is_key_pressed(KeyUp) or devices.is_key_pressed(KeyW)
	{
		world,
		movement: { axis: input_axis(devices), jump: if (jump_pressed) Jump else KeepMoving },
		restart: if (space_pressed) Restart else Wait,
		tools: tool_input(devices, camera),
		# Bound the step so a stalled window cannot send the player through a platform.
		dt: Math.clamp(input.time.elapsed_seconds, { min: 0, max: 0.25 }),
	}
}

next_world : Level, Cycle -> World
next_world = |level, cycle| {
	match cycle.world.state {
		Playing => advance_world(level, { world: cycle.world, movement: cycle.movement, input: cycle.tools, dt: cycle.dt })
		Won | GameOver => if (cycle.restart == Restart) new_world(level) else cycle.world
	}
}

Msg : []

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64), NonFiniteCamera, ZeroZoom])
update! = |model, input, _io| {
	camera = camera_for(model.level, model.world.player.position)?
	cycle = cycle_for({ world: model.world, camera, input })
	update_zone = Trace.begin!("advance cave world")
	world = next_world(model.level, cycle)
	Trace.end!(update_zone)
	Ok({ ..model, world })
}

## The camera follows the player, so it is a pure function of the model and is
## derived here rather than stored.
render! : Model, Draw.Frame => Try({}, [Exit(I64), NonFiniteCamera, ScopeLimit, ZeroZoom])
render! = |model, frame| {
	camera = camera_for(model.level, model.world.player.position)?
	viewport = camera.viewport({ x: screen_width, y: screen_height })

	frame.clear!(Color.from_hex_rgb(0x101820))
	frame.with_camera!(
		camera,
		|world_frame| {
			draw_world!(world_frame, { model, viewport })
			Ok({})
		},
	)?
	hud_zone = Trace.begin!("draw cave HUD")
	draw_hud!(frame, model)
	Trace.end!(hud_zone)

	Ok({})
}

camera_for : Level, Physics.Point -> Try(Camera.Camera2D, [NonFiniteCamera, ZeroZoom])
camera_for = |level, target| {
	map_target = Cave.Space.world_to_map(target)
	zoom = 0.96
	half_width = screen_width * 0.5 / zoom
	half_height = screen_height * 0.5 / zoom
	clamped = {
		x: Math.clamp(map_target.x, { min: half_width, max: level.bounds.right() - half_width }),
		y: Math.clamp(map_target.y, { min: half_height, max: level.bounds.bottom() - half_height }),
	}
	Camera.follow(clamped, { screen: { x: screen_width, y: screen_height }, zoom })
}

WorldView : { phase : F32, viewport : Math.Rect }

draw_world! : Draw.Frame, { model : Model, viewport : Math.Rect } => {}
draw_world! = |frame, { model, viewport }| {
	{ level, background, tiles, characters, enemies_texture, world, .. } = model
	view = { phase: world.phase, viewport }
	frame.rectangle_gradient_v!({ x: level.bounds.x, y: level.bounds.y, width: level.bounds.width, height: level.bounds.height, color_top: Color.from_hex_rgb(0x27394a), color_bottom: Color.from_hex_rgb(0x141820) })
	frame.texture!({ texture: background, placement: Into(level.bounds), tint: Color.with_alpha(Color.white, 130) })
	tilemap_zone = Trace.begin!("draw cave tilemap")
	level.tilemap.draw!(frame, { within: View(viewport) })
	Trace.end!(tilemap_zone)
	actors_zone = Trace.begin!("draw cave actors")
	landmarks_zone = Trace.begin!("draw cave landmarks")
	draw_checkpoints!(frame, { tiles, level, world })
	draw_goal!(frame, { tiles, level, world })
	Trace.end!(landmarks_zone)
	gems_zone = Trace.begin!("draw cave gems and hazards")
	draw_gems!(frame, { tiles, gems: world.gems, view })
	draw_hazard_marks!(frame, { tiles, hazards: level.hazards, view })
	Trace.end!(gems_zone)
	obstacles_zone = Trace.begin!("draw cave mirrors and enemies")
	draw_mirrors!(frame, { mirrors: level.mirrors, view })
	draw_enemies!(frame, { texture: enemies_texture, enemies: world.enemies, view })
	Trace.end!(obstacles_zone)
	tools_zone = Trace.begin!("draw cave tools and player")
	draw_tools!(frame, world)
	draw_player!(frame, { texture: characters, player: world.player })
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

draw_tile_sprite! : Draw.Frame, { texture : Draw.Texture, source : Math.Rect, position : Math.Vec2, scale : F32, rotation : F32 } => {}
draw_tile_sprite! = |frame, { texture, source, position, scale, rotation }|
	frame.texture!({ texture: texture, source: Region(source), placement: At(position), scale: { x: scale, y: scale }, origin: Center, rotation })

draw_gems! : Draw.Frame, { tiles : Draw.Texture, gems : List(Gem), view : WorldView } => {}
draw_gems! = |frame, { tiles, gems, view: { phase, viewport } }| {
	for gem in gems {
		if gem.state == Available {
			position = Cave.Space.world_to_map(gem.position)
			pulse = 0.86 + ping_pong(wrap_unit(phase + U64.to_f32(gem.id) * 0.07)) * 0.12
			radius = 42 * pulse
			if Math.Circle.{ center: position, radius }.overlaps_rect(viewport) {
				frame.circle_gradient!({ center: position, radius, color_inner: Color.with_alpha(Color.from_hex_rgb(0x55c7ff), 80), color_outer: Color.with_alpha(Color.from_hex_rgb(0x55c7ff), 0) })
				draw_tile_sprite!(frame, { texture: tiles, source: gem_source, position, scale: 0.72 * pulse, rotation: phase * 60 })
			}
		}
	}
}

draw_hazard_marks! : Draw.Frame, { tiles : Draw.Texture, hazards : List(Danger), view : WorldView } => {}
draw_hazard_marks! = |frame, { tiles, hazards, view: { phase, viewport } }| {
	for hazard in hazards {
		position = Cave.Space.world_to_map(hazard.position)
		radius = hazard.radius * 1.8
		if Math.Circle.{ center: position, radius }.overlaps_rect(viewport) {
			frame.circle_gradient!({ center: position, radius, color_inner: Color.with_alpha(Color.from_hex_rgb(0xf94144), 60), color_outer: Color.with_alpha(Color.from_hex_rgb(0xf94144), 0) })
			draw_tile_sprite!(frame, { texture: tiles, source: saw_source, position, scale: 0.78, rotation: phase * 260 })
		}
	}
}

draw_checkpoints! : Draw.Frame, { tiles : Draw.Texture, level : Level, world : World } => {}
draw_checkpoints! = |frame, { tiles, level, world }| {
	for checkpoint in level.checkpoints {
		checkpoint_position = Cave.Space.world_to_map(checkpoint)
		reached = checkpoint_position.y >= (Cave.Space.world_to_map(world.checkpoint)).y
		tint = if (reached) Color.white else Color.with_alpha(Color.white, 120)
		sprite : Draw.TextureDraw
		sprite = { texture: tiles, source: Region(checkpoint_source), placement: At(checkpoint_position), scale: { x: 0.74, y: 0.74 }, origin: Center, tint }
		frame.texture!(sprite)
	}
}

draw_goal! : Draw.Frame, { tiles : Draw.Texture, level : Level, world : World } => {}
draw_goal! = |frame, { tiles, level, world }| {
	ready = world.collected == level.gems.len()
	position = Cave.Space.world_to_map(level.goal)
	color = if (ready) Color.from_hex_rgb(0x90be6d) else Color.from_hex_rgb(0xadb5bd)
	frame.circle_gradient!({ center: position, radius: if (ready) 86 else 54, color_inner: Color.with_alpha(color, 95), color_outer: Color.with_alpha(color, 0) })
	draw_tile_sprite!(frame, { texture: tiles, source: goal_source, position, scale: if (ready) 1.0 else 0.82, rotation: 0 })
}

draw_mirrors! : Draw.Frame, { mirrors : List(Mirror), view : WorldView } => {}
draw_mirrors! = |frame, { mirrors, view: { phase, viewport } }| {
	for mirror in mirrors {
		segment = mirror.segment(phase)
		start = Cave.Space.world_to_map(segment.start)
		end = Cave.Space.world_to_map(segment.end)
		center = Cave.Space.world_to_map(mirror.position)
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

draw_enemies! : Draw.Frame, { texture : Draw.Texture, enemies : List(Enemy), view : WorldView } => {}
draw_enemies! = |frame, { texture, enemies, view: { phase, viewport } }| {
	for enemy in enemies {
		if enemy.state == Alive {
			position = Cave.Space.world_to_map(enemy.position)
			pulse = 0.9 + ping_pong(wrap_unit(phase + U64.to_f32(enemy.id) * 0.09)) * 0.08
			radius = F32.max(enemy.radius + 3, 34 * pulse)
			if Math.Circle.{ center: position, radius }.overlaps_rect(viewport) {
				frame.circle!({ center: position, radius: enemy.radius + 3, style: Draw.outlined(Color.with_alpha(Color.from_hex_rgb(0xffba08), 150), 2) })
				draw_tile_sprite!(frame, { texture, source: enemy_source(enemy, phase), position, scale: 0.72 * pulse, rotation: 0 })
			}
		}
	}
}

draw_tools! : Draw.Frame, World => {}
draw_tools! = |frame, world| {
	draw_laser!(frame, world.laser)
	draw_hook!(frame, { player: world.player, hook: world.hook })
}

draw_laser! : Draw.Frame, LaserState => {}
draw_laser! = |frame, laser| {
	match laser {
		LaserOff => {}
		LaserOn(segments) => {
			laser_color = Color.from_hex_rgb(0x72f7ff)
			for segment in segments {
				start = Cave.Space.world_to_map(segment.start)
				end = Cave.Space.world_to_map(segment.end)
				frame.line!({ start, end, stroke: Draw.stroke(Color.with_alpha(laser_color, 85), 8) })
				frame.line!({ start, end, stroke: Draw.stroke(Color.white, 2) })
				frame.circle_gradient!({ center: end, radius: 18, color_inner: Color.with_alpha(laser_color, 160), color_outer: Color.with_alpha(laser_color, 0) })
			}
		}
	}
}

draw_hook! : Draw.Frame, { player : Player, hook : HookState } => {}
draw_hook! = |frame, { player, hook }| {
	start = Cave.Space.world_to_map(player.position)
	match hook {
		HookIdle => {}
		HookFlying(projectile) => {
			end = Cave.Space.world_to_map(projectile.position)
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
	if player.contact == Airborne {
		player_jump_source
	} else if F32.abs(velocity.x) > 8 {
		if (player.animation.frame % 2 == 0) player_walk_a_source else player_walk_b_source
	} else {
		player_idle_source
	}
}

draw_player! : Draw.Frame, { texture : Draw.Texture, player : Player } => {}
draw_player! = |frame, { texture: characters, player }| {
	tint = if (player.invulnerable_for > 0) Color.with_alpha(Color.white, 145) else Color.white
	position = Cave.Space.world_to_map(player.position)
	frame.texture!({ texture: characters, source: Region(player_source(player)), placement: At(position), scale: { x: 0.58, y: 0.58 }, origin: Center, tint })
	bounds = player_rect_at(player.position)
	frame.rectangle!({ x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height, style: Draw.outlined(Color.with_alpha(Color.white, 90), 2) })
}

draw_hud! : Draw.Frame, Model => {}
draw_hud! = |frame, model| {
	{ level, world, font, .. } = model
	frame.rectangle_gradient_v!({ x: 0, y: 0, width: screen_width, height: 76, color_top: Color.with_alpha(Color.black, 220), color_bottom: Color.with_alpha(Color.black, 110) })
	frame.text!({ position: { x: 22, y: 16 }, text: "Cave Climb", size: 27, spacing: Draw.default_spacing, color: Color.white, font: Loaded(font) })
	frame.text!({ position: { x: 220, y: 18 }, text: "Gems ${world.collected.to_str()}/${level.gems.len().to_str()}", size: 20, spacing: Draw.default_spacing, color: Color.from_hex_rgb(0x55c7ff), font: Loaded(font) })
	frame.text!({ position: { x: 380, y: 18 }, text: "Lives ${world.lives.to_str()}", size: 20, spacing: Draw.default_spacing, color: Color.light_gray, font: Loaded(font) })
	frame.text!({ position: { x: 505, y: 18 }, text: if (world.collected == level.gems.len()) "Goal open" else "Collect every gem", size: 20, spacing: Draw.default_spacing, color: if (world.collected == level.gems.len()) Color.from_hex_rgb(0x90be6d) else Color.light_gray, font: Loaded(font) })
	frame.fps!({ position: { x: 735, y: 20 }, size: 18, color: Color.gray })

	if world.flash > 0 {
		frame.rectangle!({ x: 0, y: 0, width: screen_width, height: screen_height, style: Draw.filled(Color.with_alpha(Color.red, 80)) })
	}

	match world.state {
		Playing => {}
		Won => draw_modal!(frame, { font, title: "Summit reached", subtitle: "Press SPACE to climb again", accent: Color.from_hex_rgb(0x90be6d) })
		GameOver => draw_modal!(frame, { font, title: "Climb failed", subtitle: "Press SPACE to restart", accent: Color.from_hex_rgb(0xf94144) })
	}
}

draw_modal! : Draw.Frame, { font : Text.Font, title : Str, subtitle : Str, accent : Color.Rgba } => {}
draw_modal! = |frame, { font, title, subtitle, accent }| {
	frame.rectangle!({ x: 0, y: 0, width: screen_width, height: screen_height, style: Draw.filled(Color.with_alpha(Color.black, 125)) })
	frame.rounded_rectangle!({ x: 182, y: 226, width: 436, height: 152, radius: 8, segments: 8, style: Draw.filled_and_outlined({ fill: Color.with_alpha(Color.black, 232), outline: accent, thickness: 4 }) })
	Text.Run.{ content: title, font, size: 30 }.draw!(frame, { position: { x: screen_width * 0.5, y: 276 }, color: Color.white, align: { vertical: Middle, horizontal: Center } })
	Text.Run.{ content: subtitle, font, size: 21 }.draw!(frame, { position: { x: screen_width * 0.5, y: 326 }, color: Color.light_gray, align: { vertical: Middle, horizontal: Center } })
}

## A tilemap decimal is used as authored.
expect map_number(Ok(Number(2.5)), { object_id: 1, property: Radius, default: 30 }) == Ok(2.5)

## A tilemap integer also supplies a valid radius.
expect map_number(Ok(Integer(20)), { object_id: 1, property: Radius, default: 30 }) == Ok(20)

## An optional radius uses the default when the map has no property.
expect map_number(Err(NotFound), { object_id: 1, property: Radius, default: 30 }) == Ok(30)

## An authored property with the wrong kind identifies its object and field.
expect map_number(Ok(Text("bad radius")), { object_id: 1, property: Radius, default: 30 }) == Err(InvalidMapProperty({ object_id: 1, property: Radius }))

## Map and physics coordinates round trip.
expect Cave.Space.world_to_map(Cave.Space.map_to_world({ x: 10, y: 20 })) == { x: 10, y: 20 }

## The player bounds are centered on the mapped physics position.
expect player_rect_at(Cave.Space.map_to_world({ x: 10, y: 20 })) == Math.rect(-11, -9, player_width, player_height)

## The timer saturates when the step exceeds its remaining duration.
expect tick_timer({ remaining: 0.1, dt: 0.2 }) == 0

## A phase wraps after one cycle.
expect F32.abs(wrap_unit(1.2) - 0.2) < 0.0001

## The screen center maps to the following camera's target.
expect {
	match Camera.follow({ x: 100, y: 200 }, { screen: { x: screen_width, y: screen_height }, zoom: 2 }) {
		Ok(camera) => camera.screen_to_world({ x: screen_width * 0.5, y: screen_height * 0.5 }) == { x: 100, y: 200 }
		Err(_) => False
	}
}

## Aiming away from the origin gives a unit direction to the target.
expect direction_to(Physics.origin, { point: Physics.point_xy(3, 4), facing: 1 }).components() == { x: 0.6, y: 0.8, z: 0 }

## Holding right on the ground brings the player to movement speed.
expect steered_x_velocity({ speed: 0, move_axis: 1, contact: Grounded, dt: 1 }) == move_speed

## Ground friction brings the player to a stop when no direction is held.
expect steered_x_velocity({ speed: 20, move_axis: 0, contact: Grounded, dt: 1 }) == 0

test_enemy : Enemy
test_enemy = { id: 1, position: Physics.point_xy(30, 0), radius: 4, state: Alive }

## A recorded hit defeats the matching enemy.
expect kill_laser_enemies([test_enemy], [test_enemy.id]).map(|enemy| { id: enemy.id, state: enemy.state }) == [{ id: test_enemy.id, state: Defeated }]

## An unrelated hit leaves the enemy alive.
expect kill_laser_enemies([test_enemy], [2]).map(|enemy| enemy.state) == [Alive]

test_gem : Gem
test_gem = { id: 1, position: Physics.origin, state: Available }

## An out-of-range gem remains available.
expect {
	result = collect_gems([test_gem], Physics.point_xy(100, 100))
	{ states: result.gems.map(|gem| gem.state), count: result.collected } == { states: [Available], count: 0 }
}

## A gem at the player is marked collected and counted once.
expect {
	result = collect_gems([test_gem], Physics.origin)
	{ states: result.gems.map(|gem| gem.state), count: result.collected } == { states: [Collected], count: 1 }
}

## Walking over an already collected gem adds no points.
expect {
	result = collect_gems([{ ..test_gem, state: Collected }], Physics.origin)
	{ states: result.gems.map(|gem| gem.state), count: result.collected } == { states: [Collected], count: 0 }
}

test_level : Level
test_level =
	{
		tilemap: Tilemap.empty,
		spawn: Physics.origin,
		goal: Physics.point_xy(1000, 1000),
		gems: [],
		hazards: [],
		mirrors: [],
		enemy_spawns: [],
		checkpoints: [],
		bounds: Math.rect(0, 0, 2000, 2000),
	}

test_scene : LaserScene
test_scene = { tilemap: Tilemap.empty, mirrors: [], enemies: [], shooter: Physics.origin, phase: 0 }

test_beam : LaserBeam
test_beam = {
	ray: { origin: Physics.origin, direction: Physics.vector(1, 0, 0), length: 100 },
	path: Direct,
	trace: empty_trace,
}

## Flight stops at the beam's exact limit in an empty scene.
expect {
	trace = laser_trace_from(test_scene, test_beam)
	trace.segments.map(|segment| segment.end.coords()) == [{ x: 100, y: 0, z: 0 }]
}

## An enemy directly in the beam ends the trace and records its defeat.
expect {
	trace = laser_trace_from({ ..test_scene, enemies: [test_enemy] }, test_beam)
	{ killed: trace.killed, ends: trace.segments.map(|segment| segment.end.coords()) } == { killed: [test_enemy.id], ends: [{ x: 30, y: 0, z: 0 }] }
}

## A defeated enemy no longer intercepts the beam.
expect laser_trace_from({ ..test_scene, enemies: [{ ..test_enemy, state: Defeated }] }, test_beam).killed == []

## A direct beam never hits its shooter.
expect laser_trace_from(test_scene, test_beam).shooter == Untouched

## A mirror facing the beam can reflect it back onto its shooter.
expect {
	mirror : Mirror
	mirror = { id: 1, position: Physics.point_xy(60, 0), length: 40, base_turn: 0.25, spin: 0 }
	scene = { ..test_scene, mirrors: [mirror] }
	trace = laser_trace_from(scene, { ..test_beam, ray: { ..test_beam.ray, length: 160 } })
	{ shooter: trace.shooter, ends: trace.segments.map(|segment| segment.end.coords().x) } == { shooter: HitShooter, ends: [60, 8] }
}

## With no fire command, there are no beam segments or hits.
expect {
	trace = advance_laser(test_scene, { aim: Physics.point_xy(100, 0), facing: 1, command: HoldFire })
	{ points: trace.segments.map(|segment| segment.end.coords()), killed: trace.killed, shooter: trace.shooter }
		== { points: [], killed: [], shooter: Untouched }
}

## The reflection cap stops a beam at the mirror.
expect {
	mirror : Mirror
	mirror = { id: 1, position: Physics.point_xy(60, 0), length: 40, base_turn: 0.25, spin: 0 }
	scene = { ..test_scene, mirrors: [mirror], shooter: Physics.point_xy(-100, 0) }
	trace = laser_trace_from(scene, { ..test_beam, path: Reflected(laser_bounce_limit) })
	trace.segments.map(|segment| segment.end.coords().x) == [60]
}

## A press while held launches the hook and releasing both tools clears the commands.
expect {
	match Camera.follow({ x: 100, y: 200 }, { screen: { x: screen_width, y: screen_height }, zoom: 2 }) {
		Err(_) => False
		Ok(camera) => {
			pressed = tool_input(Devices.none.with_mouse_button_pressed(Right).with_mouse_button_down(Left), camera)
			held = tool_input(Devices.none.with_mouse_button_down(Right), camera)
			released = tool_input(Devices.none.with_mouse_button_released(Right), camera)
			{ hook: [pressed.hook, held.hook, released.hook], laser: [pressed.laser, held.laser, released.laser] }
				== { hook: [Launch, Hold, Release], laser: [Fire, HoldFire, HoldFire] }
		}
	}
}

## The last matching checkpoint takes precedence when two are nearby.
expect {
	result = checkpoint_hit([Physics.origin, Physics.point_xy(15, 0)], Physics.origin)
	match result {
		Ok(point) => point.coords() == { x: 15, y: 0, z: 0 }
		Err(_) => False
	}
}

## A finished game waits for the player's restart command.
expect {
	world = { ..new_world(test_level), state: Won, lives: 1 }
	cycle = {
		world,
		movement: { axis: 0, jump: KeepMoving },
		restart: Wait,
		tools: { aim: Physics.origin, laser: HoldFire, hook: Release },
		dt: 0,
	}
	next_world(test_level, cycle).state == Won
}

## Restarting a finished game restores the spawn and initial lives.
expect {
	world = { ..new_world(test_level), state: GameOver, lives: 0 }
	cycle = {
		world,
		movement: { axis: 0, jump: KeepMoving },
		restart: Restart,
		tools: { aim: Physics.origin, laser: HoldFire, hook: Release },
		dt: 0,
	}
	restarted = next_world(test_level, cycle)
	{ state: restarted.state, lives: restarted.lives, position: restarted.player.position.coords() }
		== { state: Playing, lives: new_world(test_level).lives, position: test_level.spawn.coords() }
}
