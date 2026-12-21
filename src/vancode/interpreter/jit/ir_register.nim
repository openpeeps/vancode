# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## IR recording layer for the register JIT (IR-1a: recording seam only).
##
## The recorder walks register bytecode (`CachedOps`) over a pc range
## once and produces a flat instruction list. Semantics live on the
## instructions themselves: original pc, opcode, def/use value ids,
## control successors, effect class, raw arguments. Analysis facts
## (kinds, encoded masks, pins, hoisted globals) are NOT part of the
## instruction meaning; later milestones carry them in side tables
## keyed by instruction id so passes can invalidate and recompute them.
##
## Value model: every def creates a fresh value id; reads reference
## the reaching def id (slot-versioned during the linear recording
## walk, entry values for reads with no earlier def in pc order).
## Value ids are independent of frame slots; `slot` on a value is
## only the migration mapping used by the first lowering.
##
## This module deliberately does not lower anything yet. `verifyIr`
## checks structural validity (targets, reaching defs, effect
## consistency) so later passes can trust the recorded form.
##
## Deopt contract (binding on later passes): every guard/deopt exit
## must resume the interpreter with exact state at the original pc.
## Current exit kinds: entry-guard failure (fragment closure returns
## -2; VM interprets the lap, guard streak drives kind resampling,
## capped, then disable), snapshot deopt (stub returns
## -jitDeoptBase - pc; live slots materialized per-pc decode modes,
## hoisted globals flushed; streak disables at cap), method bail
## flag (whole-proc closure reinterprets the chunk), and ordinary
## lap/proc exits. A pass may move, duplicate, sink, or delete an
## operation only if the resume mapping at its original pc still
## reconstructs exact state, traps included. Slots whose analysis
## kind is unknown stay on guarded lanes; entry-guard resampling
## engages only for concrete-kind live-in slots.

import std/[tables, sets, sequtils, algorithm]
import ../[chunk, value, vm]
import ./jit_values

type
  IrEffect* = enum
    iePure     ## no side effect, no trap: freely foldable/deletable
    ieTrap     ## may trap (div/mod by zero class): never speculated
    ieRead     ## reads memory/globals (may trap on bad shapes)
    ieWrite    ## writes memory/globals
    ieCall     ## host/native call: may mutate anything reachable
    ieControl  ## jumps, returns, halts, try edges
    ieUnknown  ## unclassified: treated as all of the above

  IrValue* = object
    defPc*: int    ## original pc of the def, -1 for entry/live-in values
    slot*: int     ## home frame slot (migration mapping), -1 if none

  IrInstr* = object
    pc*: int
    op*: Opcode
    defSlots*: seq[int]  ## frame slots defined (usually 0 or 1)
    defVals*: seq[int]   ## value ids defined, parallel to defSlots
    srcSlots*: seq[int]  ## frame slots read, parallel to srcVals
    srcVals*: seq[int]   ## reaching value ids read (-1 when outside frame)
    succs*: seq[int]     ## successor original pcs (fallthrough + targets)
    effect*: IrEffect
    dead*: bool        ## marked by passes (e.g. DCE): lowering skips the body
    hasFold*: bool     ## foldConsts proved a constant result
    foldVal*: int64    ## constant result when hasFold
    fwdFromSlot*: int  ## forwardLoads: holder slot for replicated loads, -1 none
    sunkInit*: bool    ## sinkObjects: ConstrObj replaced by field-slot copies
    sinkFields*: seq[int] ## scratch slots per field position (ConstrObj only)
    sinkField*: int    ## sinkObjects: scratch slot for GetF/SetF, -1 none
    licmFrom*: int     ## licmHoist: scratch slot holding the hoisted load, -1 none
    keyPc*: int        ## licmHoist: pc of key def to materialize (LoadS/LoadG)
    keySlot*: int      ## licmHoist: key slot materialized preheader
    recvPc*: int       ## licmHoist: pc of LoadG receiver def inside loop, -1 none
    elemInt*: bool     ## elemIntSpec: element proven raw int by entry validation
    ptrSlot*: int = -1 ## inductionPtr: scratch element pointer for this load
    ptrBaseSlot*: int = -1 ## inductionPtr: scratch array base (first element)
    ptrEndSlot*: int = -1 ## inductionPtr: scratch one-past-end pointer
    ptrOff*: int64 = 0 ## inductionPtr: byte offset from the induction element
    ptrStep*: int64 = 0 ## inductionPtr: byte bump emitted at this update
    pureCall*: bool = false ## CallD to a proven-pure intrinsic bridge
    arg2*: int64         ## raw operand fields, copied for lowering parity
    arg3*: int64

  IrModule* = object
    instrs*: seq[IrInstr]      ## in pc order over [loPc, hiPc)
    values*: seq[IrValue]      ## indexed by value id
    entryVals*: seq[int]       ## per-slot entry value id, -1 when none
    frameSize*: int
    loPc*: int
    hiPc*: int
    licmAt*: Table[int, seq[int]] ## loop top pc -> hoisted instr indices
    ptrAt*: Table[int, seq[tuple[recv, idx, elem, base, last, recvPc,
        idxPc: int]]]
      ## inductionPtr: loop top pc -> (receiver slot, index slot, pointer
      ## scratch, base scratch, end scratch, LoadG pc materializing the
      ## receiver pre-init or -1, LoadG pc materializing a global index
      ## pre-init or -1) entries run on the loop entry edge

proc fragUsesDefs*(oc: Opcode, cached: CachedOps, pc: int):
    tuple[uses: seq[int], defs: seq[int]] =
  ## Register use/def sets for liveness (see `fragLiveIn` in
  ## compiler_register). Moved here so the IR recorder and the
  ## existing analyses share one definition.
  template both(u: int, d: int) =
    if u >= 0 and u < 0xFFFF: result.uses.add(u)
    if d >= 0 and d < 0xFFFF: result.defs.add(d)
  template useOnly(u: int) =
    if u >= 0 and u < 0xFFFF: result.uses.add(u)
  template defOnly(d: int) =
    if d >= 0 and d < 0xFFFF: result.defs.add(d)
  case oc
  of opcRLoadTrue, opcRLoadFalse, opcRLoadNil, opcRLoadJNil,
     opcRLoadPointer, opcRLoadProc, opcRLoadI, opcRLoadF, opcRLoadS,
     opcRLoadG, opcRCatchValue, opcRCreateCoro:
    defOnly(cached.regDst(pc))
  of opcRMove:
    both(cached.regA(pc), cached.regDst(pc))
  of opcRStoreG, opcRThrow, opcRCoroYield:
    useOnly(cached.regDst(pc))
  of opcRInc, opcRDec:
    both(cached.regDst(pc), cached.regDst(pc))
  of opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI,
     opcRAddF, opcRSubF, opcRMultF, opcRDivF,
     opcREqB, opcREqI, opcRLessI, opcRGreaterI,
     opcREqF, opcRLessF, opcRGreaterF, opcREqS, opcRConcatStr:
    both(cached.regA(pc), cached.regDst(pc))
    useOnly(cached.regB(pc))
  of opcRNegI, opcRNegF, opcRInvB:
    both(cached.regA(pc), cached.regDst(pc))
  of opcRGetF:
    both(cached.regA(pc), cached.regDst(pc))
  of opcRSetF:
    useOnly(cached.regDst(pc))
    useOnly(cached.regA(pc))
  of opcRGetI, opcRGetJ, opcRGetDyn:
    both(cached.regA(pc), cached.regDst(pc))
    useOnly(cached.arg2[pc].int)
  of opcRSetI, opcRSetJ:
    useOnly(cached.regDst(pc))
    useOnly(cached.regA(pc))
    useOnly(cached.arg2[pc].int)
  of opcRSetDyn:
    both(cached.regA(pc), cached.regDst(pc))
    useOnly(cached.regB(pc))
    useOnly(cached.arg2[pc].int)
  of opcRDynOp, opcRPatOp:
    both(cached.regA(pc), cached.regDst(pc))
    useOnly(cached.regB(pc))
  of opcRConstrArray, opcRConstrObj:
    defOnly(cached.regDst(pc))
    for i in 0 ..< cached.arg2[pc].int:
      useOnly(cached.regA(pc) + i)
  of opcRJumpIfTrue, opcRJumpIfFalse:
    useOnly(cached.regDst(pc))
  of opcRCallD:
    defOnly(cached.regDst(pc))
    let argBase = cached.regA(pc)
    for i in 0 ..< (cached.arg3[pc] and 0xFF).int:
      useOnly(argBase + i)
  of opcRCallI:
    defOnly(cached.regDst(pc))
    useOnly(cached.regA(pc))
    for i in 0 ..< cached.arg3[pc].int:
      useOnly(cached.arg2[pc].int + i)
  of opcRReturnVal:
    useOnly(cached.regDst(pc))
  of opcRHalt:
    useOnly(cached.regDst(pc))
  of opcRCoroResume:
    defOnly(cached.regDst(pc))
    useOnly(cached.regA(pc))
    for i in 0 ..< cached.arg3[pc].int:
      useOnly(cached.arg2[pc].int + i)
  else:
    discard

proc irEffectOf*(oc: Opcode): IrEffect =
  ## Conservative effect class per opcode. `iePure` requires no side
  ## effect and no trap under interpreter semantics; floating-point
  ## division follows IEEE (inf/NaN results), never a trap. Anything
  ## not proven pure here must be treated as effectful by passes.
  case oc
  of opcRNoop, opcRMove,
     opcRLoadTrue, opcRLoadFalse, opcRLoadI, opcRLoadF, opcRLoadS,
     opcRAddI, opcRSubI, opcRMultI,
     opcRAddF, opcRSubF, opcRMultF, opcRDivF,
     opcRNegI, opcRNegF, opcRInvB, opcRInc, opcRDec,
     opcREqB, opcREqI, opcRLessI, opcRGreaterI,
     opcREqF, opcRLessF, opcRGreaterF, opcREqS:
    iePure
  of opcRDivI, opcRModI:
    ieTrap
  of opcRLoadNil, opcRLoadJNil, opcRLoadPointer, opcRLoadProc,
     opcRLoadG, opcRCatchValue, opcRGetF, opcRGetI, opcRGetJ, opcRGetDyn:
    ieRead
  of opcRStoreG, opcRSetF, opcRSetI, opcRSetJ, opcRSetDyn:
    ieWrite
  of opcRCallD, opcRCallI, opcRCoroYield, opcRCoroResume, opcRCreateCoro:
    ieCall
  of opcRJump, opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse,
     opcRReturnVal, opcRReturnVoid, opcRHalt,
     opcRTryBegin, opcRTryEnd, opcRThrow:
    ieControl
  else:
    ieUnknown

proc recordIr*(cached: CachedOps, loPc, hiPc, frameSize: int): IrModule =
  ## Record [loPc, hiPc) of `cached` into IR.
  ##
  ## Phase 1 computes reaching definitions per (pc, slot) over the
  ## recorded graph (entry sentinel -2 for range-entry values).
  ## Phase 2 assigns value ids: one per (slot, defpc), one entry
  ## value per slot, and one merge (phi) value per (slot, pc) whose
  ## reaching set at a use is not a singleton. Instructions store
  ## reaching value ids for reads, so def/use chains are correct at
  ## joins and back-edges independent of the linear pc walk.
  ## Successors are raw original pcs (range-exit edges included).
  let n = hiPc - loPc
  var irm = IrModule(frameSize: frameSize, loPc: loPc, hiPc: hiPc,
    entryVals: newSeqWith(frameSize, -1))
  if n <= 0:
    return irm
  var succsTab = newSeq[seq[int]](n)
  var predsTab = newSeq[seq[int]](n)
  for pc in loPc ..< hiPc:
    let oc = cached.opcodes[pc]
    let i = pc - loPc
    case oc
    of opcRJump, opcRJumpBack:
      succsTab[i].add(cached.jumpTargets[pc])
    of opcRReturnVal, opcRReturnVoid, opcRHalt:
      discard
    of opcRJumpIfTrue, opcRJumpIfFalse:
      succsTab[i].add(cached.jumpTargets[pc])
      if pc + 1 < hiPc:
        succsTab[i].add(pc + 1)
    else:
      if pc + 1 < hiPc:
        succsTab[i].add(pc + 1)
    for s in succsTab[i]:
      if s >= loPc and s < hiPc:
        predsTab[s - loPc].add(i)
  var reachIn = newSeq[seq[HashSet[int]]](n)
  var reachOut = newSeq[seq[HashSet[int]]](n)
  for i in 0 ..< n:
    reachIn[i] = newSeq[HashSet[int]](frameSize)
    reachOut[i] = newSeq[HashSet[int]](frameSize)
  for slot in 0 ..< frameSize:
    reachIn[0][slot].incl(-2)
  var changed = true
  var rounds = 0
  while changed and rounds < 1000:
    changed = false
    inc rounds
    for i in 0 ..< n:
      let pc = loPc + i
      if i > 0:
        for slot in 0 ..< frameSize:
          var newIn: HashSet[int]
          for p in predsTab[i]:
            newIn = newIn.union(reachOut[p][slot])
          if newIn != reachIn[i][slot]:
            reachIn[i][slot] = newIn
            changed = true
      reachOut[i] = reachIn[i]
      let (_, defs) = fragUsesDefs(cached.opcodes[pc], cached, pc)
      for d in defs:
        if d >= 0 and d < frameSize:
          reachOut[i][d] = initHashSet[int]()
          reachOut[i][d].incl(pc)
  var byDef = initTable[tuple[slot, defPc: int], int]()
  var byEntry = initTable[int, int]()
  var byMerge = initTable[tuple[slot, pc: int], int]()
  proc valueForDef(slot, defPc: int): int =
    if defPc < 0:
      if slot in byEntry:
        return byEntry[slot]
      let id = irm.values.len
      irm.values.add(IrValue(defPc: -1, slot: slot))
      byEntry[slot] = id
      irm.entryVals[slot] = id
      return id
    let key = (slot, defPc)
    if key in byDef:
      return byDef[key]
    let id = irm.values.len
    irm.values.add(IrValue(defPc: defPc, slot: slot))
    byDef[key] = id
    id
  proc valueForMerge(slot, pc: int): int =
    let key = (slot, pc)
    if key in byMerge:
      return byMerge[key]
    let id = irm.values.len
    irm.values.add(IrValue(defPc: pc, slot: slot))
    byMerge[key] = id
    id
  for pc in loPc ..< hiPc:
    let i = pc - loPc
    let oc = cached.opcodes[pc]
    let (uses, defs) = fragUsesDefs(oc, cached, pc)
    var ins = IrInstr(pc: pc, op: oc, effect: irEffectOf(oc),
      arg2: cached.arg2[pc], arg3: cached.arg3[pc], succs: succsTab[i],
      fwdFromSlot: -1, sinkField: -1, licmFrom: -1, recvPc: -1)
    for u in uses:
      ins.srcSlots.add(u)
      if u < 0 or u >= frameSize:
        ins.srcVals.add(-1)
      else:
        let reach = reachIn[i][u]
        if reach.len == 1:
          for d in reach:
            ins.srcVals.add(valueForDef(u, d))
            break
        else:
          ins.srcVals.add(valueForMerge(u, pc))
    for d in defs:
      ins.defSlots.add(d)
      if d >= 0 and d < frameSize:
        ins.defVals.add(valueForDef(d, pc))
      else:
        ins.defVals.add(-1)
    irm.instrs.add(ins)
  result = irm

