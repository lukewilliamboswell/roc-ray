## Ball movement and geometry for Breakout.
import rr.Math

ready_gap = 2.F32

launch_velocity : Math.Vec2
launch_velocity = { x: 170, y: -340 }

Ball := {
	pos : Math.Vec2,
	velocity : Math.Vec2,
}.{
	radius = 8.F32

	## Places a newly launched ball just above the center of the paddle.
	on : Math.Rect -> Ball
	on = |paddle| {
		pos: {
			x: paddle.center().x,
			y: paddle.y - radius - ready_gap,
		},
		velocity: launch_velocity,
	}

	## Advances the ball along its current velocity for `dt` seconds.
	move : Ball, F32 -> Ball
	move = |ball, dt| { ..ball, pos: ball.pos.add(ball.velocity.scale(dt)) }

	## Builds the circle used to test this ball against paddles and bricks.
	circle : Ball -> Math.Circle
	circle = |ball| Math.circle(ball.pos, radius)
}
