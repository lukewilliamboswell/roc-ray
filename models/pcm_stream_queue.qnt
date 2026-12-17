// Bounded PCM queue between the frame thread and native audio mixer,
// corresponding to `pcm_stream.Queue` in src/pcm_stream.zig and the
// `Audio.PcmStream` host wrappers in src/host_native.zig.
module pcm_stream_queue {
  pure val capacity = 4
  pure val defaultRate = 48000
  pure val validRates = Set(24000, 48000, 96000)
  pure val invalidRate = 4000
  pure val candidateRates = validRates.union(Set(invalidRate))
  // Bound total admitted blocks so TLC exhausts two full capacity cycles
  // including cursor wraparound in seconds.
  pure val maxSubmitted = 8

  type Reply =
    | Init
    | Submitted
    | QueueFull
    | RateChanged
    | SampleRateOutOfRange
    | ConsumedBlock(int)
    | UnderrunSilence
    | Drained(int)

  type State = {
    streamRate: int,
    blocks: List[int],
    readCursor: int,
    writeCursor: int,
    lastReply: Reply,
  }

  var state: State

  action init = state' = {
    streamRate: defaultRate,
    blocks: List(),
    readCursor: 0,
    writeCursor: 0,
    lastReply: Init,
  }

  action submitBlock = all {
    state.blocks.length() == capacity or state.writeCursor < maxSubmitted,
    if (state.blocks.length() < capacity) {
      state' = {
        ...state,
        blocks: state.blocks.append(state.streamRate),
        writeCursor: state.writeCursor + 1,
        lastReply: Submitted,
      }
    } else {
      state' = {
        ...state,
        lastReply: QueueFull,
      }
    },
  }

  action setSampleRate(rate: int): bool =
    if (validRates.contains(rate)) {
      state' = {
        ...state,
        streamRate: rate,
        lastReply: RateChanged,
      }
    } else {
      state' = {
        ...state,
        lastReply: SampleRateOutOfRange,
      }
    }

  action consumeHead =
    if (state.blocks.length() > 0) {
      state' = {
        ...state,
        blocks: state.blocks.tail(),
        readCursor: state.readCursor + 1,
        lastReply: ConsumedBlock(state.blocks.head()),
      }
    } else {
      state' = {
        ...state,
        lastReply: UnderrunSilence,
      }
    }

  action drainAll = state' = {
    ...state,
    blocks: List(),
    readCursor: state.writeCursor,
    lastReply: Drained(state.blocks.length()),
  }

  action step = any {
    submitBlock,
    nondet rate = candidateRates.oneOf()
    setSampleRate(rate),
    consumeHead,
    drainAll,
  }

  val invBounds = all {
    state.blocks.length() >= 0 and state.blocks.length() <= capacity,
    state.readCursor >= 0,
    state.writeCursor >= state.readCursor,
    state.writeCursor <= maxSubmitted,
    state.writeCursor - state.readCursor == state.blocks.length(),
  }

  val invRates = all {
    validRates.contains(state.streamRate),
    state.blocks.indices().forall(i => validRates.contains(state.blocks.nth(i))),
    match state.lastReply {
      | ConsumedBlock(rate) => validRates.contains(rate)
      | Drained(count) => count >= 0 and count <= capacity
      | _ => true
    },
  }

  val allInvariants = all { invBounds, invRates }

  val coverageWitness = all {
    state.blocks.length() == capacity,
    state.readCursor > 0,
    state.blocks.indices().exists(i => state.blocks.nth(i) != state.streamRate),
  }

  // Negated-reachability property for counterexample generation (not in allInvariants):
  // violated when a block submitted at 24 kHz survives a live switch to 96 kHz,
  // a second block is queued at 96 kHz, and consuming pops 24 kHz first.
  val noRateSwitchPreservesQueuedBlock = not(all {
    state.lastReply == ConsumedBlock(24000),
    state.streamRate == 96000,
    state.blocks.length() > 0,
    state.blocks.head() == 96000,
  })

  run capacityAndQueueFullTest = init
    .then(submitBlock).expect(state.lastReply == Submitted and state.blocks.length() == 1)
    .then(submitBlock).then(submitBlock).then(submitBlock)
    .expect(state.blocks.length() == capacity and allInvariants)
    .then(submitBlock).expect(state.lastReply == QueueFull and state.blocks.length() == capacity and allInvariants)
    .then(consumeHead).expect(state.lastReply == ConsumedBlock(48000) and state.readCursor == 1 and allInvariants)
    .then(submitBlock).expect(state.lastReply == Submitted and state.writeCursor == 5 and allInvariants)
    .then(drainAll).expect(state.lastReply == Drained(4) and state.blocks == List() and state.readCursor == 5 and allInvariants)
    .then(consumeHead).expect(state.lastReply == UnderrunSilence and state.readCursor == 5 and allInvariants)

  run rateSwitchPreservesQueuedBlockTest = init
    .then(setSampleRate(24000)).expect(state.lastReply == RateChanged and state.streamRate == 24000)
    .then(submitBlock).expect(state.lastReply == Submitted and state.blocks == List(24000))
    .then(setSampleRate(96000)).expect(state.lastReply == RateChanged and state.streamRate == 96000)
    .then(submitBlock).expect(state.lastReply == Submitted and state.blocks == List(24000, 96000))
    .then(setSampleRate(invalidRate)).expect(state.lastReply == SampleRateOutOfRange and state.streamRate == 96000)
    .then(consumeHead)
    .expect(all {
      state.lastReply == ConsumedBlock(24000),
      state.streamRate == 96000,
      state.blocks == List(96000),
      not(noRateSwitchPreservesQueuedBlock),
      allInvariants,
    })
    .then(consumeHead).expect(state.lastReply == ConsumedBlock(96000) and state.blocks == List() and allInvariants)

  run drainEmptyQueueTest = init
    .then(drainAll).expect(state.lastReply == Drained(0) and state.readCursor == 0 and state.writeCursor == 0 and allInvariants)

  run wraparoundCoverageTest = init
    .then(setSampleRate(24000)).then(submitBlock).then(consumeHead)
    .then(submitBlock).then(setSampleRate(96000)).then(submitBlock).then(submitBlock).then(submitBlock)
    .expect(coverageWitness and allInvariants)
}
