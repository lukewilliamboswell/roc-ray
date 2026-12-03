module capture_lifecycle {
  type Limit = Frames(int) | UntilStopped
  type Target = FrameFiles | Container
  type Failure = OpenFailed | FrameFailed | FinalizeFailed
  type Status = Idle | Active | Finished | Failed(Failure)
  type Result = None | Accepted | AlreadyRecording | NotRecording | Refused(Failure)

  type State = {
    status: Status, result: Result, target: Target, sinkOpen: bool, closed: bool,
    limit: Limit, stride: int, sources: int, frames: int, dropped: int,
  }

  var state: State

  action init = state' = {
    status: Idle, result: None, target: FrameFiles, sinkOpen: false, closed: false,
    limit: UntilStopped, stride: 1, sources: 0, frames: 0, dropped: 0,
  }

  pure def atLimit(limit: Limit, frames: int): bool = match limit {
    | Frames(cap) => frames >= cap
    | UntilStopped => false
  }

  // The frame count is the count admitted for readback and encoding. It
  // includes a selected frame whose readback or encoding subsequently fails.
  // Model one windowed session and its container, if any. Start, stop and cap
  // finalization are atomic from the application's next Capture.Status sample.
  action beginRecording(target, limit, stride, canOpen) = all {
    not(state.closed),
    state.status != Active,
    val isEmpty = atLimit(limit, 0)
    val opened = target != Container or canOpen
    state' = {
      ...state,
      status: if (isEmpty) Finished else if (opened) Active else Failed(OpenFailed),
      result: if (isEmpty or opened) Accepted else Refused(OpenFailed),
      target: target, sinkOpen: not(isEmpty) and opened and target == Container,
      limit: limit, stride: stride, sources: 0, frames: 0, dropped: 0,
    },
  }

  action refuseDuplicate = all {
    not(state.closed),
    state.status == Active,
    state' = { ...state, result: AlreadyRecording },
  }

  action presentFrame(canWrite, canFinalize) = all {
    not(state.closed),
    state.status == Active,
    state.sources < 5,
    val keep = state.sources % state.stride == 0
    val frames = state.frames + (if (keep) 1 else 0)
    val completes = atLimit(state.limit, frames)
    val finalizeOk = not(state.sinkOpen) or canFinalize
    val nextStatus =
      if (keep and not(canWrite)) Failed(FrameFailed)
      else if (completes) (if (finalizeOk) Finished else Failed(FinalizeFailed))
      else Active
    state' = {
      ...state, status: nextStatus,
      sinkOpen: state.sinkOpen and nextStatus != Finished and nextStatus != Failed(FinalizeFailed),
      sources: state.sources + 1, frames: frames,
      dropped: state.dropped + (if (keep) 0 else 1),
    },
  }

  action stopRecording(canFinalize) = all {
    not(state.closed),
    val ended = match state.status {
      | Failed(reason) => { status: Failed(reason), result: Refused(reason) }
      | Active => if (state.sinkOpen and not(canFinalize))
          { status: Failed(FinalizeFailed), result: Refused(FinalizeFailed) }
        else { status: Finished, result: Accepted }
      | _ => { status: state.status, result: NotRecording }
    }
    state' = { ...state, status: ended.status, result: ended.result, sinkOpen: false },
  }

  action shutdown = all {
    not(state.closed),
    state' = { ...state, closed: true, status: Idle, sinkOpen: false },
  }

  action step = any {
    nondet target = Set(FrameFiles, Container).oneOf()
    nondet limit = Set(Frames(0), Frames(1), Frames(2), UntilStopped).oneOf()
    nondet stride = Set(1, 2).oneOf()
    nondet canOpen = Set(false, true).oneOf()
    beginRecording(target, limit, stride, canOpen),
    refuseDuplicate,
    nondet canWrite = Set(false, true).oneOf()
    nondet canFinalize = Set(false, true).oneOf()
    presentFrame(canWrite, canFinalize),
    nondet canFinalize = Set(false, true).oneOf()
    stopRecording(canFinalize),
    shutdown,
    state' = state,
  }

  val allInvariants = all {
    state.sources == state.frames + state.dropped,
    state.frames <= state.sources,
    state.status == Active implies not(atLimit(state.limit, state.frames)),
    state.sinkOpen implies all {
      not(state.closed),
      state.target == Container,
      state.status == Active or state.status == Failed(FrameFailed),
    },
    state.closed implies not(state.sinkOpen),
    state.limit == Frames(0) implies all {
      not(state.sinkOpen),
      state.sources == 0,
    },
  }

  val coverageWitness = state.status == Finished and state.frames > 0 and not(state.sinkOpen)

  run emptyRecordingDoesNotOpenSinkTest = init.then(beginRecording(Container, Frames(0), 1, false))
    .expect(state.status == Finished and state.result == Accepted and allInvariants)
    .then(stopRecording(true))
    .expect(state.result == NotRecording and state.status == Finished and allInvariants)

  run strideAndCapTest = init.then(beginRecording(Container, Frames(2), 2, true))
    .then(presentFrame(true, true)).then(presentFrame(true, true)).then(presentFrame(true, true))
    .expect(coverageWitness and state.frames == 2 and state.dropped == 1 and allInvariants)

  run duplicatePreservesRecordingTest = init.then(beginRecording(Container, UntilStopped, 1, true))
    .then(presentFrame(true, true)).then(refuseDuplicate)
    .expect(state.status == Active and state.result == AlreadyRecording and state.frames == 1 and state.sinkOpen and allInvariants)

  run failedFrameAndRetryTest = init.then(beginRecording(Container, UntilStopped, 1, true))
    .then(presentFrame(false, true))
    .expect(state.status == Failed(FrameFailed) and state.frames == 1 and state.sinkOpen and allInvariants)
    .then(beginRecording(FrameFiles, UntilStopped, 1, true))
    .expect(state.status == Active and state.frames == 0 and not(state.sinkOpen) and allInvariants)

  run openRefusalTest = init.then(beginRecording(Container, Frames(1), 1, false))
    .expect(state.status == Failed(OpenFailed) and state.result == Refused(OpenFailed) and allInvariants)

  run stopReturnsOriginalFailureTest = init.then(beginRecording(Container, UntilStopped, 1, true))
    .then(presentFrame(false, true)).then(stopRecording(false))
    .expect(state.status == Failed(FrameFailed) and state.result == Refused(FrameFailed) and not(state.sinkOpen) and allInvariants)

  run capFinalizeFailureTest = init.then(beginRecording(Container, Frames(1), 1, true))
    .then(presentFrame(true, false))
    .expect(state.status == Failed(FinalizeFailed) and not(state.sinkOpen) and allInvariants)

  run shutdownClosesSinkTest = init.then(beginRecording(Container, UntilStopped, 1, true))
    .then(shutdown).expect(state.closed and not(state.sinkOpen) and allInvariants)
}
