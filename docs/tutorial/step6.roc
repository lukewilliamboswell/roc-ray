app [Model, program] { rr: platform "../../platform/main.roc" }

# tag::body[]
import rr.App
import rr.Audio
import rr.Color
import rr.Devices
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

starting_lives = 3.U64

Ball : { pos : Math.Vec2, velocity : Math.Vec2 }

Model : {
	paddle_x : F32,
	ball : Ball,
	score : U64,
	lives : U64,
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
		Ok({
			paddle_x: 340,
			ball: serve,
			score: 0,
			lives: starting_lives,
			hit_sound,
			miss_sound,
		})
	},
)

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	if is_game_over(model) {
		if input.devices.is_key_pressed(KeySpace) {
			Ok(new_game(model))
		} else {
			Ok(model)
		}
	} else {
		dt = Math.clamp(input.time.elapsed_seconds, { min: 0, max: max_dt })
		direction = direction_from(input.devices)
		result = advance(model, { direction, dt })
		for event in result.events {
			match event {
				PaddleHit => result.model.hit_sound.play!()
				BallLost => result.model.miss_sound.play!()
			}
		}
		Ok(result.model)
	}
}

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |model, frame| {
	frame.clear!(Color.black)
	frame.rectangle!({ x: model.paddle_x, y: paddle_y, width: paddle_width, height: paddle_height, style: Draw.filled(Color.white) })
	frame.circle!({ center: model.ball.pos, radius: ball_radius, style: Draw.filled(Color.yellow) })
	frame.text_at!({ position: { x: 20, y: 20 }, text: "Score: ${model.score.to_str()}", size: 24, color: Color.white })
	frame.text_at!({ position: { x: 680, y: 20 }, text: "Lives: ${model.lives.to_str()}", size: 24, color: Color.white })
	if is_game_over(model) {
		frame.text_at!({ position: { x: 230, y: 280 }, text: "Game over. Press Space.", size: 32, color: Color.red })
	}
	Ok({})
}

# The rules of the game. These functions are pure, so `roc test` can check them.

direction_from : Devices.Snapshot -> F32
direction_from = |devices| {
	if devices.is_key_down(KeyLeft) {
		-1
	} else if devices.is_key_down(KeyRight) {
		1
	} else {
		0
	}
}

is_game_over : Model -> Bool
is_game_over = |model| model.lives == 0

new_game : Model -> Model
new_game = |model| {
	..model,
	paddle_x: 340,
	ball: serve,
	score: 0,
	lives: starting_lives,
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
			BallLost => { ..current, lives: current.lives - 1 }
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

## The paddle stays inside the left edge.
expect move_paddle(0, { direction: -1, dt: 0.5 }) == 0

## The paddle stays inside the right edge.
expect move_paddle(screen_width - paddle_width, { direction: 1, dt: 0.5 }) == screen_width - paddle_width

## Losing the ball produces one event and resets the ball to its serve.
expect {
	falling = { pos: { x: 400, y: screen_height }, velocity: { x: 0, y: 300 } }
	result = move_ball(falling, { paddle_x: 0, dt: 0.1 })
	actual = { events: result.events, position: result.ball.pos }
	actual == { events: [BallLost], position: serve.pos }
}

## A hit reports one event and sends the ball back upward.
expect {
	above_paddle = { pos: { x: 400, y: paddle_y - ball_radius }, velocity: { x: 0, y: 300 } }
	{ ball, events } = move_ball(above_paddle, { paddle_x: 350, dt: 0.01 })
	{ events, moving_up: ball.velocity.y < 0 } == { events: [PaddleHit], moving_up: Bool.True }
}

## A ball in open space produces an empty event list.
expect move_ball(serve, { paddle_x: 340, dt: 0.01 }).events == []

## Left moves the paddle in the negative direction.
expect direction_from(Devices.none.with_key_down(KeyLeft)) == -1

## Right moves the paddle in the positive direction.
expect direction_from(Devices.none.with_key_down(KeyRight)) == 1

## An empty snapshot leaves the paddle still.
expect direction_from(Devices.none) == 0

test_model : Model
test_model = {
	paddle_x: 340,
	ball: serve,
	score: 0,
	lives: starting_lives,
	hit_sound: Audio.Sound.stub,
	miss_sound: Audio.Sound.stub,
}

## Starting lives let play continue.
expect !is_game_over(test_model)

## The game ends when no lives remain.
expect is_game_over({ ..test_model, lives: 0 })
# end::body[]
