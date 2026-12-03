## Domain data for Cave Climb. Keeping these shapes together makes the world
## model readable without mixing it with asset loading, simulation, or drawing.
import rr.Draw
import rr.Text
import rr.Math
import rr.Physics
import rr.Sprite
import rr.Tilemap

Cave := [].{
	Space := [].{
		map_to_world : Math.Vec2 -> Physics.Point
		map_to_world = |point| Physics.point(point.x, 0 - point.y, 0)

		world_to_map : Physics.Point -> Math.Vec2
		world_to_map = |point| {
			coords = point.coords()
			{ x: coords.x, y: 0 - coords.y }
		}
	}

	GameState := [Playing, Won, GameOver].{
		is_eq : _
	}

	LaserSegment := { start : Physics.Point, end : Physics.Point }.{
		distance_to : LaserSegment, Physics.Point -> F32
		distance_to = |segment, point| {
			along = segment.end.sub(segment.start)
			length_squared = along.length_squared()
			if length_squared == 0 {
				point.distance(segment.start)
			} else {
				amount = Math.clamp(point.sub(segment.start).dot(along) / length_squared, { min: 0, max: 1 })
				point.distance(segment.start.add(along.scale(amount)))
			}
		}
	}

	LaserState : [LaserOff, LaserOn(List(LaserSegment))]

	LaserTrace : {
		segments : List(LaserSegment),
		killed : List(U64),
		shooter : [Untouched, HitShooter],
	}

	HookProjectile : {
		position : Physics.Point,
		velocity : Physics.Vector,
		age : F32,
	}

	HookLatch : { anchor : Physics.Point, rest_length : F32 }

	HookState := [HookIdle, HookFlying(HookProjectile), HookLatched(HookLatch)]

	Mirror := {
		id : U64,
		position : Physics.Point,
		length : F32,
		base_turn : F32,
		spin : F32,
	}.{
		axis : Mirror, F32 -> Physics.Vector
		axis = |mirror, phase| unit_from_turn(mirror.base_turn + phase * mirror.spin)

		normal : Mirror, F32 -> Physics.Vector
		normal = |mirror, phase| {
			components = mirror.axis(phase).components()
			Physics.vector(0 - components.y, components.x, 0).normalize()
		}

		segment : Mirror, F32 -> LaserSegment
		segment = |mirror, phase| {
			offset = mirror.axis(phase).scale(mirror.length * 0.5)
			{ start: mirror.position.add(offset.scale(-1)), end: mirror.position.add(offset) }
		}
	}

	MirrorHit : { point : Physics.Point, normal : Physics.Vector }

	LaserHit := [HitSolid(Physics.Point), HitMirror(MirrorHit), HitEnemy({ point : Physics.Point, id : U64 }), HitPlayer(Physics.Point), HitNone(Physics.Point)]

	ToolInput : {
		aim : Physics.Point,
		laser : [Fire, HoldFire],
		hook : [Launch, Hold, Release],
	}

	Gem := { id : U64, position : Physics.Point, state : [Available, Collected] }.{
		is_available_at : Gem, { point : Physics.Point, radius : F32 } -> Bool
		is_available_at = |gem, probe| gem.state == Available and gem.position.distance(probe.point) <= probe.radius
	}

	Danger := { position : Physics.Point, radius : F32 }.{
		is_touching : Danger, { point : Physics.Point, radius : F32 } -> Bool
		is_touching = |danger, probe| danger.position.distance(probe.point) <= danger.radius + probe.radius
	}

	Enemy := { id : U64, position : Physics.Point, radius : F32, state : [Alive, Defeated] }.{
		is_hit_at : Enemy, Physics.Point -> Bool
		is_hit_at = |enemy, point| enemy.state == Alive and enemy.position.distance(point) <= enemy.radius
	}

	Level : {
		tilemap : Tilemap,
		spawn : Physics.Point,
		goal : Physics.Point,
		gems : List(Gem),
		hazards : List(Danger),
		mirrors : List(Mirror),
		enemy_spawns : List(Enemy),
		checkpoints : List(Physics.Point),
		bounds : Math.Rect,
	}

	Player := {
		position : Physics.Point,
		velocity : Physics.Vector,
		contact : [Grounded, Airborne],
		facing : F32,
		animation : Sprite.Animation,
		invulnerable_for : F32,
	}.{
		new : Physics.Point -> Player
		new = |position| {
			position,
			velocity: Physics.zero,
			contact: Airborne,
			facing: 1,
			animation: Sprite.animation({ frame_count: 2, fps: 8 }),
			invulnerable_for: 0,
		}
	}

	World : {
		player : Player,
		gems : List(Gem),
		collected : U64,
		enemies : List(Enemy),
		checkpoint : Physics.Point,
		lives : U64,
		state : GameState,
		phase : F32,
		flash : F32,
		laser : LaserState,
		hook : HookState,
	}

	Model : {
		font : Text.Font,
		tiles : Draw.Texture,
		characters : Draw.Texture,
		enemies_texture : Draw.Texture,
		background : Draw.Texture,
		level : Level,
		world : World,
	}

}

wrap_turn : F32 -> F32
wrap_turn = |value| if (value >= 1) wrap_turn(value - 1) else if (value < 0) wrap_turn(value + 1) else value

quarter_wave : F32 -> F32
quarter_wave = |amount| {
	t = Math.clamp01(amount)
	t * (2 - t)
}

sin_turn : F32 -> F32
sin_turn = |turn| {
	t = wrap_turn(turn)
	if t < 0.25 {
		quarter_wave(t * 4)
	} else if t < 0.5 {
		quarter_wave((0.5 - t) * 4)
	} else if t < 0.75 {
		0 - quarter_wave((t - 0.5) * 4)
	} else {
		0 - quarter_wave((1 - t) * 4)
	}
}

unit_from_turn : F32 -> Physics.Vector
unit_from_turn = |turn| Physics.vector(sin_turn(turn + 0.25), sin_turn(turn), 0).normalize()

## Turns wrap after a full circle.
expect wrap_turn(1.25) == 0.25

## The zero-turn direction points right.
expect unit_from_turn(0).components() == { x: 1, y: 0, z: 0 }

## Distance is measured to the closest point along the beam.
expect {
	segment : Cave.LaserSegment
	segment = { start: Physics.point_xy(0, 0), end: Physics.point_xy(10, 0) }
	segment.distance_to(Physics.point_xy(5, 3)) == 3
}
