// Cooperative TCP listener/connection lifecycle, deferred close, and bounded
// shared read working budget, corresponding to src/tcp_effect.zig and the
// TCP heaps in src/host_native.zig.
module tcp_lifecycle {
  pure val maxListeners = 1
  pure val listenerIds = Set(0)
  pure val maxConnections = 2
  pure val connectionIds = Set(0, 1)
  // Represents the 16 MiB shared read working budget in 4 MiB units.
  // A read of `req` in {1, 2} reserves `2 * req` units (2 or 4), covering
  // both the host read buffer and the Roc list copy at delivery.
  pure val readBudgetMax = 4
  pure val readRequests = Set(1, 2)

  type HandleStatus = HandleUnused | HandleOpen | HandleClosing | HandleClosed
  type Listener = { status: HandleStatus, accepting: bool, closedOnUnwind: bool }
  type Connection = {
    status: HandleStatus,
    writeShutDown: bool,
    readCharge: int,
    writing: bool,
    closedOnUnwind: bool,
    fullDuplexClose: bool,
  }

  type AcceptOutcome = AcceptOk | AcceptTimeout | AcceptClosed | AcceptUnavailable
  type ReadOutcome =
    | ReadBytes
    | ReadEndOfStream
    | ReadTimeout
    | ReadClosed
    | ReadConnectionReset
    | ReadUnavailable
  type WriteOutcome = WriteOk | WriteTimeout | WriteClosed | WriteBrokenPipe | WriteUnavailable
  type BudgetPressure = NoPressure | SawBusy | ReleasedAfterBusy | Recovered

  type Reply =
    | Init
    | Ok
    | Parked
    | Bytes
    | EndOfStream
    | Timeout
    | Closed
    | ConnectionReset
    | BrokenPipe
    | Busy
    | AlreadyAccepting
    | AlreadyReading
    | AlreadyWriting
    | ResourceLimit
    | Unavailable

  type State = {
    active: bool,
    listeners: int -> Listener,
    connections: int -> Connection,
    readBudget: int,
    budgetPressure: BudgetPressure,
    lastReply: Reply,
  }

  var state: State

  pure val unusedListener: Listener = { status: HandleUnused, accepting: false, closedOnUnwind: false }
  pure val openListener: Listener = { status: HandleOpen, accepting: false, closedOnUnwind: false }
  pure val unusedConnection: Connection = {
    status: HandleUnused,
    writeShutDown: false,
    readCharge: 0,
    writing: false,
    closedOnUnwind: false,
    fullDuplexClose: false,
  }
  pure val openConnectionRecord: Connection = {
    status: HandleOpen,
    writeShutDown: false,
    readCharge: 0,
    writing: false,
    closedOnUnwind: false,
    fullDuplexClose: false,
  }

  pure def freeListenerSlot(ls: int -> Listener): int =
    if (ls.get(0).status == HandleUnused or ls.get(0).status == HandleClosed) 0
    else -1

  pure def freeConnectionSlot(conns: int -> Connection): int =
    if (conns.get(0).status == HandleUnused) 0
    else if (conns.get(1).status == HandleUnused) 1
    else if (conns.get(0).status == HandleClosed) 0
    else if (conns.get(1).status == HandleClosed) 1
    else -1

  pure def liveCountListeners(ls: int -> Listener): int =
    listenerIds.filter(lid => ls.get(lid).status == HandleOpen or ls.get(lid).status == HandleClosing).size()

  pure def liveCountConnections(conns: int -> Connection): int =
    connectionIds.filter(cid => conns.get(cid).status == HandleOpen or conns.get(cid).status == HandleClosing).size()

