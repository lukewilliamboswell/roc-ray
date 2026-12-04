app [Model, program] { rr: platform "../../platform/main.roc" }

# The snippets in the manual's "Roc for RocRay" chapter, gathered into one app
# so that `blueprint run check-tutorial` compiles and tests them.
#
# Each snippet's end marker sits on the line straight after its last line, and
# is followed by the `expect` that tests it. The manual's renderer requires a
# snippet not to end in a blank line, and `roc fmt` keeps a comment directly
# after a definition only when an `expect` or the end of the file follows it.

# tag::imports[]
import rr.App
import rr.Audio
import rr.Color
import rr.Draw
# end::imports[]

Model : { score : U64 }

Msg : []

program = { init!, update!, render! }

init! : App.Init(Model, [])
init! = App.init({ title: "Primer" }, |_io| Ok({ score: 0 }))

update! : Model, App.Input(Msg), App.Io => Try(Model, [Exit(I64)])
update! = |model, _input, _io| Ok(model)

render! : Model, Draw.Frame => Try({}, [Exit(I64)])
render! = |model, frame| {
	frame.clear!(Color.black)
	# tag::interpolation[]
	frame.text_at!({ position: { x: 20, y: 20 }, text: "Score: ${model.score.to_str()}", size: 24, color: Color.white })
	# end::interpolation[]
	Ok({})
}

# tag::values[]
speed = 480.F32

title = "Paddle"

lives = 3.U64
# end::values[]
## Annotated literals keep the chosen width and type.
expect { speed, lives, title } == { speed: 480, lives: 3, title: "Paddle" }

# tag::block[]
area = {
	width = 800.F32
	height = 600.F32
	width * height
}
# end::block[]
## The last expression supplies the value of the block.
expect area > 0

# tag::records[]
paddle = { x: 340.F32, y: 560.F32, width: 120.F32 }

paddle_x = paddle.x

moved = { ..paddle, x: paddle.x + 10 }
# end::records[]
## A record update changes the new copy of the position.
expect { before: paddle_x, after: moved.x } == { before: 340, after: 350 }

# tag::pun[]
make_point : F32, F32 -> { x : F32, y : F32 }
make_point = |x, y| { x, y }
# end::pun[]
## Record field shorthand uses the matching argument names.
expect make_point(1, 2) == { x: 1, y: 2 }

# tag::single-field[]
make_score : U64 -> { score : U64 }
make_score = |score| {
	score,
}

make_score_in_full : U64 -> { score : U64 }
make_score_in_full = |score| { score: score }
# end::single-field[]
## Both single-field record spellings construct the same value.
expect make_score(7) == make_score_in_full(7)

# tag::alias[]
Point : { x : F32, y : F32 }

origin : Point
origin = { x: 0, y: 0 }
# end::alias[]
## The point alias gives the origin plain record fields.
expect origin.x == 0

# tag::nominal[]
Lives := U64.{
	lose_one : Lives -> Lives
	lose_one = |Lives.(count)| Lives.(count - 1)
}
# end::nominal[]
## A nominal value can expose an operation on its wrapped count.
expect {
	Lives.(left) = Lives.(3).lose_one()
	left == 2
}

# tag::tags[]
Event : [PaddleHit, BallLost]

points_for : Event -> U64
points_for = |event|
	match event {
		PaddleHit => 1
		BallLost => 0
	}
# end::tags[]
## Losing a ball earns no points.
expect points_for(BallLost) == 0

# tag::payloads[]
Shape : [Circle(F32), Box(F32, F32)]

area_of : Shape -> F32
area_of = |shape|
	match shape {
		Circle(radius) => 3.14159 * radius * radius
		Box(width, height) => width * height
	}
# end::payloads[]
## A box area multiplies its width and height.
expect area_of(Box(2, 3)) == 6

# tag::if[]
direction_for : { negative : Bool, positive : Bool } -> F32
direction_for = |{ negative, positive }|
	if negative {
		-1
	} else if positive {
		1
	} else {
		0
	}
# end::if[]
## The negative input requests movement to the left.
expect direction_for({ negative: Bool.True, positive: Bool.False }) == -1

# tag::functions[]
double : F32 -> F32
double = |x| x * 2

clamp_speed : F32, F32 -> F32
clamp_speed = |value, limit| if (value > limit) limit else value
# end::functions[]
## A speed above the limit is reduced to the limit.
expect clamp_speed(900, 600) == 600

# tag::tuples[]
split_score : U64 -> (U64, U64)
split_score = |score| (score // 10, score % 10)

tens_digit = {
	(tens, _ones) = split_score(42)
	tens
}
# end::tuples[]
## Tuple destructuring extracts the first digit.
expect tens_digit == 4

# tag::methods[]
config : App.Config
config = { title: "Paddle", size: { width: 800, height: 600 } }

score_text = (42.U64).to_str()

same_text = U64.to_str(42)
# end::methods[]
## A method call and a qualified call format the same score.
expect score_text == same_text

## A configuration literal preserves the supplied title.
expect config.title == "Paddle"

# tag::try[]
Sounds : { hit : Audio.Sound, miss : Audio.Sound }

make_sounds! : {} => Try(Sounds, Audio.GenerateSoundError)
make_sounds! = |{}| {
	hit = Audio.generate_sound!({ frequency_hz: 660, duration_ms: 60 })?
	miss = Audio.generate_sound!({ frequency_hz: 160, duration_ms: 300 })?
	Ok({ hit, miss })
}
# end::try[]
# tag::expect[]
## Doubling two returns four.
expect double(2) == 4

## A paddle hit earns one point.
expect points_for(PaddleHit) == 1

## Splitting a two-digit score gives both digits in order.
expect {
	(tens, ones) = split_score(42)
	{ tens, ones } == { tens: 4, ones: 2 }
}
# end::expect[]
## Zero stays zero when doubled.
expect double(0) == 0

# tag::effectful[]
play_for! : Event, Audio.Sound => {}
play_for! = |event, hit_sound|
	match event {
		PaddleHit => hit_sound.play!()
		_ => {}
	}
# end::effectful[]
