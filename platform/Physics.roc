## 3D projective geometric algebra for points, lines, planes, and the motors
## that move them. Use `Math` for ordinary 2D vectors and shapes.
import Math

Physics := [].{

	## A finite point represented in homogeneous coordinates.
	Point :: { e032 : F32, e013 : F32, e021 : F32, e123 : F32 }.{

		## Return the Euclidean coordinates.
		coords : Point -> Coords
		coords = |Point.(point_value)| {
			x: point_value.e032 / point_value.e123,
			y: point_value.e013 / point_value.e123,
			z: point_value.e021 / point_value.e123,
		}

		## Return the x and y coordinates for 2D drawing.
		xy : Point -> Math.Vec2
		xy = |point_value| {
			position = point_value.coords()
			Math.vec2(position.x, position.y)
		}

		## Translate by a free vector.
		add : Point, Vector -> Point
		add = |point_value, vector_value| {
			position = point_value.coords()
			offset = vector_value.components()
			Physics.point(position.x + offset.x, position.y + offset.y, position.z + offset.z)
		}

		## Return the vector from another point to this one.
		sub : Point, Point -> Vector
		sub = |point_value, other| {
			a = point_value.coords()
			b = other.coords()
			Physics.vector(a.x - b.x, a.y - b.y, a.z - b.z)
		}

		## Compute the Euclidean distance between two points.
		distance : Point, Point -> F32
		distance = |point_value, other| point_value.sub(other).length()

		## Construct a plane through this point with the given normal.
		plane_with_normal : Point, Vector -> Try(Plane, [ZeroNormal])
		plane_with_normal = |point_value, normal| {
			through_origin = Physics.plane(normal, 0)?
			Plane.(coefficients) = through_origin
			Ok(Plane.({ ..coefficients, e0: 0 - through_origin.signed_distance(point_value) }))
		}

		## Construct a line through this point and another.
		line : Point, Point -> Line
		line = |point_value, other| {
			a = point_value.coords()
			b = other.coords()
			direction = other.sub(point_value).components()
			moment = Physics.vector(a.x, a.y, a.z).cross(Physics.vector(b.x, b.y, b.z)).components()
			Line.(
				{
					e01: moment.x,
					e02: moment.y,
					e03: moment.z,
					e23: direction.x,
					e31: direction.y,
					e12: direction.z,
				},
			)
		}
	}

	## A free direction or translation.
	Vector :: { e032 : F32, e013 : F32, e021 : F32 }.{

		## Return the x, y, and z components.
		components : Vector -> Coords
		components = |Vector.(vector_value)| { x: vector_value.e032, y: vector_value.e013, z: vector_value.e021 }

		## Return the x and y components for 2D drawing.
		xy : Vector -> Math.Vec2
		xy = |Vector.(vector_value)| Math.vec2(vector_value.e032, vector_value.e013)

		## Add two vectors.
		add : Vector, Vector -> Vector
		add = |Vector.(a), Vector.(b)| Physics.vector(a.e032 + b.e032, a.e013 + b.e013, a.e021 + b.e021)

		## Subtract another vector from this one.
		sub : Vector, Vector -> Vector
		sub = |Vector.(a), Vector.(b)| Physics.vector(a.e032 - b.e032, a.e013 - b.e013, a.e021 - b.e021)

		## Scale a vector by a scalar.
		scale : Vector, F32 -> Vector
		scale = |Vector.(vector_value), amount|
			Physics.vector(vector_value.e032 * amount, vector_value.e013 * amount, vector_value.e021 * amount)

		## Compute the Euclidean dot product.
		dot : Vector, Vector -> F32
		dot = |Vector.(a), Vector.(b)| a.e032 * b.e032 + a.e013 * b.e013 + a.e021 * b.e021

		## Compute the Euclidean cross product.
		cross : Vector, Vector -> Vector
		cross = |Vector.(a), Vector.(b)|
			Physics.vector(
				a.e013 * b.e021 - a.e021 * b.e013,
				a.e021 * b.e032 - a.e032 * b.e021,
				a.e032 * b.e013 - a.e013 * b.e032,
			)

		## Compute the squared Euclidean length.
		length_squared : Vector -> F32
		length_squared = |vector_value| vector_value.dot(vector_value)

		## Compute the Euclidean length.
		length : Vector -> F32
		length = |vector_value| Math.sqrt(vector_value.length_squared())

		## Return a unit vector, or zero for a zero-length input.
		normalize : Vector -> Vector
		normalize = |vector_value| {
			magnitude = vector_value.length()
			if magnitude == 0 {
				Physics.zero
			} else {
				vector_value.scale(1 / magnitude)
			}
		}

		## Reflect a vector across the plane with the given normal.
		reflect : Vector, Vector -> Vector
		reflect = |direction, normal| {
			unit = normal.normalize()
			direction.sub(unit.scale(2 * direction.dot(unit)))
		}

		## Construct a translation motor for this offset.
		translation : Vector -> Motor
		translation = |Vector.(offset)| Motor.(
			{
				s: 1,
				e23: 0,
				e31: 0,
				e12: 0,
				e01: -0.5 * offset.e032,
				e02: -0.5 * offset.e013,
				e03: -0.5 * offset.e021,
				e0123: 0,
			},
		)
	}

	## A plane with a unit normal.
	Plane :: { e0 : F32, e1 : F32, e2 : F32, e3 : F32 }.{

		## Compute the signed Euclidean distance to a point.
		signed_distance : Plane, Point -> F32
		signed_distance = |Plane.(plane_value), point_value| {
			position = point_value.coords()
			plane_value.e1 * position.x + plane_value.e2 * position.y + plane_value.e3 * position.z + plane_value.e0
		}

		## Project a point onto this plane.
		project : Plane, Point -> Point
		project = |Plane.(plane_value), point_value| {
			normal = Physics.vector(plane_value.e1, plane_value.e2, plane_value.e3)
			point_value.add(normal.scale(0 - Plane.(plane_value).signed_distance(point_value)))
		}
	}

	## A line represented by six Plücker coordinates.
	Line :: { e01 : F32, e02 : F32, e03 : F32, e23 : F32, e31 : F32, e12 : F32 }

	## A motor represented in the even subalgebra.
	Motor :: { s : F32, e23 : F32, e31 : F32, e12 : F32, e01 : F32, e02 : F32, e03 : F32, e0123 : F32 }.{

		## Extract the offset from this translation motor.
		offset : Motor -> Vector
		offset = |Motor.(motor)| Physics.vector(-2 * motor.e01, -2 * motor.e02, -2 * motor.e03)

		## Apply this translation to a point.
		apply : Motor, Point -> Point
		apply = |motor, point_value| point_value.add(motor.offset())
	}

	## A simple particle body with its position and velocity.
	Body := { position : Point, velocity : Vector }.{

		## Integrate acceleration into velocity over the time step.
		apply_acceleration : Body, Vector, F32 -> Body
		apply_acceleration = |body_value, acceleration, dt| {
			..body_value,
			velocity: body_value.velocity.add(acceleration.scale(dt)),
		}

		## Integrate velocity into position over the time step.
		integrate : Body, F32 -> Body
		integrate = |body_value, dt| { ..body_value, position: body_value.position.add(body_value.velocity.scale(dt)) }
	}

	## Euclidean x, y, and z components.
	Coords : { x : F32, y : F32, z : F32 }

	## Construct a finite point.
	point : F32, F32, F32 -> Point
	point = |x, y, z| Point.({ e032: x, e013: y, e021: z, e123: 1 })

	## Construct a finite point in the z=0 plane.
	point_xy : F32, F32 -> Point
	point_xy = |x, y| Physics.point(x, y, 0)

	## The coordinate origin.
	origin : Point
	origin = Physics.point(0, 0, 0)

	## Construct a free vector.
	vector : F32, F32, F32 -> Vector
	vector = |x, y, z| Vector.({ e032: x, e013: y, e021: z })

	## Construct a free vector in the z=0 plane.
	vector_xy : F32, F32 -> Vector
	vector_xy = |x, y| Physics.vector(x, y, 0)

	## The zero vector.
	zero : Vector
	zero = Physics.vector(0, 0, 0)

	## The plane whose points have a dot product of `offset` with `normal`.
	## The constructor normalizes both and rejects a zero normal.
	plane : Vector, F32 -> Try(Plane, [ZeroNormal])
	plane = |normal, offset| {
		direction = normal.components()
		scale_factor = F32.max(F32.abs(direction.x), F32.max(F32.abs(direction.y), F32.abs(direction.z)))
		if scale_factor == 0 {
			Err(ZeroNormal)
		} else {
			# Scale before squaring so small and large finite normals stay representable.
			scaled = Physics.vector(direction.x / scale_factor, direction.y / scale_factor, direction.z / scale_factor)
			magnitude = scaled.length()
			unit = scaled.scale(1 / magnitude).components()
			Ok(Plane.({ e0: 0 - (offset / scale_factor) / magnitude, e1: unit.x, e2: unit.y, e3: unit.z }))
		}
	}

	## The translation motor that leaves points where they are.
	motor_identity : Motor
	motor_identity = Physics.zero.translation()

	## Construct a particle body.
	body : Point, Vector -> Body
	body = |position, velocity| { position, velocity }
}

