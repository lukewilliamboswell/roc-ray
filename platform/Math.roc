## Small 2D vector and rectangle helpers.
##
## Coordinates follow `Draw`: x increases rightward and y downward. Rectangles
## use a top-left position, width, and height.
##
## ```roc
## next = model.position.add(model.velocity.scale(input.time.elapsed_seconds))
## ```
##
MathVec2 := { x : F32, y : F32 }.{

	## Add two vectors component-wise.
	add : MathVec2, MathVec2 -> MathVec2
	add = |a, b| { x: a.x + b.x, y: a.y + b.y }

	## Subtract two vectors component-wise.
	sub : MathVec2, MathVec2 -> MathVec2
	sub = |a, b| { x: a.x - b.x, y: a.y - b.y }

	## Multiply both vector components by a scalar.
	scale : MathVec2, F32 -> MathVec2
	scale = |vector, amount| { x: vector.x * amount, y: vector.y * amount }

	## Compute the vector dot product.
	dot : MathVec2, MathVec2 -> F32
	dot = |a, b| a.x * b.x + a.y * b.y

	## Squared vector length.
	length_squared : MathVec2 -> F32
	length_squared = |vector| vector.dot(vector)

	## Euclidean vector length.
	length : MathVec2 -> F32
	length = |vector| Math.sqrt(vector.length_squared())

	## Squared distance between two points.
	distance_squared : MathVec2, MathVec2 -> F32
	distance_squared = |a, b| a.sub(b).length_squared()

	## Euclidean distance between two points.
	distance : MathVec2, MathVec2 -> F32
	distance = |a, b| Math.sqrt(a.distance_squared(b))

	## Return a unit vector, or zero when the input has zero length.
	normalize : MathVec2 -> MathVec2
	normalize = |vector| {
		magnitude = vector.length()
		if (magnitude == 0) Math.zero else vector.scale(1 / magnitude)
	}

	## Encode this vector as one semantic leaf for formats that support 2D
	## vectors. Shader uniform records use this for one GLSL `vec2`.
	encoder_for : encoding -> (MathVec2, state -> Try(state, err))
		where [
			encoding.encode_vec2 : MathVec2, state -> Try(state, err),
		]
	encoder_for = |_encoding| {
		Encoding : encoding

		|value, state| Encoding.encode_vec2(value, state)
	}

	## Compare two vectors by components.
	is_eq : _
}

MathRect := { x : F32, y : F32, width : F32, height : F32 }.{

	## Left edge of a rectangle.
	left : MathRect -> F32
	left = |rect| rect.x

	## Right edge of a rectangle.
	right : MathRect -> F32
	right = |rect| rect.x + rect.width

	## Top edge of a rectangle.
	top : MathRect -> F32
	top = |rect| rect.y

	## Bottom edge of a rectangle.
	bottom : MathRect -> F32
	bottom = |rect| rect.y + rect.height

	## Center point of a rectangle.
	center : MathRect -> Math.Vec2
	center = |rect| { x: rect.x + rect.width * 0.5, y: rect.y + rect.height * 0.5 }

	## Closest point in or on a rectangle.
	closest_point : MathRect, Math.Vec2 -> Math.Vec2
	closest_point = |rect, point| {
		x: Math.clamp(point.x, { min: rect.left(), max: rect.right() }),
		y: Math.clamp(point.y, { min: rect.top(), max: rect.bottom() }),
	}

	## Whether a rectangle contains a point, including its edges.
	contains : MathRect, Math.Vec2 -> Bool
	contains = |rect, point| point.x >= rect.left() and point.x <= rect.right() and point.y >= rect.top() and point.y <= rect.bottom()

	## Whether two rectangles overlap or touch.
	overlaps : MathRect, MathRect -> Bool
	overlaps = |a, b| a.left() <= b.right() and a.right() >= b.left() and a.top() <= b.bottom() and a.bottom() >= b.top()

	## Compare two rectangles by fields.
	is_eq : _
}

