## Breakout sounds, fonts, and prepared text loaded during application startup.
import rr.Audio
import rr.Draw
import rr.Text

GameAssets := {
	sounds : Sounds,
	font : Text.Font,
	title : Text.Prepared,
	hint : Text.Prepared,
	launch_line : Text.Prepared,
	won_line : Text.Prepared,
	over_line : Text.Prepared,
	restart_line : Text.Prepared,
}.{
	Sounds : {
		paddle : Audio.Sound,
		brick : Audio.Sound,
		wall : Audio.Sound,
		lose : Audio.Sound,
		start : Audio.Sound,
	}

	## Prepares all Breakout sounds, fonts, and text before the first frame.
	load! : () => Try(GameAssets, [DurationOutOfRange(Audio.DurationError), FontUnavailable, ResourceLimit, SoundGenerationFailed])
	load! = || {
		font = Draw.read_builtin_font!()
		Ok({
			font,
			title: Text.Run.{ content: "BREAKOUT", font, size: 28, spacing: 5 }.prepare!()?,
			hint: Text.Run.{ content: "A / D  or  ARROWS  move    SPACE  launch    ESC  quit", font, size: 17 }.prepare!()?,
			launch_line: Text.Run.{ content: "PRESS SPACE TO LAUNCH", font, size: 26 }.prepare!()?,
			won_line: Text.Run.{ content: "WALL CLEARED", font, size: 34 }.prepare!()?,
			over_line: Text.Run.{ content: "GAME OVER", font, size: 34 }.prepare!()?,
			restart_line: Text.Run.{ content: "PRESS SPACE TO PLAY AGAIN", font, size: 19 }.prepare!()?,
			sounds: {
				paddle: Audio.generate_sound!({ frequency_hz: 440, duration_ms: 50 })?,
				brick: Audio.generate_sound!({ frequency_hz: 760, duration_ms: 45 })?,
				wall: Audio.generate_sound!({ frequency_hz: 260, duration_ms: 40 })?,
				lose: Audio.generate_sound!({ frequency_hz: 140, duration_ms: 180 })?,
				start: Audio.generate_sound!({ frequency_hz: 520, duration_ms: 70 })?,
			},
		})
	}
}
