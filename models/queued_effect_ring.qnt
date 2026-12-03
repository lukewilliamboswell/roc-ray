// Frame-thread producer and one off-thread writer, corresponding to
// Streams.queue, Streams.stop, and Streams.drainLoop in src/stdio_effect.zig.
module queued_effect_ring {
  // A small ring and chunk still allow wraparound, short writes, and a
  // refilled ring while the writer holds its own copy.
  pure val capacity = 3
  pure val chunk = 2
  pure val streams = Set(0, 1)

  type Byte = A | B | Newline | Vacant
  type Payload = { text: List[Byte], suffix: List[Byte] }
  type Ring = { slots: List[Byte], head: int, size: int, dead: bool }
  type Writer = Idle | Writing({ stream: int, bytes: List[Byte] })
  type Lifetime = Inactive | Open | Draining | Closed
  type Reply = NoCall | Accepted | TooLarge | Unavailable | BufferFull
  type State = {
    lifetime: Lifetime,
    rings: int -> Ring,
    writer: Writer,
    next: int,
    reply: Reply,
    // Independent, ordered unwritten bytes per stream, including the copy
    // in the writer. Only successful admission, write, or loss changes it.
    unwritten: int -> List[Byte],
    remainingAtShutdown: int,
  }

  var state: State

  pure val emptyRing: Ring = { slots: List(Vacant, Vacant, Vacant), head: 0, size: 0, dead: false }
  pure val payloads: Set[Payload] = Set(
    { text: List(), suffix: List() },
    { text: List(A), suffix: List() },
    { text: List(B), suffix: List(Newline) },
    { text: List(A, B), suffix: List(Newline) },
    { text: List(A, B, A), suffix: List(Newline) },
  )

  pure def min(a: int, b: int): int = if (a < b) a else b
  pure def offset(start: int, count: int): int = (start + count).imod(capacity)

  pure def ringBytes(ring: Ring): List[Byte] =
    range(0, ring.size).foldl(List(), (bytes, index) => bytes.append(ring.slots.nth(offset(ring.head, index))))

  pure def appendBytes(ring: Ring, bytes: List[Byte]): Ring = {
    val start = offset(ring.head, ring.size)
    val slots = range(0, bytes.length()).foldl(ring.slots, (slots, index) =>
      slots.replaceAt(offset(start, index), bytes.nth(index)))
    { ...ring, slots: slots, size: ring.size + bytes.length() }
  }

  pure def takeBytes(ring: Ring, count: int): Ring = {
    // Stale bytes outside the live interval are unobservable. Canonicalize
    // them so exploration need not distinguish their previous contents.
    val slots = range(ring.head, ring.head + count).foldl(ring.slots, (slots, index) =>
      slots.replaceAt(index, Vacant))
    { ...ring, slots: slots, head: offset(ring.head, count), size: ring.size - count }
  }

  pure def available(lifetime: Lifetime): bool = lifetime == Open or lifetime == Draining

  pure def scratchFor(writer: Writer, stream: int): List[Byte] =
    match writer {
      | Idle => List()
      | Writing(write) => if (stream == write.stream) write.bytes else List()
    }

  val stdout = state.rings.get(0)
  val stderr = state.rings.get(1)
  val retained = stdout.size + stderr.size
    + scratchFor(state.writer, 0).length() + scratchFor(state.writer, 1).length()
  val ready = streams.filter(stream => state.rings.get(stream).size > 0)

