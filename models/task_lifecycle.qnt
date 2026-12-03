module task_lifecycle {
  pure val taskIds = Set(0, 1, 2, 3)
  pure val liveLimit = 2

  // Abstracts the queue, live slots, and results in src/tasks.zig. Task IDs
  // stand in for closures and messages. Each transition runs serially.
  type State = {
    nextId: int,
    pending: List[int],
    live: Set[int],
    staged: List[int],
    cancelled: Set[int],
    closed: bool,
    // Histories used to check start order and delivery order independently.
    started: List[int],
    completed: List[int],
    delivered: List[int],
  }

  var state: State

  pure def ids(items: List[int]): Set[int] =
    items.foldl(Set(), (seen, id) => seen.union(Set(id)))

  action init = state' = {
    nextId: 0,
    pending: List(),
    live: Set(),
    staged: List(),
    cancelled: Set(),
    closed: false,
    started: List(),
    completed: List(),
    delivered: List(),
  }

  action spawn = all {
    not(state.closed),
    taskIds.contains(state.nextId),
    state' = { ...state, nextId: state.nextId + 1, pending: state.pending.append(state.nextId) },
  }

  action start = all {
    not(state.closed),
    state.pending.length() > 0,
    state.live.size() < liveLimit,
    val id = state.pending.head()
    state' = {
      ...state,
      pending: state.pending.tail(),
      live: state.live.union(Set(id)),
      started: state.started.append(id),
    },
  }

  // A live task can finish in any order. Completion includes reaping its slot.
  action finish(id) = all {
    not(state.closed),
    state.live.contains(id),
    state' = {
      ...state,
      live: state.live.exclude(Set(id)),
      staged: state.staged.append(id),
      completed: state.completed.append(id),
    },
  }

  // Only the input boundary moves staged messages to the application.
  action nextInput = all {
    not(state.closed),
    state' = { ...state, staged: List(), delivered: state.delivered.concat(state.staged) },
  }

  // Abstracts orderly shutdown after cancellation and draining have completed.
  action shutdown = all {
    not(state.closed),
    state' = {
      ...state,
      closed: true,
      cancelled: ids(state.pending).union(state.live).union(ids(state.staged)),
      pending: List(),
      live: Set(),
      staged: List(),
    },
  }

  action step = any {
    spawn,
    start,
    nondet id = taskIds.oneOf()
    finish(id),
    nextInput,
    shutdown,
    // A stopped host can stutter without producing another input.
    all { state.closed, state' = state },
  }

  val invLiveLimit = state.live.size() <= liveLimit

  val invFifoStart = all {
    state.started.length() <= taskIds.size(),
    taskIds.forall(id => if (id < state.started.length()) state.started.nth(id) == id else true),
  }

  val invTaskAccounting = {
    val accounted = ids(state.pending)
      .union(state.live)
      .union(ids(state.staged))
      .union(ids(state.delivered))
      .union(state.cancelled)
    val count = state.pending.length() + state.live.size() + state.staged.length()
      + state.delivered.length() + state.cancelled.size()
    accounted == taskIds.filter(id => id < state.nextId) and count == accounted.size()
  }

  val invDeliveryOrder = all {
    state.delivered.length() <= state.completed.length(),
    taskIds.forall(index =>
      if (index < state.delivered.length()) state.delivered.nth(index) == state.completed.nth(index)
      else true),
    state.closed or state.completed == state.delivered.concat(state.staged),
  }

  val invShutdownDrained = not(state.closed) or all {
    state.pending == List(),
    state.live == Set(),
    state.staged == List(),
  }

  val allInvariants = all {
    invLiveLimit,
    invFifoStart,
    invTaskAccounting,
    invDeliveryOrder,
    invShutdownDrained,
  }

  run deliveryTest = init
    .then(spawn).then(start)
    .then(spawn).then(start)
    .then(spawn)
    .expect(state.live == Set(0, 1) and state.pending == List(2) and allInvariants)
    .then(finish(1)).then(start)
    .then(finish(0))
    .expect(state.delivered == List() and state.staged == List(1, 0))
    .then(nextInput).then(nextInput)
    .expect(state.delivered == List(1, 0) and state.live == Set(2) and allInvariants)

  run shutdownTest = init
    .then(spawn).then(start)
    .then(spawn).then(start)
    .then(spawn)
    .then(finish(1))
    .then(shutdown)
    .expect(state.closed and state.cancelled == Set(0, 1, 2) and state.delivered == List() and allInvariants)
}