## A finite point yields the original Euclidean coordinates.
expect Physics.point(3, 4, 5).coords() == { x: 3, y: 4, z: 5 }

## A point projects to its drawing coordinates.
expect Physics.point_xy(3, 4).xy() == Math.vec2(3, 4)

## A free vector yields its original components.
expect Physics.vector(3, 4, 5).components() == { x: 3, y: 4, z: 5 }

## Length follows the Pythagorean distance.
expect Physics.vector(3, 4, 0).length() == 5

## Point distance measures separation in all three directions.
expect Physics.origin.distance(Physics.point(2, 3, 6)) == 7

## A 3-4-5 vector normalizes to the exact expected components.
expect Physics.vector(0, 3, 4).normalize().components() == { x: 0, y: 0.6, z: 0.8 }

## Reflection reverses the component along the plane's normal.
expect Physics.vector(1, -1, 0).reflect(Physics.vector(0, 1, 0)).components() == { x: 1, y: 1, z: 0 }

## A zero normal cannot construct a plane.
expect match Physics.plane(Physics.zero, 0) {
	Err(ZeroNormal) => Bool.True
	Ok(_) => Bool.False
}

## Scaling the normal and offset together preserves the plane.
expect {
	ground = Physics.plane(Physics.vector(0, 2, 0), 4)?
	ground.signed_distance(Physics.point(2, 5, 3)) == 3
}

