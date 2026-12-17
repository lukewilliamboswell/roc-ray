module host_teardown {
  type Mode = Windowed | Headless
  type Stage = HttpWithdrawn | TcpWithdrawn | SqliteInterrupted | ChildrenEnded | TasksJoined |
    WorkerReservationsReleased | CaptureFinalized | ResourcesReleased | PcmDrained |
    AudioClosed | WindowClosed | ConfigReleased | RetirementDrained |
    StdioDrained | ObservatoryClosed

  type State = { mode: Mode, done: Set[Stage] }
  var state: State

  action boot(mode) = state' = { mode: mode, done: Set() }
  action init = any { boot(Windowed), boot(Headless) }

  // Model the app lifetime after its last callback, then the process-owned
  // cleanup in platform_main. Independent operations may commute.
  pure def prerequisites(mode: Mode, stage: Stage): Set[Stage] = match stage {
    | HttpWithdrawn => Set()
    | TcpWithdrawn => Set()
    | SqliteInterrupted => Set()
    | ChildrenEnded => Set()
    | TasksJoined => Set(HttpWithdrawn, TcpWithdrawn, SqliteInterrupted, ChildrenEnded)
    | WorkerReservationsReleased => Set(TasksJoined)
    | CaptureFinalized => Set(TasksJoined)
    | ResourcesReleased =>
      if (mode == Windowed) Set(WorkerReservationsReleased, CaptureFinalized)
      else Set(WorkerReservationsReleased)
    | PcmDrained => Set(ResourcesReleased)
    | AudioClosed => Set(PcmDrained)
    | WindowClosed => Set(AudioClosed)
    | ConfigReleased => if (mode == Windowed) Set(WindowClosed) else Set(ResourcesReleased)
    | RetirementDrained => Set(ConfigReleased)
    | StdioDrained => Set(RetirementDrained)
    | ObservatoryClosed => Set(StdioDrained)
  }

  pure val stages = Set(HttpWithdrawn, TcpWithdrawn, SqliteInterrupted, ChildrenEnded, TasksJoined,
    WorkerReservationsReleased, CaptureFinalized, ResourcesReleased, PcmDrained, AudioClosed,
    WindowClosed, ConfigReleased, RetirementDrained, StdioDrained, ObservatoryClosed)

  val applicable = if (state.mode == Windowed) stages
    else stages.exclude(Set(CaptureFinalized, PcmDrained, AudioClosed, WindowClosed))

  action retireStage(stage) = all {
    applicable.contains(stage),
    not(state.done.contains(stage)),
    prerequisites(state.mode, stage).subseteq(state.done),
    state' = { ...state, done: state.done.union(Set(stage)) },
  }

  action step = any {
    nondet stage = applicable.oneOf()
    retireStage(stage),
    all { state.done == applicable, state' = state },
  }

  val allInvariants = all {
    state.done.subseteq(applicable),
    state.done.forall(stage => prerequisites(state.mode, stage).subseteq(state.done)),
    state.done.contains(ObservatoryClosed) implies state.done == applicable,
  }

  val coverageWitness = state.mode == Windowed and state.done == stages

  action joinWorkers = retireStage(HttpWithdrawn).then(retireStage(TcpWithdrawn))
    .then(retireStage(SqliteInterrupted)).then(retireStage(ChildrenEnded))
    .then(retireStage(TasksJoined)).then(retireStage(WorkerReservationsReleased))

  action finishHost = retireStage(ConfigReleased).then(retireStage(RetirementDrained))
    .then(retireStage(StdioDrained)).then(retireStage(ObservatoryClosed))

  run windowedTeardownTest = boot(Windowed).then(joinWorkers)
    .then(retireStage(CaptureFinalized)).then(retireStage(ResourcesReleased))
    .then(retireStage(PcmDrained)).then(retireStage(AudioClosed))
    .then(retireStage(WindowClosed)).then(finishHost)
    .expect(coverageWitness and allInvariants)

  run headlessTeardownTest = boot(Headless).then(joinWorkers)
    .then(retireStage(ResourcesReleased)).then(finishHost)
    .expect(state.done == applicable and allInvariants)

  run cannotJoinBeforeStoppingWorkerSourcesTest = boot(Windowed)
    .then(fail(retireStage(TasksJoined)))

  run cannotJoinBeforeWithdrawingTcpTest = boot(Windowed)
    .then(retireStage(HttpWithdrawn)).then(retireStage(SqliteInterrupted))
    .then(retireStage(ChildrenEnded))
    .then(fail(retireStage(TasksJoined)))

  run cannotReleaseResourcesWithLiveCaptureTest = boot(Windowed).then(joinWorkers)
    .then(fail(retireStage(ResourcesReleased)))

  run cannotCloseAudioBeforeDrainingPcmTest = boot(Windowed).then(joinWorkers)
    .then(retireStage(CaptureFinalized)).then(retireStage(ResourcesReleased))
    .then(fail(retireStage(AudioClosed)))
}
