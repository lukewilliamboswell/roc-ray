app [Model, program] { rr: platform "../../platform/main.roc" }

# tag::body[]
import rr.App
import rr.Audio
import rr.Color
import rr.Draw
import rr.Math

screen_width = 800.F32

screen_height = 600.F32

paddle_width = 120.F32

paddle_height = 16.F32

paddle_y = 560.F32

paddle_speed = 480.F32

ball_radius = 10.F32

speed_up = 1.05.F32

# The longest time one cycle may advance the game by, in seconds.
max_dt = 0.05.F32

Ball : { pos : Math.Vec2, velocity : Math.Vec2 }

Model : {
	paddle_x : F32,
	ball : Ball,
	score : U64,
	hit_sound : Audio.Sound,
	miss_sound : Audio.Sound,
}

Event := [PaddleHit, BallLost].{
	is_eq : _
}

Msg : []

program = { init!, update!, render! }

serve : Ball
serve = { pos: { x: screen_width / 2, y: 120 }, velocity: { x: 220, y: 260 } }

init! : App.Init(Model, Audio.GenerateSoundError)
init! = App.init(
	{ title: "Paddle" },
	|_io| {
		hit_sound = Audio.generate_sound!({ frequency_hz: 660, duration_ms: 60 })?
		miss_sound = Audio.generate_sound!({ frequency_hz: 160, duration_ms: 300 })?
		Ok({ paddle_x: 340, ball: serve, score: 0, hit_sound, miss_sound })
	},
)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	dt = Math.clamp(input.time.elapsed_seconds, { min: 0, max: max_dt })
	direction =
		if input.devices.is_key_down(KeyLeft) {
			-1
		} else if input.devices.is_key_down(KeyRight) {
			1
		} else {
			0
		}
	result = advance(model, { direction, dt })
	for event in result.events {
		match event {
			PaddleHit => result.model.hit_sound.play!()
			BallLost => result.model.miss_sound.play!()
		}
	}
	Ok(result.model)
}

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |model, frame| {
	frame.clear!(Color.black)
	frame.rectangle!({ x: model.paddle_x, y: paddle_y, width: paddle_width, height: paddle_height, style: Draw.filled(Color.white) })
	frame.circle!({ center: model.ball.pos, radius: ball_radius, style: Draw.filled(Color.yellow) })
	frame.text_at!({ position: { x: 20, y: 20 }, text: "Score: ${model.score.to_str()}", size: 24, color: Color.white })
	Ok({})
}

advance : Model, { direction : F32, dt : F32 } -> { model : Model, events : List(Event) }
advance = |model, { direction, dt }| {
	paddle_x = move_paddle(model.paddle_x, { direction, dt })
	{ ball, events } = move_ball(model.ball, { paddle_x, dt })
	next = { ..model, paddle_x, ball }
	scored = List.fold(
		events,
		next,
		|current, event| match event {
			PaddleHit => { ..current, score: current.score + 1 }
			BallLost => { ..current, score: 0 }
		},
	)
	{ model: scored, events }
}

move_paddle : F32, { direction : F32, dt : F32 } -> F32
move_paddle = |x, { direction, dt }|
	Math.clamp(x + direction * paddle_speed * dt, { min: 0, max: screen_width - paddle_width })

move_ball : Ball, { paddle_x : F32, dt : F32 } -> { ball : Ball, events : List(Event) }
move_ball = |ball, { paddle_x, dt }| {
	x = ball.pos.x + ball.velocity.x * dt
	y = ball.pos.y + ball.velocity.y * dt
	off_left = x < ball_radius and ball.velocity.x < 0
	off_right = x > screen_width - ball_radius and ball.velocity.x > 0
	vx = if (off_left or off_right) -ball.velocity.x else ball.velocity.x
	vy = if (y < ball_radius and ball.velocity.y < 0) -ball.velocity.y else ball.velocity.y
	paddle = Math.rect(paddle_x, paddle_y, paddle_width, paddle_height)
	touching = Math.circle({ x, y }, ball_radius).overlaps_rect(paddle)
	if vy > 0 and touching {
		{ ball: { pos: { x, y }, velocity: { x: vx * speed_up, y: -vy * speed_up } }, events: [PaddleHit] }
	} else if y > screen_height + ball_radius {
		{ ball: serve, events: [BallLost] }
	} else {
		{ ball: { pos: { x, y }, velocity: { x: vx, y: vy } }, events: [] }
	}
}
# end::body[]