  action init = state' = {
    lifetime: Inactive,
    rings: streams.mapBy(_ => emptyRing),
    writer: Idle,
    next: 0,
    reply: NoCall,
    unwritten: streams.mapBy(_ => List()),
    remainingAtShutdown: 0,
  }

  action start = all {
    state.lifetime == Inactive,
    state' = { ...state, lifetime: Open },
  }

  action refuseOrQueue(stream: int, payload: Payload): bool = {
    val ring = state.rings.get(stream)
    val requested = payload.text.length() + payload.suffix.length()
    // This is one critical section. The acceptance check in it excludes
    // shutdown even if the producer passed the unlocked early check.
    val reply =
      if (requested > capacity) TooLarge
      else if (state.lifetime != Open or ring.dead) Unavailable
      else if (requested > capacity - ring.size) BufferFull
      else Accepted
    state' = if (reply == Accepted) {
      ...state,
      rings: state.rings.set(stream, appendBytes(appendBytes(ring, payload.text), payload.suffix)),
      unwritten: state.unwritten.set(stream, state.unwritten.get(stream).concat(payload.text.concat(payload.suffix))),
      reply: reply,
    } else {
      ...state,
      reply: reply,
    }
  }

  action stop = all {
    state.lifetime == Open or state.lifetime == Inactive,
    state' = {
      ...state,
      lifetime: if (state.lifetime == Open) Draining else Closed,
      remainingAtShutdown: retained,
    },
  }

  action take = all {
    available(state.lifetime),
    state.writer == Idle,
    ready.size() > 0,
    val stream = if (ready.contains(state.next)) state.next else 1 - state.next
    val ring = state.rings.get(stream)
    val count = min(min(ring.size, capacity - ring.head), chunk)
    state' = {
      ...state,
      rings: state.rings.set(stream, takeBytes(ring, count)),
      writer: Writing({ stream: stream, bytes: ring.slots.slice(ring.head, ring.head + count) }),
      next: 1 - stream,
    },
  }

  // Shutdown closes admission before taking the bound. A take transfers
  // bytes without changing the budget, and only one take can be outstanding.
  // A short write consumes at least one byte, while a failed destination drops
  // that stream's remaining bytes. TLC checks the accounting and join guard.
  // Termination assumes the writer is scheduled and the destination advances
  // or fails. A blocked write can wait indefinitely even with a finite budget.
  def afterDisposing(count: int): int =
    if (state.lifetime == Draining) state.remainingAtShutdown - count
    else state.remainingAtShutdown

  action commitWrite(count: int): bool = match state.writer {
    | Idle => all { false, state' = state }
    | Writing(write) => all {
        count > 0 and count <= write.bytes.length(),
        state' = {
          ...state,
          unwritten: state.unwritten.set(write.stream,
            state.unwritten.get(write.stream).slice(count, state.unwritten.get(write.stream).length())),
          writer: if (count == write.bytes.length()) Idle else Writing({
            stream: write.stream,
            bytes: write.bytes.slice(count, write.bytes.length()),
          }),
          remainingAtShutdown: afterDisposing(count),
        },
      }
  }

  // A failed destination is sealed and emptied under the lock. Any already
  // written prefix stays written. Queued bytes and an unwritten suffix on
  // this stream are abandoned. The other ring remains eligible to drain.
  action failWrite = match state.writer {
    | Idle => all { false, state' = state }
    | Writing(write) => all {
        state' = {
          ...state,
          rings: state.rings.set(write.stream, { ...emptyRing, dead: true }),
          unwritten: state.unwritten.set(write.stream, List()),
          writer: Idle,
          remainingAtShutdown: afterDisposing(write.bytes.length() + state.rings.get(write.stream).size),
        },
      }
  }

  action join = all {
    state.lifetime == Draining,
    ready == Set(),
    state.writer == Idle,
    state' = { ...state, lifetime: Closed },
  }

  action step = any {
    start,
    stop,
    nondet stream = streams.oneOf()
    nondet payload = payloads.oneOf()
    refuseOrQueue(stream, payload),
    take,
    nondet count = Set(1, 2).oneOf()
    commitWrite(count),
    failWrite,
    join,
    all { state.lifetime == Closed, state' = state },
  }

  val invCapacity = all {
    streams.contains(state.next),
    streams.forall(stream => {
      val ring = state.rings.get(stream)
      all {
        ring.slots.length() == capacity,
        ring.head >= 0 and ring.head < capacity,
        ring.size >= 0 and ring.size <= capacity,
        not(ring.dead) or all { ring.size == 0, scratchFor(state.writer, stream) == List() },
      }
    }),
    match state.writer {
      | Idle => true
      | Writing(write) => all {
          streams.contains(write.stream),
          write.bytes.length() > 0 and write.bytes.length() <= chunk,
        }
    },
    retained >= 0 and retained <= streams.size() * capacity + chunk,
  }

  val invFifo = streams.forall(stream => {
    val physical = scratchFor(state.writer, stream).concat(ringBytes(state.rings.get(stream)))
    all {
      not(physical.indices().exists(index => physical.nth(index) == Vacant)),
      physical == state.unwritten.get(stream),
    }
  })

  val invShutdown = all {
    available(state.lifetime) or retained == 0,
    if (state.lifetime == Draining) retained == state.remainingAtShutdown
    else state.remainingAtShutdown == 0,
  }

  val allInvariants = all { invCapacity, invFifo, invShutdown }

  val coverageWitness = state.lifetime == Draining and state.writer != Idle
    and stdout.size > 0 and stderr.size > 0

  pure val a: Payload = { text: List(A), suffix: List() }
  pure val line: Payload = { text: List(B), suffix: List(Newline) }
  pure val full: Payload = { text: List(A, B), suffix: List(Newline) }
  pure val oversize: Payload = { text: List(A, B, A), suffix: List(Newline) }

  run unavailableAndOversizeTest = init
    .then(refuseOrQueue(0, a)).expect(state.reply == Unavailable and retained == 0)
    .then(refuseOrQueue(0, oversize)).expect(state.reply == TooLarge and retained == 0)
    .then(stop).expect(state.lifetime == Closed and allInvariants)

  run atomicAdmissionTest = init.then(start)
    .then(refuseOrQueue(0, line)).expect(state.reply == Accepted and ringBytes(stdout) == List(B, Newline))
    .then(refuseOrQueue(0, line)).expect(all {
      state.reply == BufferFull,
      ringBytes(stdout) == List(B, Newline),
      ringBytes(stderr) == List(),
      allInvariants,
    })
    .then(refuseOrQueue(1, full)).expect(state.reply == Accepted and ringBytes(stderr) == List(A, B, Newline))

  run wraparoundAndAlternationTest = init.then(start)
    .then(refuseOrQueue(0, line)).then(take).then(commitWrite(2))
    .then(refuseOrQueue(0, full)).then(refuseOrQueue(1, a))
    .expect(stdout.head == 2 and stdout.slots == List(B, Newline, A))
    .then(take).expect(state.writer == Writing({ stream: 1, bytes: List(A) }))
    .then(commitWrite(1)).then(take)
    .expect(state.writer == Writing({ stream: 0, bytes: List(A) }) and ringBytes(stdout) == List(B, Newline))
    .then(commitWrite(1)).then(take).then(commitWrite(1))
    .expect(state.writer == Writing({ stream: 0, bytes: List(Newline) }) and allInvariants)
    .then(commitWrite(1)).expect(retained == 0 and allInvariants)

  run completeShutdownTest = init.then(start)
    .then(refuseOrQueue(0, full)).then(take).then(refuseOrQueue(0, line))
    .then(refuseOrQueue(1, full)).then(stop)
    .expect(coverageWitness and retained == 2 * capacity + chunk and allInvariants)
    .then(refuseOrQueue(1, a)).expect(state.reply == Unavailable and retained == 2 * capacity + chunk)
    .then(commitWrite(1)).then(commitWrite(1))
    .then(take).then(commitWrite(2)).then(take).then(commitWrite(1))
    .then(take).then(commitWrite(1)).then(take).then(commitWrite(2))
    .then(join).expect(state.lifetime == Closed and allInvariants)

  run inFlightWritePreventsJoinTest = init.then(start)
    .then(refuseOrQueue(0, a)).then(take).then(stop)
    .expect(ready == Set() and retained == 1 and allInvariants)
    .then(join.fail())

  run failedDestinationTest = init.then(start)
    .then(refuseOrQueue(0, full)).then(take).then(commitWrite(1))
    .then(refuseOrQueue(1, line)).then(failWrite)
    .expect(all {
      stdout.dead and stdout.size == 0,
      ringBytes(stderr) == List(B, Newline),
      allInvariants,
    })
    .then(refuseOrQueue(0, a)).expect(state.reply == Unavailable)
    .then(refuseOrQueue(1, a)).expect(state.reply == Accepted)
    .then(stop).then(take).then(failWrite).then(join)
    .expect(stderr.dead and state.lifetime == Closed and allInvariants)
}
