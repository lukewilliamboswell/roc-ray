module window_close {
  type Policy = Exit | Deliver
  type ExitCause = CloseButton | ExitKey | UpdateExit
  type Lifetime = Boundary | Updating | Stopped(ExitCause)
  type State = {
    policy: Policy,
    lifetime: Lifetime,
    pending: bool,
    currentRequest: bool,
    intervalRequests: int,
    deliveredRequests: int,
    closeInputs: int,
    totalInputs: int,
  }

  var state: State

  // Two requests in an interval distinguish coalescing from dropping an event.
  // Three inputs cover delivery, the following quiet cycle, and delivery again.
  action boot(policy) = state' = {
    policy: policy, lifetime: Boundary, pending: false, currentRequest: false,
    intervalRequests: 0, deliveredRequests: 0, closeInputs: 0, totalInputs: 0,
  }

  action init = any { boot(Exit), boot(Deliver) }

  action requestClose = all {
    state.lifetime == Boundary,
    state.intervalRequests < 2,
    state' = { ...state, pending: true, intervalRequests: state.intervalRequests + 1 },
  }

  // The host checks close policy and the configured exit key before offering
  // this cycle's input. The key bypasses Deliver just as it does in raylib.
  action exitKey = all {
    state.lifetime == Boundary,
    state' = { ...state, lifetime: Stopped(ExitKey), pending: false, intervalRequests: 0 },
  }

  action closeUnderExit = all {
    state.lifetime == Boundary, state.policy == Exit, state.pending,
    state' = { ...state, lifetime: Stopped(CloseButton), pending: false, intervalRequests: 0 },
  }

  action offerInput = all {
    state.lifetime == Boundary, state.totalInputs < 3,
    state.policy == Deliver or not(state.pending),
    state' = {
      ...state,
      lifetime: Updating,
      pending: false,
      currentRequest: state.pending,
      intervalRequests: 0,
      deliveredRequests: state.deliveredRequests + state.intervalRequests,
      closeInputs: state.closeInputs + (if (state.pending) 1 else 0),
      totalInputs: state.totalInputs + 1,
    },
  }

  action continueApp = all {
    state.lifetime == Updating,
    state' = { ...state, lifetime: Boundary, currentRequest: false },
  }

  action exitFromUpdate = all {
    state.lifetime == Updating,
    state' = { ...state, lifetime: Stopped(UpdateExit), currentRequest: false },
  }

  action step = any {
    requestClose, exitKey, closeUnderExit, offerInput, continueApp, exitFromUpdate,
    state' = state,
  }

  val allInvariants = all {
    state.pending == (state.intervalRequests > 0),
    state.currentRequest implies state.lifetime == Updating,
    state.closeInputs <= state.totalInputs,
    state.closeInputs <= state.deliveredRequests,
    state.deliveredRequests <= 2 * state.closeInputs,
    (state.policy == Exit) implies all {
      state.closeInputs == 0,
      not(state.currentRequest),
      state.deliveredRequests == 0,
    },
  }

  val coverageWitness = state.currentRequest and state.closeInputs == 1 and state.deliveredRequests == 2

  run coalescedThenQuietTest = boot(Deliver)
    .then(requestClose).then(requestClose).then(offerInput)
    .expect(coverageWitness and allInvariants)
    .then(continueApp).then(offerInput)
    .expect(not(state.currentRequest) and state.closeInputs == 1)
    .then(continueApp).then(requestClose).then(offerInput)
    .expect(state.totalInputs == 3 and state.closeInputs == 2 and state.deliveredRequests == 3 and allInvariants)

  run closeExitsWithoutInputTest = boot(Exit).then(requestClose).then(closeUnderExit)
    .expect(state.lifetime == Stopped(CloseButton) and state.totalInputs == 0 and allInvariants)

  run exitKeyIgnoresDeliverTest = boot(Deliver).then(requestClose).then(exitKey)
    .expect(state.lifetime == Stopped(ExitKey) and state.totalInputs == 0 and allInvariants)

  run updateCanActOnRequestTest = boot(Deliver).then(requestClose).then(offerInput).then(exitFromUpdate)
    .expect(state.lifetime == Stopped(UpdateExit) and state.closeInputs == 1 and allInvariants)
}
