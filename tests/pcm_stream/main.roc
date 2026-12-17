app [Model, program] { rr: platform "../../platform/main.roc" }

import rr.App
import rr.Audio

Model : { stream : Audio.PcmStream }

program = { init!, update!, render! }

block : List(I16)
block = List.repeat(0, Audio.PcmStream.block_frames * 2)

init! : App.Init(Model, [ProbeFailed])
init! = App.init({ title: "PCM stream probe" }, start!)

start! : App.Io => Try(Model, [ProbeFailed])
start! = |_io| {
	match Audio.open_pcm_stream!({ sample_rate: 7_999 }) {
		Err(SampleRateOutOfRange({ requested_hz: 7_999, min_hz: 8_000, max_hz: 192_000 })) => {}
		_ => return Err(ProbeFailed)
	}
	stream = match Audio.open_pcm_stream!({ sample_rate: 32_768 }) {
		Ok(opened) => opened
		Err(_) => return Err(ProbeFailed)
	}
	match Audio.open_pcm_stream!({}) {
		Err(ResourceLimit) => {}
		_ => return Err(ProbeFailed)
	}
	if (stream.set_sample_rate!(192_001) != Err(SampleRateOutOfRange({ requested_hz: 192_001, min_hz: 8_000, max_hz: 192_000 }))) return Err(ProbeFailed)
	if (Audio.PcmStream.stub.set_sample_rate!(44_100) != Err(PermissionDenied)) return Err(ProbeFailed)
	if (stream.set_sample_rate!(44_100) != Ok({})) return Err(ProbeFailed)
	if (stream.submit!([0]) != Err(InvalidSampleCount(1))) return Err(ProbeFailed)
	if (Audio.PcmStream.stub.submit!(block) != Err(PermissionDenied)) return Err(ProbeFailed)
	for _ in [1, 2, 3, 4] {
		if (stream.submit!(block) != Ok({})) return Err(ProbeFailed)
	}
	Ok({ stream: stream })
}

update! : Model, App.Input([]), App.Io => Try(Model, [Exit(I64)])
update! = |model, input, _io| {
	match (input.time.cycle_count, model.stream.submit!(block)) {
		(0, Err(QueueFull)) => Ok(model)
		(1, Ok({})) => {
			if (model.stream.set_sample_rate!(48_000) != Ok({})) return Err(Exit(2))
			match model.stream.submit!(block) {
				Err(QueueFull) => Err(Exit(0))
				_ => Err(Exit(3))
			}
		}
		_ => Err(Exit(3))
	}
}

render! : Model, _ => Try({}, [Exit(I64)])
render! = |_, _| Ok({})