MathCircle := { center : Math.Vec2, radius : F32 }.{

	## Whether a circle contains a point, including its edge.
	contains_point : MathCircle, Math.Vec2 -> Bool
	contains_point = |circle, point| circle.center.distance_squared(point) <= circle.radius * circle.radius

	## Whether two circles overlap or touch.
	overlaps_circle : MathCircle, MathCircle -> Bool
	overlaps_circle = |a, b| {
		radius_sum = a.radius + b.radius
		a.center.distance_squared(b.center) <= radius_sum * radius_sum
	}

	## Whether a circle and rectangle overlap or touch.
	overlaps_rect : MathCircle, Math.Rect -> Bool
	overlaps_rect = |circle, rect| circle.contains_point(rect.closest_point(circle.center))

	## Compare two circles by center and radius.
	is_eq : _
}

Math := [].{

	## Two-dimensional floating-point vector.
	Vec2 : MathVec2

	## Width and height in logical drawing or layout units.
	Size : { width : F32, height : F32 }

	## Three-dimensional floating-point vector.
	Vec3 := {
		x : F32,
		y : F32,
		z : F32,
	}.{
		encoder_for : encoding -> (Vec3, state -> Try(state, err))
			where [encoding.encode_vec3 : Vec3, state -> Try(state, err)]
		encoder_for = |_encoding| {
			Encoding : encoding
			|value, state| Encoding.encode_vec3(value, state)
		}

		## Compare two of these values.
		is_eq : _
	}

	## Construct a three-dimensional vector.
	vec3 : F32, F32, F32 -> Vec3
	vec3 = |x, y, z| { x, y, z }

	## Four-dimensional floating-point vector.
	Vec4 := {
		x : F32,
		y : F32,
		z : F32,
		w : F32,
	}.{
		encoder_for : encoding -> (Vec4, state -> Try(state, err))
			where [encoding.encode_vec4 : Vec4, state -> Try(state, err)]
		encoder_for = |_encoding| {
			Encoding : encoding
			|value, state| Encoding.encode_vec4(value, state)
		}

		## Compare two of these values.
		is_eq : _
	}

	## Construct a four-dimensional vector.
	vec4 : F32, F32, F32, F32 -> Vec4
	vec4 = |x, y, z, w| { x, y, z, w }

	## Axis-aligned rectangle represented by top-left position and size.
	Rect : MathRect

	## Circle represented by center and radius.
	Circle : MathCircle

	## Construct a two-dimensional vector.
	vec2 : F32, F32 -> Vec2
	vec2 = |x, y| { x, y }

	## The zero vector.
	zero : Vec2
	zero = { x: 0, y: 0 }

	## Construct an axis-aligned rectangle.
	rect : F32, F32, F32, F32 -> Rect
	rect = |x, y, width, height| { x, y, width, height }

	## Construct a circle.
	circle : Vec2, F32 -> Circle
	circle = |circle_center, radius| { center: circle_center, radius }

	## Clamp a value to inclusive lower and upper bounds.
	clamp : F32, { min : F32, max : F32 } -> F32
	clamp = |value, bounds| if (value < bounds.min) bounds.min else if (value > bounds.max) bounds.max else value

	## Clamp a value to the inclusive 0-to-1 range.
	clamp01 : F32 -> F32
	clamp01 = |value| Math.clamp(value, { min: 0, max: 1 })

	## Linearly interpolate between two scalars; amounts outside 0 to 1 extrapolate.
	lerp : { from : F32, to : F32, amount : F32 } -> F32
	lerp = |{ from, to, amount }| from + (to - from) * amount

	## Square root, or zero when the value is non-positive.
	sqrt : F32 -> F32
	sqrt = |value| if (value <= 0) 0 else F32.sqrt(value)

}

## Clamp caps a value above the upper bound.
expect Math.clamp(12, { min: 0, max: 10 }) == 10

## Clamp raises a value below the lower bound.
expect Math.clamp(-2, { min: 0, max: 10 }) == 0

## Linear interpolation advances by the requested fraction.
expect Math.lerp({ from: 10, to: 20, amount: 0.25 }) == 12.5