## A tiny nonzero normal is still a direction.
expect {
	ground = Physics.plane(Physics.vector(0, 1e-25, 0), 1e-25)?
	ground.signed_distance(Physics.point(0, 3, 0)) == 2
}

## A large finite normal remains normalized.
expect {
	ground = Physics.plane(Physics.vector(0, 1e25, 0), 1e25)?
	ground.signed_distance(Physics.point(0, 3, 0)) == 2
}

## A point can supply the position of a plane.
expect {
	ground = Physics.point(2, -5, 3).plane_with_normal(Physics.vector(0, 2, 0))?
	ground.signed_distance(Physics.origin) == 5
}

## Projection removes the component perpendicular to the plane.
expect {
	ground = Physics.plane(Physics.vector(0, 1, 0), 0)?
	ground.project(Physics.point(2, 5, 3)).coords() == { x: 2, y: 0, z: 3 }
}

## A cross product of independent vectors is perpendicular to them.
expect Physics.vector(2, 0, 0).cross(Physics.vector(0, 3, 0)).components() == { x: 0, y: 0, z: 6 }

## The line contains both direction and moment for points away from the origin.
expect {
	Physics.Line.(line) = Physics.point(0, 1, 0).line(Physics.point(4, 1, 0))
	line == { e01: 0, e02: 0, e03: -4, e23: 4, e31: 0, e12: 0 }
}

## A translation motor offsets the three coordinates of a point.
expect Physics.vector(2, 3, 4).translation().apply(Physics.point(1, 1, 1)).coords() == { x: 3, y: 4, z: 5 }

## The identity motor preserves a point.
expect Physics.motor_identity.apply(Physics.point(1, 1, 1)).coords() == { x: 1, y: 1, z: 1 }

## A body's updated position uses its accelerated velocity.
expect {
	body = Physics.body(Physics.origin, Physics.vector(10, 0, 0))
	body.apply_acceleration(Physics.vector(0, -2, 0), 0.5).integrate(2).position.coords() == { x: 20, y: -2, z: 0 }
}