proc markDeadPure*(m: var IrModule, liveOut: seq[seq[bool]],
    labelPcs: seq[int]): int =
  ## Marks pure instructions whose single defined slot is dead on
  ## exit per the caller's liveness (`liveOut` indexed by absolute
  ## pc). Label pcs are never marked: preheader/label emission
  ## lives in the emit body. Returns the count marked.
  var labels = initHashSet[int]()
  for p in labelPcs:
    labels.incl(p)
  result = 0
  for ins in m.instrs.mitems:
    if ins.effect != iePure or ins.defSlots.len != 1:
      continue
    let d = ins.defSlots[0]
    if d < 0 or ins.pc in labels:
      continue
    if ins.pc < liveOut.len and d < liveOut[ins.pc].len and
       not liveOut[ins.pc][d]:
      ins.dead = true
      inc result

proc foldConsts*(m: var IrModule): int =
  ## Constant-folds pure int ops whose operand values are known
  ## constants (LoadI immediates propagated through Moves and
  ## AddI/SubI/MultI/NegI/Inc/Dec). Entry and merge values are
  ## never const. Marks hasFold/foldVal; operand edges unchanged.
  ## Overflow wraps, matching the typed lanes. Returns fold count.
  var constOf = initTable[int, int64]()
  result = 0
  for ins in m.instrs.mitems:
    case ins.op
    of opcRLoadI:
      if ins.defVals.len == 1 and ins.defVals[0] >= 0:
        constOf[ins.defVals[0]] = ins.arg2
    of opcRMove:
      if ins.srcVals.len == 1 and ins.srcVals[0] in constOf and
         ins.defVals.len == 1 and ins.defVals[0] >= 0:
        constOf[ins.defVals[0]] = constOf[ins.srcVals[0]]
    of opcRAddI, opcRSubI, opcRMultI:
      if ins.srcVals.len == 2 and ins.defVals.len == 1 and
         ins.defVals[0] >= 0 and ins.srcVals[0] in constOf and
         ins.srcVals[1] in constOf:
        let a = constOf[ins.srcVals[0]]
        let b = constOf[ins.srcVals[1]]
        ins.foldVal = (case ins.op
          of opcRAddI: a + b
          of opcRSubI: a - b
          else: a * b)
        ins.hasFold = true
        constOf[ins.defVals[0]] = ins.foldVal
        inc result
    of opcRNegI:
      if ins.srcVals.len == 1 and ins.defVals.len == 1 and
         ins.defVals[0] >= 0 and ins.srcVals[0] in constOf:
        ins.foldVal = -constOf[ins.srcVals[0]]
        ins.hasFold = true
        constOf[ins.defVals[0]] = ins.foldVal
        inc result
    of opcRInc, opcRDec:
      if ins.srcVals.len == 1 and ins.defVals.len == 1 and
         ins.defVals[0] >= 0 and ins.srcVals[0] in constOf:
        ins.foldVal = constOf[ins.srcVals[0]] +
          (if ins.op == opcRInc: 1'i64 else: -1'i64)
        ins.hasFold = true
        constOf[ins.defVals[0]] = ins.foldVal
        inc result
    else:
      discard

proc forwardLoads*(m: var IrModule, labelPcs: seq[int],
    encIn: seq[seq[EncodedMask]] = @[]): int =
  ## Conservative available-loads forwarding for GetF/GetI/GetJ.
  ##
  ## Entries key (receiver value id, key) -> holder value id, valid
  ## only within a straight-line segment: cleared at label pcs, on
  ## any ieCall/ieWrite/ieUnknown instruction (aliasing through
  ## other slots or callees is unproven, so writes clear everything).
  ## Only load-to-load replication forwards by default: a stored
  ## slot's bits are not necessarily the encoding a later load
  ## returns (json loads construct json Values from raw stored
  ## values). SetF/SetI may seed an entry carrying the stored
  ## value's encoded mask; a hit then requires that mask to be a
  ## subset of the load result's encoded mask at the load pc
  ## (checked against the caller's encIn table). SetJ never seeds.
  ## A hit also requires the holder value to still be current in
  ## its home slot.
  ## GetF/SetF keys are constant string-table indices (negative
  ## namespace); GetI/SetI/GetJ/SetJ keys are index/key value ids.
  ## DynOp/container-dynamic accesses never participate.
  ## Records `fwdFromSlot` on replicated loads; returns hit count.
  var labels = initHashSet[int]()
  for p in labelPcs:
    labels.incl(p)
  var entries = initTable[tuple[recv, key: int],
    tuple[holder: int, mask: EncodedMask]]()
  proc maskAt(pc, slot: int): EncodedMask =
    if pc < encIn.len and slot >= 0 and slot < encIn[pc].len:
      encIn[pc][slot]
    else:
      {}
  proc maskSubset(a, b: EncodedMask): bool =
    for f in a:
      if f notin b:
        return false
    true
  var slotCur = newSeqWith(m.frameSize, -1)
  var canon = initTable[int, int]()
  proc canonOf(v: int): int =
    var x = v
    while x in canon:
      x = canon[x]
    x
  result = 0
  for ins in m.instrs.mitems:
    if ins.pc in labels:
      entries.clear()
    if ins.op == opcRMove and ins.srcVals.len >= 1 and
       ins.defVals.len == 1 and ins.defVals[0] >= 0 and
       ins.srcVals[0] >= 0:
      canon[ins.defVals[0]] = canonOf(ins.srcVals[0])
    case ins.op
    of opcRGetF, opcRGetI, opcRGetJ:
      let recvVal = canonOf(ins.srcVals[0])
      let keyVal = if ins.op == opcRGetF: -1 - ins.arg2.int
        else: canonOf(ins.srcVals[1])
      let keyOk = recvVal >= 0 and
        (ins.op == opcRGetF or keyVal >= 0)
      var hit = -1
      if keyOk and (recvVal, keyVal) in entries:
        let (hv, hmask) = entries[(recvVal, keyVal)]
        let hs = m.values[hv].slot
        if hs >= 0 and hs < slotCur.len and slotCur[hs] == hv and
           (encIn.len == 0 or ins.defSlots.len == 0 or
            maskSubset(hmask, maskAt(ins.pc, ins.defSlots[0]))):
          hit = hs
      if hit >= 0:
        ins.fwdFromSlot = hit
        inc result
      elif keyOk and ins.defVals.len == 1 and ins.defVals[0] >= 0:
        entries[(recvVal, keyVal)] = (ins.defVals[0],
          maskAt(ins.pc, ins.defSlots[0]))
    of opcRSetF, opcRSetI:
      entries.clear()
      var recvVal, keyVal, valVal, valSlot: int
      if ins.op == opcRSetF:
        # fragUsesDefs order: regDst is the receiver, regA the value.
        valSlot = ins.srcSlots[1]
        valVal = ins.srcVals[1]
        recvVal = canonOf(ins.srcVals[0])
        keyVal = -1 - ins.arg2.int
      else:
        recvVal = canonOf(ins.srcVals[0])
        keyVal = canonOf(ins.srcVals[1])
        valSlot = ins.srcSlots[2]
        valVal = ins.srcVals[2]
      if recvVal >= 0 and valVal >= 0 and
         (ins.op == opcRSetF or keyVal >= 0):
        let vm1 = maskAt(ins.pc, valSlot)
        if vm1.len > 0:
          entries[(recvVal, keyVal)] = (valVal, vm1)
    of opcRSetJ:
      entries.clear()
    else:
      if ins.effect in {ieCall, ieWrite, ieUnknown}:
        entries.clear()
    for j, d in ins.defSlots:
      if d >= 0 and d < slotCur.len and j < ins.defVals.len:
        slotCur[d] = ins.defVals[j]

proc sinkObjects*(m: var IrModule, cached: CachedOps,
    scratchBase: int): int =
  ## Allocation sinking for non-escaping ConstrObj values.
  ##
  ## A constructed object sinks when its canonical value (through
  ## Moves) is used only as a GetF/SetF receiver or Move source,
  ## and every field access names a field from the constructor's
  ## key list (no duplicate keys). Sunk objects allocate scratch
  ## slots from `scratchBase`: the constructor becomes field-slot
  ## copies, GetF/SetF become slot loads/stores. The object never
  ## escapes, so no materialization is needed at exits (whole-proc
  ## bail reinterprets the chunk and reconstructs it). Returns the
  ## number of scratch slots consumed.
  var canon = initTable[int, int]()
  proc canonOf(v: int): int =
    var x = v
    while x in canon:
      x = canon[x]
    x
  for ins in m.instrs:
    if ins.op == opcRMove and ins.srcVals.len >= 1 and
       ins.defVals.len == 1 and ins.defVals[0] >= 0 and
       ins.srcVals[0] >= 0:
      canon[ins.defVals[0]] = canonOf(ins.srcVals[0])
  var definerS = initTable[int, int]()
  for i, ins in m.instrs:
    for v in ins.defVals:
      if v >= 0:
        definerS[v] = i
  result = 0
  for ci in 0 ..< m.instrs.len:
    if m.instrs[ci].op != opcRConstrObj or
       m.instrs[ci].defVals.len != 1 or m.instrs[ci].defVals[0] < 0:
      continue
    let cv = canonOf(m.instrs[ci].defVals[0])
    let strKeys = cached.strKeys[m.instrs[ci].pc]
    if strKeys.len == 0:
      continue
    # Slots that may hold the candidate value through Moves
    # (flow-insensitive). A merge-valued use of such a slot hides
    # the candidate from the canonical escape check below (merge
    # values are per-use phantoms with their own ids, not the
    # candidate's), so any merge use disqualifies sinking. This
    # is the linked-list shape: the receiver reaches field loads
    # through a loop-head merge of entry and back-edge values.
    var mayHold = initHashSet[int]()
    mayHold.incl(m.instrs[ci].defSlots[0])
    var grew = true
    while grew:
      grew = false
      for ins in m.instrs:
        if ins.op == opcRMove and ins.srcVals.len >= 1 and
           ins.defSlots.len >= 1 and ins.srcVals[0] >= 0 and
           (canonOf(ins.srcVals[0]) == cv or
            (ins.srcSlots.len >= 1 and ins.srcSlots[0] in mayHold and
             ins.srcVals[0] notin definerS and
             ins.srcVals[0] < m.values.len and
             m.values[ins.srcVals[0]].defPc >= m.loPc)):
          if ins.defSlots[0] notin mayHold:
            mayHold.incl(ins.defSlots[0])
            grew = true
    var mergeBad = false
    for other in m.instrs:
      for j, sv in other.srcVals:
        if sv >= 0 and j < other.srcSlots.len and
           other.srcSlots[j] in mayHold and
           sv notin definerS and sv < m.values.len and
           m.values[sv].defPc >= m.loPc:
          mergeBad = true
          break
      if mergeBad:
        break
    if mergeBad:
      continue
    # GetF/SetF arg2 is a field ordinal into the constructor's
    # field list, so positions map directly; duplicate field
    # names stay unambiguous under ordinal addressing.
    var ok = true
    for other in m.instrs:
      for j, sv in other.srcVals:
        if sv < 0 or canonOf(sv) != cv:
          continue
        let allowed = other.op == opcRMove or
          (other.op == opcRGetF and j == 0) or
          (other.op == opcRSetF and j == 0)
        if not allowed:
          ok = false
          break
      if not ok:
        break
      if other.op in {opcRGetF, opcRSetF} and other.srcVals.len > 0 and
         other.srcVals[0] >= 0 and canonOf(other.srcVals[0]) == cv and
         (other.arg2.int < 0 or other.arg2.int >= strKeys.len):
        ok = false
        break
    if not ok:
      continue
    var slots: seq[int] = @[]
    for pi in 0 ..< strKeys.len:
      slots.add(scratchBase + result + pi)
    result += slots.len
    m.instrs[ci].sunkInit = true
    m.instrs[ci].sinkFields = slots
    for other in m.instrs.mitems:
      if other.op in {opcRGetF, opcRSetF} and other.srcVals.len > 0 and
         other.srcVals[0] >= 0 and canonOf(other.srcVals[0]) == cv:
        other.sinkField = slots[other.arg2.int]

