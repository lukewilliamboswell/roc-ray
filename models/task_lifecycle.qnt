module task_lifecycle {
  pure val taskIds = Set(0, 1, 2, 3)
  pure val liveLimit = 2

  type Origin = Init | Update | Render | Task(int)
  type Allocation = QueueAppend | CoroutineStart | ResultStaging
  type Failure = WrongPhase(Origin) | AdmissionFailed(Allocation) | AfterAdmission(Allocation)
  type Lifetime = Open | ClosingWorkers | CancellingLive | ReadyForTeardown | Closed | Fatal(Failure)

  // IDs stand for separately owned closures, messages, and worker payloads.
  // Pending closures wait for a free slot in FIFO order. Ready closures
  // already have a slot but have not entered Roc code. Finishing frees it.
  // The model leaves the presentation boundary open. If the 12-turn pump
  // stops with runnable work in a ready slot, what enforces the first-wait
  // guarantee before that cycle's render!?
  type State = {
    nextId: int,
    lifetime: Lifetime,
    pending: List[int],
    ready: List[int],
    live: Set[int],
    executing: List[int],
    parked: Set[int],
    workers: Set[int],
    queueSlots: Set[int],
    stackSlots: int,
    resultSlots: Set[int], // Space for each outstanding task in both result buffers.
    sqliteInterrupted: bool,
    childrenKilled: bool,
    deliveriesAtShutdown: int,
    started: List[int],
    completed: List[int],
    staged: List[int],
    delivered: List[int],
    cancelledQueued: List[int],
    cancelledLive: List[int],
    cancelledFinished: List[int],
    discardedUnwind: Set[int],
    lateSpawns: Set[int],
  }

  var state: State

  pure def ids(items: List[int]): Set[int] =
    items.foldl(Set(), (seen, id) => seen.union(Set(id)))

  action init = state' = {
    nextId: 0,
    lifetime: Open,
    pending: List(),
    ready: List(),
    live: Set(),
    executing: List(),
    parked: Set(),
    workers: Set(),
    queueSlots: Set(),
    stackSlots: liveLimit,
    resultSlots: Set(),
    sqliteInterrupted: false,
    childrenKilled: false,
    deliveriesAtShutdown: 0,
    started: List(),
    completed: List(),
    staged: List(),
    delivered: List(),
    cancelledQueued: List(),
    cancelledLive: List(),
    cancelledFinished: List(),
    discardedUnwind: Set(),
    lateSpawns: Set(),
  }

  def isExecuting(id: int): bool =
    if (state.executing.length() == 0) false
    else state.executing.nth(state.executing.length() - 1) == id

  def legalOrigin(origin: Origin): bool =
    match origin {
      | Update => state.executing == List()
      | Task(id) => isExecuting(id)
      | _ => false
    }

  val mayAdmit = state.lifetime == Open and taskIds.contains(state.nextId)
  val occupied = state.ready.length() + state.live.size()
  val mustQueue = occupied == state.stackSlots or state.pending.length() > 0
  val cancelling = state.live.intersect(ids(state.cancelledLive))
  // A shutdown join can let other ready coroutines run before it returns.
  val runningAllowed = state.lifetime == Open or
    (state.lifetime == CancellingLive and cancelling.size() > 0)
  val isFatal = match state.lifetime {
    | Fatal(_) => true
    | _ => false
  }

  action spawnDeferred(origin) = all {
    mayAdmit,
    legalOrigin(origin),
    val id = state.nextId
    state' = {
      ...state,
      nextId: id + 1,
      pending: if (mustQueue) state.pending.append(id) else state.pending,
      ready: if (mustQueue) state.ready else state.ready.append(id),
      queueSlots: if (mustQueue) state.queueSlots.union(Set(id)) else state.queueSlots,
      resultSlots: state.resultSlots.union(Set(id)),
    },
  }

  action spawnEager(origin) = all {
    mayAdmit,
    legalOrigin(origin),
    state.pending == List(),
    state.ready == List(),
    occupied < state.stackSlots,
    val id = state.nextId
    state' = {
      ...state,
      nextId: id + 1,
      live: state.live.union(Set(id)),
      executing: state.executing.append(id),
      resultSlots: state.resultSlots.union(Set(id)),
      started: state.started.append(id),
    },
  }

  action assignPending = all {
    state.lifetime == Open,
    state.executing == List(),
    state.pending.length() > 0,
    occupied < state.stackSlots,
    {
      val id = state.pending.head()
      all {
        state.queueSlots.contains(id),
        state' = {
          ...state,
          pending: state.pending.tail(),
          ready: state.ready.append(id),
          queueSlots: state.queueSlots.exclude(Set(id)),
        },
      }
    },
  }

  action startDeferred = all {
    state.lifetime == Open,
    state.executing == List(),
    state.ready.length() > 0,
    val id = state.ready.head()
    state' = {
      ...state,
      ready: state.ready.tail(),
      live: state.live.union(Set(id)),
      executing: List(id),
      started: state.started.append(id),
    },
  }

  // Origins represent the host phase at the call site, not a second scheduler
  // for init!, update!, or render!. A phase violation ends the run immediately.
  action refuseSpawn(origin) = all {
    state.lifetime == Open,
    state.executing == List(),
    (origin == Init and state.nextId == 0) or origin == Render,
    state' = { ...state, lifetime: Fatal(WrongPhase(origin)) },
  }

  // The fixed coroutine pool either starts before any Roc callback or fails
  // startup without accepting work.
  action failStartup = all {
    state.lifetime == Open,
    state.nextId == 0,
    state' = { ...state, lifetime: Fatal(AdmissionFailed(CoroutineStart)), stackSlots: 0 },
  }

  // Admission failure is fatal before accepting the new closure.
  action failAdmission(origin, allocation) = all {
    mayAdmit,
    legalOrigin(origin),
    allocation != CoroutineStart,
    allocation != QueueAppend or mustQueue,
    state' = { ...state, lifetime: Fatal(AdmissionFailed(allocation)) },
  }

  // These failure transitions are present so the safety check would expose
  // an attempt to enqueue, start, or stage without its reserved storage.
  action failAfterAdmission(id, allocation) = all {
    runningAllowed,
    match allocation {
      | QueueAppend => ids(state.pending).contains(id) and not(state.queueSlots.contains(id))
      | CoroutineStart => all {
          ids(state.pending).contains(id),
          occupied < liveLimit,
          occupied >= state.stackSlots,
        }
      | ResultStaging => isExecuting(id) and not(cancelling.contains(id)) and not(state.resultSlots.contains(id))
    },
    state' = { ...state, lifetime: Fatal(AfterAdmission(allocation)) },
  }

  // Only the frame thread runs these actions. A worker can hold host-owned
  // bytes while the corresponding task stack is parked.
  action park(id, worker) = all {
    runningAllowed,
    isExecuting(id),
    not(cancelling.contains(id)),
    state' = {
      ...state,
      executing: state.executing.slice(0, state.executing.length() - 1),
      parked: state.parked.union(Set(id)),
      workers: if (worker) state.workers.union(Set(id)) else state.workers,
    },
  }

  action finishWorker(id) = all {
    state.workers.contains(id),
    runningAllowed or state.lifetime == ClosingWorkers,
    state' = { ...state, workers: state.workers.exclude(Set(id)) },
  }

  action resume(id) = all {
    runningAllowed,
    state.executing == List(),
    state.parked.contains(id),
    not(state.workers.contains(id)),
    state' = {
      ...state,
      parked: state.parked.exclude(Set(id)),
      executing: List(id),
    },
  }

  action finish(id) = all {
    runningAllowed,
    isExecuting(id),
    not(cancelling.contains(id)),
    state.resultSlots.contains(id),
    state' = {
      ...state,
      live: state.live.exclude(Set(id)),
      executing: state.executing.slice(0, state.executing.length() - 1),
      staged: state.staged.append(id),
      completed: state.completed.append(id),
    },
  }

  action nextInput = all {
    state.lifetime == Open,
    state.executing == List(),
    state' = {
      ...state,
      staged: List(),
      delivered: state.delivered.concat(state.staged),
      resultSlots: state.resultSlots.exclude(ids(state.staged)),
    },
  }

  action beginShutdown = all {
    state.lifetime == Open,
    state.executing == List(),
    state' = {
      ...state,
      lifetime: ClosingWorkers,
      deliveriesAtShutdown: state.delivered.length(),
    },
  }

  // LIFO host defers signal SQLite and children before the task registry
  // starts shutdown. A worker can still be returning from the facility.
  action interruptSqlite = all {
    state.lifetime == ClosingWorkers,
    not(state.sqliteInterrupted),
    state' = { ...state, sqliteInterrupted: true },
  }

  action killChildren = all {
    state.lifetime == ClosingWorkers,
    state.sqliteInterrupted,
    not(state.childrenKilled),
    state' = { ...state, childrenKilled: true },
  }

  action dropQueued = all {
    state.lifetime == ClosingWorkers,
    state.childrenKilled,
    state.sqliteInterrupted,
    state' = {
      ...state,
      lifetime: CancellingLive,
      cancelledQueued: state.pending,
      pending: List(),
      queueSlots: Set(),
      resultSlots: state.resultSlots.exclude(ids(state.pending)),
    },
  }

  // The join holds one cancelled live task at a time. Its closure and stack
  // remain owned until the cancelled path returns.
  action cancelLive(id) = all {
    state.lifetime == CancellingLive,
    state.childrenKilled,
    state.sqliteInterrupted,
    state.ready == List(),
    cancelling == Set(),
    state.live.contains(id),
    state' = { ...state, cancelledLive: state.cancelledLive.append(id) },
  }

  // A slot that has never entered Roc code releases a closure and emits the
  // same queued-stage event as a closure from the FIFO.
  action cancelReady = all {
    state.lifetime == CancellingLive,
    cancelling == Set(),
    state.ready.length() > 0,
    val id = state.ready.head()
    state' = {
      ...state,
      ready: state.ready.tail(),
      cancelledQueued: state.cancelledQueued.append(id),
      resultSlots: state.resultSlots.exclude(Set(id)),
    },
  }

  action spawnDuringShutdown(parent) = all {
    state.lifetime == CancellingLive,
    cancelling.size() > 0,
    isExecuting(parent),
    taskIds.contains(state.nextId),
    val id = state.nextId
    state' = {
      ...state,
      nextId: id + 1,
      lateSpawns: state.lateSpawns.union(Set(id)),
      cancelledQueued: state.cancelledQueued.append(id),
    },
  }

  // Drop the returned message against the existing live cancellation. There
  // is no regular finish event and no second cancellation for this result.
  action finishCancelled(id) = all {
    state.lifetime == CancellingLive,
    isExecuting(id),
    cancelling.contains(id),
    state' = {
      ...state,
      live: state.live.exclude(Set(id)),
      executing: state.executing.slice(0, state.executing.length() - 1),
      resultSlots: state.resultSlots.exclude(Set(id)),
      discardedUnwind: state.discardedUnwind.union(Set(id)),
    },
  }

  action dropStaged = all {
    state.lifetime == CancellingLive,
    state.live == Set(),
    state.ready == List(),
    state.workers == Set(),
    state' = {
      ...state,
      lifetime: ReadyForTeardown,
      staged: List(),
      cancelledFinished: state.staged,
      resultSlots: state.resultSlots.exclude(ids(state.staged)),
    },
  }

  action teardown = all {
    state.lifetime == ReadyForTeardown,
    state.workers == Set(),
    state' = { ...state, lifetime: Closed, stackSlots: 0 },
  }

  action step = any {
    spawnDeferred(Update),
    spawnEager(Update),
    nondet parent = taskIds.oneOf()
    any { spawnDeferred(Task(parent)), spawnEager(Task(parent)), spawnDuringShutdown(parent) },
    refuseSpawn(Init),
    refuseSpawn(Render),
    failStartup,
    nondet allocation = Set(QueueAppend, ResultStaging).oneOf()
    failAdmission(Update, allocation),
    assignPending,
    startDeferred,
    nondet id = taskIds.oneOf()
    any {
      park(id, false), park(id, true), finishWorker(id), resume(id),
      finish(id), cancelLive(id), finishCancelled(id),
      failAdmission(Task(id), QueueAppend), failAdmission(Task(id), ResultStaging),
      failAfterAdmission(id, QueueAppend), failAfterAdmission(id, CoroutineStart), failAfterAdmission(id, ResultStaging),
    },
    nextInput,
    beginShutdown,
    interruptSqlite,
    killChildren,
    dropQueued,
    cancelReady,
    dropStaged,
    teardown,
    all { state.lifetime == Closed or isFatal, state' = state },
  }

  val invLiveSlots = all {
    occupied <= state.stackSlots,
    state.stackSlots <= liveLimit,
    ids(state.executing).size() == state.executing.length(),
    state.live == ids(state.executing).union(state.parked),
    ids(state.executing).intersect(state.parked) == Set(),
    state.workers.subseteq(state.parked),
    cancelling.size() <= 1,
  }

  val invFifoStart = all {
    state.started.length() <= taskIds.size(),
    taskIds.forall(id => if (id < state.started.length()) state.started.nth(id) == id else true),
  }

  val invReservations = all {
    state.queueSlots == ids(state.pending),
    state.resultSlots == ids(state.pending).union(ids(state.ready)).union(state.live).union(ids(state.staged)),
    Set(QueueAppend, CoroutineStart, ResultStaging).forall(allocation => state.lifetime != Fatal(AfterAdmission(allocation))),
  }

  val invClosures = {
    val accounted = ids(state.pending).union(ids(state.ready)).union(state.live)
      .union(ids(state.completed)).union(ids(state.cancelledQueued)).union(state.discardedUnwind)
    val count = state.pending.length() + state.ready.length() + state.live.size() + state.completed.length()
      + state.cancelledQueued.length() + state.discardedUnwind.size()
    all {
      state.nextId >= 0 and state.nextId <= taskIds.size(),
      accounted == taskIds.filter(id => id < state.nextId),
      count == accounted.size(),
    }
  }

  val invMessages = all {
    // Completion order partitions into delivered, discarded, and still held.
    state.completed == state.delivered.concat(state.cancelledFinished).concat(state.staged),
    // Live-cancelled returns are discarded against their prior observation.
    ids(state.cancelledLive) == cancelling.union(state.discardedUnwind),
    state.discardedUnwind.intersect(ids(state.completed)) == Set(),
  }

  val invCancellation = {
    val queued = ids(state.cancelledQueued)
    val live = ids(state.cancelledLive)
    val finished = ids(state.cancelledFinished)
    all {
      state.cancelledQueued.length() + state.cancelledLive.length() + state.cancelledFinished.length()
        == queued.union(live).union(finished).size(),
      state.lateSpawns.subseteq(queued),
      queued.intersect(ids(state.started)) == Set(),
      live.subseteq(ids(state.started)),
      finished.subseteq(ids(state.completed)),
      queued.union(live).union(finished).size() == 0 or (state.childrenKilled and state.sqliteInterrupted),
    }
  }

  val invShutdown = {
    val draining = state.lifetime == ReadyForTeardown or state.lifetime == Closed
    val shuttingDown = draining or state.lifetime == ClosingWorkers or state.lifetime == CancellingLive
    all {
      not(state.childrenKilled) or state.sqliteInterrupted,
      state.lifetime != CancellingLive or state.pending == List(),
      not(shuttingDown) or state.delivered.length() == state.deliveriesAtShutdown,
      state.cancelledLive == List() or state.ready == List(),
      not(draining) or all {
        state.sqliteInterrupted and state.childrenKilled,
        state.pending == List(),
        state.ready == List(),
        state.live == Set(),
        state.staged == List(),
        state.workers == Set(),
      },
      state.lifetime != Closed or state.stackSlots == 0,
    }
  }

  val allInvariants = all {
    invLiveSlots, invFifoStart, invReservations, invClosures,
    invMessages, invCancellation, invShutdown,
  }

  val coverageWitness = state.live.size() == 2 and state.pending.length() == 2

  run deliveryTest = init
    .then(spawnEager(Update)).then(park(0, false))
    .then(spawnDeferred(Update)).then(startDeferred).then(park(1, false))
    .then(spawnDeferred(Update)).then(spawnDeferred(Update))
    .expect(coverageWitness and allInvariants)
    .then(resume(1)).then(finish(1)).then(assignPending).then(startDeferred).then(park(2, false))
    .then(resume(0)).then(finish(0))
    .expect(state.delivered == List() and state.staged == List(1, 0))
    .then(nextInput).then(nextInput)
    .expect(state.delivered == List(1, 0) and state.live == Set(2) and state.pending == List(3) and allInvariants)

  run shutdownTest = init
    .then(spawnEager(Update)).then(finish(0))
    .then(spawnEager(Update)).then(park(1, true))
    .then(spawnDeferred(Update))
    .then(beginShutdown)
    .then(interruptSqlite).then(killChildren).then(dropQueued).then(cancelReady).then(cancelLive(1))
    .expect(state.workers == Set(1) and allInvariants)
    .then(finishWorker(1)).then(resume(1)).then(spawnDuringShutdown(1)).then(finishCancelled(1))
    .then(dropStaged).then(teardown)
    .expect(all {
      state.lifetime == Closed,
      state.cancelledQueued == List(2, 3),
      state.cancelledLive == List(1),
      state.cancelledFinished == List(0),
      state.lateSpawns == Set(3),
      state.discardedUnwind == Set(1),
      state.completed == List(0),
      state.delivered == List(),
      allInvariants,
    })

  run prematureCancellationTest = init.then(spawnEager(Update)).then(park(0, true))
    .then(beginShutdown).then(cancelLive(0).fail())

  run heldWorkerCannotResumeTest = init.then(spawnEager(Update)).then(park(0, true))
    .then(beginShutdown).then(interruptSqlite).then(killChildren).then(dropQueued).then(cancelLive(0))
    .then(resume(0).fail())

  run incompleteShutdownCannotTeardownTest = init.then(spawnEager(Update)).then(park(0, true))
    .then(beginShutdown).then(interruptSqlite).then(killChildren).then(dropQueued).then(cancelLive(0))
    .then(teardown.fail())

  run inputAfterShutdownTest = init.then(spawnEager(Update)).then(finish(0))
    .then(beginShutdown).then(nextInput.fail())

  run shutdownInterleavesTest = init
    .then(spawnEager(Update)).then(park(0, true))
    .then(spawnEager(Update)).then(park(1, false)).then(spawnDeferred(Update))
    .then(beginShutdown).then(interruptSqlite).then(killChildren).then(dropQueued).then(cancelLive(0))
    .then(resume(1)).then(finish(1))
    .then(finishWorker(0)).then(resume(0)).then(finishCancelled(0))
    .then(dropStaged).then(teardown)
    .expect(all {
      state.lifetime == Closed,
      state.cancelledQueued == List(2),
      state.cancelledLive == List(0),
      state.cancelledFinished == List(1),
      state.completed == List(1),
      state.delivered == List(),
      allInvariants,
    })

  run taskSpawnTest = init
    .then(spawnEager(Update)).then(spawnEager(Task(0))).then(finish(1))
    .expect(isExecuting(0) and allInvariants)
    .then(spawnDeferred(Task(0))).then(park(0, false)).then(startDeferred)
    .expect(isExecuting(2) and state.started == List(0, 1, 2) and allInvariants)

  run initRefusalTest = init.then(refuseSpawn(Init))
    .expect(state.lifetime == Fatal(WrongPhase(Init)) and state.nextId == 0 and allInvariants)

  run renderRefusalTest = init.then(spawnEager(Update)).then(finish(0)).then(refuseSpawn(Render))
    .expect(state.lifetime == Fatal(WrongPhase(Render)) and state.staged == List(0) and allInvariants)

  run queueAdmissionFailureTest = init
    .then(spawnEager(Update)).then(park(0, false)).then(spawnEager(Update))
    .then(failAdmission(Task(1), QueueAppend))
    .expect(state.lifetime == Fatal(AdmissionFailed(QueueAppend)) and state.nextId == 2 and allInvariants)

  run coroutineAdmissionFailureTest = init.then(failStartup)
    .expect(state.lifetime == Fatal(AdmissionFailed(CoroutineStart)) and state.nextId == 0 and allInvariants)

  run resultAdmissionFailureTest = init
    .then(spawnDeferred(Update)).then(failAdmission(Update, ResultStaging))
    .expect(state.lifetime == Fatal(AdmissionFailed(ResultStaging)) and state.ready == List(0) and allInvariants)
}
