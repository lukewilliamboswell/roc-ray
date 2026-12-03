module resource_handles {
  // Two heap kinds stand for wrong-kind lookup and the ordering of the frame
  // drain in host_native.zig. The bounds keep enumeration small. The token
  // generation limit stands for exhaustion of the native 40-bit field. At
  // most two Roc references per slot are represented.
  // The native tests cover bit encoding and pointer routing. This model starts
  // with correctly routed ARC operations and abstracts destruction as atomic.
  pure val frameLimit = 16
  pure val maxGeneration = 2

  type Kind = Database | Texture
  type Token = { kind: Kind, index: int, generation: int }
  type Word = Malformed | Decoded(Token)
  type SlotPhase = Free | Owned(int) | Retired
  type Slot = { kind: Kind, index: int, generation: int, phase: SlotPhase }
  type State = {
    slots: List[Slot],
    retirements: Set[Token],
    destructions: Set[Token],
    duplicateDestruction: bool,
    frameDestructions: Set[Token],
  }

  var state: State

  pure def emptySlot(kind: Kind, index: int): Slot =
    { kind: kind, index: index, generation: 0, phase: Free }

  pure def initial(slots: List[Slot]): State = {
    slots: slots,
    retirements: Set(),
    destructions: Set(),
    duplicateDestruction: false,
    frameDestructions: Set(),
  }

  action init = state' = initial(List(emptySlot(Database, 0), emptySlot(Texture, 0), emptySlot(Texture, 1)))

  pure def token(slot: Slot): Token =
    { kind: slot.kind, index: slot.index, generation: slot.generation }

  pure def refs(slot: Slot): int =
    match slot.phase {
      | Owned(count) => count
      | _ => 0
    }

  pure def tokens(slots: List[Slot], include: (Slot) => bool): Set[Token] =
    slots.foldl(Set(), (seen, slot) =>
      if (include(slot)) seen.union(Set(token(slot))) else seen)

  pure def matches(slot: Slot, handle: Token): bool =
    slot.kind == handle.kind and slot.index == handle.index

  pure def referenceCount(current: State, expected: Kind, word: Word): int =
    match word {
      | Malformed => 0
      | Decoded(handle) =>
          if (handle.kind != expected or handle.generation <= 0) 0
          else current.slots.foldl(0, (found, slot) =>
            if (matches(slot, handle) and slot.generation == handle.generation) refs(slot)
            else found)
    }

  pure def setPhase(current: State, handle: Token, phase: SlotPhase): List[Slot] =
    current.slots.foldl(List(), (slots, slot) =>
      slots.append(if (matches(slot, handle)) { ...slot, phase: phase } else slot))

  pure def retiredInHeap(current: State, kind: Kind, limit: int): Set[Token] =
    // Like drainRetired, visit slots in index order and stop at the limit.
    current.slots.foldl(Set(), (selected, slot) =>
      if (slot.kind == kind and slot.phase == Retired and selected.size() < limit)
        selected.union(Set(token(slot)))
      else selected)

  pure def destroy(current: State, selected: Set[Token]): State = {
    ...current,
    slots: current.slots.foldl(List(), (slots, slot) =>
      slots.append(if (selected.contains(token(slot))) { ...slot, phase: Free } else slot)),
    destructions: current.destructions.union(selected),
    duplicateDestruction: current.duplicateDestruction or
      selected.intersect(current.destructions) != Set(),
  }

  pure def drainFrame(current: State): State = {
    // The database heap can close one connection per drain. Both heaps spend
    // from the same budget, in host order.
    val databases = retiredInHeap(current, Database, 1)
    val textures = retiredInHeap(current, Texture, frameLimit - databases.size())
    val selected = databases.union(textures)
    val drained = destroy(current, selected)
    { ...drained, frameDestructions: selected }
  }

  pure def insert(current: State, kind: Kind): State = {
    // A full heap can reclaim its own retired slots during installation.
    // This synchronous path is independent of the end-of-frame drain.
    val hasFree = current.slots.foldl(false, (found, slot) =>
      found or (slot.kind == kind and slot.phase == Free))
    val available = if (hasFree) current
      else destroy(current, retiredInHeap(current, kind, current.slots.length()))
    val result = available.slots.foldl({ slots: List(), inserted: false }, (acc, slot) =>
      if (not(acc.inserted) and slot.kind == kind and slot.phase == Free and slot.generation < maxGeneration)
        { slots: acc.slots.append({ ...slot, generation: slot.generation + 1, phase: Owned(1) }), inserted: true }
      else { ...acc, slots: acc.slots.append(slot) })
    { ...available, slots: result.slots }
  }

  action allocate(kind) = state' = insert(state, kind)

  action retain(handle) = {
    val count = referenceCount(state, handle.kind, Decoded(handle))
    all {
      count == 1,
      state' = { ...state, slots: setPhase(state, handle, Owned(count + 1)) },
    }
  }

  action release(handle) = {
    val count = referenceCount(state, handle.kind, Decoded(handle))
    all {
      count > 0,
      state' = {
        ...state,
        slots: setPhase(state, handle, if (count == 1) Retired else Owned(count - 1)),
        retirements: if (count == 1) state.retirements.union(Set(handle)) else state.retirements,
      },
    }
  }

  action endFrame = state' = drainFrame(state)

  val owned = tokens(state.slots, slot => refs(slot) > 0)
  val awaitingDestruction = tokens(state.slots, slot => slot.phase == Retired)

  action step = any {
    nondet kind = Set(Database, Texture).oneOf()
    allocate(kind),
    nondet handle = owned.oneOf()
    retain(handle),
    nondet handle = owned.oneOf()
    release(handle),
    endFrame,
  }

  val minted = state.slots.foldl(Set(), (seen, slot) =>
    seen.union(1.to(maxGeneration).filter(generation => generation <= slot.generation)
      .map(generation => { ...token(slot), generation: generation })))

  val allInvariants = all {
    // Each generation occupies exactly one stage, and previous generations
    // must have finished destruction before the slot was reused.
    minted == owned.union(awaitingDestruction).union(state.destructions),
    owned.intersect(state.retirements) == Set(),
    awaitingDestruction.intersect(state.destructions) == Set(),
    state.retirements == awaitingDestruction.union(state.destructions),
    not(state.duplicateDestruction),
    state.frameDestructions.subseteq(state.destructions),
    state.frameDestructions.size() <= frameLimit,
    state.frameDestructions.filter(handle => handle.kind == Database).size() <= 1,
    minted.forall(handle =>
      (referenceCount(state, handle.kind, Decoded(handle)) > 0) == owned.contains(handle)),
    minted.forall(handle =>
      referenceCount(state, if (handle.kind == Texture) Database else Texture, Decoded(handle)) == 0),
  }

  pure val firstTexture = { kind: Texture, index: 0, generation: 1 }
  pure val nextTexture = { ...firstTexture, generation: 2 }
  pure val secondTexture = { ...firstTexture, index: 1 }

  val coverageWitness = state.destructions.contains(firstTexture) and owned.contains(nextTexture)

  run retirementTest = init.then(allocate(Texture)).then(retain(firstTexture)).then(release(firstTexture))
    .expect(referenceCount(state, Texture, Decoded(firstTexture)) == 1 and state.retirements == Set())
    .then(release(firstTexture))
    .expect(awaitingDestruction == Set(firstTexture) and state.destructions == Set() and allInvariants)
    .expect(referenceCount(state, Texture, Decoded(firstTexture)) == 0)
    .then(endFrame)
    .expect(state.destructions == Set(firstTexture) and awaitingDestruction == Set() and allInvariants)
    .then(allocate(Texture))
    .expect(coverageWitness and referenceCount(state, Texture, Decoded(firstTexture)) == 0 and allInvariants)

  run capacityDrainTest = init.then(allocate(Texture)).then(release(firstTexture)).then(allocate(Texture))
    .expect(owned == Set(secondTexture) and awaitingDestruction == Set(firstTexture) and state.destructions == Set())
    .then(allocate(Texture))
    .expect(owned == Set(nextTexture, secondTexture) and awaitingDestruction == Set() and allInvariants)
    .expect(state.frameDestructions == Set() and state.destructions == Set(firstTexture))

  run saturationTest = init.then(allocate(Texture)).then(allocate(Texture)).then(allocate(Texture))
    .expect(owned == Set(firstTexture, secondTexture) and state.destructions == Set() and allInvariants)

  run exhaustedSlotTest = init.then(allocate(Texture)).then(release(firstTexture)).then(endFrame)
    .then(allocate(Texture)).then(release(nextTexture)).then(endFrame).then(allocate(Texture))
    .expect(owned == Set(secondTexture) and state.destructions == Set(firstTexture, nextTexture) and allInvariants)

  run tokenValidationTest = init.then(allocate(Texture))
    .expect(all {
      referenceCount(state, Texture, Malformed) == 0,
      referenceCount(state, Texture, Decoded({ ...firstTexture, generation: 0 })) == 0,
      referenceCount(state, Texture, Decoded({ ...firstTexture, index: 2 })) == 0,
      referenceCount(state, Texture, Decoded(nextTexture)) == 0,
      referenceCount(state, Database, Decoded(firstTexture)) == 0,
      referenceCount(state, Texture, Decoded(firstTexture)) == 1,
    })

  // The exhaustive heap has only three slots. Exercise the literal boundary
  // with a fixed larger state using the same drain: the first database
  // consumes one of the 16 slots, 15 textures follow, and the rest wait.
  pure val retiredFrame = {
    val first = { ...emptySlot(Database, 0), generation: 1, phase: Retired }
    val second = { ...first, index: 1 }
    val slots = range(0, 17).foldl(List(first, second), (current, index) =>
      current.append({ ...emptySlot(Texture, index), generation: 1, phase: Retired }))
    val current = initial(slots)
    { ...current, retirements: tokens(slots, _ => true) }
  }

  run frameLimitTest = (state' = retiredFrame)
    .then(endFrame)
    .expect(all {
      state.frameDestructions.size() == 16,
      state.frameDestructions.contains({ kind: Database, index: 0, generation: 1 }),
      awaitingDestruction == Set(
        { kind: Database, index: 1, generation: 1 },
        { ...firstTexture, index: 15 },
        { ...firstTexture, index: 16 },
      ),
      allInvariants,
    })
    .then(endFrame)
    .expect(awaitingDestruction == Set() and state.destructions.size() == 19 and allInvariants)

  run capacityDrainCanExceedFrameLimitTest = (state' = retiredFrame)
    .then(allocate(Texture))
    .expect(all {
      owned == Set(nextTexture),
      state.destructions.size() == 17,
      state.destructions.forall(handle => handle.kind == Texture),
      state.frameDestructions == Set(),
      allInvariants,
    })

}