type SunkField* = tuple[recvSlot, pos, scratch, decodeKind: int]
  ## One sunk fragment field. decodeKind is the SlotKind ord of the
  ## last stored value, or -1 when the field is never written
  ## (read-only: materialize-in only, no writeback).

proc sinkFragmentObjects*(m: var IrModule, scratchBase: int,
    kindIn: seq[seq[int]], encIn: seq[seq[EncodedMask]],
    liveInTop: seq[bool]): tuple[used: int, fields: seq[SunkField]] =
  ## Fragment allocation sinking for pre-existing objects.
  ##
  ## Candidates are range-entry values (live-in slots) used in the
  ## range only as GetF/SetF receivers (through Move canonical
  ## values). Exactly one canonical receiver value may exist among
  ## all field accesses, so no alias can mutate the object behind
  ## the scratch slots. Per field, eligibility requires: every
  ## GetF destination analyzes unknown/ref (guarded consumers, so
  ## tagged scratch bits are safe), and the last SetF either stores
  ## a concrete-kind value (decodable at exit) or a tagged-only
  ## encoded mask. Fields failing eligibility stay on real lanes.
  ## Scratch slots hold tagged encodings (entry packs via
  ## jitRootValue in the closure); materialization is closure-side.
  var canon = initTable[int, int]()
  proc canonOf(v: int): int =
    var x = v
    while x in canon:
      x = canon[x]
    x
  for ins in m.instrs:
    if ins.op == opcRMove and ins.srcVals.len >= 1 and
       ins.defVals.len == 1 and ins.defVals[0] >= 0 and
       ins.srcVals[0] >= 0:
      canon[ins.defVals[0]] = canonOf(ins.srcVals[0])
  result.used = 0
  result.fields = @[]
  # The single canonical receiver among all field accesses.
  var recvCanons = initHashSet[int]()
  for ins in m.instrs:
    if ins.op in {opcRGetF, opcRSetF} and ins.srcVals.len > 0 and
       ins.srcVals[0] >= 0:
      recvCanons.incl(canonOf(ins.srcVals[0]))
  if recvCanons.len != 1:
    return
  let cv = recvCanons.toSeq[0]
  # Locate the entry slot carrying cv.
  var entrySlot = -1
  for s in 0 ..< m.frameSize:
    if s < liveInTop.len and liveInTop[s] and m.entryVals[s] >= 0 and
       canonOf(m.entryVals[s]) == cv:
      entrySlot = s
      break
  if entrySlot < 0:
    return
  # Merge guard (mirrors sinkObjects): the receiver value may
  # reach field accesses through a merge-valued use of a slot
  # that carried it through Moves; canonical checks cannot see
  # those, so any merge use of a carrying slot disqualifies.
  var definerF = initTable[int, int]()
  for i, ins in m.instrs:
    for v in ins.defVals:
      if v >= 0:
        definerF[v] = i
  var mayHoldF = initHashSet[int]()
  mayHoldF.incl(entrySlot)
  var grewF = true
  while grewF:
    grewF = false
    for ins in m.instrs:
      if ins.op == opcRMove and ins.srcVals.len >= 1 and
         ins.defSlots.len >= 1 and ins.srcVals[0] >= 0 and
         (canonOf(ins.srcVals[0]) == cv or
          (ins.srcSlots.len >= 1 and ins.srcSlots[0] in mayHoldF and
           ins.srcVals[0] notin definerF and
           ins.srcVals[0] < m.values.len and
           m.values[ins.srcVals[0]].defPc >= m.loPc)):
        if ins.defSlots[0] notin mayHoldF:
          mayHoldF.incl(ins.defSlots[0])
          grewF = true
  for ins in m.instrs:
    for j, sv in ins.srcVals:
      if sv >= 0 and j < ins.srcSlots.len and
         ins.srcSlots[j] in mayHoldF and
         sv notin definerF and sv < m.values.len and
         m.values[sv].defPc >= m.loPc:
        return
  proc kindAt(pc, slot: int): int =
    if pc < kindIn.len and slot >= 0 and slot < kindIn[pc].len:
      kindIn[pc][slot]
    else:
      -1
  proc maskAt(pc, slot: int): EncodedMask =
    if pc < encIn.len and slot >= 0 and slot < encIn[pc].len:
      encIn[pc][slot]
    else:
      {}
  # Escape check over the whole range.
  for ins in m.instrs:
    for j, sv in ins.srcVals:
      if sv < 0 or canonOf(sv) != cv:
        continue
      let allowed = ins.op == opcRMove or
        (ins.op == opcRGetF and j == 0) or
        (ins.op == opcRSetF and j == 0)
      if not allowed:
        return
    for j, d in ins.defSlots:
      if d == entrySlot and ins.defVals[j] >= 0 and
         canonOf(ins.defVals[j]) != cv:
        return
  # Per-field eligibility and scratch assignment.
  var posOrder: seq[int] = @[]
  var eligible = initTable[int, bool]()
  var decodeKindOf = initTable[int, int]()
  for ins in m.instrs:
    if ins.op notin {opcRGetF, opcRSetF} or ins.srcVals.len == 0 or
       ins.srcVals[0] < 0 or canonOf(ins.srcVals[0]) != cv:
      continue
    let pos = ins.arg2.int
    if pos < 0:
      continue
    if pos notin eligible:
      eligible[pos] = true
      decodeKindOf[pos] = -1
      posOrder.add(pos)
    if ins.op == opcRGetF:
      if ins.defSlots.len == 1:
        let k = kindAt(ins.pc, ins.defSlots[0])
        if k != skUnknown.ord and k != skRef.ord:
          eligible[pos] = false
      else:
        eligible[pos] = false
    else:
      # SetF: srcSlots = [receiver, value]; record last decode kind.
      if ins.srcSlots.len >= 2:
        let valSlot = ins.srcSlots[1]
        decodeKindOf[pos] = kindAt(ins.pc, valSlot)
        let mk = maskAt(ins.pc, valSlot)
        let taggedOnly = efRawInt notin mk and efRawBool notin mk and
          efRawFloat notin mk
        let dk = decodeKindOf[pos]
        if dk != skInt.ord and dk != skFloat.ord and dk != skBool.ord and
           not taggedOnly:
          eligible[pos] = false
  var scratchOf = initTable[int, int]()
  for pos in posOrder:
    if not eligible[pos]:
      continue
    let scratch = scratchBase + result.used
    inc result.used
    scratchOf[pos] = scratch
    result.fields.add((entrySlot, pos, scratch, decodeKindOf[pos]))
  if result.fields.len == 0:
    return
  for ins in m.instrs.mitems:
    if ins.op in {opcRGetF, opcRSetF} and ins.srcVals.len > 0 and
       ins.srcVals[0] >= 0 and canonOf(ins.srcVals[0]) == cv and
       ins.arg2.int in scratchOf:
      ins.sinkField = scratchOf[ins.arg2.int]

proc licmHoist*(m: var IrModule, cached: CachedOps, chunk: Chunk,
    scratchBase: int, kindIn: seq[seq[int]],
    encIn: seq[seq[EncodedMask]]): int =
  ## Loop-invariant load hoisting (v1, conservative).
  ##
  ## Candidates: GetF/GetI loads and GetDyn "length" loads inside a
  ## JumpBack loop whose receiver (and key, except a LoadS const
  ## key) is defined outside the loop. Disqualifiers: any ieCall
  ## in the loop that is not marked pureCall (proven-pure
  ## intrinsic bridge, marked by the driver); any ieUnknown
  ## instruction reading the receiver;
  ## any container write in the loop on another receiver (aliasing
  ## unproven) or on the same receiver (except other-field SetF
  ## for a GetF candidate); raw-float receiver/key encodings
  ## without a concrete float kind (bridge misdecode class).
  ## Hoisted loads execute once at the loop preheader (driver
  ## emits bridge calls there); inner loads become slot copies.
  ## GetJ is excluded (json results are rooted tags that stale).
  ## Returns scratch slots consumed.
  var canon = initTable[int, int]()
  proc canonOf(v: int): int =
    var x = v
    while x in canon:
      x = canon[x]
    x
  for ins in m.instrs:
    if ins.op == opcRMove and ins.srcVals.len >= 1 and
       ins.defVals.len == 1 and ins.defVals[0] >= 0 and
       ins.srcVals[0] >= 0:
      canon[ins.defVals[0]] = canonOf(ins.srcVals[0])
  var definer = initTable[int, int]()
  for i, ins in m.instrs:
    for v in ins.defVals:
      if v >= 0:
        definer[v] = i
  proc licmDefPc(m: IrModule, definer: Table[int, int], v: int): int =
    ## -1 entry, -2 merge/unknown, else defining pc.
    if v < 0:
      -2
    elif v in definer:
      m.instrs[definer[v]].pc
    elif m.values[v].defPc < 0:
      -1
    else:
      -2
  proc kindAt(pc, slot: int): int =
    if pc < kindIn.len and slot >= 0 and slot < kindIn[pc].len:
      kindIn[pc][slot]
    else:
      -1
  proc maskAt(pc, slot: int): EncodedMask =
    if pc < encIn.len and slot >= 0 and slot < encIn[pc].len:
      encIn[pc][slot]
    else:
      {}
  proc rawFloatOk(pc, slot: int): bool =
    efRawFloat notin maskAt(pc, slot) or kindAt(pc, slot) == skFloat.ord
  var loops: seq[tuple[top, back: int]] = @[]
  for ins in m.instrs:
    if ins.op == opcRJumpBack and ins.succs.len > 0:
      let t = ins.succs[0]
      if t >= m.loPc and t < ins.pc:
        loops.add((t, ins.pc))
  loops.sort(proc (a, b: tuple[top, back: int]): int =
    cmp(a.back - a.top, b.back - b.top))
  var handled = initHashSet[int]()
  result = 0
  for (top, back) in loops:
    # Entry edges: only fallthrough from top-1 (or range entry).
    var entryOk = top == m.loPc
    for ins in m.instrs:
      if top in ins.succs and ins.pc < top and ins.pc != top - 1:
        entryOk = false
    if not entryOk and top > m.loPc:
      var hasFall = false
      for ins in m.instrs:
        if ins.pc == top - 1 and top in ins.succs:
          hasFall = true
      entryOk = hasFall
    if not entryOk:
      continue
    var hasCall = false
    for ins in m.instrs:
      # Proven-pure intrinsic calls (pureCall, marked by the
      # driver from regIntrinsicFor) do not mutate anything the
      # hoisted load could observe; other calls still block LICM.
      if ins.pc >= top and ins.pc <= back and ins.effect == ieCall and
         not ins.pureCall:
        hasCall = true
        break
    if hasCall:
      continue
    for idx, ins in m.instrs:
      if ins.pc < top or ins.pc > back or idx in handled:
        continue
      if ins.sinkField >= 0:
        continue
      var isLen = false
      var keyDefIdx = -1
      if ins.op == opcRGetDyn:
        if ins.srcVals.len < 2:
          continue
        let kv = canonOf(ins.srcVals[1])
        if kv notin definer:
          continue
        keyDefIdx = definer[kv]
        let kd = m.instrs[keyDefIdx]
        if kd.op != opcRLoadS:
          continue
        if chunk.strings[kd.arg2.uint16] != "length":
          continue
        isLen = true
      elif ins.op notin {opcRGetF, opcRGetI, opcRLoadG}:
        continue
      var recvLoadPc = -1
      var recvGid: int64 = -1
      var keyLoadPc = -1
      var keyGid: int64 = -1
      var recvVal = -1
      if ins.op == opcRLoadG:
        recvGid = ins.arg2
      else:
        if ins.srcVals.len == 0 or ins.srcVals[0] < 0:
          continue
        recvVal = canonOf(ins.srcVals[0])
        let rdp = licmDefPc(m, definer, recvVal)
        if rdp == -2:
          continue
        if rdp >= top:
          if recvVal notin definer or
             m.instrs[definer[recvVal]].op != opcRLoadG:
            continue
          recvLoadPc = rdp
          recvGid = m.instrs[definer[recvVal]].arg2
        if ins.op == opcRGetI:
          if ins.srcVals.len < 2:
            continue
          let kv2 = canonOf(ins.srcVals[1])
          let kdp = licmDefPc(m, definer, kv2)
          if kdp == -2:
            continue
          if kdp >= top:
            if kv2 notin definer or
               m.instrs[definer[kv2]].op != opcRLoadG:
              continue
            keyLoadPc = kdp
            keyGid = m.instrs[definer[kv2]].arg2
      if ins.op != opcRLoadG:
        # Bridge-packed hoisted results are tagged/raw by bridge
        # packing, not lane packing: only guarded (unknown/ref)
        # consumers may receive them.
        if ins.defSlots.len != 1:
          continue
        let dk = kindAt(ins.pc, ins.defSlots[0])
        if dk != skUnknown.ord and dk != skRef.ord:
          continue
      if ins.op != opcRLoadG and not rawFloatOk(ins.pc, ins.srcSlots[0]):
        continue
      if ins.op == opcRGetI and not rawFloatOk(ins.pc, ins.srcSlots[1]):
        continue
      # Symbolic length proof for GetDyn-length candidates: a
      # LessI(q, lenVal-1) condition in the loop bounds q (and
      # q+1) below the current length on the fallthrough path, so
      # SetDyn/SetI writes with those indices cannot resize.
      var provenQ = -1
      var provenOne = -1
      var provenCondPc = -1
      if isLen and ins.defVals.len == 1:
        let lenC = canonOf(ins.defVals[0])
        for oins in m.instrs:
          if oins.pc < top or oins.pc > back or
             oins.op != opcRLessI or oins.srcVals.len < 2:
            continue
          let bv = canonOf(oins.srcVals[1])
          if bv notin definer:
            continue
          let bd = m.instrs[definer[bv]]
          if bd.op != opcRSubI or bd.srcVals.len < 2 or
             canonOf(bd.srcVals[0]) != lenC:
            continue
          let kv1 = canonOf(bd.srcVals[1])
          if kv1 notin definer:
            continue
          let kd = m.instrs[definer[kv1]]
          if kd.op != opcRLoadI or kd.arg2 != 1:
            continue
          provenQ = canonOf(oins.srcVals[0])
          provenOne = kv1
          provenCondPc = oins.pc
          break
      var bad = false
      for oins in m.instrs:
        if oins.pc < top or oins.pc > back:
          continue
        if oins.op == opcRStoreG:
          if recvGid >= 0 and oins.arg2 == recvGid:
            bad = true
            break
          if keyGid >= 0 and oins.arg2 == keyGid:
            bad = true
            break
        if oins.op in {opcRSetF, opcRSetI, opcRSetJ, opcRSetDyn} and
           ins.op != opcRLoadG:
          let wRecv = if oins.srcVals.len > 0 and oins.srcVals[0] >= 0:
            canonOf(oins.srcVals[0]) else: -1
          if wRecv != recvVal:
            bad = true
            break
          if isLen and provenQ >= 0 and oins.pc > provenCondPc and
             oins.op in {opcRSetDyn, opcRSetI}:
            let wKeySlot = if oins.op == opcRSetDyn:
              cached.arg2[oins.pc].int else: oins.srcSlots[1]
            var wKeyVal = -1
            for j, ss in oins.srcSlots:
              if ss == wKeySlot:
                wKeyVal = canonOf(oins.srcVals[j])
                break
            var idxOk = wKeyVal == provenQ
            if not idxOk and wKeyVal in definer:
              let wd = m.instrs[definer[wKeyVal]]
              if wd.op == opcRAddI and wd.srcVals.len >= 2:
                let c0 = canonOf(wd.srcVals[0])
                let c1 = canonOf(wd.srcVals[1])
                let isOne0 = c0 in definer and
                  m.instrs[definer[c0]].op == opcRLoadI and
                  m.instrs[definer[c0]].arg2 == 1
                let isOne1 = c1 in definer and
                  m.instrs[definer[c1]].op == opcRLoadI and
                  m.instrs[definer[c1]].arg2 == 1
                idxOk = (c0 == provenQ and isOne1) or
                  (c1 == provenQ and isOne0)
            if idxOk:
              continue
          if ins.op == opcRGetF and oins.op == opcRSetF and
             oins.arg2 == ins.arg2:
            bad = true
            break
          if ins.op != opcRGetF or oins.op != opcRSetF:
            bad = true
            break
        if oins.effect == ieUnknown:
          for sv in oins.srcVals:
            if sv >= 0 and canonOf(sv) == recvVal:
              bad = true
              break
        if bad:
          break
      if bad:
        continue
      let scratch = scratchBase + result
      inc result
      m.instrs[idx].licmFrom = scratch
      m.instrs[idx].recvPc = recvLoadPc
      if ins.op == opcRGetI and keyLoadPc >= 0:
        m.instrs[idx].keyPc = keyLoadPc
        m.instrs[idx].keySlot = ins.srcSlots[1]
      if isLen:
        m.instrs[idx].keyPc = m.instrs[keyDefIdx].pc
        m.instrs[idx].keySlot = m.instrs[keyDefIdx].defSlots[0]
      if top notin m.licmAt:
        m.licmAt[top] = @[]
      m.licmAt[top].add(idx)
      handled.incl(idx)