## Vector length follows the Pythagorean distance.
expect Math.Vec2.{ x: 3, y: 4 }.length() == 5

## Point distance is independent of the common offset.
expect Math.Vec2.{ x: 10, y: 10 }.distance({ x: 13, y: 14 }) == 5

## Normalizing the zero vector preserves zero.
expect Math.zero.normalize() == Math.zero

## Normalization computes the unit vector’s horizontal component.
expect F32.abs(Math.Vec2.{ x: 3, y: 4 }.normalize().x - 0.6) < 0.0001

## Normalization computes the unit vector’s vertical component.
expect F32.abs(Math.Vec2.{ x: 3, y: 4 }.normalize().y - 0.8) < 0.0001

## Rectangle containment includes the top-left edge.
expect Math.rect(10, 20, 30, 40).contains({ x: 10, y: 20 })

## Rectangle containment includes the bottom-right edge.
expect Math.rect(10, 20, 30, 40).contains({ x: 40, y: 60 })

## Rectangle containment excludes a point past the right edge.
expect !(Math.rect(10, 20, 30, 40).contains({ x: 41, y: 60 }))

## Rectangles overlap when their boundary corners touch.
expect Math.rect(0, 0, 10, 10).overlaps(Math.rect(10, 10, 5, 5))

## Rectangles separated by a horizontal gap do not overlap.
expect !(Math.rect(0, 0, 10, 10).overlaps(Math.rect(11, 10, 5, 5)))

## Circles overlap when their perimeters touch.
expect Math.circle({ x: 0, y: 0 }, 5).overlaps_circle(Math.circle({ x: 8, y: 0 }, 3))

## Circles separated by a gap do not overlap.
expect !(Math.circle({ x: 0, y: 0 }, 5).overlaps_circle(Math.circle({ x: 9, y: 0 }, 3)))

## A circle touching the rectangle edge overlaps it.
expect Math.circle({ x: 15, y: 5 }, 5).overlaps_rect(Math.rect(20, 0, 10, 10))

## A circle outside the rectangle with a gap does not overlap it.
expect !(Math.circle({ x: 14, y: 5 }, 5).overlaps_rect(Math.rect(20, 0, 10, 10)))

## The vector method returns its length.
expect Math.vec2(3, 4).length() == 5

## The rectangle method includes its top-left corner.
expect Math.rect(10, 20, 30, 40).contains(Math.vec2(10, 20))

## The circle method includes a point on its perimeter.
expect Math.circle(Math.zero, 5).contains_point(Math.vec2(3, 4))

## Vectors with equal components compare equal.
expect Math.vec2(1, 2) == Math.vec2(1, 2)

## Vector equality compares each component.
expect {
	vector = Math.vec2(1, 2)
	actual =
		\\x differs: ${Str.inspect(vector != Math.vec2(2, 2))}
		\\y differs: ${Str.inspect(vector != Math.vec2(1, 3))}
	expected =
		\\x differs: True
		\\y differs: True
	actual == expected
}

## Rectangles with equal fields compare equal.
expect Math.rect(1, 2, 3, 4) == Math.rect(1, 2, 3, 4)

## Rectangle equality compares each field.
expect List.all([Math.rect(0, 2, 3, 4), Math.rect(1, 0, 3, 4), Math.rect(1, 2, 0, 4), Math.rect(1, 2, 3, 0)], |rect| rect != Math.rect(1, 2, 3, 4))

## Circles with equal centers and radii compare equal.
expect Math.circle(Math.vec2(1, 2), 3) == Math.circle(Math.vec2(1, 2), 3)

## Circle equality compares center and radius.
expect {
	circle = Math.circle(Math.vec2(1, 2), 3)
	actual =
		\\center differs: ${Str.inspect(circle != Math.circle(Math.vec2(0, 2), 3))}
		\\radius differs: ${Str.inspect(circle != Math.circle(Math.vec2(1, 2), 4))}
	expected =
		\\center differs: True
		\\radius differs: True
	actual == expected
}