  action init = state' = {
    active: true,
    listeners: listenerIds.mapBy(_ => unusedListener),
    connections: connectionIds.mapBy(_ => unusedConnection),
    readBudget: 0,
    budgetPressure: NoPressure,
    lastReply: Init,
  }

  action listen =
    if (not(state.active)) {
      state' = { ...state, lastReply: Unavailable }
    } else {
      val lid = freeListenerSlot(state.listeners)
      if (lid < 0) {
        state' = { ...state, lastReply: ResourceLimit }
      } else {
        state' = {
          ...state,
          listeners: state.listeners.set(lid, openListener),
          lastReply: Ok,
        }
      }
    }

  action startAccept(lid: int): bool = {
    val l = state.listeners.get(lid)
    all {
      l.status != HandleUnused,
      if (l.status != HandleOpen) {
        state' = { ...state, lastReply: Closed }
      } else if (l.accepting) {
        state' = { ...state, lastReply: AlreadyAccepting }
      } else if (not(state.active)) {
        state' = { ...state, lastReply: Unavailable }
      } else {
        state' = {
          ...state,
          listeners: state.listeners.set(lid, { ...l, accepting: true }),
          lastReply: Parked,
        }
      },
    }
  }

  action finishAccept(lid: int, acceptOutcome: AcceptOutcome): bool = {
    val l = state.listeners.get(lid)
    all {
      l.accepting,
      if (l.status == HandleClosing) {
        all {
          acceptOutcome == AcceptClosed,
          state' = {
            ...state,
            listeners: state.listeners.set(lid, { status: HandleClosed, accepting: false, closedOnUnwind: true }),
            lastReply: Closed,
          },
        }
      } else if (not(state.active)) {
        all {
          acceptOutcome == AcceptUnavailable,
          state' = {
            ...state,
            listeners: state.listeners.set(lid, { ...l, accepting: false }),
            lastReply: Unavailable,
          },
        }
      } else {
        match acceptOutcome {
          | AcceptOk => {
              val cid = freeConnectionSlot(state.connections)
              if (cid < 0) {
                state' = {
                  ...state,
                  listeners: state.listeners.set(lid, { ...l, accepting: false }),
                  lastReply: ResourceLimit,
                }
              } else {
                state' = {
                  ...state,
                  listeners: state.listeners.set(lid, { ...l, accepting: false }),
                  connections: state.connections.set(cid, openConnectionRecord),
                  lastReply: Ok,
                }
              }
            }
          | AcceptTimeout =>
              state' = {
                ...state,
                listeners: state.listeners.set(lid, { ...l, accepting: false }),
                lastReply: Timeout,
              }
          | _ => all { false, state' = state }
        }
      },
    }
  }

  action closeListener(lid: int): bool = {
    val l = state.listeners.get(lid)
    all {
      l.status != HandleUnused,
      state' = {
        ...state,
        listeners: state.listeners.set(lid, {
          ...l,
          status: if (l.accepting) HandleClosing else HandleClosed,
        }),
        lastReply: Ok,
      },
    }
  }

  action openConnection =
    if (not(state.active)) {
      state' = { ...state, lastReply: Unavailable }
    } else {
      val cid = freeConnectionSlot(state.connections)
      if (cid < 0) {
        state' = { ...state, lastReply: ResourceLimit }
      } else {
        state' = {
          ...state,
          connections: state.connections.set(cid, openConnectionRecord),
          lastReply: Ok,
        }
      }
    }

  action startRead(cid: int, req: int): bool = {
    val c = state.connections.get(cid)
    val charge = 2 * req
    all {
      c.status != HandleUnused,
      readRequests.contains(req),
      if (c.status != HandleOpen) {
        state' = { ...state, lastReply: Closed }
      } else if (c.readCharge > 0) {
        state' = { ...state, lastReply: AlreadyReading }
      } else if (not(state.active)) {
        state' = { ...state, lastReply: Unavailable }
      } else if (charge > readBudgetMax - state.readBudget) {
        state' = {
          ...state,
          budgetPressure: if (state.budgetPressure == NoPressure) SawBusy else state.budgetPressure,
          lastReply: Busy,
        }
      } else {
        state' = {
          ...state,
          connections: state.connections.set(cid, { ...c, readCharge: charge }),
          readBudget: state.readBudget + charge,
          budgetPressure: if (state.budgetPressure == ReleasedAfterBusy) Recovered else state.budgetPressure,
          lastReply: Parked,
        }
      },
    }
  }

  action finishRead(cid: int, readOutcome: ReadOutcome): bool = {
    val c = state.connections.get(cid)
    val deferredClosed = c.status == HandleClosing and not(c.writing)
    val nextConn = {
      ...c,
      readCharge: 0,
      status: if (deferredClosed) HandleClosed else c.status,
      closedOnUnwind: if (deferredClosed) true else c.closedOnUnwind,
    }
    val nextPressure = if (state.budgetPressure == SawBusy) ReleasedAfterBusy else state.budgetPressure
    all {
      c.readCharge > 0,
      if (c.status == HandleClosing) {
        all {
          readOutcome == ReadClosed,
          state' = {
            ...state,
            connections: state.connections.set(cid, nextConn),
            readBudget: state.readBudget - c.readCharge,
            budgetPressure: nextPressure,
            lastReply: Closed,
          },
        }
      } else if (not(state.active)) {
        all {
          readOutcome == ReadUnavailable,
          state' = {
            ...state,
            connections: state.connections.set(cid, nextConn),
            readBudget: state.readBudget - c.readCharge,
            budgetPressure: nextPressure,
            lastReply: Unavailable,
          },
        }
      } else {
        match readOutcome {
          | ReadBytes =>
              state' = {
                ...state,
                connections: state.connections.set(cid, nextConn),
                readBudget: state.readBudget - c.readCharge,
                budgetPressure: nextPressure,
                lastReply: Bytes,
              }
          | ReadEndOfStream =>
              state' = {
                ...state,
                connections: state.connections.set(cid, nextConn),
                readBudget: state.readBudget - c.readCharge,
                budgetPressure: nextPressure,
                lastReply: EndOfStream,
              }
          | ReadTimeout =>
              state' = {
                ...state,
                connections: state.connections.set(cid, nextConn),
                readBudget: state.readBudget - c.readCharge,
                budgetPressure: nextPressure,
                lastReply: Timeout,
              }
          | ReadConnectionReset =>
              state' = {
                ...state,
                connections: state.connections.set(cid, nextConn),
                readBudget: state.readBudget - c.readCharge,
                budgetPressure: nextPressure,
                lastReply: ConnectionReset,
              }
          | _ => all { false, state' = state }
        }
      },
    }
  }

  action startWrite(cid: int): bool = {
    val c = state.connections.get(cid)
    all {
      c.status != HandleUnused,
      if (c.status != HandleOpen) {
        state' = { ...state, lastReply: Closed }
      } else if (c.writeShutDown) {
        state' = { ...state, lastReply: BrokenPipe }
      } else if (c.writing) {
        state' = { ...state, lastReply: AlreadyWriting }
      } else if (not(state.active)) {
        state' = { ...state, lastReply: Unavailable }
      } else {
        state' = {
          ...state,
          connections: state.connections.set(cid, { ...c, writing: true }),
          lastReply: Parked,
        }
      },
    }
  }

  action finishWrite(cid: int, writeOutcome: WriteOutcome): bool = {
    val c = state.connections.get(cid)
    val deferredClosed = c.status == HandleClosing and c.readCharge == 0
    val nextConn = {
      ...c,
      writing: false,
      status: if (deferredClosed) HandleClosed else c.status,
      closedOnUnwind: if (deferredClosed) true else c.closedOnUnwind,
    }
    all {
      c.writing,
      if (c.status == HandleClosing) {
        all {
          writeOutcome == WriteClosed,
          state' = {
            ...state,
            connections: state.connections.set(cid, nextConn),
            lastReply: Closed,
          },
        }
      } else if (not(state.active)) {
        all {
          writeOutcome == WriteUnavailable,
          state' = {
            ...state,
            connections: state.connections.set(cid, nextConn),
            lastReply: Unavailable,
          },
        }
      } else {
        match writeOutcome {
          | WriteOk =>
              state' = {
                ...state,
                connections: state.connections.set(cid, nextConn),
                lastReply: Ok,
              }
          | WriteTimeout =>
              state' = {
                ...state,
                connections: state.connections.set(cid, nextConn),
                lastReply: Timeout,
              }
          | WriteBrokenPipe =>
              state' = {
                ...state,
                connections: state.connections.set(cid, nextConn),
                lastReply: BrokenPipe,
              }
          | _ => all { false, state' = state }
        }
      },
    }
  }

  action shutdownWrite(cid: int): bool = {
    val c = state.connections.get(cid)
    all {
      c.status != HandleUnused,
      if (c.status != HandleOpen) {
        state' = { ...state, lastReply: Closed }
      } else {
        state' = {
          ...state,
          connections: state.connections.set(cid, { ...c, writeShutDown: true }),
          lastReply: Ok,
        }
      },
    }
  }

  action closeConnection(cid: int): bool = {
    val c = state.connections.get(cid)
    val activeOps = c.readCharge > 0 or c.writing
    val bothActive = c.readCharge > 0 and c.writing
    all {
      c.status != HandleUnused,
      state' = {
        ...state,
        connections: state.connections.set(cid, {
          ...c,
          status: if (activeOps) HandleClosing else HandleClosed,
          writeShutDown: true,
          fullDuplexClose: c.fullDuplexClose or bothActive,
        }),
        lastReply: Ok,
      },
    }
  }

  action deactivate = all {
    state.active,
    state' = { ...state, active: false, lastReply: Unavailable },
  }

  action step = any {
    listen,
    nondet lid = listenerIds.oneOf()
    startAccept(lid),
    nondet lid = listenerIds.oneOf()
    nondet acceptOutcome = Set(AcceptOk, AcceptTimeout, AcceptClosed, AcceptUnavailable).oneOf()
    finishAccept(lid, acceptOutcome),
    nondet lid = listenerIds.oneOf()
    closeListener(lid),
    openConnection,
    nondet cid = connectionIds.oneOf()
    nondet req = readRequests.oneOf()
    startRead(cid, req),
    nondet cid = connectionIds.oneOf()
    nondet readOutcome = Set(
      ReadBytes, ReadEndOfStream, ReadTimeout, ReadClosed, ReadConnectionReset, ReadUnavailable
    ).oneOf()
    finishRead(cid, readOutcome),
    nondet cid = connectionIds.oneOf()
    startWrite(cid),
    nondet cid = connectionIds.oneOf()
    nondet writeOutcome = Set(WriteOk, WriteTimeout, WriteClosed, WriteBrokenPipe, WriteUnavailable).oneOf()
    finishWrite(cid, writeOutcome),
    nondet cid = connectionIds.oneOf()
    shutdownWrite(cid),
    nondet cid = connectionIds.oneOf()
    closeConnection(cid),
    deactivate,
  }

  val invBudget = {
    val reservedSum = connectionIds.fold(0, (acc, cid) => acc + state.connections.get(cid).readCharge)
    all {
      state.readBudget >= 0 and state.readBudget <= readBudgetMax,
      state.readBudget == reservedSum,
      connectionIds.forall(cid => Set(0, 2, 4).contains(state.connections.get(cid).readCharge)),
    }
  }

  val invListeners = all {
    liveCountListeners(state.listeners) <= maxListeners,
    listenerIds.forall(lid => {
      val l = state.listeners.get(lid)
      all {
        l.status == HandleUnused implies (not(l.accepting) and not(l.closedOnUnwind)),
        l.status == HandleOpen implies not(l.closedOnUnwind),
        l.status == HandleClosing implies (l.accepting and not(l.closedOnUnwind)),
        l.status == HandleClosed implies not(l.accepting),
      }
    }),
  }

  val invConnections = all {
    liveCountConnections(state.connections) <= maxConnections,
    connectionIds.forall(cid => {
      val c = state.connections.get(cid)
      all {
        c.status == HandleUnused implies all {
          not(c.writeShutDown),
          c.readCharge == 0,
          not(c.writing),
          not(c.closedOnUnwind),
          not(c.fullDuplexClose),
        },
        c.status == HandleOpen implies (not(c.closedOnUnwind) and not(c.fullDuplexClose)),
        c.status == HandleClosing implies all {
          c.writeShutDown,
          c.readCharge > 0 or c.writing,
          not(c.closedOnUnwind),
        },
        c.status == HandleClosed implies all {
          c.writeShutDown,
          c.readCharge == 0,
          not(c.writing),
        },
        c.fullDuplexClose implies (c.status == HandleClosing or c.status == HandleClosed),
      }
    }),
  }

  val allInvariants = all { invBudget, invListeners, invConnections }

  val coverageWitness = connectionIds.exists(cid => {
    val c = state.connections.get(cid)
    c.status == HandleClosed and c.closedOnUnwind
  }) and state.readBudget == 0

  // Negated-reachability properties for counterexample generation (not in allInvariants).
  val noFullDuplexDeferredClose = not(connectionIds.exists(cid => {
    val c = state.connections.get(cid)
    c.status == HandleClosed and c.closedOnUnwind and c.fullDuplexClose and state.readBudget == 0
  }))

  val noBudgetSaturationThenRecovery = state.budgetPressure != Recovered

  run listenerAcceptAndDeferredCloseTest = init
    .then(listen).expect(state.lastReply == Ok and state.listeners.get(0).status == HandleOpen)
    .then(listen).expect(state.lastReply == ResourceLimit)
    .then(startAccept(0)).expect(state.lastReply == Parked and state.listeners.get(0).accepting)
    .then(startAccept(0)).expect(state.lastReply == AlreadyAccepting)
    .then(finishAccept(0, AcceptOk)).expect(state.lastReply == Ok and state.connections.get(0).status == HandleOpen)
    .then(startAccept(0)).then(closeListener(0))
    .expect(state.listeners.get(0).status == HandleClosing and state.listeners.get(0).accepting)
    .then(startAccept(0)).expect(state.lastReply == Closed)
    .then(finishAccept(0, AcceptClosed))
    .expect(state.lastReply == Closed and state.listeners.get(0).status == HandleClosed and state.listeners.get(0).closedOnUnwind)
    .then(closeListener(0)).expect(state.lastReply == Ok and state.listeners.get(0).status == HandleClosed and allInvariants)

  run fullDuplexDeferredCloseTest = init
    .then(openConnection).expect(state.lastReply == Ok and state.connections.get(0).status == HandleOpen)
    .then(startRead(0, 1)).expect(state.lastReply == Parked and state.readBudget == 2)
    .then(startRead(0, 1)).expect(state.lastReply == AlreadyReading and state.readBudget == 2)
    .then(startWrite(0)).expect(state.lastReply == Parked and state.connections.get(0).writing)
    .then(startWrite(0)).expect(state.lastReply == AlreadyWriting)
    .then(closeConnection(0))
    .expect(state.connections.get(0).status == HandleClosing and state.connections.get(0).fullDuplexClose)
    .then(finishRead(0, ReadClosed))
    .expect(state.lastReply == Closed and state.connections.get(0).status == HandleClosing and state.readBudget == 0)
    .then(finishWrite(0, WriteClosed))
    .expect(all {
      state.lastReply == Closed,
      state.connections.get(0).status == HandleClosed,
      state.connections.get(0).closedOnUnwind,
      coverageWitness,
      not(noFullDuplexDeferredClose),
      allInvariants,
    })

  run budgetSaturationAndRecoveryTest = init
    .then(openConnection).then(openConnection)
    .then(openConnection).expect(state.lastReply == ResourceLimit)
    .then(startRead(0, 2)).expect(state.lastReply == Parked and state.readBudget == 4)
    .then(startRead(1, 1)).expect(state.lastReply == Busy and state.readBudget == 4 and state.budgetPressure == SawBusy)
    .then(finishRead(0, ReadBytes)).expect(state.lastReply == Bytes and state.readBudget == 0 and state.budgetPressure == ReleasedAfterBusy)
    .then(startRead(1, 1)).expect(state.lastReply == Parked and state.readBudget == 2 and not(noBudgetSaturationThenRecovery))
    .then(finishRead(1, ReadEndOfStream)).expect(state.lastReply == EndOfStream and state.readBudget == 0 and allInvariants)

  run halfCloseAndDeactivateTest = init
    .then(openConnection)
    .then(shutdownWrite(0)).expect(state.lastReply == Ok and state.connections.get(0).writeShutDown)
    .then(shutdownWrite(0)).expect(state.lastReply == Ok)
    .then(startWrite(0)).expect(state.lastReply == BrokenPipe)
    .then(startRead(0, 1)).expect(state.lastReply == Parked and state.readBudget == 2)
    .then(deactivate).expect(not(state.active) and state.lastReply == Unavailable)
    .then(openConnection).expect(state.lastReply == Unavailable)
    .then(listen).expect(state.lastReply == Unavailable)
    .then(finishRead(0, ReadUnavailable)).expect(state.lastReply == Unavailable and state.readBudget == 0)
    .then(closeConnection(0)).expect(state.connections.get(0).status == HandleClosed)
    .then(shutdownWrite(0)).expect(state.lastReply == Closed and allInvariants)
}