type IrRange* = tuple[lo, hi: int64]
  ## Inclusive integer interval for a slot at an instruction entry.
  ## int64.low/high bounds mean unbounded (full range).

const rangeFull*: IrRange = (int64.low, int64.high)

proc satAdd1(a, b: int64): tuple[v: int64, ovf: bool] =
  if (b > 0 and a > int64.high - b) or (b < 0 and a < int64.low - b):
    (0, true)
  else:
    (a + b, false)

proc rangeAdd(a, b: IrRange): IrRange =
  let (lo, o1) = satAdd1(a.lo, b.lo)
  let (hi, o2) = satAdd1(a.hi, b.hi)
  if o1 or o2: rangeFull else: (lo, hi)

proc rangeSub(a, b: IrRange): IrRange =
  let (lo, o1) = satAdd1(a.lo, -b.hi)
  let (hi, o2) = satAdd1(a.hi, -b.lo)
  if o1 or o2 or b.hi == int64.low or b.lo == int64.low:
    rangeFull
  else:
    (lo, hi)

proc rangeMul(a, b: IrRange): IrRange =
  proc mul1(x, y: int64): tuple[v: int64, ovf: bool] =
    if x == 0 or y == 0:
      return (0'i64, false)
    if x == -1 and y == int64.low:
      return (0'i64, true)
    if y == -1 and x == int64.low:
      return (0'i64, true)
    let p = x * y
    if p div x != y:
      (0'i64, true)
    else:
      (p, false)
  if a == rangeFull or b == rangeFull:
    return rangeFull
  var lo = int64.high
  var hi = int64.low
  for x in [a.lo, a.hi]:
    for y in [b.lo, b.hi]:
      let (p, ovf) = mul1(x, y)
      if ovf:
        return rangeFull
      lo = min(lo, p)
      hi = max(hi, p)
  (lo, hi)

proc analyzeRanges*(m: IrModule, cached: CachedOps): seq[seq[IrRange]] =
  ## Per-instruction entry slot intervals over the recorded graph.
  ##
  ## Fixpoint over IR successors with edge refinement at
  ## conditional jumps whose condition is a LessI/GreaterI/EqI
  ## defined by the immediately preceding instruction (loop-header
  ## bounds), and widening to full range for bounds still moving
  ## after 16 rounds. Unknown producers yield the full range.
  ## Result is indexed by instruction index, then slot.
  let n = m.instrs.len
  result = newSeq[seq[IrRange]](n)
  if n == 0:
    return
  var inSt = newSeq[seq[IrRange]](n)
  var outSt = newSeq[seq[IrRange]](n)
  for i in 0 ..< n:
    inSt[i] = newSeqWith(m.frameSize, (int64.high, int64.low))
    outSt[i] = newSeqWith(m.frameSize, (int64.high, int64.low))
  for slot in 0 ..< m.frameSize:
    inSt[0][slot] = rangeFull
  proc srcRange(ins: IrInstr, st: seq[IrRange], j: int): IrRange =
    if j < ins.srcSlots.len:
      let s = ins.srcSlots[j]
      if s >= 0 and s < st.len:
        return st[s]
    rangeFull
  proc transfer(ins: IrInstr, inp: seq[IrRange]): seq[IrRange] =
    result = inp
    if ins.defSlots.len == 0:
      return
    let d = ins.defSlots[0]
    if d < 0 or d >= result.len:
      return
    case ins.op
    of opcRLoadI:
      result[d] = (ins.arg2, ins.arg2)
    of opcRLoadTrue:
      result[d] = (1'i64, 1'i64)
    of opcRLoadFalse:
      result[d] = (0'i64, 0'i64)
    of opcRMove:
      result[d] = srcRange(ins, inp, 0)
    of opcRAddI:
      result[d] = rangeAdd(srcRange(ins, inp, 0), srcRange(ins, inp, 1))
    of opcRSubI:
      result[d] = rangeSub(srcRange(ins, inp, 0), srcRange(ins, inp, 1))
    of opcRMultI:
      result[d] = rangeMul(srcRange(ins, inp, 0), srcRange(ins, inp, 1))
    of opcRNegI:
      let r = srcRange(ins, inp, 0)
      result[d] = if r.lo == int64.low:
        rangeFull
      else:
        (-r.hi, -r.lo)
    of opcRInc:
      let r = srcRange(ins, inp, 0)
      let (lo, o1) = satAdd1(r.lo, 1)
      let (hi, o2) = satAdd1(r.hi, 1)
      result[d] = if o1 or o2: rangeFull else: (lo, hi)
    of opcRDec:
      let r = srcRange(ins, inp, 0)
      let (lo, o1) = satAdd1(r.lo, -1)
      let (hi, o2) = satAdd1(r.hi, -1)
      result[d] = if o1 or o2: rangeFull else: (lo, hi)
    of opcRLessI, opcRGreaterI, opcREqI, opcREqB, opcRLessF,
       opcRGreaterF, opcREqF:
      result[d] = (0'i64, 1'i64)
    else:
      result[d] = rangeFull
  proc refineEdge(fromIdx, toPc: int, st: seq[IrRange]): seq[IrRange] =
    result = st
    let ins = m.instrs[fromIdx]
    if ins.op != opcRJumpIfFalse or fromIdx == 0:
      return
    let prev = m.instrs[fromIdx - 1]
    if prev.op notin {opcRLessI, opcRGreaterI, opcREqI}:
      return
    if prev.defSlots.len == 0 or prev.srcSlots.len < 2:
      return
    let condSlot = ins.srcSlots[0]
    if prev.defSlots[0] != condSlot:
      return
    let aSlot = prev.srcSlots[0]
    let bSlot = prev.srcSlots[1]
    if aSlot < 0 or bSlot < 0 or aSlot >= st.len or bSlot >= st.len:
      return
    let fallthrough = toPc == ins.pc + 1
    let ra = st[aSlot]
    let rb = st[bSlot]
    case prev.op
    of opcRLessI:
      if fallthrough:
        if rb.hi > int64.low:
          result[aSlot].hi = min(result[aSlot].hi, rb.hi - 1)
        if ra.lo < int64.high:
          result[bSlot].lo = max(result[bSlot].lo, ra.lo + 1)
      else:
        result[aSlot].lo = max(result[aSlot].lo, rb.lo)
        if ra.hi < int64.high:
          result[bSlot].hi = min(result[bSlot].hi, ra.hi)
    of opcRGreaterI:
      if fallthrough:
        result[aSlot].lo = max(result[aSlot].lo, rb.lo + 1)
        if ra.hi > int64.low:
          result[bSlot].hi = min(result[bSlot].hi, ra.hi - 1)
      else:
        if rb.hi > int64.low:
          result[aSlot].hi = min(result[aSlot].hi, rb.hi)
        result[bSlot].lo = max(result[bSlot].lo, ra.lo)
    of opcREqI:
      if fallthrough:
        let lo = max(ra.lo, rb.lo)
        let hi = min(ra.hi, rb.hi)
        result[aSlot] = (lo, hi)
        result[bSlot] = (lo, hi)
    else:
      discard
  var idxOfPc = initTable[int, int]()
  for i, ins in m.instrs:
    idxOfPc[ins.pc] = i
  var thresholds: seq[int64] = @[]
  for oc2 in cached.opcodes:
    discard oc2
  for i, ins in m.instrs:
    if ins.op == opcRLoadI:
      if ins.arg2 notin thresholds:
        thresholds.add(ins.arg2)
  thresholds.sort()
  proc widenUp(x: int64): int64 =
    for t in thresholds:
      if t >= x:
        return t
    int64.high
  proc widenDown(x: int64): int64 =
    result = int64.low
    for t in thresholds:
      if t <= x:
        result = t
  var changed = true
  var rounds = 0
  while changed and rounds < 200:
    changed = false
    inc rounds
    let widen = rounds > 8
    for i in 0 ..< n:
      outSt[i] = transfer(m.instrs[i], inSt[i])
      for s in m.instrs[i].succs:
        if s notin idxOfPc:
          continue
        let j = idxOfPc[s]
        let contrib = refineEdge(i, s, outSt[i])
        for slot in 0 ..< m.frameSize:
          var lo = min(inSt[j][slot].lo, contrib[slot].lo)
          var hi = max(inSt[j][slot].hi, contrib[slot].hi)
          if widen:
            if lo < inSt[j][slot].lo:
              lo = widenDown(lo)
            if hi > inSt[j][slot].hi:
              hi = widenUp(hi)
          if lo != inSt[j][slot].lo or hi != inSt[j][slot].hi:
            inSt[j][slot] = (lo, hi)
            changed = true
  result = inSt

proc canonChase(canon: Table[int, int], v: int): int =
  var x = v
  while x in canon:
    x = canon[x]
  x

proc elemRecvKey(m: IrModule, canon: Table[int, int],
    definer: Table[int, int], v: int): tuple[kind: int, id: int] =
  ## kind 0 = entry value id (canonical), 1 = global gid.
  let cv = canonChase(canon, v)
  if cv in definer and m.instrs[definer[cv]].op == opcRLoadG:
    (1, m.instrs[definer[cv]].arg2.int)
  else:
    (0, cv)

proc elemKindAt(kindIn: seq[seq[int]], pc, slot: int): int =
  if pc < kindIn.len and slot >= 0 and slot < kindIn[pc].len:
    kindIn[pc][slot]
  else:
    -1

proc elemIsLoad(m: IrModule, canon: Table[int, int],
    definer: Table[int, int], kindIn: seq[seq[int]], i: int,
    key: tuple[kind: int, id: int]): bool =
  let ins = m.instrs[i]
  ins.op in {opcRGetDyn, opcRGetI} and ins.srcVals.len >= 2 and
    elemRecvKey(m, canon, definer, ins.srcVals[0]) == key and
    elemKindAt(kindIn, ins.pc, ins.srcSlots[1]) == skInt.ord

proc elemProvenIndex(m: IrModule, canon: Table[int, int],
    definer: Table[int, int], provenQ, v: int): bool =
  let cv = canonChase(canon, v)
  if cv == provenQ:
    return true
  if cv in definer:
    let wd = m.instrs[definer[cv]]
    if wd.op == opcRAddI and wd.srcVals.len >= 2:
      let c0 = canonChase(canon, wd.srcVals[0])
      let c1 = canonChase(canon, wd.srcVals[1])
      let isOne0 = c0 in definer and
        m.instrs[definer[c0]].op == opcRLoadI and
        m.instrs[definer[c0]].arg2 == 1
      let isOne1 = c1 in definer and
        m.instrs[definer[c1]].op == opcRLoadI and
        m.instrs[definer[c1]].arg2 == 1
      return (c0 == provenQ and isOne1) or
        (c1 == provenQ and isOne0)
  false

proc elemValOk(m: IrModule, canon: Table[int, int],
    definer: Table[int, int], kindIn: seq[seq[int]],
    key: tuple[kind: int, id: int], pc, valSlot, valVal: int): bool =
  if elemKindAt(kindIn, pc, valSlot) == skInt.ord:
    return true
  let cv = canonChase(canon, valVal)
  cv in definer and
    elemIsLoad(m, canon, definer, kindIn, definer[cv], key)

proc elemIntSpec*(m: var IrModule, cached: CachedOps, chunk: Chunk,
    kindIn: seq[seq[int]]): seq[tuple[recv: int, gname: string]] =
  ## Element-kind specialization planning for fragment receivers.
  ##
  ## Groups GetDyn/GetI loads by canonical receiver (entry value,
  ## or global id for LoadG reloads). The first group passing all
  ## checks is marked `elemInt` on its int-keyed loads and returned
  ## as (entrySlot, "") or (-1, globalName) for closure validation
  ## (storage kind byte == arrIntOnly at fragment entry):
  ##   - receiver defined outside the range (entry value or LoadG
  ##     of one gid, never StoreG'd in range);
  ##   - no ieCall anywhere in the range;
  ##   - every container write in the range stores a proven-int
  ##     value (skInt kind, or a load from the candidate receiver
  ##     itself: induction keeps storage int-only);
  ##   - writes to the candidate receiver use only indices proven
  ##     non-resizing by the symbolic LessI(q, len-1) pattern
  ##     (or there are no such writes).
  ## Consumers may then treat marked load results as raw ints.
  var canon = initTable[int, int]()
  for ins in m.instrs:
    if ins.op == opcRMove and ins.srcVals.len >= 1 and
       ins.defVals.len == 1 and ins.defVals[0] >= 0 and
       ins.srcVals[0] >= 0:
      canon[ins.defVals[0]] = canonChase(canon, ins.srcVals[0])
  var definer = initTable[int, int]()
  for i, ins in m.instrs:
    for v in ins.defVals:
      if v >= 0:
        definer[v] = i
  result = @[]
  if m.instrs.len == 0:
    return
  var hasCall = false
  for ins in m.instrs:
    if ins.effect == ieCall:
      hasCall = true
      break
  if hasCall:
    return
  var groupKeys: seq[tuple[kind: int, id: int]] = @[]
  for i, ins in m.instrs:
    if ins.op in {opcRGetDyn, opcRGetI} and ins.srcVals.len >= 2 and
       elemKindAt(kindIn, ins.pc, ins.srcSlots[1]) == skInt.ord:
      let k = elemRecvKey(m, canon, definer, ins.srcVals[0])
      if k notin groupKeys:
        groupKeys.add(k)
  for key in groupKeys:
    var marked: seq[int] = @[]
    for i in 0 ..< m.instrs.len:
      if elemIsLoad(m, canon, definer, kindIn, i, key):
        marked.add(i)
    if marked.len == 0:
      continue
    var recvSlot = -1
    var gid = -1
    if key.kind == 1:
      gid = key.id
    else:
      let cv = key.id
      if cv in definer:
        continue
      if m.values[cv].defPc >= 0:
        continue
      recvSlot = m.values[cv].slot
      if recvSlot < 0:
        continue
    var provenQ = -1
    var provenCondPc = -1
    var lenVal = -1
    for i, ins in m.instrs:
      discard i
      if ins.op == opcRGetDyn and ins.defVals.len == 1 and
         ins.srcVals.len >= 1 and
         elemRecvKey(m, canon, definer, ins.srcVals[0]) == key:
        let kv = ins.srcVals[1]
        if kv in definer:
          let kd = m.instrs[definer[kv]]
          if kd.op == opcRLoadS and
             chunk.strings[kd.arg2.uint16] == "length":
            lenVal = ins.defVals[0]
            break
    if lenVal >= 0:
      let lenC = canonChase(canon, lenVal)
      for oins in m.instrs:
        if oins.op != opcRLessI or oins.srcVals.len < 2:
          continue
        let bv = canonChase(canon, oins.srcVals[1])
        if bv notin definer:
          continue
        let bd = m.instrs[definer[bv]]
        if bd.op != opcRSubI or bd.srcVals.len < 2 or
           canonChase(canon, bd.srcVals[0]) != lenC:
          continue
        let kv1 = canonChase(canon, bd.srcVals[1])
        if kv1 notin definer:
          continue
        let kd = m.instrs[definer[kv1]]
        if kd.op != opcRLoadI or kd.arg2 != 1:
          continue
        provenQ = canonChase(canon, oins.srcVals[0])
        provenCondPc = oins.pc
        break
    var ok = true
    for oins in m.instrs:
      if oins.op == opcRStoreG:
        if gid >= 0 and oins.arg2.int == gid:
          ok = false
          break
        continue
      if oins.op in {opcRSetF, opcRSetI, opcRSetJ, opcRSetDyn}:
        let wRecvKey = if oins.srcVals.len > 0 and oins.srcVals[0] >= 0:
          elemRecvKey(m, canon, definer, oins.srcVals[0])
        else:
          (kind: -1, id: -1)
        let sameRecv = wRecvKey == key
        if oins.op in {opcRSetF, opcRSetJ} and sameRecv:
          ok = false
          break
        # Operand orders (fragUsesDefs): SetF [recv, val],
        # SetDyn [recv, key, val] (arg2 is the value slot),
        # SetI/SetJ [recv, key, val].
        let valSlot = if oins.op == opcRSetF: oins.srcSlots[1]
          elif oins.op == opcRSetDyn: oins.srcSlots[2]
          else: oins.srcSlots[2]
        let valVal = oins.srcVals[if oins.op == opcRSetF: 1
          elif oins.op == opcRSetDyn: 2 else: 2]
        if not elemValOk(m, canon, definer, kindIn, key,
            oins.pc, valSlot, valVal):
          ok = false
          break
        if sameRecv and oins.op in {opcRSetDyn, opcRSetI}:
          if provenQ < 0 or oins.pc <= provenCondPc:
            ok = false
            break
          var kv = -1
          if oins.op == opcRSetDyn:
            kv = oins.srcVals[1]
          else:
            kv = oins.srcVals[1]
          if kv < 0 or
             not elemProvenIndex(m, canon, definer, provenQ, kv):
            ok = false
            break
    if not ok:
      continue
    for i in marked:
      m.instrs[i].elemInt = true
    if gid >= 0:
      result = @[(-1, chunk.strings[gid.uint16])]
    else:
      result = @[(recvSlot, "")]
    break

proc inductionPtr*(m: var IrModule, cached: CachedOps, chunk: Chunk,
    scratchBase: int, kindIn: seq[seq[int]],
    encIn: seq[seq[EncodedMask]]): int =
  ## Strength reduction for induction-indexed loads (v1).
  ##
  ## Finds a loop-local index slot advanced by a constant step
  ## (Inc/Dec, AddI/SubI by a LoadI constant of 1 or 2, possibly
  ## computed into a temp and completed by a Move, or the global
  ## LoadG/StoreG equivalents) whose
  ## only in-loop definition is that update, plus GetI/GetDyn loads
  ## keyed by it (or by it plus/minus a small constant) on one
  ## canonical receiver. Accepted loads are marked with a pointer
  ## scratch (plus base/end scratches); the driver initializes the
  ## pointer on the loop entry edge, bumps it at the update
  ## instruction, and loads through it with a range check against
  ## the base/end scratches, falling back to the ordinary slow
  ## bridge outside the range. The index slot itself is maintained
  ## exactly as before, so slow bridges and deopt materialization
  ## never see the pointer.
  ##
  ## Soundness restrictions (no alias analysis exists): the loop
  ## contains no ieCall instruction; StoreG may appear only as
  ## the matched global-index update (global mode) or to globals
  ## other than the receiver global; unknown-effect instructions
  ## (DynOp class) may appear only when they do not read the
  ## receiver (mirrors licmHoist); the receiver slot is either
  ## never defined in the loop or
  ## only reloaded from one global (LoadG materialized again at
  ## pointer init); same-receiver SetI/SetDyn writes are allowed
  ## only at indices proven non-resizing by the symbolic
  ## LessI(q, len-1) pattern (see licmHoist); every other container
  ## write rejects the candidate. Element values may still change
  ## under the pointer (proven stores are fine: the load reads
  ## current memory), but the elements buffer cannot move.
  ## Returns scratch slots consumed (3 per accepted loop).
  var canon = initTable[int, int]()
  for ins in m.instrs:
    if ins.op == opcRMove and ins.srcVals.len >= 1 and
       ins.defVals.len == 1 and ins.defVals[0] >= 0 and
       ins.srcVals[0] >= 0:
      canon[ins.defVals[0]] = canonChase(canon, ins.srcVals[0])
  var definer = initTable[int, int]()
  for i, ins in m.instrs:
    for v in ins.defVals:
      if v >= 0:
        definer[v] = i
  proc kindAt(pc, slot: int): int =
    if pc < kindIn.len and slot >= 0 and slot < kindIn[pc].len:
      kindIn[pc][slot]
    else:
      -1
  proc maskAt(pc, slot: int): EncodedMask =
    if pc < encIn.len and slot >= 0 and slot < encIn[pc].len:
      encIn[pc][slot]
    else:
      {}
  proc rawFloatOk(pc, slot: int): bool =
    efRawFloat notin maskAt(pc, slot) or kindAt(pc, slot) == skFloat.ord
  proc constOf(m: IrModule, v: int): tuple[ok: bool, val: int64] =
    let cv = canonChase(canon, v)
    if cv in definer:
      let d = m.instrs[definer[cv]]
      if d.op == opcRLoadI:
        return (true, d.arg2)
    (false, 0'i64)
  proc tempOk(m: IrModule, top, back: int, gid: int64, s: int): bool =
    ## Slot defined in [top, back] only by LoadG reloads of one
    ## global (the gradual-frontend index temp pattern).
    if s < 0:
      return false
    var anyDef = false
    for oins in m.instrs:
      if oins.pc < top or oins.pc > back:
        continue
      if s in oins.defSlots:
        anyDef = true
        if oins.op != opcRLoadG or oins.arg2 != gid:
          return false
    anyDef
  proc classifyRecv(m: IrModule, ins: IrInstr, top, back: int):
      tuple[ok: bool, key: tuple[kind: int, id: int], slot: int,
        gid: int64, recvPc: int] =
    ## Classify by reaching value, not slot (expression temps
    ## rotate slots within a loop). Group key (1, gid) when the
    ## receiver value is a LoadG reload inside the range before
    ## this instruction; (0, value id) when it is the entry value
    ## or defined outside the range. recvPc is that LoadG pc, or
    ## -1 when the driver needs no receiver materialization.
    ## slot is the init slot: the value's home slot for kind 0
    ## (holds the receiver at the entry edge), this instruction's
    ## receiver slot for kind 1 (driver materializes LoadG there).
    result = (false, (0, -1), -1, -1'i64, -1)
    if ins.srcVals.len == 0 or ins.srcSlots.len == 0:
      return
    let slot = ins.srcSlots[0]
    if slot < 0 or ins.srcVals[0] < 0:
      return
    let rv = canonChase(canon, ins.srcVals[0])
    result.slot = slot
    if rv in definer:
      let rd = m.instrs[definer[rv]]
      if rd.op == opcRLoadG and rd.pc >= top and rd.pc <= back and
         rd.pc < ins.pc:
        result.key = (1, rd.arg2.int)
        result.gid = rd.arg2
        result.recvPc = rd.pc
        result.ok = true
      elif rd.pc < top:
        result.key = (0, rv)
        result.slot = m.values[rv].slot
        result.ok = true
      return
    if rv < m.values.len and m.values[rv].defPc < 0:
      result.key = (0, rv)
      result.slot = m.values[rv].slot
      result.ok = true
  var loops: seq[tuple[top, back: int]] = @[]
  for ins in m.instrs:
    if ins.op == opcRJumpBack and ins.succs.len > 0:
      let t = ins.succs[0]
      if t >= m.loPc and t < ins.pc:
        loops.add((t, ins.pc))
  loops.sort(proc (a, b: tuple[top, back: int]): int =
    cmp(a.back - a.top, b.back - b.top))
  var handled = initHashSet[int]()
  result = 0
  for (top, back) in loops:
    var entryOk = top == m.loPc
    for ins in m.instrs:
      if top in ins.succs and ins.pc < top and ins.pc != top - 1:
        entryOk = false
    if not entryOk and top > m.loPc:
      var hasFall = false
      for ins in m.instrs:
        if ins.pc == top - 1 and top in ins.succs:
          hasFall = true
      entryOk = hasFall
    if not entryOk:
      continue
    var badLoop = false
    for ins in m.instrs:
      if ins.pc < top or ins.pc > back:
        continue
      if ins.effect == ieCall:
        badLoop = true
        break
    if badLoop:
      continue
    var defCount = initTable[int, int]()
    for ins in m.instrs:
      if ins.pc < top or ins.pc > back:
        continue
      for d in ins.defSlots:
        if d >= 0:
          defCount[d] = defCount.getOrDefault(d) + 1
    for updIdx, upd in m.instrs:
      if upd.pc < top or upd.pc > back or upd.ptrStep != 0:
        continue
      if upd.defSlots.len != 1:
        continue
      let dstSlot = upd.defSlots[0]
      if dstSlot < 0:
        continue
      var stepBytes: int64 = 0
      var idxGid = -1'i64
      var matchedStorePc = -1
      var updI = updIdx
      # Slot-resident mode: the update writes the index slot
      # itself and is its only in-loop definition.
      if defCount.getOrDefault(dstSlot) == 1:
        if upd.op == opcRMove and upd.srcSlots.len == 1 and
           upd.srcVals.len == 1:
          # Two-instruction update: AddI/SubI into a temp slot,
          # Move into the index slot (gradual codegen temp
          # pattern). The bump rides the arithmetic instruction.
          let tv = canonChase(canon, upd.srcVals[0])
          if tv in definer:
            let aIdx = definer[tv]
            let aIns = m.instrs[aIdx]
            if aIns.pc >= top and aIns.pc <= back:
              proc idxBaseOk(m: IrModule, v: int): bool =
                v >= 0 and v < m.values.len and
                  m.values[v].slot == dstSlot and v notin definer
              if aIns.op == opcRAddI and aIns.srcVals.len >= 2:
                let (ok1, c1) = constOf(m, aIns.srcVals[1])
                let (ok2, c2) = constOf(m, aIns.srcVals[0])
                if idxBaseOk(m, aIns.srcVals[0]) and ok1 and
                   c1 >= 1 and c1 <= 2:
                  stepBytes = c1 * 16
                  updI = aIdx
                elif idxBaseOk(m, aIns.srcVals[1]) and ok2 and
                   c2 >= 1 and c2 <= 2:
                  stepBytes = c2 * 16
                  updI = aIdx
              elif aIns.op == opcRSubI and aIns.srcVals.len >= 2:
                let (ok1, c1) = constOf(m, aIns.srcVals[1])
                if idxBaseOk(m, aIns.srcVals[0]) and ok1 and
                   c1 >= 1 and c1 <= 2:
                  stepBytes = -c1 * 16
                  updI = aIdx
        case upd.op
        of opcRInc:
          if upd.srcSlots.len > 0 and upd.srcSlots[0] == dstSlot:
            stepBytes = 16
        of opcRDec:
          if upd.srcSlots.len > 0 and upd.srcSlots[0] == dstSlot:
            stepBytes = -16
        of opcRAddI:
          if upd.srcSlots.len >= 2:
            if upd.srcSlots[0] == dstSlot:
              let (ok1, c1) = constOf(m, upd.srcVals[1])
              if ok1 and c1 >= 1 and c1 <= 2:
                stepBytes = c1 * 16
            elif upd.srcSlots[1] == dstSlot:
              let (ok1, c1) = constOf(m, upd.srcVals[0])
              if ok1 and c1 >= 1 and c1 <= 2:
                stepBytes = c1 * 16
        of opcRSubI:
          if upd.srcSlots.len >= 2 and upd.srcSlots[0] == dstSlot:
            let (ok1, c1) = constOf(m, upd.srcVals[1])
            if ok1 and c1 >= 1 and c1 <= 2:
              stepBytes = -c1 * 16
        else:
          discard
      if stepBytes == 0:
        # Global mode: gradual-frontend loop variables live in
        # globals. The update computes LoadG(gid) +/- const into
        # a temp and StoreG(gid) writes it back; the pointer
        # bump mirrors the temp result at the update.
        proc gidOf(m: IrModule, v: int): int64 =
          let cv = canonChase(canon, v)
          if cv in definer:
            let d = m.instrs[definer[cv]]
            if d.op == opcRLoadG:
              return d.arg2
          -1'i64
        var gid = -1'i64
        case upd.op
        of opcRInc, opcRDec:
          if upd.srcSlots.len > 0 and upd.srcSlots[0] == dstSlot:
            var g = -1'i64
            var okAll = true
            var anyOther = false
            for oins in m.instrs:
              if oins.pc < top or oins.pc > back or oins.pc == upd.pc:
                continue
              if dstSlot in oins.defSlots:
                anyOther = true
                if oins.op != opcRLoadG:
                  okAll = false
                  break
                if g < 0:
                  g = oins.arg2
                elif oins.arg2 != g:
                  okAll = false
                  break
            if okAll and anyOther:
              gid = g
              stepBytes = if upd.op == opcRInc: 16'i64 else: -16'i64
        of opcRAddI:
          if upd.srcSlots.len >= 2 and
             defCount.getOrDefault(dstSlot) == 1:
            let g0 = gidOf(m, upd.srcVals[0])
            let g1 = gidOf(m, upd.srcVals[1])
            let (oka, ca) = constOf(m, upd.srcVals[1])
            let (okb, cb) = constOf(m, upd.srcVals[0])
            if g0 >= 0 and oka and ca >= 1 and ca <= 2:
              gid = g0
              stepBytes = ca * 16
            elif g1 >= 0 and okb and cb >= 1 and cb <= 2:
              gid = g1
              stepBytes = cb * 16
        of opcRSubI:
          if upd.srcSlots.len >= 2 and
             defCount.getOrDefault(dstSlot) == 1:
            let g0 = gidOf(m, upd.srcVals[0])
            let (oka, ca) = constOf(m, upd.srcVals[1])
            if g0 >= 0 and oka and ca >= 1 and ca <= 2:
              gid = g0
              stepBytes = -ca * 16
        else:
          discard
        if gid >= 0 and stepBytes != 0:
          for oins in m.instrs:
            if oins.pc < top or oins.pc > back:
              continue
            if oins.op == opcRStoreG and oins.arg2 == gid and
               oins.srcSlots.len >= 1 and
               oins.srcSlots[0] == dstSlot and
               oins.srcVals.len >= 1 and
               oins.srcVals[0] in definer and
               definer[oins.srcVals[0]] == updIdx:
              matchedStorePc = oins.pc
              break
          if matchedStorePc >= 0:
            idxGid = gid
      if stepBytes == 0:
        continue
      let slotResident = idxGid < 0
      let idxSlot = dstSlot
      if slotResident and kindAt(top, idxSlot) != skInt.ord:
        continue
      proc baseOff(m: IrModule, top, back: int, idxGid: int64,
          updIdx: int, idxSlot: int,
          v: int, depth: int): tuple[ok: bool, off: int64] =
        ## Byte offset of a key value relative to the induction
        ## index: entry/merge values for the index slot and the
        ## update's own def are offset 0 (the single in-loop def
        ## keeps every loop-carried reaching set within
        ## {entry-side, update}); in global mode a LoadG reload
        ## of the index global into a temp slot is offset 0;
        ## derived AddI/SubI by small LoadI constants shift the
        ## offset. Anything else rejects.
        if v < 0 or depth > 2:
          return (false, 0'i64)
        if v in definer:
          let di = definer[v]
          let dins = m.instrs[di]
          if di == updIdx:
            return (true, 0'i64)
          if idxGid >= 0 and dins.op == opcRLoadG and
             dins.arg2 == idxGid and dins.defSlots.len == 1 and
             tempOk(m, top, back, idxGid, dins.defSlots[0]):
            return (true, 0'i64)
          if dins.op == opcRMove and dins.srcVals.len >= 1:
            return baseOff(m, top, back, idxGid, updIdx, idxSlot,
              dins.srcVals[0], depth + 1)
          if dins.op == opcRAddI and dins.srcVals.len >= 2:
            let (ok1, c1) = constOf(m, dins.srcVals[1])
            if ok1 and c1 >= -8 and c1 <= 8:
              let (bok, boff) = baseOff(m, top, back, idxGid, updIdx,
                idxSlot, dins.srcVals[0], depth + 1)
              if bok:
                return (true, boff + c1 * 16)
            let (ok2, c2) = constOf(m, dins.srcVals[0])
            if ok2 and c2 >= -8 and c2 <= 8:
              let (bok, boff) = baseOff(m, top, back, idxGid, updIdx,
                idxSlot, dins.srcVals[1], depth + 1)
              if bok:
                return (true, boff + c2 * 16)
            return (false, 0'i64)
          if dins.op == opcRSubI and dins.srcVals.len >= 2:
            let (ok1, c1) = constOf(m, dins.srcVals[1])
            if ok1 and c1 >= -8 and c1 <= 8:
              let (bok, boff) = baseOff(m, top, back, idxGid, updIdx,
                idxSlot, dins.srcVals[0], depth + 1)
              if bok:
                return (true, boff - c1 * 16)
            return (false, 0'i64)
          return (false, 0'i64)
        if idxGid < 0 and v < m.values.len and
           m.values[v].slot == idxSlot:
          return (true, 0'i64)
        (false, 0'i64)
      var candLoads: seq[tuple[idx, off: int64,
          key: tuple[kind: int, id: int], slot: int, gid: int64,
          recvPc: int]] = @[]
      for li, lins in m.instrs:
        if lins.pc < top or lins.pc > back or li in handled:
          continue
        if lins.op notin {opcRGetI, opcRGetDyn}:
          continue
        if lins.srcVals.len < 2 or lins.srcSlots.len < 2:
          continue
        if kindAt(lins.pc, lins.srcSlots[1]) != skInt.ord:
          continue
        let (bok, boff) = baseOff(m, top, back, idxGid, updI, idxSlot,
          lins.srcVals[1], 0)
        if not bok:
          continue
        let (cok, ckey, cslot, cgid, crcvPc) =
          classifyRecv(m, lins, top, back)
        if not cok:
          continue
        if ckey.kind == 1:
          let rv = canonChase(canon, lins.srcVals[0])
          if rv notin definer:
            continue
          let rd = m.instrs[definer[rv]]
          if rd.op != opcRLoadG or rd.arg2 != cgid or rd.pc >= lins.pc:
            continue
        else:
          discard
        if crcvPc < 0 and not rawFloatOk(top, cslot):
          continue
        if not rawFloatOk(lins.pc, cslot):
          continue
        candLoads.add((li.int64, boff, ckey, cslot, cgid, crcvPc))
      if candLoads.len == 0:
        continue
      let gKey = candLoads[0].key
      let gSlot = candLoads[0].slot
      let gRecvPc = candLoads[0].recvPc
      var group: typeof(candLoads) = @[]
      for c in candLoads:
        if c.key == gKey:
          group.add(c)
      var provenQ = -1
      var provenCondPc = -1
      var lenVal = -1
      for lins in m.instrs:
        if lins.op == opcRGetDyn and lins.pc >= top and
           lins.pc <= back and lins.defVals.len == 1 and
           lins.srcVals.len >= 2:
          let (lok, lkey, lslot, lgid, lrecvPc) =
            classifyRecv(m, lins, top, back)
          discard lrecvPc
          if lok and lkey == gKey and
             (gKey.kind == 1 or lslot == gSlot):
            let kv = lins.srcVals[1]
            if kv in definer:
              let kd = m.instrs[definer[kv]]
              if kd.op == opcRLoadS and
                 chunk.strings[kd.arg2.uint16] == "length":
                lenVal = lins.defVals[0]
                break
      if lenVal >= 0:
        let lenC = canonChase(canon, lenVal)
        for oins in m.instrs:
          if oins.pc < top or oins.pc > back or
             oins.op != opcRLessI or oins.srcVals.len < 2:
            continue
          let bv = canonChase(canon, oins.srcVals[1])
          if bv notin definer:
            continue
          let bd = m.instrs[definer[bv]]
          if bd.op != opcRSubI or bd.srcVals.len < 2 or
             canonChase(canon, bd.srcVals[0]) != lenC:
            continue
          let kv1 = canonChase(canon, bd.srcVals[1])
          if kv1 notin definer:
            continue
          let kd = m.instrs[definer[kv1]]
          if kd.op != opcRLoadI or kd.arg2 != 1:
            continue
          provenQ = canonChase(canon, oins.srcVals[0])
          provenCondPc = oins.pc
          break
      var bad = false
      for oins in m.instrs:
        if oins.pc < top or oins.pc > back:
          continue
        if oins.effect == ieUnknown:
          # Unknown-effect ops (DynOp class) are allowed unless
          # they read the receiver value: scalar arithmetic cannot
          # resize or move the elements buffer, but consuming
          # the receiver value itself is outside what the effect
          # model can reason about. Value-based (temp slots
          # rotate, so slot numbers say nothing).
          for sv in oins.srcVals:
            if sv < 0:
              continue
            let cv = canonChase(canon, sv)
            if gKey.kind == 1:
              if cv in definer:
                let rd = m.instrs[definer[cv]]
                if rd.op == opcRLoadG and rd.arg2.int == gKey.id:
                  bad = true
                  break
            elif cv == gKey.id or
                 (cv notin definer and cv < m.values.len and
                  m.values[cv].slot == gSlot):
              bad = true
              break
          if bad:
            break
        if oins.op == opcRStoreG:
          if idxGid >= 0 and oins.arg2 == idxGid:
            if oins.pc != matchedStorePc:
              bad = true
              break
          elif gKey.kind == 1 and oins.arg2.int == gKey.id:
            bad = true
            break
        if oins.op in {opcRSetF, opcRSetJ}:
          bad = true
          break
        if oins.op in {opcRSetI, opcRSetDyn}:
          let (wok, wkey, wslot, wgid, wrecvPc) =
            classifyRecv(m, oins, top, back)
          discard wgid
          discard wrecvPc
          if not wok or wkey != gKey or
             (gKey.kind == 0 and wslot != gSlot):
            bad = true
            break
          if provenQ < 0 or oins.pc <= provenCondPc:
            bad = true
            break
          if oins.srcVals.len < 2 or
             not elemProvenIndex(m, canon, definer, provenQ,
               oins.srcVals[1]):
            bad = true
            break
      if bad:
        continue
      var initIdxSlot = idxSlot
      var idxPc = -1
      if idxGid >= 0:
        initIdxSlot = m.instrs[group[0].idx.int].srcSlots[1]
        for oins in m.instrs:
          if oins.pc >= top and oins.pc <= back and
             oins.op == opcRLoadG and oins.arg2 == idxGid:
            idxPc = oins.pc
            break
      let baseS = scratchBase + result
      let endS = scratchBase + result + 1
      let ptrS = scratchBase + result + 2
      result += 3
      for c in group:
        let li = c.idx.int
        m.instrs[li].ptrSlot = ptrS
        m.instrs[li].ptrBaseSlot = baseS
        m.instrs[li].ptrEndSlot = endS
        m.instrs[li].ptrOff = c.off
        handled.incl(li)
      m.instrs[updI].ptrStep = stepBytes
      m.instrs[updI].ptrSlot = ptrS
      if top notin m.ptrAt:
        m.ptrAt[top] = @[]
      m.ptrAt[top].add((gSlot, initIdxSlot, ptrS, baseS, endS, gRecvPc,
        idxPc))
      break

proc verifyIr*(m: IrModule): seq[string] =
  ## Structural verification of a recorded module. Returns human
  ## readable errors (empty = valid). Checks: contiguous pc coverage,
  ## successor targets, def/use consistency, reaching defs for every
  ## src value, and effect-class consistency with `irEffectOf`.
  let n = m.hiPc - m.loPc
  if m.instrs.len != n:
    result.add("instr count " & $m.instrs.len & " != range " & $n)
    return
  var idxOf = newSeqWith(n, -1)
  for i, ins in m.instrs:
    if ins.pc != m.loPc + i:
      result.add("instr " & $i & " pc=" & $ins.pc & " expected " & $(m.loPc + i))
    else:
      idxOf[i] = i
  for i, ins in m.instrs:
    discard i
    if ins.effect != irEffectOf(ins.op):
      result.add("pc=" & $ins.pc & " effect mismatch")
    for j, d in ins.defSlots:
      let v = ins.defVals[j]
      if v >= 0:
        if v >= m.values.len:
          result.add("pc=" & $ins.pc & " def value " & $v & " out of range")
        elif m.values[v].defPc != ins.pc or m.values[v].slot != d:
          result.add("pc=" & $ins.pc & " def value " & $v & " metadata mismatch")
    for s in ins.succs:
      if s >= m.loPc and s < m.hiPc and idxOf[s - m.loPc] < 0:
        result.add("pc=" & $ins.pc & " successor " & $s & " not recorded")
  # Reaching-defs fixpoint over the recorded graph. Entry values are
  # available at the range head; out-of-range successors are exits.
  var avail = newSeq[HashSet[int]](n)
  for v in m.entryVals:
    if v >= 0:
      avail[0].incl(v)
  # Merge (phi) values are owned by no instruction def: seed them at
  # their pc so uses at joins and loop heads resolve.
  var isDef = newSeq[bool](m.values.len)
  for ins in m.instrs:
    for v in ins.defVals:
      if v >= 0 and v < isDef.len:
        isDef[v] = true
  for vid, val in m.values:
    if not isDef[vid] and val.defPc >= m.loPc and val.defPc < m.hiPc:
      avail[val.defPc - m.loPc].incl(vid)
  var changed = true
  var rounds = 0
  while changed and rounds < 1000:
    changed = false
    inc rounds
    for i, ins in m.instrs:
      var outSet = avail[i]
      for v in ins.defVals:
        if v >= 0:
          outSet.incl(v)
      for s in ins.succs:
        if s >= m.loPc and s < m.hiPc:
          let j = s - m.loPc
          for v in outSet:
            if v notin avail[j]:
              avail[j].incl(v)
              changed = true
  for i, ins in m.instrs:
    for j, v in ins.srcVals:
      if v >= 0 and v notin avail[i]:
        result.add("pc=" & $ins.pc & " use of value " & $v &
          " (slot=" & $ins.srcSlots[j] & ") has no reaching def")

# ---------------------------------------------------------------------------
# SSA conversion prototype (decision gate: analysis only, no lowering).
#
# Minimal SSA over the recorded range graph: basic blocks from leaders,
# Cooper-style dominators, Cytron iterated-dominance-frontier phi
# placement per slot, renaming with per-slot version stacks. Produces
# value ids independent of frame slots (slot only seeds entry values),
# a dominator tree, and def/use chains consumable by later analyses.
# Unreachable blocks (dead code after returns) are excluded; their
# instructions keep useVal/defVal = -1. This prototype is invoked only
# under jitLog at plan sites today; whether it earns a lowering path is
# the gate decision, measured with coverage, conversion cost, live
# range pressure, and missed-opportunity counters (SsaStats).
# ---------------------------------------------------------------------------

type
  SsaBlock* = object
    startIdx*: int      ## first instruction index in the module
    endIdx*: int        ## one past the last instruction index
    preds*: seq[int]
    succs*: seq[int]
    idom*: int = -1
    domChildren*: seq[int]
    phiSlots*: seq[int] ## slots with a phi in this block
    phiVal*: seq[int]   ## parallel SSA value ids
    phiOps*: seq[seq[int]] ## parallel to phiSlots, then preds (-1 unset)

  SsaModule* = object
    blocks*: seq[SsaBlock]
    reachable*: seq[bool]
    valBlock*: seq[int] ## defining block per SSA value, -1 = entry value
    valInstr*: seq[int] ## defining instruction index, -1 = phi/entry
    useVal*: seq[seq[int]] ## per instruction, per srcSlot: SSA value id
    defVal*: seq[int]   ## per instruction: SSA value id defined, -1 none
    entryVals*: seq[int] ## per slot entry SSA value id
    phiCount*: int

  SsaStats* = object
    totalInstrs*: int     ## reachable instructions converted
    redundantLoads*: int  ## ieRead instrs repeating a dominating load
    invariantArith*: int  ## pure instrs in loops with all-outside operands
    loopCarried*: int     ## phis sitting in loop head blocks
    peakLive*: int        ## peak simultaneously live SSA values (RPO linarized)
    sinkEscapes*: int     ## identity-needing uses of sunk objects

proc convertSsa*(m: IrModule): tuple[ok: bool, ssa: SsaModule,
    stats: SsaStats] =
  ## Convert a recorded module to minimal SSA. Analysis only: the
  ## source module is not modified and nothing is lowered from the
  ## result yet. ok=false only for an empty/unrecorded module.
  let n = m.instrs.len
  result.stats.totalInstrs = n
  if n == 0:
    return (false, SsaModule(), result.stats)
  var outM = SsaModule()
  # Basic blocks from leaders.
  var idxOfPc = initTable[int, int]()
  for i, ins in m.instrs:
    idxOfPc[ins.pc] = i
  var isLeader = newSeq[bool](n)
  isLeader[0] = true
  for i, ins in m.instrs:
    for s in ins.succs:
      if s in idxOfPc:
        isLeader[idxOfPc[s]] = true
    if i + 1 < n and (ins.pc + 1) notin ins.succs:
      isLeader[i + 1] = true
  var blockOf = newSeqWith(n, -1)
  for i in 0 ..< n:
    if isLeader[i]:
      outM.blocks.add(SsaBlock(startIdx: i, endIdx: i + 1))
      blockOf[i] = outM.blocks.len - 1
    else:
      blockOf[i] = outM.blocks.len - 1
      outM.blocks[^1].endIdx = i + 1
  let nb = outM.blocks.len
  for bi in 0 ..< nb:
    var succSet: seq[int] = @[]
    for i in outM.blocks[bi].startIdx ..< outM.blocks[bi].endIdx:
      for s in m.instrs[i].succs:
        if s in idxOfPc and blockOf[idxOfPc[s]] notin succSet:
          succSet.add(blockOf[idxOfPc[s]])
    outM.blocks[bi].succs = succSet
    for sb in outM.blocks[bi].succs:
      outM.blocks[sb].preds.add(bi)
  # Reachability from block 0.
  outM.reachable = newSeqWith(nb, false)
  var stack = @[0]
  outM.reachable[0] = true
  while stack.len > 0:
    let b = stack.pop()
    for sb in outM.blocks[b].succs:
      if not outM.reachable[sb]:
        outM.reachable[sb] = true
        stack.add(sb)
  # Reverse postorder (iterative DFS) over reachable blocks.
  var visited = newSeqWith(nb, false)
  var post: seq[int] = @[]
  var dfsStack: seq[tuple[b, childIdx: int]] = @[(0, 0)]
  visited[0] = true
  while dfsStack.len > 0:
    let top = dfsStack[^1]
    if top.childIdx < outM.blocks[top.b].succs.len:
      let sb = outM.blocks[top.b].succs[top.childIdx]
      dfsStack[^1].childIdx += 1
      if outM.reachable[sb] and not visited[sb]:
        visited[sb] = true
        dfsStack.add((sb, 0))
    else:
      post.add(top.b)
      discard dfsStack.pop()
  var rpo: seq[int] = @[]
  for i in countdown(post.high, 0):
    rpo.add(post[i])
  var rpoNum = newSeqWith(nb, -1)
  for pos, b in rpo:
    rpoNum[b] = pos
  proc intersect(mm: IrModule, blocks: seq[SsaBlock], rpoNum: seq[int],
      a0, b0: int): int =
    var a = a0
    var b = b0
    while a != b:
      while rpoNum[a] > rpoNum[b]:
        a = blocks[a].idom
      while rpoNum[b] > rpoNum[a]:
        b = blocks[b].idom
    a
  for bi in 0 ..< nb:
    outM.blocks[bi].idom = -1
  outM.blocks[0].idom = 0
  var changed = true
  while changed:
    changed = false
    for b in rpo:
      if b == 0:
        continue
      var newIdom = -1
      for p in outM.blocks[b].preds:
        if not outM.reachable[p] or outM.blocks[p].idom < 0:
          continue
        if newIdom < 0:
          newIdom = p
        else:
          newIdom = intersect(m, outM.blocks, rpoNum, p, newIdom)
      if newIdom >= 0 and outM.blocks[b].idom != newIdom:
        outM.blocks[b].idom = newIdom
        changed = true
  for b in rpo:
    if b != 0 and outM.blocks[b].idom >= 0:
      outM.blocks[outM.blocks[b].idom].domChildren.add(b)
  # Dominance frontiers.
  var df = newSeq[HashSet[int]](nb)
  for b in 0 ..< nb:
    # Block 0 has a virtual entry predecessor (range entry), so
    # loop heads at the range start still get frontiers.
    let effPreds = outM.blocks[b].preds.len + (if b == 0: 1 else: 0)
    if not outM.reachable[b] or effPreds < 2:
      continue
    for p in outM.blocks[b].preds:
      if not outM.reachable[p]:
        continue
      var runner = p
      while runner >= 0 and runner != outM.blocks[b].idom:
        df[runner].incl(b)
        if runner == outM.blocks[b].idom:
          break
        runner = outM.blocks[runner].idom
  # Phi placement per slot (iterated dominance frontiers).
  let frameSize = m.frameSize
  var defBlocks = newSeq[seq[int]](frameSize)
  for i, ins in m.instrs:
    let b = blockOf[i]
    if not outM.reachable[b]:
      continue
    for d in ins.defSlots:
      if d >= 0 and d < frameSize and b notin defBlocks[d]:
        defBlocks[d].add(b)
  for slot in 0 ..< frameSize:
    if defBlocks[slot].len == 0:
      continue
    var placed = initHashSet[int]()
    var ever = initHashSet[int]()
    var work: seq[int] = @[]
    for b in defBlocks[slot]:
      work.add(b)
      ever.incl(b)
    while work.len > 0:
      let b = work.pop()
      for y in df[b]:
        if y in placed:
          continue
        placed.incl(y)
        outM.blocks[y].phiSlots.add(slot)
        outM.blocks[y].phiVal.add(-1)
        outM.blocks[y].phiOps.add(newSeqWith(
          outM.blocks[y].preds.len + (if y == 0: 1 else: 0), -1))
        inc outM.phiCount
        if y notin ever:
          ever.incl(y)
          work.add(y)
  # Renaming walk over the dominator tree.
  outM.entryVals = newSeq[int](frameSize)
  proc newVal(ssa: var SsaModule, blk, instr: int): int =
    result = ssa.valBlock.len
    ssa.valBlock.add(blk)
    ssa.valInstr.add(instr)
  for slot in 0 ..< frameSize:
    outM.entryVals[slot] = outM.newVal(-1, -1)
  outM.useVal = newSeq[seq[int]](n)
  outM.defVal = newSeqWith(n, -1)
  var stacks = newSeq[seq[int]](frameSize)
  for slot in 0 ..< frameSize:
    stacks[slot] = @[outM.entryVals[slot]]
  proc rename(ssa: var SsaModule, b: int) =
    var pushed: seq[int] = @[]
    for k, slot in ssa.blocks[b].phiSlots:
      let v = ssa.newVal(b, -1)
      ssa.blocks[b].phiVal[k] = v
      if b == 0:
        ssa.blocks[b].phiOps[k][0] = ssa.entryVals[slot]
      stacks[slot].add(v)
      pushed.add(slot)
    for i in ssa.blocks[b].startIdx ..< ssa.blocks[b].endIdx:
      let ins = m.instrs[i]
      ssa.useVal[i] = newSeq[int](ins.srcSlots.len)
      for j, slot in ins.srcSlots:
        if slot >= 0 and slot < frameSize and stacks[slot].len > 0:
          ssa.useVal[i][j] = stacks[slot][^1]
        else:
          ssa.useVal[i][j] = -1
      for d in ins.defSlots:
        if d >= 0 and d < frameSize:
          let v = ssa.newVal(b, i)
          ssa.defVal[i] = v
          stacks[d].add(v)
          pushed.add(d)
    for sb in ssa.blocks[b].succs:
      if not outM.reachable[sb]:
        continue
      let predPos = outM.blocks[sb].preds.find(b)
      if predPos < 0:
        continue
      let opIdx = predPos + (if sb == 0: 1 else: 0)
      for k, slot in ssa.blocks[sb].phiSlots:
        if stacks[slot].len > 0:
          ssa.blocks[sb].phiOps[k][opIdx] = stacks[slot][^1]
    for child in ssa.blocks[b].domChildren:
      ssa.rename(child)
    for slot in pushed:
      discard stacks[slot].pop()
  if outM.reachable[0]:
    outM.rename(0)
  result = (true, outM, result.stats)
  # Statistics on the converted module.
  result.stats.totalInstrs = 0
  var ownerBlock = newSeqWith(n, -1)
  for bi in 0 ..< nb:
    for i in outM.blocks[bi].startIdx ..< outM.blocks[bi].endIdx:
      ownerBlock[i] = bi
  for bi in 0 ..< nb:
    if outM.reachable[bi]:
      result.stats.totalInstrs += outM.blocks[bi].endIdx -
        outM.blocks[bi].startIdx
  proc dominates(ssa: SsaModule, a, b: int): bool =
    var x = b
    while x >= 0:
      if x == a:
        return true
      if x == 0:
        return false
      x = ssa.blocks[x].idom
    false
  # Redundant dominating loads.
  var seenLoad = initTable[string, int]()
  for i in 0 ..< n:
    let b = ownerBlock[i]
    if b < 0 or not outM.reachable[b]:
      continue
    let ins = m.instrs[i]
    if ins.effect != ieRead:
      continue
    var key = $ins.op.ord & "/" & $ins.arg2 & "/"
    for v in outM.useVal[i]:
      key.add($v & ",")
    if key in seenLoad:
      let fb = ownerBlock[seenLoad[key]]
      if fb == b or dominates(outM, fb, b):
        inc result.stats.redundantLoads
    else:
      seenLoad[key] = i
  # Natural loops from backedges.
  var loopBlocksAll = initHashSet[int]()
  var loopHeadBlocks = initHashSet[int]()
  for b in 0 ..< nb:
    if not outM.reachable[b]:
      continue
    for sb in outM.blocks[b].succs:
      if outM.reachable[sb] and dominates(outM, sb, b):
        loopHeadBlocks.incl(sb)
        var loopSet = initHashSet[int]()
        loopSet.incl(sb)
        loopSet.incl(b)
        var st = @[b]
        while st.len > 0:
          let x = st.pop()
          for p in outM.blocks[x].preds:
            if outM.reachable[p] and p notin loopSet:
              loopSet.incl(p)
              st.add(p)
        for lb in loopSet:
          loopBlocksAll.incl(lb)
  var invariantSeen = initHashSet[int]()
  for i in 0 ..< n:
    let b = ownerBlock[i]
    if b < 0 or b notin loopBlocksAll or i in invariantSeen:
      continue
    let ins = m.instrs[i]
    if ins.effect != iePure:
      continue
    var allOutside = true
    for v in outM.useVal[i]:
      if v >= 0 and outM.valBlock[v] >= 0 and
         outM.valBlock[v] in loopBlocksAll:
        allOutside = false
        break
    if allOutside and outM.useVal[i].len > 0:
      invariantSeen.incl(i)
      inc result.stats.invariantArith
  for b in loopHeadBlocks:
    result.stats.loopCarried += outM.blocks[b].phiSlots.len
  # Peak live values under RPO linearization.
  var linPos = newSeqWith(nb, 0)
  var cursor = 0
  for b in rpo:
    linPos[b] = cursor
    cursor += outM.blocks[b].endIdx - outM.blocks[b].startIdx
  let linTotal = cursor
  if linTotal > 0 and outM.valBlock.len > 0:
    var firstPos = newSeqWith(outM.valBlock.len, -1)
    var lastPos = newSeqWith(outM.valBlock.len, -1)
    for i in 0 ..< n:
      let b = ownerBlock[i]
      if b < 0 or not outM.reachable[b]:
        continue
      let pos = linPos[b] + (i - outM.blocks[b].startIdx)
      for v in outM.useVal[i]:
        if v >= 0:
          if firstPos[v] < 0 or pos < firstPos[v]:
            firstPos[v] = pos
          if pos > lastPos[v]:
            lastPos[v] = pos
      let dv = outM.defVal[i]
      if dv >= 0 and (firstPos[dv] < 0 or pos < firstPos[dv]):
        firstPos[dv] = pos
    for b in rpo:
      let bstart = linPos[b]
      let bend = bstart + (outM.blocks[b].endIdx -
        outM.blocks[b].startIdx) - 1
      for k, slot in outM.blocks[b].phiSlots:
        let pv = outM.blocks[b].phiVal[k]
        if pv >= 0 and (firstPos[pv] < 0 or bstart < firstPos[pv]):
          firstPos[pv] = bstart
        for pi, op in outM.blocks[b].phiOps[k]:
          if op >= 0 and not (b == 0 and pi == 0):
            let predIdx = (if b == 0: pi - 1 else: pi)
            let pb = outM.blocks[b].preds[predIdx]
            let pend = linPos[pb] + (outM.blocks[pb].endIdx -
              outM.blocks[pb].startIdx) - 1
            if pend > lastPos[op]:
              lastPos[op] = pend
            if firstPos[op] < 0:
              firstPos[op] = pend
    var diff = newSeq[int](linTotal + 2)
    for v in 0 ..< outM.valBlock.len:
      if firstPos[v] >= 0 and lastPos[v] >= firstPos[v]:
        diff[firstPos[v]] += 1
        if lastPos[v] + 1 < diff.len:
          diff[lastPos[v] + 1] -= 1
    var cur = 0
    for p in 0 ..< linTotal:
      cur += diff[p]
      if cur > result.stats.peakLive:
        result.stats.peakLive = cur
  # Sink escape uses: canonical values of sunk ConstrObj defs flowing
  # into identity-needing positions (store value, global store,
  # return, call arguments).
  var canon = initTable[int, int]()
  for ins in m.instrs:
    if ins.op == opcRMove and ins.srcVals.len >= 1 and
       ins.defVals.len == 1 and ins.defVals[0] >= 0 and
       ins.srcVals[0] >= 0:
      canon[ins.defVals[0]] = canonChase(canon, ins.srcVals[0])
  var sunkVals = initHashSet[int]()
  for ins in m.instrs:
    if ins.sunkInit and ins.defVals.len == 1 and ins.defVals[0] >= 0:
      sunkVals.incl(canonChase(canon, ins.defVals[0]))
  if sunkVals.len > 0:
    for ins in m.instrs:
      var escIdx: seq[int] = @[]
      case ins.op
      of opcRReturnVal, opcRHalt, opcRStoreG:
        if ins.srcVals.len >= 1:
          escIdx = @[0]
      of opcRSetF:
        if ins.srcVals.len >= 2:
          escIdx = @[1]
      of opcRSetI, opcRSetJ, opcRSetDyn:
        if ins.srcVals.len >= 3:
          escIdx = @[2]
      of opcRCallD:
        for j in 1 ..< ins.srcVals.len:
          escIdx.add(j)
      of opcRCallI:
        for j in 0 ..< ins.srcVals.len:
          escIdx.add(j)
      else:
        discard
      for j in escIdx:
        let sv = ins.srcVals[j]
        if sv >= 0 and canonChase(canon, sv) in sunkVals:
          inc result.stats.sinkEscapes
          break
  result = (true, outM, result.stats)

proc verifySsa*(m: IrModule, ssa: SsaModule): seq[string] =
  ## Dominance verification for convertSsa output: every use value
  ## is defined by a dominating instruction (or a dominating phi,
  ## or the entry value), and every phi operand is defined in the
  ## corresponding predecessor block (or dominates it).
  proc dominates(ssa: SsaModule, a, b: int): bool =
    var x = b
    while x >= 0:
      if x == a:
        return true
      if x == 0:
        return false
      x = ssa.blocks[x].idom
    false
  let n = m.instrs.len
  var ownerBlock = newSeqWith(n, -1)
  for bi, blk in ssa.blocks:
    for i in blk.startIdx ..< blk.endIdx:
      ownerBlock[i] = bi
  for bi, blk in ssa.blocks:
    if bi >= ssa.reachable.len or not ssa.reachable[bi]:
      continue
    for k, slot in blk.phiSlots:
      discard slot
      let pv = blk.phiVal[k]
      if pv < 0 or pv >= ssa.valBlock.len or ssa.valBlock[pv] != bi or
         ssa.valInstr[pv] != -1:
        result.add("phi value " & $pv & " in block " & $bi &
          " has bad def metadata")
      for pi, op in blk.phiOps[k]:
        if bi == 0 and pi == 0:
          # Virtual entry operand: must be the slot entry value.
          if op < 0 or op >= ssa.valBlock.len or
             ssa.valBlock[op] != -1:
            result.add("phi in block 0 slot=" & $slot &
              " bad entry operand")
          continue
        let predIdx = (if bi == 0: pi - 1 else: pi)
        let pb0 = blk.preds[predIdx]
        if pb0 >= ssa.reachable.len or not ssa.reachable[pb0]:
          continue
        if op < 0 or op >= ssa.valBlock.len:
          result.add("phi in block " & $bi & " slot=" & $slot &
            " missing operand for pred " & $pi)
          continue
        let vb = ssa.valBlock[op]
        let pb = blk.preds[predIdx]
        if vb >= 0 and vb != pb and not dominates(ssa, vb, pb):
          result.add("phi operand v" & $op & " (block " & $vb &
            ") does not dominate pred block " & $pb)
  for i in 0 ..< n:
    let b = ownerBlock[i]
    if b < 0 or b >= ssa.reachable.len or not ssa.reachable[b]:
      continue
    let ins = m.instrs[i]
    for j, slot in ins.srcSlots:
      if slot < 0 or slot >= m.frameSize:
        continue
      if j >= ssa.useVal[i].len:
        result.add("pc=" & $ins.pc & " missing SSA use")
        continue
      let v = ssa.useVal[i][j]
      if v < 0:
        result.add("pc=" & $ins.pc & " unresolved SSA use slot=" &
          $slot)
        continue
      if v >= ssa.valBlock.len:
        result.add("pc=" & $ins.pc & " SSA value " & $v &
          " out of range")
        continue
      let vb = ssa.valBlock[v]
      if vb < 0:
        continue
      if vb == b:
        if ssa.valInstr[v] >= i:
          result.add("pc=" & $ins.pc & " use of v" & $v &
            " defined later in same block")
      elif not dominates(ssa, vb, b):
        result.add("pc=" & $ins.pc & " use of v" & $v & " (block " &
          $vb & ") not dominated by def block")
