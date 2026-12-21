# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Whole-proc JIT compiler for the register backend. Consumes
## register `CachedOps` directly and emits slot-direct native
## code through the register-only `emit_register` emitter:
## operands are read from frame slots, results store back to
## slots, and bridge calls marshal slot values into argument
## registers. There is no operand stack. Register indexes are
## the JIT frame slots directly (slot i = register i), which the
## published closure sizes from `frameSize`.
##
## Soundness discipline mirrors the stack frontend: a per-register
## kind dataflow (meet at joins, bottom = unassigned) decides
## inline-vs-bridge lowering per instruction. Anything the analysis
## cannot prove (operand kinds outside the lane's set, opcodes with
## no native lowering) fails the whole proc to the interpreter,
## exactly like the stack compiler's bail-outs. Never emits wrong
## code: bail is always available. Host-defined opcodes compile
## only when a `jitAllow` branch admits them and a
## `jitEmit` branch emits them (see `jitRegAdmitted`).
import std/[tables, sysatomics, macros, monotimes, times]
import pkg/voodoo/extensibles
import dynasm

import ../[chunk, value, vm]
import ./compiler_bridge, ./emit_register, ./ir_register

type
  RegDataflowResult = tuple[inStates: seq[seq[int]],
    encInStates: seq[seq[EncodedMask]], reached: seq[bool],
    kindOut: seq[seq[int]], encOut: seq[seq[EncodedMask]]]

  RegBail = object of CatchableError
    ## Internal control flow: abandon this compile attempt.

  FloatRiskBail = object of RegBail
    ## Float-risk bridge guard fired: retry the compile boxed
    ## (float results travel tagged) instead of abandoning it to
    ## the interpreter.

when defined(features.vancode.jitLog):
  var fragEntries, fragGuardFails, fragRuns, fragDeopts: int
template bail(msg: string = "") =
  raise newException(RegBail, if msg.len > 0: msg else: "register JIT bail")

template logBail(msg: string) =
  ## Standard bail diagnostic (jitLog builds only): one grep-able
  ## warning line per abandoned compile attempt.
  when defined(features.vancode.jitLog):
    stderr.writeLine "[warning] opcode bailed: ", msg

const
  kBottom = -1
    ## Dataflow code for "no predecessor has reached this slot yet".

  unsupportedRegOps* = {opcRTryBegin, opcRTryEnd,
    opcRThrow, opcRCatchValue, opcRImportModule, opcRCreateCoro,
    opcRCoroResume, opcRCoroYield}
    ## Core register opcodes with no native lowering yet: presence
    ## anywhere in the proc fails the compile to the interpreter
    ## (the stack frontend declines the same shapes).

proc meetKind(a, b: int): int {.inline.} =
  if a == kBottom: b
  elif b == kBottom: a
  elif a == b: a
  else: skUnknown.ord

proc kindAt(st: seq[int], slot: int): SlotKind {.inline.} =
  if slot < 0 or slot >= st.len or st[slot] == kBottom: skUnknown
  else: SlotKind(st[slot])

proc setKind(st: var seq[int], slot: int, k: SlotKind) {.inline.} =
  if slot >= 0:
    while st.len <= slot: st.add(kBottom)
    st[slot] = k.ord

proc encodedAt*(st: seq[EncodedMask], slot: int): EncodedMask {.inline.} =
  ## Encoded mask for a slot. Missing or bottom slots read as fully
  ## unknown: the kind walk makes the same conservative choice there.
  if slot < 0 or slot >= st.len or st[slot].len == 0: encAll
  else: st[slot]

proc setEncoded*(st: var seq[EncodedMask], slot: int,
    m: EncodedMask) {.inline.} =
  if slot >= 0:
    while st.len <= slot: st.add({})
    st[slot] = m

proc joinEncodedState(st: var seq[EncodedMask], src: seq[EncodedMask],
    frameSize: int): bool {.inline.} =
  ## Union `src` into `st` slot by slot. Returns true on change.
  while st.len < frameSize: st.add({})
  for i in 0 ..< frameSize:
    let incoming = if i < src.len: src[i] else: {}
    let joined = st[i] + incoming
    if joined != st[i]:
      st[i] = joined
      result = true

proc resultKindOf(tp: Proc): SlotKind =
  ## Callee result kind from its static return flags (mirrors the
  ## stack frontend's `procResultKind`).
  if tp == nil: return skUnknown
  if tp.jitReturnBool: skBool
  elif tp.jitReturnString or tp.jitReturnRef: skRef
  elif tp.jitReturnFloat: skFloat
  else: skInt

proc regIntrinsicFor*(name: string):
    tuple[fn: pointer, resKind: SlotKind] =
  ## Register-frontend mirror of the stack compiler's
  ## `intrinsicBridgeFor`: allocation-free native bridge for an
  ## intrinsic-eligible host name (core operator spellings owned
  ## here; frontends extend the same "jitIntrinsicName" anchor
  ## with their own spellings, exactly as for the stack frontend;
  ## only one frontend compiles per binary).
  extendableCase "jitIntrinsicName":
    case name
    of "-": result = (cast[pointer](jitArithSub), skFloat)
    of "*": result = (cast[pointer](jitArithMul), skFloat)
    of "/": result = (cast[pointer](jitArithDiv), skFloat)
    of "%": result = (cast[pointer](jitArithMod), skFloat)
    of "+": result = (cast[pointer](jitFloatAdd), skFloat)
    of "<": result = (cast[pointer](jitCmpLt), skBool)
    of "<=": result = (cast[pointer](jitCmpLe), skBool)
    of ">": result = (cast[pointer](jitCmpGt), skBool)
    of ">=": result = (cast[pointer](jitCmpGe), skBool)
    of "==": result = (cast[pointer](jitCmpEq), skBool)
    of "!=": result = (cast[pointer](jitCmpNe), skBool)
    of "neg": result = (cast[pointer](jitNegNum), skFloat)
    of "charCodeAt", "charcodeat":
      # Result is NOT proven int: in-range reads pack a raw ord,
      # out-of-range reads pack NaN float bits, nil receivers a
      # tagged nil. Seeding skInt put float bits in slots that
      # kind-trusting consumers decode as tyInt (huge-int
      # misreads); skUnknown routes consumers through the
      # shape-resolving lanes and risky-operand normalization.
      result = (cast[pointer](jitStrCharCodeAt), skUnknown)
    else: result = (nil, skUnknown)

proc regIntrinsicArity*(fn: pointer): int =
  ## Arity for slot-bridge intrinsic emission in this frontend, by
  ## bridge identity (mirrors the stack frontend's intrinsicClass
  ## classification). 0 = keep the generic bridge.
  if fn == nil: return 0
  if fn in [cast[pointer](jitArithSub), cast[pointer](jitArithMul),
      cast[pointer](jitArithDiv), cast[pointer](jitArithMod),
      cast[pointer](jitFloatAdd), cast[pointer](jitCmpLt),
      cast[pointer](jitCmpLe), cast[pointer](jitCmpGt),
      cast[pointer](jitCmpGe), cast[pointer](jitCmpEq),
      cast[pointer](jitCmpNe), cast[pointer](jitStrCharCodeAt)]:
    return 2
  if fn in [cast[pointer](jitMathFloor), cast[pointer](jitMathCeil),
      cast[pointer](jitMathTrunc), cast[pointer](jitMathAbs),
      cast[pointer](jitMathSqrt), cast[pointer](jitNegNum)]:
    return 1
  0

proc jitRegAdmitted(oc: Opcode): bool =
  ## Allowlist for the register JIT frontend: core register opcodes
  ## plus host-defined ones admitted via
  ## `extendCaseStmt "jitAllow"` (same anchor as the stack
  ## frontend; in a register binary only this frontend is compiled,
  ## so the injected branches see register opcodes).
  extendableCase "jitAllow":
    case oc
    of opcRNoop, opcRLoadTrue, opcRLoadFalse, opcRLoadNil, opcRLoadJNil,
       opcRLoadPointer, opcRLoadProc, opcRLoadI,
       opcRLoadF, opcRLoadS, opcRLoadG, opcRMove, opcRStoreG,
       opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI, opcRNegI,
       opcRAddF, opcRSubF, opcRMultF, opcRDivF, opcRNegF, opcRInvB,
       opcRInc, opcRDec, opcREqB, opcREqI, opcRLessI, opcRGreaterI,
       opcREqF, opcRLessF, opcRGreaterF, opcREqS, opcRConcatStr,
       opcRGetF, opcRSetF, opcRGetI, opcRSetI, opcRGetJ, opcRSetJ,
       opcRGetDyn, opcRSetDyn,
       opcRDynOp, opcRPatOp, opcRConstrArray, opcRConstrObj,
       opcRJump, opcRJumpIfTrue, opcRJumpIfFalse, opcRJumpBack,
       opcRCallD, opcRCallI, opcRReturnVal, opcRReturnVoid, opcRHalt:
      result = true
    else:
      result = false

proc regIntLaneOp*(op: int32): bool {.inline.} =
  ## Register-backend int-lane ops: the shared dynIntLaneOp set
  ## plus sub/mul (exact int64 ALU with overflow fallback to the
  ## slow bridge; the stack backend's lane helper does not cover
  ## them, so the predicate stays register-local).
  dynIntLaneOp(op) or op in {dopSub.int32, dopMul.int32}

proc dynIntLaneEligible*(dynOpId: int32, ka, kb: SlotKind,
    encA, encB: EncodedMask, boxedFloats: bool): bool {.inline.} =
  ## The ONE eligibility predicate for the register DynOp int
  ## lanes (guarded and direct forms share it). Emission branch
  ## selection, the encoded-state mirror's lane branch, and its
  ## operand-normalization mirror must all use this proc so the
  ## three-way agreement (kind refinement, lane taken, enc mask)
  ## holds by construction. Sub/mul additionally require
  ## raw-float-free operand masks (their int lane would read
  ## genuine float bits as ints) and are disabled in boxed
  ## attempts; every op requires the raw-trust kind gate.
  regIntLaneOp(dynOpId) and
    (not boxedFloats or
     dynOpId notin {dopSub.int32, dopMul.int32}) and
    (dynOpId notin {dopSub.int32, dopMul.int32} or
     (efRawFloat notin encA and efRawFloat notin encB)) and
    dynIntLaneKindOk(ka.kindToTypeId) and
    dynIntLaneKindOk(kb.kindToTypeId)

proc dynArithRefined*(dop: DynOpId, ka, kb: SlotKind,
    encA, encB: EncodedMask, boxedFloats: bool,
    haveEnc: bool = true): bool {.inline.} =
  ## Operand-refined `skInt` post-kind for dopAdd/dopSub/dopMul.
  ## Refinement (post-kind skInt) holds IFF emission takes the
  ## int lane and stores a raw-int result there (no float-lane
  ## preemption exists for sub/mul; for add the earlier lanes
  ## need ref/float-proven operands, which the kind gate below
  ## already excludes). Kind-only analyses (haveEnc=false, the
  ## inlined-leaf prechecks in `analyzeLeaf`, which run without
  ## encoded state) refine on proven operand kinds plus the
  ## kind gate alone; every emitRange driver passes enc state,
  ## so the gated form is the one emission observes.
  if dop in {dopSub, dopMul} and boxedFloats:
    return false
  if not dynIntLaneKindOk(ka.kindToTypeId) or
      not dynIntLaneKindOk(kb.kindToTypeId):
    return false
  if ka in {skInt, skBool} and kb in {skInt, skBool}:
    if not haveEnc:
      return true
    # Encoded form must not admit genuine float bits: a proven
    # kind over a float-capable mask (charCodeAt-style results)
    # would otherwise claim skInt for a float-lane outcome.
    if efRawFloat notin encA and efRawFloat notin encB:
      return true
    return false
  if dop == dopAdd or not haveEnc:
    return false
  # Mask refinement (sub/mul only): numeric-only operand masks
  # keep the int lane exact (the guarded probe resolves or
  # falls back; raw float forms are excluded here, so no float
  # bits can be trusted as ints on the fast path).
  let numForms = {efRawInt, efRawFloat, efTaggedInt, efTaggedFloat}
  efRawFloat notin encA and efRawFloat notin encB and
    encA.len > 0 and encB.len > 0 and
    (encA - numForms).len == 0 and (encB - numForms).len == 0

proc transferKinds(oc: Opcode, cached: CachedOps, pc: int,
    st: var seq[int], callTarget: Proc = nil,
    inlineRk: SlotKind = skUnknown,
    encSt: seq[EncodedMask] = @[], boxedFloats: bool = false) =
  ## One instruction's effect on register kinds.
  template dst(): int = cached.regDst(pc)
  template srcK(r: int): SlotKind = kindAt(st, r)
  case oc
  of opcRLoadTrue, opcRLoadFalse:
    st.setKind(dst(), skBool)
  of opcRLoadI:
    st.setKind(dst(), skInt)
  of opcRLoadF:
    st.setKind(dst(), skFloat)
  of opcRLoadNil, opcRLoadS, opcRLoadProc, opcRLoadJNil,
     opcRConstrArray, opcRConstrObj, opcRCreateCoro, opcRConcatStr:
    st.setKind(dst(), skRef)
  of opcRLoadG, opcRLoadPointer, opcRGetF, opcRGetI, opcRGetJ,
     opcRGetDyn, opcRCatchValue, opcRCoroResume:
    st.setKind(dst(), skUnknown)
  of opcRMove:
    st.setKind(dst(), srcK(cached.regA(pc)))
  of opcRInc, opcRDec, opcRNegI, opcRAddI, opcRSubI, opcRMultI,
     opcRDivI, opcRModI:
    st.setKind(dst(), skInt)
  of opcRAddF, opcRSubF, opcRMultF, opcRDivF, opcRNegF:
    st.setKind(dst(), skFloat)
  of opcRInvB, opcREqB, opcREqI, opcRLessI, opcRGreaterI, opcREqF,
     opcRLessF, opcRGreaterF, opcREqS:
    st.setKind(dst(), skBool)
  of opcRDynOp:
    let dop = DynOpId(cached.arg2[pc].int)
    if dop in {dopAdd, dopSub, dopMul}:
      # Operand-refined result kind (`dynArithRefined`): the
      # post-kind is skInt iff emission takes the int lane and
      # stores a raw-int result there. Without refinement,
      # back-edge meets degrade loop-carried int accumulators
      # to unknown and every lap goes generic-bridge. The
      # predicate is shared with the encoded-state mirror so
      # kind, lane, and mask cannot diverge (a float-lane
      # result in an skInt slot is read back as a huge int by
      # kind-trusting consumers).
      let ka = srcK(cached.regA(pc))
      let kb = srcK(cached.regB(pc))
      let refined = dynArithRefined(dop, ka, kb,
        encodedAt(encSt, cached.regA(pc)),
        encodedAt(encSt, cached.regB(pc)),
        boxedFloats, encSt.len > 0)
      if refined:
        st.setKind(dst(), skInt)
      elif dop == dopAdd:
        st.setKind(dst(), skUnknown)
      else:
        st.setKind(dst(), dynOpResultKind(dop))
    else:
      st.setKind(dst(), dynOpResultKind(dop))
  of opcRPatOp:
    st.setKind(dst(), patOpResultKind(PatOpId(cached.arg2[pc].int),
                                     srcK(cached.regA(pc))))
  of opcRSetDyn:
    st.setKind(dst(), skUnknown)
  of opcRCallD:
    if callTarget != nil and callTarget.hasResult:
      var rk = resultKindOf(callTarget)
      if callTarget.kind == pkForeign:
        let intrRk = regIntrinsicFor(callTarget.name)
        if intrRk.fn != nil and regIntrinsicArity(intrRk.fn) > 0:
          rk = intrRk.resKind
      if inlineRk != skUnknown:
        # Inlined leaf with a proven raw numeric result: the slot
        # carries raw bits, not the tagged convention.
        rk = inlineRk
      st.setKind(dst(), rk)
  # Core ops with no register write (StoreG/Set* only read their
  # dst slot): degrading it to Unknown here would poison
  # loop-carried slots at back-edge merges.
  of opcRStoreG, opcRSetF, opcRSetI, opcRSetJ, opcRJump, opcRJumpBack,
     opcRJumpIfTrue, opcRJumpIfFalse, opcRReturnVal, opcRReturnVoid,
     opcRHalt, opcRNoop, opcRTryBegin, opcRTryEnd, opcRThrow:
    discard
  else:
    # Host-defined (admitted) opcode: result kind unknown. The
    # packing convention puts dst in `arg1` low bits (see
    # `register/vm.nim`); guard the range via setKind's len growth.
    if dst() >= 0 and dst() < 0xFFFF:
      st.setKind(dst(), skUnknown)

proc transferEncodedKinds*(oc: Opcode, cached: CachedOps, pc: int,
    kindSt: seq[int], encSt: var seq[EncodedMask],
    callTarget: Proc = nil, inlineRk: SlotKind = skUnknown,
    boxedFloats: bool = false) =
  ## Shadow encoded-state transfer for one register instruction.
  ## `kindSt` is the pre-instruction abstract kind state used by
  ## `transferKinds`; this proc does not mutate it. Masks include
  ## slow-path encodings for the current compile attempt: float
  ## producers are raw-only in a plain compile and gain the tagged
  ## float form in a boxed retry, where `shouldBox` may box them.
  ## A proven-raw mask is meant to be a sound subset, not a guess
  ## from the value kind alone.
  template floatArithMask(): EncodedMask =
    (if boxedFloats: {efRawFloat, efTaggedFloat} else: {efRawFloat})
  template dst(): int = cached.regDst(pc)
  template srcEnc(r: int): EncodedMask = encodedAt(encSt, r)
  template srcK(r: int): SlotKind = kindAt(kindSt, r)
  case oc
  of opcRLoadTrue, opcRLoadFalse:
    encSt.setEncoded(dst(), {efRawBool})
  of opcRLoadI:
    encSt.setEncoded(dst(), {efRawInt})
  of opcRLoadF:
    encSt.setEncoded(dst(), floatArithMask())
  of opcRLoadNil, opcRLoadJNil, opcRLoadS, opcRLoadProc, opcRLoadPointer,
     opcRConstrArray, opcRConstrObj, opcRConcatStr:
    encSt.setEncoded(dst(), {efTaggedRef})
  of opcRLoadG, opcRGetF, opcRGetI, opcRGetJ:
    # Pack-by-value producers (`jitPackSlotValue` on slow paths,
    # raw ints on fast paths, tagged forms for everything else):
    # never raw float/bool bits. Forwarded LoadG sources hold
    # tagged encodings by the skRef-kind restriction at StoreG.
    encSt.setEncoded(dst(), {efRawInt, efTaggedInt, efTaggedFloat,
      efTaggedBool, efTaggedRef})
  of opcRGetDyn:
    var gm = {efRawInt, efTaggedInt, efTaggedFloat,
      efTaggedBool, efTaggedRef}
    when defined(amd64):
      if not boxedFloats and
          efTaggedRef in srcEnc(cached.regA(pc)) and
          srcK(cached.arg2[pc].int) != skRef:
        # Plain-attempt general-array lane: float elements ride
        # raw bits into the destination slot (boxed attempts keep
        # floats tagged, so the lane is disabled there).
        gm.incl(efRawFloat)
    # Pre-instruction receiver/key masks: refinements below must
    # not read the just-written destination mask when the
    # destination slot aliases the receiver or key slot (the
    # element value overwrites the slot either way).
    let recvPreEnc = srcEnc(cached.regA(pc))
    let keyPreEnc = srcEnc(cached.arg2[pc].int)
    encSt.setEncoded(dst(), gm)
    when defined(amd64):
      # amd64 GetDyn resolves unknown-kind float keys inline:
      # integral conversions store raw ints back to the key
      # slot, failures box it tagged. Raw float bits no longer
      # reach downstream consumers from this key slot.
      let keySlot = cached.arg2[pc].int
      if keySlot != dst() and srcK(keySlot) == skUnknown:
        var km = keyPreEnc
        km.excl(efRawFloat)
        km.incl(efTaggedFloat)
        encSt.setEncoded(keySlot, km)
      # A float-risky receiver is converted in place at emission
      # (jitBoxReturnSlot): genuine float bits become tagged
      # floats, tagged and raw-int forms pass through.
      let recvSlot = cached.regA(pc)
      if recvSlot != dst() and not boxedFloats and
          srcK(recvSlot) == skUnknown and
          efRawFloat in recvPreEnc and recvPreEnc != {efRawFloat}:
        var rm = recvPreEnc
        rm.excl(efRawFloat)
        rm.incl(efTaggedFloat)
        encSt.setEncoded(recvSlot, rm)
  of opcRCatchValue, opcRCoroResume:
    encSt.setEncoded(dst(), encAll)
  of opcRMove:
    encSt.setEncoded(dst(), srcEnc(cached.regA(pc)))
  of opcRInc, opcRDec, opcRNegI, opcRAddI, opcRSubI, opcRMultI,
     opcRDivI, opcRModI:
    encSt.setEncoded(dst(), {efRawInt})
  of opcRAddF, opcRSubF, opcRMultF, opcRDivF, opcRNegF:
    let aPreF = srcEnc(cached.regA(pc))
    let bPreF: EncodedMask = if oc == opcRNegF: {}
      else: srcEnc(cached.regB(pc))
    encSt.setEncoded(dst(), floatArithMask())
    if not boxedFloats:
      # Operand normalization mirror (emission normFloatOperand):
      # skFloat operands admitting raw-int forms become raw
      # float bits in place before the typed lane reads them.
      for (opSlot, opPre) in [(cached.regA(pc), aPreF),
          (cached.regB(pc), bPreF)]:
        if opSlot != dst() and srcK(opSlot) == skFloat and
            efRawInt in opPre:
          encSt.setEncoded(opSlot, {efRawFloat})
  of opcRInvB, opcREqB, opcREqI, opcRLessI, opcRGreaterI, opcREqF,
     opcRLessF, opcRGreaterF:
    encSt.setEncoded(dst(), {efRawBool})
  of opcREqS:
    encSt.setEncoded(dst(), {efRawBool, efTaggedBool})
  of opcRDynOp:
    let dynOpId = cached.arg2[pc].int32
    let dop = DynOpId(dynOpId)
    let dynIsBin = dynOpId < dopNeg.int32
    let ka = srcK(cached.regA(pc))
    var kb = skInt
    if dynIsBin: kb = srcK(cached.regB(pc))
    var mask: EncodedMask
    # Result masks follow `dynBinaryOp`/`dynUnaryOp` result types and
    # `jitDynOpSlow` packing: arithmetic always yields a float value
    # (raw bits, or tagged float when a boxed retry boxes the slot),
    # comparisons always yield a bool (raw 0/1), bitwise/shift ops
    # always yield an int (raw), and add yields int (raw), float
    # (tagged), or string (tagged) by runtime operand types.
    var addMask = {efRawInt, efTaggedFloat, efTaggedRef}
    if dynIsBin and efTaggedRef notin srcEnc(cached.regA(pc)) and
        efTaggedRef notin srcEnc(cached.regB(pc)):
      # Neither operand can be a string, so the concat result form
      # is unreachable; int (raw) and float (tagged) remain.
      addMask = {efRawInt, efTaggedFloat}
    if dynIsBin and dop == dopAdd and
        ((ka == skRef and kb == skInt) or
         (kb == skRef and ka == skInt)):
      mask = addMask
    elif dynIsBin and dop == dopAdd and (ka == skRef or kb == skRef):
      mask = addMask
    elif dynIsBin and dop == dopAdd and ka == skFloat and kb == skFloat:
      # Float-add lane boxes its raw result back to tagged float.
      mask = addMask
    elif dynIsBin and dynIntLaneEligible(dynOpId, ka, kb,
        srcEnc(cached.regA(pc)), srcEnc(cached.regB(pc)),
        boxedFloats):
      if dop in {dopEq, dopNe}:
        mask = {efRawBool}
      elif dop == dopMod:
        mask = {efRawInt, efRawFloat}
        if boxedFloats: mask.incl(efTaggedFloat)
      elif dop == dopAdd:
        mask = addMask
      elif dop in {dopSub, dopMul}:
        # Overflow/probe fallbacks return raw float bits
        # (jitDynOpSlow packs sub/mul results as bits) or tagged
        # floats on the generic path. When the refined post-kind
        # (transferKinds) is not skInt the lane stores float bits
        # on the fast path too, so raw ints never appear; when it
        # refines to skInt the fast path stores raw ints and only
        # the overflow fallback adds the float forms. The refined
        # predicate is shared with transferKinds
        # (`dynArithRefined`), not the dst pre-kind (unknown at
        # loop-header meets).
        let refinedM = dynArithRefined(dop, ka, kb,
          srcEnc(cached.regA(pc)), srcEnc(cached.regB(pc)),
          boxedFloats)
        if refinedM:
          mask = {efRawInt, efRawFloat, efTaggedFloat}
        else:
          mask = {efRawFloat, efTaggedFloat}
      else:
        mask = {efRawInt}
    elif dop in {dopSub, dopMul, dopDiv, dopLt, dopGt, dopMod}:
      if dop in {dopLt, dopGt}:
        mask = {efRawBool}
      else:
        mask = floatArithMask()
    else:
      case dop
      of dopSub, dopMul, dopDiv, dopMod, dopPow, dopNeg, dopPos:
        mask = floatArithMask()
      of dopEq, dopNe, dopLt, dopLe, dopGt, dopGe, dopNot:
        mask = {efRawBool}
      of dopAdd:
        mask = addMask
      of dopBitAnd, dopBitOr, dopBitXor, dopShl, dopShr, dopUshr,
         dopBitNot:
        mask = {efRawInt}
      of dopTypeof:
        mask = {efTaggedRef}
      else:
        mask = encAll
    # Operand normalization mirror: emission converts float-risky
    # unknown-kind operands in place only in the guarded int lane
    # and the generic bridge branch (direct float-lane singletons
    # excluded), so their masks lose raw float here only when one
    # of those branches would be taken. Branch predicates mirror
    # the emission chain; captured pre-instruction for aliasing.
    let aPreD = srcEnc(cached.regA(pc))
    let bPreD = if dynIsBin: srcEnc(cached.regB(pc)) else: {}
    encSt.setEncoded(dst(), mask)
    if not boxedFloats:
      let b1D = dynIsBin and dop == dopAdd and
        ((ka == skRef and kb == skInt) or
         (kb == skRef and ka == skInt))
      let b2D = dynIsBin and dop == dopAdd and
        (ka == skRef or kb == skRef)
      let b3D = dynIsBin and dop == dopAdd and
        ka == skFloat and kb == skFloat
      let b4D = dynIsBin and dop in {dopEq, dopNe, dopMod} and
        (efRawFloat in aPreD or efRawFloat in bPreD)
      let provFloatA = ka == skFloat or
        (aPreD.len > 0 and (aPreD - {efRawFloat, efTaggedFloat}).len == 0)
      let provFloatB = kb == skFloat or
        (bPreD.len > 0 and (bPreD - {efRawFloat, efTaggedFloat}).len == 0)
      let numericD = {efRawInt, efRawBool, efRawFloat, efTaggedInt,
        efTaggedFloat, efTaggedBool}
      let b5D = dynIsBin and dop == dopAdd and
        (provFloatA or provFloatB) and
        (aPreD - numericD).len == 0 and (bPreD - numericD).len == 0
      let b6D = dynIsBin and dynIntLaneEligible(dynOpId, ka, kb,
        aPreD, bPreD, boxedFloats)
      let intDirDD = aPreD.len > 0 and bPreD.len > 0 and
        (aPreD - {efRawInt, efRawBool}).len == 0 and
        (bPreD - {efRawInt, efRawBool}).len == 0
      let b7D = dynOpId in {dopSub.int32, dopMul.int32, dopDiv.int32,
        dopLt.int32, dopGt.int32, dopMod.int32, dopLe.int32,
        dopGe.int32}
      let convBranchD = (b6D and not intDirDD and
          not b1D and not b2D and not b3D and not b4D and not b5D) or
        (not b1D and not b2D and not b3D and not b4D and not b5D and
         not b6D and not b7D)
      if convBranchD:
        for (opSlot, opPre) in [(cached.regA(pc), aPreD),
            (cached.regB(pc), bPreD)]:
          if dynIsBin or opSlot == cached.regA(pc):
            if opSlot != dst() and srcK(opSlot) == skUnknown and
                efRawFloat in opPre and opPre != {efRawFloat} and
                opSlot < kindSt.len and kindSt[opSlot] != kBottom:
              var om = opPre
              om.excl(efRawFloat)
              om.incl(efTaggedFloat)
              encSt.setEncoded(opSlot, om)
  of opcRPatOp:
    let pop = PatOpId(cached.arg2[pc].int)
    var mask: EncodedMask
    if pop in {popRootObj, popRootArr}:
      # `jitPatOpSlow` repacks the operand by value.
      mask = {efRawInt, efTaggedFloat, efTaggedBool, efTaggedRef}
    elif pop in {popIsArray, popDeleteProp}:
      mask = {efRawBool, efRawInt, efTaggedFloat, efTaggedRef}
    else:
      mask = {efRawInt, efTaggedFloat, efTaggedBool, efTaggedRef}
    encSt.setEncoded(dst(), mask)
  of opcRSetDyn:
    let recvPreS = srcEnc(cached.regA(pc))
    let valPreS = srcEnc(cached.arg2[pc].int)
    let keyPreS = srcEnc(cached.regB(pc))
    encSt.setEncoded(dst(), encAll)
    when defined(amd64):
      # amd64 SetDyn resolves float keys inline (runtime check,
      # any static kind) and stores the converted int (or a
      # tagged float on failure) back to the key slot.
      let keySlot = cached.regB(pc)
      if keySlot != dst():
        var km = keyPreS
        km.excl(efRawFloat)
        km.incl(efTaggedFloat)
        encSt.setEncoded(keySlot, km)
    if not boxedFloats:
      # Operand normalization mirror (emission convertRisky):
      # receiver and value slots lose raw float bits here.
      for (opSlot, opPre) in [(cached.regA(pc), recvPreS),
          (cached.arg2[pc].int, valPreS)]:
        if opSlot != dst() and srcK(opSlot) == skUnknown and
            efRawFloat in opPre and opPre != {efRawFloat} and
            opSlot < kindSt.len and kindSt[opSlot] != kBottom:
          var om = opPre
          om.excl(efRawFloat)
          om.incl(efTaggedFloat)
          encSt.setEncoded(opSlot, om)
  of opcRCallD:
    let argcTC = (cached.arg3[pc] and 0xFF).int
    var argPreC: seq[EncodedMask] = @[]
    for ai in 0 ..< argcTC:
      argPreC.add(srcEnc(cached.regA(pc) + ai))
    if callTarget != nil and callTarget.hasResult:
      var mask: EncodedMask
      if inlineRk != skUnknown:
        case inlineRk
        of skInt: mask = {efRawInt}
        of skBool: mask = {efRawBool}
        of skFloat: mask = floatArithMask()
        else: mask = encAll
      else:
        var rk = resultKindOf(callTarget)
        var isIntrinsic = false
        var intrFn: pointer = nil
        if callTarget.kind == pkForeign:
          let intrRk = regIntrinsicFor(callTarget.name)
          if intrRk.fn != nil and regIntrinsicArity(intrRk.fn) > 0:
            rk = intrRk.resKind
            isIntrinsic = true
            intrFn = intrRk.fn
        if isIntrinsic:
          if intrFn == cast[pointer](jitStrCharCodeAt):
            # Raw ord in range, NaN bits out of range, tagged nil
            # on nil receiver (see regIntrinsicFor).
            mask = {efRawInt, efRawFloat, efTaggedRef}
          else:
            case rk
            of skFloat: mask = floatArithMask()
            of skBool: mask = {efRawBool}
            of skInt: mask = {efRawInt, efRawFloat, efTaggedRef}
            else: mask = encAll
        else:
          case rk
          of skBool: mask = {efRawBool}
          of skRef:
            mask = {efTaggedInt, efTaggedFloat, efTaggedBool, efTaggedRef}
          of skFloat:
            mask = {efRawFloat, efRawInt, efRawBool, efTaggedRef}
          of skInt:
            mask = {efRawInt, efRawBool, efRawFloat, efTaggedRef}
          else: mask = encAll
      encSt.setEncoded(dst(), mask)
    if not boxedFloats:
      # Argument normalization mirror (emission normFloatOperand
      # at intrinsic/generic call sites).
      for ai in 0 ..< argcTC:
        let aSlotC = cached.regA(pc) + ai
        if aSlotC != dst() and srcK(aSlotC) == skFloat and
            efRawInt in argPreC[ai]:
          encSt.setEncoded(aSlotC, {efRawFloat})
  of opcRStoreG, opcRSetF, opcRSetI, opcRSetJ, opcRJump, opcRJumpBack,
     opcRJumpIfTrue, opcRJumpIfFalse, opcRReturnVal, opcRReturnVoid,
     opcRHalt, opcRNoop, opcRTryBegin, opcRTryEnd, opcRThrow:
    discard
  else:
    if dst() >= 0 and dst() < 0xFFFF:
      encSt.setEncoded(dst(), encAll)

proc encodedFromParamKind*(t: int32): EncodedMask =
  ## Possible entry encodings for a declared parameter kind, following
  ## `nativeParamSlot` for declared procs. Undeclared or `any` params
  ## keep primitive ints raw and box other primitives.
  case t
  of tyInt.int32: {efRawInt, efTaggedFloat, efTaggedRef}
  of tyBool.int32: {efRawInt, efRawBool, efTaggedFloat, efTaggedRef}
  of tyFloat.int32: {efRawFloat, efTaggedBool, efTaggedRef}
  else: {efRawInt, efTaggedFloat, efTaggedBool, efTaggedRef}

proc convertElidable*(enc: EncodedMask, have: SlotKind,
    want: int32): bool =
  ## jitConvertSlot elision proof: every encoding the argument slot
  ## may hold already matches the declared param packing
  ## bit-for-bit (`nativeParamSlot` conventions), so conversion
  ## would be an identity. Numeric raw forms only: tagged forms
  ## would need unroot/re-root even when the value is unchanged.
  if enc.len == 0: return false
  case want
  of tyInt.int32: have == skInt and (enc - {efRawInt}).len == 0
  of tyBool.int32: have == skBool and (enc - {efRawBool}).len == 0
  of tyFloat.int32: have == skFloat and (enc - {efRawFloat}).len == 0
  of tyAny.int32: have == skInt and (enc - {efRawInt}).len == 0
  else: false

proc directCallEligible*(tp: Proc, argc: int): bool =
  ## Direct compiled-to-compiled call eligibility: native proc
  ## already compiled (native entry published), arity matches.
  tp != nil and tp.kind == pkNative and tp.jitForeign != nil and
    tp.chunk != nil and argc == tp.paramCount and tp.jitMaxLocal > 0

proc intPreferable*(enc: EncodedMask, want: int32): bool =
  ## Argument encodings are numeric-only (int/float, raw or
  ## tagged), so an integral value packs as a raw int under a
  ## tyAny want via jitConvertSlotIntPrefer instead of rooting
  ## as a tagged float.
  want == tyAny.int32 and enc.len > 0 and
    (enc - {efRawInt, efRawFloat, efTaggedInt, efTaggedFloat}).len == 0

proc encodedFromSampleKind*(t: int32,
    boxedFloats: bool = true): EncodedMask =
  ## Entry encodings for one sampled fragment slot type, following the
  ## fragment closure packing for the current attempt. Plain attempts
  ## pack floats raw; boxed attempts may pack either form.
  case t
  of tyInt.int32: {efRawInt}
  of tyBool.int32: {efRawBool}
  of tyFloat.int32:
    if boxedFloats: {efRawFloat, efTaggedFloat} else: {efRawFloat}
  else: {efTaggedRef}

proc encodedFromHoistedKind*(t: int32,
    boxedFloats: bool = true): EncodedMask =
  ## Entry encodings for a hoisted fragment global slot by sampled
  ## global type id, following the fragment closure packing.
  ## Boxed attempts always pack hoisted floats tagged.
  case t
  of tyInt.int32: {efRawInt}
  of tyBool.int32: {efRawBool}
  of tyFloat.int32:
    if boxedFloats: {efTaggedFloat} else: {efRawFloat}
  else: {efTaggedRef}

proc resolveCallDirect(vm: Vm, theProc: Proc,
    cached: CachedOps, pc: int): Proc =
  ## Callee `Proc` for a direct call, mirroring the register VM's
  ## `opcRCallD` resolution (own chunk, then imported modules).
  let procId = cached.arg2[pc].int
  let file = theProc.chunk.strings[(cached.arg3[pc] shr 16).uint16]
  if procId == theProc.procId and file == theProc.chunk.file:
    return theProc
  var owner: Script = nil
  if file in vm.importedModules:
    owner = vm.importedModules[file]
  if owner == nil:
    for _, s in vm.importedModules:
      if procId >= 0 and procId < s.procs.len and
         s.procs[procId].chunk != nil and
         s.procs[procId].chunk.file == file:
        owner = s
        break
  if owner != nil and procId >= 0 and procId < owner.procs.len:
    return owner.procs[procId]
  nil

proc publishRegisterCode(theProc: Proc, codeBuf: ExecutableBuffer,
    frameLocals: int, vm: Vm, isMain: bool,
    boxedFloats = false): ForeignProc =
  ## Publish a finished buffer and build the interpreter-facing
  ## closure. Same ABI and result conventions as the stack frontend's
  ## publisher; the frame width comes from the register file size
  ## instead of a local-slot scan.
  let fnPtr = codeBuf.mem
  jitTrackCodeBuf(fnPtr, codeBuf.length)
  jitTrackNimBuf(codeBuf)
  theProc.jitMaxLocal = max(frameLocals, theProc.paramCount)
  atomicStoreN(addr theProc.jitCodePtr, fnPtr, AtomicRelease)
  if theProc.procId >= 0:
    jitFnTable[theProc.procId] = fnPtr
    jitProcTable[theProc.procId] = cast[pointer](theProc)
    jitParamCount[theProc.procId] = theProc.paramCount
  let theProcPtr = cast[pointer](theProc)
  let vmPtr = cast[pointer](vm)
  result = proc (args: StackView, argc: int): Value {.closure.} =
    let tp = cast[Proc](theProcPtr)
    let localFn = atomicLoadN(addr tp.jitCodePtr, AtomicAcquire)
    if localFn == nil:
      return Value(typeId: tyNil)
    let localMaxLocal = tp.jitMaxLocal
    let pkinds = getProcParamKinds(tp)
    const jitSmallFrame = 8
    let needLocals = max(localMaxLocal, 1)
    type JitFn = proc (flatArgs: ptr int64, argc: int): int64 {.cdecl.}
    var resultI: int64
    if needLocals <= jitSmallFrame:
      var smallBuf: array[jitSmallFrame, int64]
      let hasDeclared = pkinds.len > 0
      for i in 0 ..< min(argc, localMaxLocal):
        let pk = if i < pkinds.len: pkinds[i] else: tyAny.int32
        smallBuf[i] = nativeParamSlot(args[i], pk, hasDeclared)
      resultI = cast[JitFn](localFn)(addr smallBuf[0], argc)
      if methodBailFlag:
        methodBailFlag = false
        var gargs = newSeq[Value](argc)
        for gq in 0 ..< argc: gargs[gq] = args[gq]
        return interpretProcChunk(tp, gargs)
      for i in 0 ..< min(argc, localMaxLocal):
        if boxedFloats:
          let (bv, bok) = jitTryUnroot(smallBuf[i])
          if bok: args[i] = bv
          elif args[i].typeId == tyInt: args[i].intVal = smallBuf[i]
        elif args[i].typeId == tyInt:
          args[i].intVal = smallBuf[i]
    else:
      var flatLocals = newSeq[int64](needLocals)
      let hasDeclaredBig = pkinds.len > 0
      for i in 0 ..< min(argc, localMaxLocal):
        let pk = if i < pkinds.len: pkinds[i] else: tyAny.int32
        flatLocals[i] = nativeParamSlot(args[i], pk, hasDeclaredBig)
      resultI = cast[JitFn](localFn)(addr flatLocals[0], argc)
      if methodBailFlag:
        methodBailFlag = false
        var gargs = newSeq[Value](argc)
        for gq in 0 ..< argc: gargs[gq] = args[gq]
        return interpretProcChunk(tp, gargs)
      for i in 0 ..< min(argc, localMaxLocal):
        if boxedFloats:
          let (bv, bok) = jitTryUnroot(flatLocals[i])
          if bok: args[i] = bv
          elif args[i].typeId == tyInt: args[i].intVal = flatLocals[i]
        elif args[i].typeId == tyInt:
          args[i].intVal = flatLocals[i]
    if isMain:
      let vx = cast[Vm](vmPtr)
      if vx.jit.getOutput != nil:
        return vx.jit.getOutput(vmPtr)
    if tp.jitReturnString or tp.jitReturnRef:
      result = jitUnrootValue(resultI)
    elif tp.jitReturnBool:
      result = Value(typeId: tyBool, boolVal: resultI != 0)
    elif tp.jitReturnFloat:
      result = initValue(cast[float64](resultI))
    else:
      let (rv, rok) = jitTryUnroot(resultI)
      result = if rok: rv else: initValue(resultI)

const inlineLeafRegOps* = {opcRNoop, opcRLoadTrue, opcRLoadFalse,
  opcRLoadNil, opcRLoadJNil, opcRLoadPointer, opcRLoadProc, opcRLoadI,
  opcRLoadF, opcRLoadS, opcRLoadG, opcRMove, opcRStoreG, opcRInc, opcRDec,
  opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI, opcRNegI,
  opcRAddF, opcRSubF, opcRMultF, opcRDivF, opcRNegF, opcRInvB,
  opcREqB, opcREqI, opcRLessI, opcRGreaterI, opcREqF, opcRLessF,
  opcRGreaterF, opcREqS, opcRConcatStr, opcRGetF, opcRSetF, opcRGetI,
  opcRSetI, opcRGetDyn, opcRSetDyn, opcRDynOp, opcRPatOp}
  ## Register opcodes allowed inside an inlined leaf body (mirrors the
  ## stack frontend's inline set): pure value computation, no calls,
  ## jumps, constructors, or JSON access.

proc analyzeLeaf(cc: CachedOps, seed: seq[SlotKind],
    callTps: seq[Proc] = @[]): seq[seq[int]]

proc inlineShapeEligible(vm: Vm, tp: Proc, theProc: Proc):
    tuple[ok: bool, cached: CachedOps, endPc: int] =
  ## Whether `tp`'s body shape can inline at a call site in
  ## `theProc`: a small native leaf (<= 32 body ops) ending in a
  ## single return, with no calls or control flow. `endPc` is the
  ## index just past the final return (trailing noops excluded
  ## from the count). Tagged-return (`skRef`) leaves additionally
  ## need a seeded result-kind proof at the call site before the
  ## inline arm may emit (see `inlineSeededResultKind`); shape
  ## alone does not license the raw result.
  if tp == nil or tp == theProc or tp.kind != pkNative or
     tp.chunk == nil:
    return (false, nil, 0)
  let cc = vm.getCachedOps(tp.chunk)
  if cc == nil: return (false, nil, 0)
  # Truncate at the first return (codegen appends an epilogue
  # return after it, dead for inline purposes — same as stack).
  var firstRet = -1
  for pc in 0 ..< cc.opcodes.len:
    if cc.opcodes[pc] in {opcRReturnVal, opcRReturnVoid}:
      firstRet = pc
      break
  if firstRet < 0 or firstRet > 32: return (false, nil, 0)
  for pc in 0 ..< firstRet:
    if cc.opcodes[pc] notin inlineLeafRegOps:
      if cc.opcodes[pc] == opcRCallD:
        # Intrinsic host calls (e.g. Math.floor inside a predicate
        # leaf) inline through the intrinsic emission arm.
        let tp2 = resolveCallDirect(vm, tp, cc, pc)
        if tp2 != nil and tp2.kind == pkForeign and tp2.hasResult and
            regIntrinsicArity(regIntrinsicFor(tp2.name).fn) > 0 and
            (cc.arg3[pc] and 0xFF).int ==
              regIntrinsicArity(regIntrinsicFor(tp2.name).fn):
          continue
      return (false, nil, 0)
  (true, cc, firstRet + 1)

proc analyzeLeaf(cc: CachedOps, seed: seq[SlotKind],
    callTps: seq[Proc]): seq[seq[int]] =
  ## Linear kind states for an inlined leaf body, seeded from the
  ## call-site argument kinds (leaf bodies are straight-line).
  result = newSeq[seq[int]](cc.opcodes.len)
  var st = newSeq[int](cc.frameSize)
  for i in 0 ..< cc.frameSize: st[i] = kBottom
  for i in 0 ..< min(seed.len, cc.frameSize):
    st[i] = seed[i].ord
  for pc in 0 ..< cc.opcodes.len:
    var snap = newSeq[int](st.len)
    for i in 0 ..< st.len: snap[i] = st[i]
    result[pc] = snap
    transferKinds(cc.opcodes[pc], cc, pc, st,
      if pc < callTps.len: callTps[pc] else: nil)

proc inlineResultKind(vm: Vm, tp: Proc, theProc: Proc): SlotKind =
  ## Proven raw result kind for an inlinable leaf whose declared
  ## convention is tagged (`skRef`): analyze the leaf body with
  ## unknown seeds, so a numeric result kind found here holds for
  ## every call site and downstream consumers may read the slot
  ## raw. `skFloat` is excluded (boxed-float mode would still
  ## expect the tagged form); `skUnknown` = keep the convention.
  result = skUnknown
  if tp == nil or not tp.hasResult or resultKindOf(tp) != skRef:
    return
  let (ok, cc, inlEnd) = inlineShapeEligible(vm, tp, theProc)
  if not ok:
    return
  var leafCallTps = newSeq[Proc](cc.opcodes.len)
  for lpc in 0 ..< inlEnd:
    if cc.opcodes[lpc] == opcRCallD:
      leafCallTps[lpc] = resolveCallDirect(vm, tp, cc, lpc)
  let st0 = analyzeLeaf(cc, @[], leafCallTps)
  let lk = kindAt(st0[inlEnd - 1], cc.regDst(inlEnd - 1))
  if lk in {skInt, skBool}:
    result = lk

proc inlineProvenEligible(vm: Vm, tp: Proc, theProc: Proc): bool =
  ## Conservative inline predicate for structural decisions that
  ## must not depend on a per-call-site seed proof (fragment
  ## global hoisting): shape eligible, and for tagged-return
  ## leaves the seed-independent result kind is not unknown.
  let (ok, cc, inlEnd) = inlineShapeEligible(vm, tp, theProc)
  if not ok: return false
  if resultKindOf(tp) == skRef:
    let st0 = analyzeLeaf(cc, @[], @[])
    if kindAt(st0[inlEnd - 1], cc.regDst(inlEnd - 1)) == skUnknown:
      return false
  true

proc callArgKinds(st: seq[int], argBase: int, argc: int): seq[SlotKind] =
  result = @[]
  for i in 0 ..< argc:
    result.add(kindAt(st, argBase + i))

proc inlineSeededResultKind*(vm: Vm, tp: Proc, theProc: Proc,
    seed: seq[SlotKind]): SlotKind =
  ## Raw result kind proven for one call site from the caller's
  ## argument kinds: analyze the leaf body seeded with `seed`.
  ## Only tagged-return (`skRef`) leaves use this (other callees
  ## already publish their declared raw convention). A proven
  ## float result rides raw bits and the caller destination takes
  ## the float kind; return and bridge consumers box or decode by
  ## that kind, exactly as for a float-declared callee.
  result = skUnknown
  if tp == nil or not tp.hasResult or resultKindOf(tp) != skRef:
    return
  let (ok, cc, inlEnd) = inlineShapeEligible(vm, tp, theProc)
  if not ok:
    return
  var leafCallTps = newSeq[Proc](cc.opcodes.len)
  for lpc in 0 ..< inlEnd:
    if cc.opcodes[lpc] == opcRCallD:
      leafCallTps[lpc] = resolveCallDirect(vm, tp, cc, lpc)
  let st = analyzeLeaf(cc, seed, leafCallTps)
  let lk = kindAt(st[inlEnd - 1], cc.regDst(inlEnd - 1))
  if lk in {skInt, skBool, skFloat}:
    result = lk

proc computeFloatRisky(cached: CachedOps, lo, hi: int,
    callTps: seq[Proc], frameSize: int, seedRisky: seq[bool]): seq[bool] =
  ## Slots in lo..hi that may hold raw float bits at runtime
  ## (float-lane/dynop-arith producers write raw bits; bridges
  ## reinterpret raw slots by baked kind, reading `tyAny` raws as
  ## ints). dopAdd excluded: its results travel raw-int or tagged,
  ## never as raw float bits.
  result = newSeq[bool](frameSize)
  for i in 0 ..< min(seedRisky.len, frameSize):
    result[i] = seedRisky[i]
  for opc2 in lo ..< min(hi + 1, cached.opcodes.len):
    var riskyDst = -1
    case cached.opcodes[opc2]
    of opcRLoadF, opcRNegF, opcRAddF, opcRSubF, opcRMultF, opcRDivF:
      riskyDst = cached.regDst(opc2)
    of opcRDynOp:
      if DynOpId(cached.arg2[opc2].int) in {dopSub, dopMul,
          dopDiv, dopMod, dopPow, dopNeg, dopPos}:
        riskyDst = cached.regDst(opc2)
    of opcRCallD:
      if opc2 < callTps.len and callTps[opc2] != nil and
          callTps[opc2].hasResult and
          (resultKindOf(callTps[opc2]) == skFloat or
           (callTps[opc2].kind == pkForeign and
            regIntrinsicFor(callTps[opc2].name).fn ==
              cast[pointer](jitStrCharCodeAt))):
        # charCodeAt results may carry NaN bits (out of range)
        # under an unknown kind: risky like float producers.
        riskyDst = cached.regDst(opc2)
    of opcRGetDyn:
      # The plain-attempt general-array lane loads float elements
      # as raw bits into the destination slot.
      riskyDst = cached.regDst(opc2)
    else: discard
    if riskyDst >= 0 and riskyDst < frameSize:
      result[riskyDst] = true
  # Risk propagates through moves (loop-carried slots fed by mov
  # chains from float producers): iterate to a fixpoint over the
  # range so back-edge cycles settle.
  var changed = true
  var passes = 0
  while changed and passes < hi - lo + 2:
    changed = false
    inc passes
    for opc2 in lo ..< min(hi + 1, cached.opcodes.len):
      if cached.opcodes[opc2] == opcRMove:
        let d = cached.regDst(opc2)
        let s = cached.regA(opc2)
        if d >= 0 and d < frameSize and s >= 0 and s < frameSize and
            result[s] and not result[d]:
          result[d] = true
          changed = true

proc computeBoxSlots(cached: CachedOps, lo, hi: int,
    inStates: seq[seq[int]], risky: seq[bool]): seq[bool] =
  ## Slots whose float results must travel tagged in a boxed
  ## compile: float-risky slots some pc reads with an unknown or
  ## ref baked kind. Float-baked consumers decode either
  ## representation (resolve-first), and meet-sound kinds keep
  ## precisely-kinded reads on single-representation paths, so
  ## only unknown/ref reads can misread raw float bits. Moves
  ## copy representation verbatim, so a seeded dst pulls its
  ## sources into the set (fixpoint over the range).
  var size = 0
  for pc in lo ..< min(hi + 1, inStates.len):
    size = max(size, inStates[pc].len)
  result = newSeq[bool](size)
  for s in 0 ..< size:
    if s >= risky.len or not risky[s]: continue
    for pc in lo ..< min(hi + 1, inStates.len):
      if s < inStates[pc].len and
          inStates[pc][s] in {skUnknown.ord, skRef.ord}:
        result[s] = true
        break
  var changed = true
  var passes = 0
  while changed and passes < hi - lo + 2:
    changed = false
    inc passes
    for pc in lo ..< min(hi + 1, cached.opcodes.len):
      if cached.opcodes[pc] == opcRMove:
        let d = cached.regDst(pc)
        let s = cached.regA(pc)
        if d >= 0 and d < size and s >= 0 and s < size and
            result[d] and not result[s]:
          result[s] = true
          changed = true

proc regLapBodyMayRoot(vm: Vm, cached: CachedOps, lo, hi: int,
    states: seq[seq[int]], callTps: seq[Proc], theProc: Proc,
    chunkX: Chunk, hoistedG: Table[string, int]): bool =
  ## Whether loop body pcs lo..hi can root ring temporaries worth
  ## releasing per lap, mirroring the stack frontend's
  ## lapBodyMayRoot/lapCallInfoMethod classification for calls:
  ## lane/intrinsic foreign calls (Math.floor inside an inlined
  ## isEven) and inlinable numeric leaves do not root payloads, so
  ## numeric-only loops (collatz) skip compaction and its per-lap
  ## bridge calls. The container/string/dynop triggers below stay
  ## conservative: register guarded lanes root tagged results on
  ## guard misses at rates the stack lanes do not, and loops over
  ## tagged receivers (sieve, mat_mul) wrap onto live slots
  ## without per-lap compaction.
  ## Gating errors only affect retention/cost, never correctness:
  ## compaction itself is exact for any loop it runs in. The one
  ## correctness-adjacent case is strCharCodeAt, classified rooting
  ## below mirroring the stack gate: its tagged receiver slot must
  ## stay valid across ring wraps.
  proc numKind(pc, slot: int): bool =
    slot >= 0 and pc < states.len and slot < states[pc].len and
      SlotKind(states[pc][slot]) in {skInt, skBool, skFloat}
  for pc in lo .. hi:
    case cached.opcodes[pc]
    of opcRCallD:
      var tp: Proc = nil
      if pc < callTps.len: tp = callTps[pc]
      if tp == nil:
        tp = resolveCallDirect(vm, theProc, cached, pc)
      if tp != nil and tp.kind == pkForeign:
        let intr = regIntrinsicFor(tp.name)
        if intr.fn == cast[pointer](jitStrCharCodeAt):
          return true
        let iArity = regIntrinsicArity(intr.fn)
        let aCnt = (cached.arg3[pc] and 0xFF).int
        if intr.fn != nil and iArity > 0 and aCnt == iArity and
            tp.paramCount == iArity:
          continue
        return true
      if tp != nil:
        let (okI, ccI, inlEndI) = inlineShapeEligible(vm, tp, theProc)
        if okI:
          var seeds: seq[SlotKind]
          let aBase = cached.regA(pc)
          let aCnt = (cached.arg3[pc] and 0xFF).int
          for ai in 0 ..< aCnt:
            seeds.add(kindAt(states[pc], aBase + ai))
          let sub = analyzeLeaf(ccI, seeds)
          if resultKindOf(tp) == skRef and
              kindAt(sub[inlEndI - 1],
                ccI.regDst(inlEndI - 1)) == skUnknown:
            # Seeded proof missing: emission keeps the generic
            # bridge for this call, which may root temporaries.
            return true
          if regLapBodyMayRoot(vm, ccI, 0, ccI.opcodes.len - 1, sub,
              @[], tp, tp.chunk, hoistedG):
            return true
          continue
      return true
    of opcRGetDyn, opcRSetDyn, opcRGetI, opcRSetI, opcRGetF, opcRSetF,
       opcRGetJ, opcRSetJ, opcREqS, opcRConcatStr, opcRPatOp,
       opcRConstrArray, opcRConstrObj,
       opcRLoadJNil, opcRLoadPointer, opcRLoadProc:
      # LoadS/LoadNil stay non-triggering like the stack gate's
      # PushS/PushNil: a string constant load alone roots only the
      # immortal chunk string, and loops that build strings with
      # it trigger via the add/concat cases below.
      return true
    of opcRLoadG:
      # Hoisted globals load from a scratch slot and root nothing.
      if chunkX == nil or
          chunkX.strings[cached.arg2[pc].int.uint16] notin hoistedG:
        return true
    of opcRDynOp:
      let opId = DynOpId(cached.arg2[pc].int)
      # Only string-producing dynops root ring temporaries on their
      # common paths (string-add lane results, typeof strings);
      # arithmetic/comparison/bitwise lanes and their slow bridges
      # pack raw numerics/bools without rooting.
      if opId == dopTypeof:
        return true
      if opId == dopAdd:
        let bothNum = numKind(pc, cached.regA(pc)) and
          numKind(pc, cached.regB(pc))
        if not bothNum: return true
    else: discard
  false

proc computeLapSites(vm: Vm, cached: CachedOps, lo, hi: int,
    states: seq[seq[int]], callTps: seq[Proc], theProc: Proc,
    chunkX: Chunk, hoistedG: Table[string, int]):
    tuple[sites: Table[int, int32], backs: Table[int, int32]] =
  ## Lap-compaction sites for back-edges in lo..hi whose body may
  ## root ring temporaries. Self-calling procs skip (their ring use
  ## is checkpoint-bounded; lap marks would corrupt ancestors).
  result = (initTable[int, int32](), initTable[int, int32]())
  if theProc != nil:
    for pc in lo .. hi:
      if cached.opcodes[pc] == opcRCallD and pc < callTps.len and
          callTps[pc] == theProc:
        return
  for pc in lo .. hi:
    let oc = cached.opcodes[pc]
    if oc notin {opcRJumpBack, opcRJump}: continue
    let tgt = cached.jumpTargets[pc]
    if tgt < lo or tgt >= pc: continue
    if oc == opcRJump and tgt notin result.sites and
        not regLapBodyMayRoot(vm, cached, tgt, pc, states, callTps,
          theProc, chunkX, hoistedG):
      continue
    if oc == opcRJumpBack and
        not regLapBodyMayRoot(vm, cached, tgt, pc, states, callTps,
          theProc, chunkX, hoistedG):
      continue
    if tgt notin result.sites:
      result.sites[tgt] = jitAllocLapSite()
    result.backs[pc] = result.sites[tgt]

proc fragLiveIn(cached: CachedOps, frameSize: int): seq[seq[bool]]
proc selectPins(cached: CachedOps, loPc, hiPc: int, frameSize: int,
    liveIn: seq[seq[bool]],
    hoistedAccess: Table[int, seq[int]] = initTable[int, seq[int]]()):
    Table[int, int]

proc lapSlotIndices(cached: CachedOps, inStates: seq[seq[int]],
    callTps: seq[Proc], loPc, hiPc, frameSize: int,
    hoistedG: Table[string, int] = initTable[string, int]()): seq[int32] =
  ## Frame slots the indexed lap compaction must collect for the
  ## loop [loPc, hiPc]: slots whose value can be observed outside
  ## the lap's own straight-line flow: live at the loop boundary
  ## (liveIn at the header or at any exit successor), or read
  ## anywhere in the range. Dead temps packed into the window may
  ## hold stale-but-valid roots; re-rooting them every lap is pure
  ## waste, and their entries die with the segment harmlessly
  ## because nothing reads the slot again. Hoisted-global slots
  ## sit above the kind-analysis frame and are always collected.
  ## Kinds play no part: a slot proven `skInt` by the kind
  ## analysis can still hold a tagged float at runtime (dynop
  ## slow paths root tagged results), so liveness alone decides.
  var readInLoop = newSeq[bool](frameSize)
  for pc in loPc .. hiPc:
    if pc < 0 or pc >= cached.opcodes.len: continue
    for u in fragUsesDefs(cached.opcodes[pc], cached, pc).uses:
      if u >= 0 and u < frameSize: readInLoop[u] = true
  # Boundary liveness: liveIn at the header plus liveIn at every
  # exit successor of the range.
  let liveIn = fragLiveIn(cached, frameSize)
  var boundary = newSeq[bool](frameSize)
  let n = cached.opcodes.len
  proc addLive(tt: int) =
    if tt >= 0 and tt < n and tt < liveIn.len:
      for i in 0 ..< min(frameSize, liveIn[tt].len):
        if liveIn[tt][i]: boundary[i] = true
  addLive(loPc)
  for pc in loPc .. hiPc:
    if pc < 0 or pc >= n: continue
    let oc = cached.opcodes[pc]
    case oc
    of opcRJump, opcRJumpBack:
      let t = cached.jumpTargets[pc]
      if t < loPc or t > hiPc: addLive(t)
    of opcRJumpIfTrue, opcRJumpIfFalse:
      let t = cached.jumpTargets[pc]
      if t < loPc or t > hiPc: addLive(t)
      if pc + 1 < loPc or pc + 1 > hiPc: addLive(pc + 1)
    of opcRReturnVal, opcRReturnVoid, opcRHalt:
      discard
    else:
      if pc + 1 < loPc or pc + 1 > hiPc: addLive(pc + 1)
  for slot in hoistedG.values:
    if slot >= 0 and slot < frameSize:
      boundary[slot] = true
  for slot in 0 ..< frameSize:
    if boundary[slot] or readInLoop[slot]:
      result.add(slot.int32)

macro defineEmitRanges(def: untyped): untyped =
  ## Emit the emitter proc below twice: `emitRange` as written
  ## (whole-proc anchor jitEmit) and `emitRangeTrace`, a
  ## renamed copy with the anchor swapped to
  ## jitTrace (fragment compilation). The copy is
  ## made by round-tripping the parser AST through repr/
  ## parseExpr, so identifiers re-resolve as plain source in the
  ## new proc (host emit branches keep working in both). The
  ## trace instantiation is called with theProc=nil plus the
  ## fragment's frag/exitLblFor tables.
  let whole = if def.kind == nnkStmtList: def[0] else: def
  var traced = parseExpr(repr(def))
  proc walk(n: NimNode) =
    for i in 0 ..< n.len:
      let c = n[i]
      if c.kind == nnkStrLit and c.strVal == "jitEmit":
        n[i] = newLit("jitTrace")
      elif c.kind == nnkIdent and c.strVal == "emitRange":
        n[i] = ident("emitRangeTrace")
      elif c.len > 0:
        walk(c)
  walk(traced)
  result = newStmtList(whole, traced)

defineEmitRanges:
  proc emitRange(vm: Vm, jit: var RegJit, theProc: Proc, isMain: bool,
      cached: CachedOps, chunk: Chunk, ownerScript: Script,
      frag: ptr LoopFragment, exitLblFor: Table[int, int],
      inStates: seq[seq[int]],
      callTps: seq[Proc], labelFor: Table[int, int],
      frameSize: int, inlineBase: int, emitOffset: int, laneTag: string,
      selfHoles: var seq[int], skipReturnAt: var int,
      pcLo: int, pcHi: int, seedRisky: seq[bool] = @[],
      lapSites: Table[int, int32] = initTable[int, int32](),
      lapBackEdges: Table[int, int32] = initTable[int, int32](),
      boxedFloats: bool = false, boxSlots: seq[bool] = @[],
      hoistedG: Table[string, int] = initTable[string, int](),
      encInStates: seq[seq[EncodedMask]] = @[],
      headConversions: Table[int, seq[tuple[slot: int32,
        tag: int32]]] = initTable[int, seq[tuple[slot: int32,
        tag: int32]]](),
      intConversions: Table[int, seq[tuple[slot: int32,
        mask: int32]]] = initTable[int, seq[tuple[slot: int32,
        mask: int32]]](),
      pinOf: Table[int, int] = initTable[int, int](),
      fragDirect: Table[int, tuple[items: int,
        len: int]] = initTable[int, tuple[items: int, len: int]](),
      fragDeopt: Table[int, int] = initTable[int, int](),
      irmIn: IrModule = IrModule()) =
    ## Emit native code for pcs pcLo..<pcHi of `cached`. Slot indexes
    ## are remapped by `emitOffset` (0 for the compiled proc body,
    ## the inline scratch base for inlined leaf bodies). Emission
    ## is slot-direct via `emit_register`: operands live in frame
    ## slots, results store back to slots, and bridge calls
    ## marshal slot values into argument registers. There is no
    ## operand stack and no register cache to flush; the
    ## `flushCache` template below is a no-op kept so branch code
    ## reads uniformly.
    template kindOf(pc: int, slot: int): SlotKind =
      kindAt(inStates[pc], slot)
    proc encOf(pc: int, slot: int): EncodedMask =
      if pc < encInStates.len: encodedAt(encInStates[pc], slot)
      else: encAll
    proc laneDirect(m: EncodedMask): tuple[direct: bool, enc: int32] =
      ## `emitDynFloatLane` floatDirect proof for one operand mask:
      ## singleton raw float (bits move) or raw int/bool only
      ## (convert). Anything tagged or mixed stays guarded.
      if m == {efRawFloat}: (true, 1'i32)
      elif m.len > 0 and (m - {efRawInt, efRawBool}).len == 0:
        (true, 0'i32)
      else: (false, 0'i32)
    template requireKinds(pc: int, slot: int, allowed: set[SlotKind]) =
      if kindOf(pc, slot) notin allowed:
        raise newException(RegBail, "kind " & $kindOf(pc, slot) &
          " slot " & $slot & " pc " & $pc &
          " op " & $cached.opcodes[pc])
    proc labelOf(t: int): int =
      labelFor.getOrDefault(t, -1)
    # LoadG/StoreG forwarding cache: gid -> slot currently holding
    # the global's value encoding. Cleared at labels and calls,
    # invalidated when the holding slot is overwritten; a hit
    # turns a LoadG bridge round-trip into a plain slot move.
    var gFwd = initTable[int, int]()
    var prevPc = -1
    # Slots that may hold raw float bits (float-lane/dynop-arith
    # producers): bridges bake operand kinds and reinterpret raw
    # slots by kind (`tyAny` raws read as ints), so an unknown-kind
    # risky slot at a bridge site must bail to the interpreter
    # rather than misread float bits as a huge int. Guarded lanes
    # resolve by tag/exponent and stay sound.
    var floatRisky = computeFloatRisky(cached, pcLo, pcHi - 1, callTps,
      frameSize, seedRisky)
    let effBox = if boxSlots.len > 0: boxSlots
      elif boxedFloats: computeBoxSlots(cached, pcLo, pcHi - 1, inStates,
        floatRisky)
      else: newSeq[bool](0)
    template shouldBox(r: int): bool =
      boxedFloats and r >= 0 and r < effBox.len and effBox[r]
    proc floatRiskyAt(pc: int, slot: int): bool =
      # Reached pcs only: dead epilogue returns sit past an analysis
      # sink (kind kBottom) and never execute. In boxed retries
      # float slots travel tagged, so the hazard this guards
      # cannot arise and the check is disabled. The per-pc encoded
      # mask decides: a risky slot whose mask at this pc excludes
      # raw float bits decodes correctly under tyAny packing on
      # every encoding it can actually hold here.
      not boxedFloats and pc < inStates.len and slot >= 0 and
        slot < inStates[pc].len and inStates[pc][slot] != kBottom and
        kindOf(pc, slot) == skUnknown and
        slot < floatRisky.len and floatRisky[slot] and
        efRawFloat in encOf(pc, slot)
    template guardFloat(pc: int, slot: int) =
      if floatRiskyAt(pc, slot):
        raise newException(FloatRiskBail,
          "float-risk bridge slot " & $slot & " pc " & $pc)
    proc canConvertRisky(pc: int, slot: int): bool =
      not boxedFloats and pc < inStates.len and slot >= 0 and
        slot < inStates[pc].len and inStates[pc][slot] != kBottom and
        kindOf(pc, slot) == skUnknown and
        efRawFloat in encOf(pc, slot) and
        not laneDirect(encOf(pc, slot)).direct
    template convertRisky(pc: int, slot: int, bail: bool) =
      # In-place operand normalization instead of bailing: a
      # float-risky unknown-kind operand that is not already a
      # direct float-lane singleton converts through
      # jitBoxReturnSlot (tagged pass-through, genuine float bits
      # rooted tagged, raw ints unchanged), so downstream bridges
      # decode it by tag. Mirrored by encoded-transfer refinements
      # at the same pcs. With `bail`, unconverted risky operands
      # keep the old guardFloat bail (direct-singleton receivers
      # at container bridges); without it, branch-local guards
      # downstream still apply.
      var convDone = false
      if canConvertRisky(pc, slot):
        var mbC = 0'i32
        for f in encOf(pc, slot):
          mbC = mbC or (1'i32 shl f.ord)
        nregCallSlotImm(jit.a, cast[pointer](jitBoxReturnSlot),
          slot + emitOffset, mbC)
        if emitOffset == 0 and slot in pinOf:
          nregPinLoadSlot(jit.a, slot, pinOf[slot])
        var staleC: seq[int] = @[]
        for k, v in gFwd.pairs:
          if v == slot: staleC.add(k)
        for k in staleC: gFwd.del(k)
        convDone = true
      if bail and not convDone:
        guardFloat(pc, slot)
    template normFloatOperand(pc: int, slot: int) =
      # Kind/mask disagreement normalization for kind-trusting
      # float consumers: a skFloat slot whose mask admits raw-int
      # forms (register int-lane sub/mul results) is converted in
      # place to raw float bits (box first so genuine float bits
      # root tagged before the number conversion re-reads them).
      if not boxedFloats and kindOf(pc, slot) == skFloat and
          efRawInt in encOf(pc, slot):
        when defined(features.vancode.jitLog):
          stderr.writeLine "[jit-register] normfloat pc=", pc,
            " slot=", slot, " proc=",
            (if theProc != nil: theProc.name else: "<fragment>")
        var mbN = 0'i32
        for f in encOf(pc, slot):
          mbN = mbN or (1'i32 shl f.ord)
        nregCallSlotImm(jit.a, cast[pointer](jitSlotToFloatBitsNorm),
          slot + emitOffset, mbN)
        if emitOffset == 0 and slot in pinOf:
          nregPinLoadSlot(jit.a, slot, pinOf[slot])
    # Pinned slots (whole-proc x64 only): dual-write keeps memory
    # authoritative for every non-pin reader (bridges, compaction,
    # exits); pin-aware loads/stores keep the register current.
    let pinCountE = pinOf.len
    proc loadSlot(a: var Assembler, slot: int) =
      if emitOffset == 0 and slot in pinOf:
        nregLoadPin(a, slot, pinOf[slot])
      else:
        nregLoad(a, slot)
    proc storeSlot(a: var Assembler, slot: int) =
      nregStore(a, slot)
      if emitOffset == 0 and slot in pinOf:
        nregPinFromRax(a, pinOf[slot])
    # Dead constant-load elimination: bridge-emitting loads
    # (LoadS/LoadNil/...) whose destination is overwritten before
    # any read on every path (the Math.floor name string in an
    # inlined isEven leaf, copied aside and never read) skip their
    # bridge entirely. Liveness over the emitted range; range
    # exits are all-live except returns, and try regions disable
    # the analysis (handler edges are not in jumpTargets).
    var deadLoad = newSeq[bool](cached.opcodes.len)
    var liveOutL: seq[seq[bool]]
    block:
      let nAll = cached.opcodes.len
      var hasTry = false
      for q in pcLo ..< pcHi:
        if cached.opcodes[q] in {opcRTryBegin, opcRThrow}:
          hasTry = true
          break
      if not hasTry and pcHi - pcLo > 1:
        let fsL = frameSize
        var liveInL = newSeq[seq[bool]](nAll)
        liveOutL = newSeq[seq[bool]](nAll)
        for q in pcLo ..< pcHi:
          liveInL[q] = newSeq[bool](fsL)
          liveOutL[q] = newSeq[bool](fsL)
        proc succsL(q: int, outs: var seq[int]) =
          case cached.opcodes[q]
          of opcRJump, opcRJumpBack:
            outs.add(cached.jumpTargets[q])
          of opcRReturnVal, opcRReturnVoid, opcRHalt:
            discard
          of opcRJumpIfTrue, opcRJumpIfFalse:
            outs.add(cached.jumpTargets[q])
            if q + 1 < nAll: outs.add(q + 1)
          else:
            if q + 1 < nAll: outs.add(q + 1)
        var changedL = true
        var guardL = 0
        while changedL and guardL < 10000:
          changedL = false
          inc guardL
          for q in countdown(pcHi - 1, pcLo):
            var newOut = newSeq[bool](fsL)
            var succL: seq[int] = @[]
            succsL(q, succL)
            for s in succL:
              if s >= pcLo and s < pcHi:
                for i in 0 ..< fsL:
                  if liveInL[s][i]: newOut[i] = true
              elif s >= 0 and s < nAll and
                  cached.opcodes[s] in {opcRReturnVal, opcRHalt}:
                # Range-boundary return (inline leaf result): the
                # caller reads the return slot after emitRange.
                let rd = cached.regDst(s)
                if rd >= 0 and rd < fsL: newOut[rd] = true
              elif s >= 0 and s < nAll and
                  cached.opcodes[s] notin {opcRReturnVoid}:
                for i in 0 ..< fsL: newOut[i] = true
            var newIn = newOut
            let (usesL, defsL) = fragUsesDefs(cached.opcodes[q],
              cached, q)
            for d in defsL:
              if d >= 0 and d < fsL: newIn[d] = false
            # A Move whose destination is dead does not use its
            # source (its emission is skipped too), so constant
            # loads feeding only dead copies die with it.
            let moveDstL = cached.regDst(q)
            let deadMoveL = cached.opcodes[q] == opcRMove and
              moveDstL >= 0 and moveDstL < fsL and
              not newOut[moveDstL]
            for u in usesL:
              if u >= 0 and u < fsL:
                if deadMoveL and u == cached.regA(q): continue
                newIn[u] = true
            if newIn != liveInL[q] or newOut != liveOutL[q]:
              liveInL[q] = newIn
              liveOutL[q] = newOut
              changedL = true
        for q in pcLo ..< pcHi:
          if cached.opcodes[q] in {opcRLoadS, opcRLoadNil,
              opcRLoadJNil, opcRLoadPointer, opcRLoadProc,
              opcRMove}:
            let d = cached.regDst(q)
            if d >= 0 and d < fsL and not liveOutL[q][d]:
              deadLoad[q] = true
    var irmE = block:
      if irmIn.instrs.len > 0:
        irmIn
      elif emitOffset == 0 and pcHi - pcLo <= 2048 and frameSize <= 512:
        let cand = recordIr(cached, pcLo, pcHi, frameSize)
        if verifyIr(cand).len == 0: cand else: IrModule()
      else:
        IrModule()
    when defined(features.vancode.jitLog):
      if irmE.instrs.len > 0:
        stderr.writeLine "[ir] replay instrs=", irmE.instrs.len
    if irmE.instrs.len > 0:
      var labelPcs: seq[int] = @[]
      for k in labelFor.keys:
        labelPcs.add(k)
      discard markDeadPure(irmE, liveOutL, labelPcs)
      discard foldConsts(irmE)
      let fwdHits = forwardLoads(irmE, labelPcs, encInStates)
      when defined(features.vancode.jitLog):
        stderr.writeLine "[ir] replay fwdHits=", fwdHits
    var defIdxByVal = initTable[int, int]()
    if irmE.instrs.len > 0:
      for iiE, insE in irmE.instrs:
        for vvE in insE.defVals:
          if vvE >= 0:
            defIdxByVal[vvE] = iiE
    template flushCache() =
      discard
    template emitBody() =
      let laneTag = laneTag & "_" & $rep
      pc = if irmE.instrs.len > 0: irmE.instrs[pcIter - pcLo].pc else: pcIter
      let oc = cached.opcodes[pc]
      template boxDstFloat(r: int) =
        ## Box one slot's raw float bits to the tagged convention in
        ## place (boxed compiles only; tagged input passes through
        ## jitBoxSlot unchanged, so this is idempotent).
        if shouldBox(r):
          nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
            r + emitOffset, tyFloat.int32)
          if emitOffset == 0 and r in pinOf:
            nregPinLoadSlot(jit.a, r, pinOf[r])
      if irmE.instrs.len > 0:
        let insE = irmE.instrs[pcIter - pcLo]
        if insE.dead:
          if emitOffset == 0 and pc in intConversions:
            # Back-edge int-canonical conversion: runs right after the
            # defining Move, before any consumer reads the slot.
            for (slotC, maskC) in intConversions[pc]:
              flushCache()
              if slotC.int in gFwd:
                gFwd.del(slotC.int)
              nregCallSlotImm(jit.a, cast[pointer](jitSlotFloatToInt),
                slotC.int, maskC)
          if emitOffset == 0 and pinOf.len > 0:
            # Universal dual-write coherence: reload a pinned slot's
            # register from memory after any defining pc. Covers
            # lane-internal stores and in-place conversions above;
            # memory stays authoritative for every non-pin reader.
            let dP = cached.regDst(pc)
            var defP = false
            case oc
            of opcRStoreG, opcRSetF, opcRSetI, opcRSetJ, opcRJump,
               opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse,
               opcRReturnVal, opcRReturnVoid, opcRHalt, opcRNoop,
               opcRTryBegin, opcRTryEnd, opcRThrow:
              discard
            of opcRCallD:
              defP = callTps[pc] != nil and callTps[pc].hasResult
            else:
              defP = dP >= 0 and dP < frameSize
            if defP and dP in pinOf:
              nregPinLoadSlot(jit.a, dP, pinOf[dP])
          prevPc = pc
          inc pcIter
          continue
        if insE.hasFold and pc notin labelFor:
          nregConst(jit.a, insE.defSlots[0] + emitOffset, insE.foldVal)
          if emitOffset == 0 and pc in intConversions:
            # Back-edge int-canonical conversion: runs right after the
            # defining Move, before any consumer reads the slot.
            for (slotC, maskC) in intConversions[pc]:
              flushCache()
              if slotC.int in gFwd:
                gFwd.del(slotC.int)
              nregCallSlotImm(jit.a, cast[pointer](jitSlotFloatToInt),
                slotC.int, maskC)
          if emitOffset == 0 and pinOf.len > 0:
            # Universal dual-write coherence: reload a pinned slot's
            # register from memory after any defining pc. Covers
            # lane-internal stores and in-place conversions above;
            # memory stays authoritative for every non-pin reader.
            let dP = cached.regDst(pc)
            var defP = false
            case oc
            of opcRStoreG, opcRSetF, opcRSetI, opcRSetJ, opcRJump,
               opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse,
               opcRReturnVal, opcRReturnVoid, opcRHalt, opcRNoop,
               opcRTryBegin, opcRTryEnd, opcRThrow:
              discard
            of opcRCallD:
              defP = callTps[pc] != nil and callTps[pc].hasResult
            else:
              defP = dP >= 0 and dP < frameSize
            if defP and dP in pinOf:
              nregPinLoadSlot(jit.a, dP, pinOf[dP])
          prevPc = pc
          inc pcIter
          continue
      if prevPc >= 0:
        let poc = cached.opcodes[prevPc]
        if poc == opcRCallD:
          gFwd.clear
        elif poc notin {opcRLoadG, opcRStoreG}:
          let pd = cached.regDst(prevPc)
          var stale: seq[int] = @[]
          for k, v in gFwd.pairs:
            if v == pd: stale.add(k)
          for k in stale: gFwd.del(k)
      if emitOffset == 0 and pc in labelFor:
        flushCache()
        gFwd.clear
        if (rep == 0 or pc != pcLo) and pc in headConversions:
          # Preheader entry conversion: runs on the fallthrough
          # path only (back-edges jump straight to the label).
          for (slotC, tagC) in headConversions[pc]:
            nregCallSlotImm(jit.a, cast[pointer](jitDynToFloatBits),
              slotC.int, tagC)
            if emitOffset == 0 and slotC.int in pinOf:
              nregPinLoadSlot(jit.a, slotC.int, pinOf[slotC.int])
        if (rep == 0 or pc != pcLo) and irmE.instrs.len > 0 and pc in irmE.licmAt:
          # LICM preheader: hoisted loads execute once on the
          # fallthrough edge (back-edges jump straight to the label).
          for li in irmE.licmAt[pc]:
            let lins = irmE.instrs[li]
            let lpc = lins.pc
            if lins.recvPc >= 0:
              flushCache()
              let gnameR = chunk.strings[cached.arg2[lins.recvPc].uint16]
              if gnameR in hoistedG:
                loadSlot(jit.a, hoistedG[gnameR])
              else:
                nregCallPtr(jit.a, cast[pointer](jitBridgePushG),
                  cast[int64](jitImmortalStr(gnameR)))
              storeSlot(jit.a, cached.regA(lpc) + emitOffset)
            case lins.op
            of opcRLoadG:
              flushCache()
              if chunk.strings[cached.arg2[lpc].uint16] in hoistedG:
                loadSlot(jit.a,
                  hoistedG[chunk.strings[cached.arg2[lpc].uint16]])
              else:
                nregCallPtr(jit.a, cast[pointer](jitBridgePushG),
                  cast[int64](jitImmortalStr(
                    chunk.strings[cached.arg2[lpc].uint16])))
              storeSlot(jit.a, lins.licmFrom + emitOffset)
            of opcRGetF:
              nregCallSlot2Imm(jit.a, cast[pointer](jitGetFieldSlow),
                cached.regA(lpc) + emitOffset, lins.arg2.int32,
                kindOf(lpc, cached.regA(lpc)).kindToTypeId)
              storeSlot(jit.a, lins.licmFrom + emitOffset)
            of opcRGetI:
              if lins.keyPc >= 0:
                flushCache()
                let gnameK = chunk.strings[cached.arg2[lins.keyPc].uint16]
                if gnameK in hoistedG:
                  loadSlot(jit.a, hoistedG[gnameK])
                else:
                  nregCallPtr(jit.a, cast[pointer](jitBridgePushG),
                    cast[int64](jitImmortalStr(gnameK)))
                storeSlot(jit.a, cached.arg2[lpc].int + emitOffset)
              nregBridge2(jit.a, cast[pointer](jitGetItemSlow),
                cached.regA(lpc) + emitOffset,
                cached.arg2[lpc].int + emitOffset,
                kindOf(lpc, cached.regA(lpc)).kindToTypeId or
                (kindOf(lpc, cached.arg2[lpc].int).kindToTypeId shl 8))
              storeSlot(jit.a, lins.licmFrom + emitOffset)
            of opcRGetDyn:
              flushCache()
              nregCallPtr(jit.a, cast[pointer](jitBridgePushStr),
                cast[int64](jitImmortalStr(
                  chunk.strings[cached.arg2[lins.keyPc].uint16])))
              storeSlot(jit.a, lins.keySlot + emitOffset)
              nregBridge2(jit.a, cast[pointer](jitGetDynSlow),
                cached.regA(lpc) + emitOffset,
                cached.arg2[lpc].int + emitOffset,
                kindOf(lpc, cached.regA(lpc)).kindToTypeId or
                (kindOf(lpc, cached.arg2[lpc].int).kindToTypeId shl 8))
              storeSlot(jit.a, lins.licmFrom + emitOffset)
            else:
              discard
        if (rep == 0 or pc != pcLo) and irmE.instrs.len > 0 and
           pc in irmE.ptrAt:
          # Pointer-bump init: runs once on the loop entry edge
          # (back-edges jump straight to the label below, and
          # unrolled fallthrough past rep 0 must not re-init).
          for (recvS, idxS, ptrS, baseS, endS, recvP, idxP) in
             irmE.ptrAt[pc]:
            if recvP >= 0:
              flushCache()
              let gnameP = chunk.strings[cached.arg2[recvP].uint16]
              if gnameP in hoistedG:
                loadSlot(jit.a, hoistedG[gnameP])
              else:
                nregCallPtr(jit.a, cast[pointer](jitBridgePushG),
                  cast[int64](jitImmortalStr(gnameP)))
              storeSlot(jit.a, recvS + emitOffset)
            if idxP >= 0:
              flushCache()
              let gnameI = chunk.strings[cached.arg2[idxP].uint16]
              if gnameI in hoistedG:
                loadSlot(jit.a, hoistedG[gnameI])
              else:
                nregCallPtr(jit.a, cast[pointer](jitBridgePushG),
                  cast[int64](jitImmortalStr(gnameI)))
              storeSlot(jit.a, idxS + emitOffset)
            nregPtrInit(jit.a, recvS + emitOffset, idxS + emitOffset,
              ptrS + emitOffset, baseS + emitOffset,
              endS + emitOffset)
        if rep == 0 or pc != pcLo:
          nregLabel(jit.a, labelFor[pc])
        if pc in lapSites:
          nregRingLapMark(jit.a, cast[pointer](jitRingMarkLap), lapSites[pc])
      extendableCase "jitEmit":
        case oc
        of opcRNoop:
          discard
        of opcRLoadTrue:
          flushCache()
          nregConst(jit.a, cached.regDst(pc) + emitOffset, 1'i64)
        of opcRLoadFalse:
          flushCache()
          nregConst(jit.a, cached.regDst(pc) + emitOffset, 0'i64)
        of opcRLoadNil:
          if not deadLoad[pc]:
            flushCache()
            nregCall0(jit.a, cast[pointer](jitNilTag))
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRLoadJNil:
          if not deadLoad[pc]:
            flushCache()
            nregCallPtr(jit.a, cast[pointer](jitBridgeJNil), 0'i64)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRLoadPointer:
          if not deadLoad[pc]:
            flushCache()
            nregCallPtr(jit.a, cast[pointer](jitBridgeNilPointer), 0'i64)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRLoadProc:
          if not deadLoad[pc]:
            flushCache()
            nregCallPtrImm(jit.a, cast[pointer](jitPushProcSlow),
              cast[int64](jitImmortalStr(
                chunk.strings[cached.arg2[pc].uint16])),
              cached.arg3[pc].int32)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRLoadI:
          flushCache()
          nregConst(jit.a, cached.regDst(pc) + emitOffset,
            cached.arg2[pc])
        of opcRLoadF:
          flushCache()
          nregConst(jit.a, cached.regDst(pc) + emitOffset,
            cached.arg2[pc])
          if shouldBox(cached.regDst(pc)):
            nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
              cached.regDst(pc) + emitOffset, tyFloat.int32)
        of opcRLoadS:
          if not deadLoad[pc]:
            flushCache()
            nregCallPtr(jit.a, cast[pointer](jitBridgePushStr),
              cast[int64](jitImmortalStr(
                chunk.strings[cached.arg2[pc].uint16])))
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRLoadG:
          let hgNameL = chunk.strings[cached.arg2[pc].int.uint16]
          if irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].licmFrom >= 0:
            flushCache()
            loadSlot(jit.a,
              irmE.instrs[pcIter - pcLo].licmFrom + emitOffset)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
          elif frag != nil and hgNameL in hoistedG:
            # Hoisted global: the scratch slot carries the loop
            # value (entry pack / exit writeback in the closure).
            # Keyed by name: inlined leaf bodies resolve gids in
            # their own chunk's string table.
            flushCache()
            loadSlot(jit.a, hoistedG[hgNameL])
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
            var staleH: seq[int] = @[]
            for k, v in gFwd.pairs:
              if v == cached.regDst(pc): staleH.add(k)
            for k in staleH: gFwd.del(k)
          else:
            let gidL = cached.arg2[pc].int
            let dstL = cached.regDst(pc)
            if gidL in gFwd:
              # Forwarded: the holding slot's encoding already
              # resolves to the global's current value.
              let fwdSlot = gFwd[gidL]
              if fwdSlot != dstL:
                flushCache()
                loadSlot(jit.a, fwdSlot + emitOffset)
                storeSlot(jit.a, dstL + emitOffset)
            else:
              flushCache()
              nregCallPtr(jit.a, cast[pointer](jitBridgePushG),
                cast[int64](jitImmortalStr(
                  chunk.strings[gidL.uint16])))
              storeSlot(jit.a, dstL + emitOffset)
            var staleL: seq[int] = @[]
            for k, v in gFwd.pairs:
              if v == dstL: staleL.add(k)
            for k in staleL: gFwd.del(k)
            gFwd[gidL] = dstL
        of opcRMove:
          let dstM = cached.regDst(pc)
          let srcM = cached.regA(pc)
          if dstM != srcM and not deadLoad[pc]:
            flushCache()
            loadSlot(jit.a, srcM + emitOffset)
            storeSlot(jit.a, dstM + emitOffset)
        of opcRStoreG:
          let hgNameS = chunk.strings[cached.arg2[pc].int.uint16]
          if frag != nil and hgNameS in hoistedG:
            let scratchG = hoistedG[hgNameS]
            flushCache()
            loadSlot(jit.a, cached.regDst(pc) + emitOffset)
            storeSlot(jit.a, scratchG)
          else:
            flushCache()
            nregCallPtrSlotImm(jit.a, cast[pointer](jitBridgePopG),
              cast[int64](jitImmortalStr(
                chunk.strings[cached.arg2[pc].uint16])),
              cached.regDst(pc) + emitOffset,
              kindOf(pc, cached.regDst(pc)).kindToTypeId)
            let gidS = cached.arg2[pc].int
            let dstS = cached.regDst(pc)
            if kindOf(pc, dstS) != skRef and
                efRawFloat in encOf(pc, dstS):
              # Raw float bits stored: a forwarded LoadG would copy
              # the bits (or the pre-store encoding) where a tagged
              # float encoding is expected and misread them as a
              # huge int. Invalidate this global's forwarding (and
              # any entry aliasing the value slot).
              var staleF: seq[int] = @[]
              for k, v in gFwd.pairs:
                if v == dstS or k == gidS: staleF.add(k)
              for k in staleF: gFwd.del(k)
            if kindOf(pc, dstS) == skRef:
              # Slot holds a tagged encoding (a forwarded LoadG
              # would reproduce it exactly). Raw float/int/bool
              # bits must never be forwarded: consumers would
              # misread them (float bits as a huge int).
              var staleS: seq[int] = @[]
              for k, v in gFwd.pairs:
                if v == dstS: staleS.add(k)
              for k in staleS: gFwd.del(k)
              gFwd[gidS] = dstS
        of opcRInc:
          flushCache()
          requireKinds(pc, cached.regDst(pc), {skInt})
          nregInc(jit.a, cached.regDst(pc) + emitOffset)
          if irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].ptrStep != 0:
            nregPtrBump(jit.a,
              irmE.instrs[pcIter - pcLo].ptrSlot + emitOffset,
              irmE.instrs[pcIter - pcLo].ptrStep)
        of opcRDec:
          flushCache()
          requireKinds(pc, cached.regDst(pc), {skInt})
          nregDec(jit.a, cached.regDst(pc) + emitOffset)
          if irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].ptrStep != 0:
            nregPtrBump(jit.a,
              irmE.instrs[pcIter - pcLo].ptrSlot + emitOffset,
              irmE.instrs[pcIter - pcLo].ptrStep)
        of opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI,
           opcREqB, opcREqI, opcRLessI, opcRGreaterI:
          # Unknown-kind operands ride the raw lane like the stack
          # frontend (codegen only emits int lanes for int-typed
          # expressions; globals arrive packed raw when int). A
          # precisely-known float/ref operand bails instead.
          requireKinds(pc, cached.regA(pc), {skInt, skBool, skUnknown})
          requireKinds(pc, cached.regB(pc), {skInt, skBool, skUnknown})
          let aRegI = cached.regA(pc)
          let bRegI = cached.regB(pc)
          flushCache()
          let opI = case oc
            of opcRAddI: 0'i32
            of opcRSubI: 1'i32
            of opcRMultI: 2'i32
            of opcRDivI: 3'i32
            of opcRModI: 4'i32
            of opcREqB, opcREqI: 5'i32
            of opcRLessI: 6'i32
            else: 7'i32
          let pinAI = if emitOffset == 0:
            pinOf.getOrDefault(aRegI, 0) else: 0
          let pinBI = if emitOffset == 0:
            pinOf.getOrDefault(bRegI, 0) else: 0
          nregBinInt(jit.a, opI, cached.regDst(pc) + emitOffset,
            aRegI + emitOffset, bRegI + emitOffset, pinAI, pinBI)
          if irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].ptrStep != 0:
            nregPtrBump(jit.a,
              irmE.instrs[pcIter - pcLo].ptrSlot + emitOffset,
              irmE.instrs[pcIter - pcLo].ptrStep)
        of opcRAddF, opcRSubF, opcRMultF, opcRDivF,
           opcREqF, opcRLessF, opcRGreaterF:
          requireKinds(pc, cached.regA(pc),
            {skInt, skBool, skFloat, skUnknown})
          requireKinds(pc, cached.regB(pc),
            {skInt, skBool, skFloat, skUnknown})
          let aRegF = cached.regA(pc)
          let bRegF = cached.regB(pc)
          # Guarded float lane (mirrors the stack frontend's else
          # branch): resolves tagged operands and falls back to the
          # same intrinsic bridge, but numeric operands run one
          # hardware op with no call. Op numbering matches
          # `emitDynFloatLane`: 5=add, 0=sub, 1=mul, 2=div, 6=eq,
          # 3=lt, 4=gt.
          let laneOpF = case oc
            of opcRAddF: 5'i32
            of opcRSubF: 0'i32
            of opcRMultF: 1'i32
            of opcRDivF: 2'i32
            of opcREqF: 6'i32
            of opcRLessF: 3'i32
            else: 4'i32
          let laneFnF = case oc
            of opcRAddF: cast[pointer](jitFloatAdd)
            of opcRSubF: cast[pointer](jitFloatSub)
            of opcRMultF: cast[pointer](jitFloatMul)
            of opcRDivF: cast[pointer](jitFloatDiv)
            of opcREqF: cast[pointer](jitFloatEq)
            of opcRLessF: cast[pointer](jitFloatLess)
            else: cast[pointer](jitFloatGreater)
          let kindsF = kindOf(pc, aRegF).kindToTypeId or
            (kindOf(pc, bRegF).kindToTypeId shl 8)
          let encAF = encOf(pc, aRegF)
          let encBF = encOf(pc, bRegF)
          let (dirAF, encAV) = laneDirect(encAF)
          let (dirBF, encBV) = laneDirect(encBF)
          let untagF = encodedRawOnly(encAF) and encodedRawOnly(encBF)
          let directF = dirAF and dirBF
          normFloatOperand(pc, aRegF)
          normFloatOperand(pc, bRegF)
          if directF:
            flushCache()
            nregFloatBin(jit.a, laneOpF, cached.regDst(pc) + emitOffset,
              aRegF + emitOffset, bRegF + emitOffset,
              encAV == 1, encBV == 1, pc, laneTag,
              pinOf.getOrDefault(aRegF, 0),
              pinOf.getOrDefault(bRegF, 0),
              pinOf.getOrDefault(cached.regDst(pc), 0))
          else:
            flushCache()
            nregFloatLaneGuarded(jit.a, laneFnF, laneOpF, kindsF,
              cached.regDst(pc) + emitOffset,
              aRegF + emitOffset, bRegF + emitOffset, pc, laneTag,
              untagF)
          if shouldBox(cached.regDst(pc)) and oc in {opcRAddF,
              opcRSubF, opcRMultF, opcRDivF}:
            nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
              cached.regDst(pc) + emitOffset, tyFloat.int32)
        of opcRNegI:
          requireKinds(pc, cached.regA(pc), {skInt, skBool, skUnknown})
          flushCache()
          nregNegI(jit.a, cached.regDst(pc) + emitOffset,
            cached.regA(pc) + emitOffset)
        of opcRNegF:
          guardFloat(pc, cached.regA(pc))
          normFloatOperand(pc, cached.regA(pc))
          requireKinds(pc, cached.regA(pc),
            {skInt, skBool, skFloat, skUnknown})
          let (dirNF, encNV) = laneDirect(
            encOf(pc, cached.regA(pc)))
          if dirNF:
            flushCache()
            nregNegF(jit.a, cached.regDst(pc) + emitOffset,
              cached.regA(pc) + emitOffset, encNV == 1)
            if shouldBox(cached.regDst(pc)):
              nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
                cached.regDst(pc) + emitOffset, tyFloat.int32)
          else:
            flushCache()
            nregNegFGuarded(jit.a, cast[pointer](jitFloatNeg),
              kindOf(pc, cached.regA(pc)).kindToTypeId,
              cached.regDst(pc) + emitOffset,
              cached.regA(pc) + emitOffset, pc, laneTag,
              encodedRawOnly(encOf(pc, cached.regA(pc))))
            if shouldBox(cached.regDst(pc)):
              nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
                cached.regDst(pc) + emitOffset, tyFloat.int32)
        of opcRInvB:
          requireKinds(pc, cached.regA(pc), {skInt, skBool, skUnknown})
          flushCache()
          nregInvB(jit.a, cached.regDst(pc) + emitOffset,
            cached.regA(pc) + emitOffset)
        of opcREqS:
          guardFloat(pc, cached.regA(pc))
          guardFloat(pc, cached.regB(pc))
          flushCache()
          nregBridge2(jit.a, cast[pointer](jitEqStrSlow),
            cached.regA(pc) + emitOffset, cached.regB(pc) + emitOffset,
            kindOf(pc, cached.regA(pc)).kindToTypeId or
            (kindOf(pc, cached.regB(pc)).kindToTypeId shl 8))
          storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRConcatStr:
          guardFloat(pc, cached.regA(pc))
          guardFloat(pc, cached.regB(pc))
          flushCache()
          nregBridge2(jit.a, cast[pointer](jitConcatStrSlow),
            cached.regA(pc) + emitOffset, cached.regB(pc) + emitOffset,
            kindOf(pc, cached.regA(pc)).kindToTypeId or
            (kindOf(pc, cached.regB(pc)).kindToTypeId shl 8))
          storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRGetJ:
          if irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].licmFrom >= 0:
            flushCache()
            loadSlot(jit.a,
              irmE.instrs[pcIter - pcLo].licmFrom + emitOffset)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
          elif irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].fwdFromSlot >= 0:
            flushCache()
            loadSlot(jit.a,
              irmE.instrs[pcIter - pcLo].fwdFromSlot + emitOffset)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
          else:
            guardFloat(pc, cached.regA(pc))
            guardFloat(pc, cached.arg2[pc].int)
            flushCache()
            nregBridge2(jit.a, cast[pointer](jitGetJsonSlow),
              cached.regA(pc) + emitOffset,
              cached.arg2[pc].int + emitOffset,
              kindOf(pc, cached.regA(pc)).kindToTypeId or
              (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8))
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRSetJ:
          guardFloat(pc, cached.regDst(pc))
          guardFloat(pc, cached.regA(pc))
          guardFloat(pc, cached.arg2[pc].int)
          flushCache()
          nregBridge3s(jit.a, cast[pointer](jitSetJsonSlow),
            cached.regDst(pc) + emitOffset,
            cached.regA(pc) + emitOffset,
            cached.arg2[pc].int + emitOffset,
            kindOf(pc, cached.regDst(pc)).kindToTypeId or
            (kindOf(pc, cached.regA(pc)).kindToTypeId shl 8) or
            (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 16))
        of opcRGetF:
          if irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].licmFrom >= 0:
            flushCache()
            loadSlot(jit.a,
              irmE.instrs[pcIter - pcLo].licmFrom + emitOffset)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
          elif irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].sinkField >= 0:
            flushCache()
            loadSlot(jit.a,
              irmE.instrs[pcIter - pcLo].sinkField + emitOffset)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
          elif irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].fwdFromSlot >= 0:
            flushCache()
            loadSlot(jit.a,
              irmE.instrs[pcIter - pcLo].fwdFromSlot + emitOffset)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
          else:
            guardFloat(pc, cached.regA(pc))
            flushCache()
            nregGetF(jit.a, cast[pointer](jitGetFieldSlow),
                  kindOf(pc, cached.regA(pc)).kindToTypeId,
                  cached.arg2[pc].int,
                  cached.regDst(pc) + emitOffset,
                  cached.regA(pc) + emitOffset, pc, laneTag)
        of opcRSetF:
          if irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].sinkField >= 0:
            flushCache()
            loadSlot(jit.a, cached.regA(pc) + emitOffset)
            storeSlot(jit.a,
              irmE.instrs[pcIter - pcLo].sinkField + emitOffset)
          else:
            guardFloat(pc, cached.regDst(pc))
            guardFloat(pc, cached.regA(pc))
            flushCache()
            nregSetF(jit.a, cast[pointer](jitSetFieldSlow),
                  kindOf(pc, cached.regDst(pc)).kindToTypeId or
                  (kindOf(pc, cached.regA(pc)).kindToTypeId shl 8),
                  cached.arg2[pc].int,
                  cached.regDst(pc) + emitOffset,
                  cached.regA(pc) + emitOffset, pc, laneTag)
        of opcRGetI:
          if irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].fwdFromSlot >= 0:
            flushCache()
            loadSlot(jit.a,
              irmE.instrs[pcIter - pcLo].fwdFromSlot + emitOffset)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
          elif irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].ptrSlot >= 0:
            guardFloat(pc, cached.regA(pc))
            guardFloat(pc, cached.arg2[pc].int)
            flushCache()
            nregGetPtr(jit.a, cast[pointer](jitGetItemSlow),
                  kindOf(pc, cached.regA(pc)).kindToTypeId or
                  (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8),
                  cached.regDst(pc) + emitOffset,
                  cached.regA(pc) + emitOffset,
                  cached.arg2[pc].int + emitOffset,
                  irmE.instrs[pcIter - pcLo].ptrSlot + emitOffset,
                  irmE.instrs[pcIter - pcLo].ptrBaseSlot + emitOffset,
                  irmE.instrs[pcIter - pcLo].ptrEndSlot + emitOffset,
                  irmE.instrs[pcIter - pcLo].ptrOff, pc, laneTag)
          else:
            guardFloat(pc, cached.regA(pc))
            guardFloat(pc, cached.arg2[pc].int)
            flushCache()
            nregGetI(jit.a, cast[pointer](jitGetItemSlow),
                  kindOf(pc, cached.regA(pc)).kindToTypeId or
                  (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8),
                  cached.regDst(pc) + emitOffset,
                  cached.regA(pc) + emitOffset,
                  cached.arg2[pc].int + emitOffset, pc, laneTag)
        of opcRSetI:
          guardFloat(pc, cached.regDst(pc))
          guardFloat(pc, cached.regA(pc))
          guardFloat(pc, cached.arg2[pc].int)
          flushCache()
          nregSetI(jit.a, cast[pointer](jitSetItemSlow),
                kindOf(pc, cached.regDst(pc)).kindToTypeId or
                (kindOf(pc, cached.regA(pc)).kindToTypeId shl 8) or
                (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 16),
                cached.regDst(pc) + emitOffset,
                cached.regA(pc) + emitOffset,
                cached.arg2[pc].int + emitOffset, pc, laneTag)
        of opcRGetDyn:
          if irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].licmFrom >= 0:
            flushCache()
            loadSlot(jit.a,
              irmE.instrs[pcIter - pcLo].licmFrom + emitOffset)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
          elif irmE.instrs.len > 0 and pc notin fragDirect and
             irmE.instrs[pcIter - pcLo].ptrSlot >= 0:
            convertRisky(pc, cached.regA(pc), true)
            when defined(amd64):
              discard
            else:
              guardFloat(pc, cached.arg2[pc].int)
            flushCache()
            nregGetPtr(jit.a, cast[pointer](jitGetDynSlow),
                  kindOf(pc, cached.regA(pc)).kindToTypeId or
                  (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8),
                  cached.regDst(pc) + emitOffset,
                  cached.regA(pc) + emitOffset,
                  cached.arg2[pc].int + emitOffset,
                  irmE.instrs[pcIter - pcLo].ptrSlot + emitOffset,
                  irmE.instrs[pcIter - pcLo].ptrBaseSlot + emitOffset,
                  irmE.instrs[pcIter - pcLo].ptrEndSlot + emitOffset,
                  irmE.instrs[pcIter - pcLo].ptrOff, pc, laneTag)
          else:
            # Receiver may hold raw float bits (a previous GetDyn
            # float-element lane): convert it in place so the slow
            # bridge can never misdecode it under tyAny, instead
            # of bailing the whole compile (direct-lane singleton
            # receivers keep the bail via convertRisky's guard).
            convertRisky(pc, cached.regA(pc), true)
            when defined(amd64):
              # nregGetDyn resolves unknown-kind float keys inline
              # and boxes the key slot on failure (see nregSetDyn).
              discard
            else:
              guardFloat(pc, cached.arg2[pc].int)
            flushCache()
            let (dItemsC, dLenC) = if emitOffset == 0 and
                pc in fragDirect:
              (fragDirect[pc].items, fragDirect[pc].len)
            else:
              (-1, -1)
            let dLblC = if emitOffset == 0 and pc in fragDeopt:
              fragDeopt[pc]
            else:
              -1
            nregGetDyn(jit.a, cast[pointer](jitGetDynSlow),
                    kindOf(pc, cached.regA(pc)).kindToTypeId or
                    (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8),
                    cached.regDst(pc) + emitOffset,
                    cached.regA(pc) + emitOffset,
                    cached.arg2[pc].int + emitOffset, pc,
                    cast[pointer](jitBoxByteStr),
                    cast[pointer](jitBoxSlot), not boxedFloats,
                    dItemsC, dLenC, dLblC, laneTag)
        of opcRSetDyn:
          convertRisky(pc, cached.regA(pc), true)
          when defined(amd64):
            # nregSetDyn resolves float keys inline and boxes the
            # key slot on conversion failure, so the slow bridge
            # never decodes raw float bits under a tyAny tag here.
            discard
          else:
            guardFloat(pc, cached.regB(pc))
          convertRisky(pc, cached.arg2[pc].int, true)
          flushCache()
          nregSetDyn(jit.a, cast[pointer](jitSetDynSlow),
                  kindOf(pc, cached.regA(pc)).kindToTypeId or
                  (kindOf(pc, cached.regB(pc)).kindToTypeId shl 8) or
                  (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 16),
                  cached.regDst(pc) + emitOffset,
                  cached.regA(pc) + emitOffset,
                  cached.regB(pc) + emitOffset,
                  cached.arg2[pc].int + emitOffset, pc,
                  cast[pointer](jitBoxSlot), laneTag)
        of opcRDynOp:
          let dynOpId = cached.arg2[pc].int32
          let dynIsBin = dynOpId < dopNeg.int32
          let aRegD = cached.regA(pc)
          let bRegD = cached.regB(pc)
          var kb = skInt
          if dynIsBin:
            kb = kindOf(pc, bRegD)
          let ka = kindOf(pc, aRegD)
          let insDynE = if irmE.instrs.len > 0:
            irmE.instrs[pcIter - pcLo] else: IrInstr()
          # BinInt direct-reads raw slot bits: the kind disjunct
          # must additionally prove raw-int/bool-only encodings
          # (a refined arith result's mask admits tagged/float
          # fallback forms); the elemInt disjunct stands on the
          # int-only array entry guard instead.
          let elemCmpOk = irmE.instrs.len > 0 and dynIsBin and
            dynOpId in {dopEq.int32, dopLt.int32, dopGt.int32} and
            insDynE.srcVals.len >= 2 and
            (((kindOf(pc, aRegD) == skInt and
              encOf(pc, aRegD).len > 0 and
              (encOf(pc, aRegD) - {efRawInt, efRawBool}).len == 0)) or
              (insDynE.srcVals[0] in defIdxByVal and
                irmE.instrs[defIdxByVal[insDynE.srcVals[0]]].elemInt)) and
            (((kindOf(pc, bRegD) == skInt and
              encOf(pc, bRegD).len > 0 and
              (encOf(pc, bRegD) - {efRawInt, efRawBool}).len == 0)) or
              (insDynE.srcVals[1] in defIdxByVal and
                irmE.instrs[defIdxByVal[insDynE.srcVals[1]]].elemInt))
          let kindsPacked = ka.kindToTypeId or (kb.kindToTypeId shl 8)
          let encAD = encOf(pc, aRegD)
          let encBD = if dynIsBin: encOf(pc, bRegD) else: encAll
          let (dirAD, encADV) = laneDirect(encAD)
          let (dirBD, encBDV) = laneDirect(encBD)
          let untagD = encodedRawOnly(encAD) and
            (not dynIsBin or encodedRawOnly(encBD))
          let directD = dirAD and (not dynIsBin or dirBD)
          if elemCmpOk:
            flushCache()
            let cmpOpE = case DynOpId(dynOpId)
              of dopEq: 5'i32
              of dopLt: 6'i32
              else: 7'i32
            nregBinInt(jit.a, cmpOpE, cached.regDst(pc) + emitOffset,
              aRegD + emitOffset, bRegD + emitOffset,
              pinOf.getOrDefault(aRegD, 0), pinOf.getOrDefault(bRegD, 0))
          elif dynIsBin and dynOpId == dopAdd.int32 and
             ((ka == skRef and kb == skInt) or
              (kb == skRef and ka == skInt)):
            # Int-lane-first add via the guarded slot int lane: the
            # ref side resolves tagged tyInt or falls back exactly.
            # Loop-carried accumulators through inlined calls stay
            # skRef in the kind analysis; without this they pay the
            # string-add bridge per iteration.
            flushCache()
            nregDynIntLaneGuarded(jit.a, cast[pointer](jitDynOpSlow),
              DynOpId(dynOpId), kindsPacked,
              cached.regDst(pc) + emitOffset,
              aRegD + emitOffset, bRegD + emitOffset, pc, laneTag,
              kindOf(pc, cached.regDst(pc)) != skInt)
          elif dynIsBin and dynOpId == dopAdd.int32 and
             (ka == skRef or kb == skRef):
            # String-add lane: pure bridge call, marshaled from
            # slots. The encoding disjuncts speculate on
            # mixed-kind accumulators (loop-header meets degrade
            # string accumulators to unknown); jitDynStrAdd
            # resolves first and falls through exact otherwise.
            flushCache()
            nregBridge2(jit.a, cast[pointer](jitDynStrAdd),
              aRegD + emitOffset, bRegD + emitOffset, kindsPacked)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
          elif dynIsBin and dynOpId == dopAdd.int32 and
               ka == skFloat and kb == skFloat:
            # Float-add lane: both operands proven float, but the
            # dopAdd result kind is Unknown and the slow bridge packs
            # floats tagged (jitPackSlotValue), so box the result
            # back to tagged form. Anything non-numeric at runtime
            # falls back to jitDynOpSlow via the 3-arg wrapper.
            when defined(features.vancode.jitLog):
              stderr.writeLine "[jit-register] dynop float-add lane pc=", pc
            if directD:
              flushCache()
              nregFloatBin(jit.a, 5'i32, cached.regDst(pc) + emitOffset,
                aRegD + emitOffset, bRegD + emitOffset,
                encADV == 1, encBDV == 1, pc, laneTag,
                pinOf.getOrDefault(aRegD, 0),
                pinOf.getOrDefault(bRegD, 0),
                pinOf.getOrDefault(cached.regDst(pc), 0))
            else:
              flushCache()
              nregFloatLaneGuarded(jit.a,
                cast[pointer](jitDynOpAddBridge), 5'i32, kindsPacked,
                cached.regDst(pc) + emitOffset,
                aRegD + emitOffset, bRegD + emitOffset, pc, laneTag,
                untagD)
            nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
              cached.regDst(pc) + emitOffset, tyFloat.int32)
          elif dynIsBin and dynOpId in {dopEq.int32, dopNe.int32,
               dopMod.int32} and
               (efRawFloat in encAD or efRawFloat in encBD):
            # Float-risky equality/remainder: JS bridges int/float
            # numerically for ===/!== and dopMod is defined on
            # doubles, so the float lane is exact here where the
            # int lane would probe-fail on float bits and misdecode
            # under tyAny in its slow bridge.
            flushCache()
            let eqOp = case DynOpId(dynOpId)
              of dopEq: 6'i32
              of dopNe: 7'i32
              else: 8'i32
            let eqFn = case DynOpId(dynOpId)
              of dopEq: cast[pointer](jitDynOpEq)
              of dopNe: cast[pointer](jitDynOpNe)
              else: cast[pointer](jitDynOpMod)
            if directD:
              nregFloatBin(jit.a, eqOp, cached.regDst(pc) + emitOffset,
                aRegD + emitOffset, bRegD + emitOffset,
                encADV == 1, encBDV == 1, pc, laneTag,
                pinOf.getOrDefault(aRegD, 0),
                pinOf.getOrDefault(bRegD, 0),
                pinOf.getOrDefault(cached.regDst(pc), 0))
            else:
              nregFloatLaneGuarded(jit.a, eqFn, eqOp, kindsPacked,
                cached.regDst(pc) + emitOffset,
                aRegD + emitOffset, bRegD + emitOffset, pc, laneTag,
                untagD)
          elif dynIsBin and dynOpId == dopAdd.int32 and
               ((ka == skFloat or
                 (encAD.len > 0 and
                  (encAD - {efRawFloat, efTaggedFloat}).len == 0)) or
                (kb == skFloat or
                 (encBD.len > 0 and
                  (encBD - {efRawFloat, efTaggedFloat}).len == 0))) and
               (encAD - {efRawInt, efRawBool, efRawFloat, efTaggedInt,
                 efTaggedFloat, efTaggedBool}).len == 0 and
               (encBD - {efRawInt, efRawBool, efRawFloat, efTaggedInt,
                 efTaggedFloat, efTaggedBool}).len == 0:
            # Numeric add with one provably-float side: the guarded
            # float-add lane computes in doubles and boxes tagged,
            # exact JS semantics for numeric operands (the lane
            # slow fallback covers any runtime surprise).
            flushCache()
            if directD:
              nregFloatBin(jit.a, 5'i32, cached.regDst(pc) + emitOffset,
                aRegD + emitOffset, bRegD + emitOffset,
                encADV == 1, encBDV == 1, pc, laneTag,
                pinOf.getOrDefault(aRegD, 0),
                pinOf.getOrDefault(bRegD, 0),
                pinOf.getOrDefault(cached.regDst(pc), 0))
            else:
              nregFloatLaneGuarded(jit.a,
                cast[pointer](jitDynOpAddBridge), 5'i32, kindsPacked,
                cached.regDst(pc) + emitOffset,
                aRegD + emitOffset, bRegD + emitOffset, pc, laneTag,
                untagD)
            nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
              cached.regDst(pc) + emitOffset, tyFloat.int32)
          elif dynIsBin and dynIntLaneEligible(dynOpId, ka, kb,
               encAD, encBD, boxedFloats):
            let intDirD = encAD.len > 0 and encBD.len > 0 and
              (encAD - {efRawInt, efRawBool}).len == 0 and
              (encBD - {efRawInt, efRawBool}).len == 0
            # dstFloat must follow the transfer post-kind, not the
            # pre-instruction kind: refined sub/mul results are skInt
            # downstream even when the loop-header meet leaves the dst
            # pre-kind unknown, and storing float bits there lets
            # kind-trusting bridges (tyInt packing) misread them.
            let dstFloatD = block:
              var postStD = inStates[pc]
              transferKinds(oc, cached, pc, postStD, nil, skUnknown,
                (if pc < encInStates.len: encInStates[pc] else: @[]),
                boxedFloats)
              kindAt(postStD, cached.regDst(pc)) != skInt
            when defined(features.vancode.jitLog):
              stderr.writeLine "[jit-register] dynlane pc=", pc,
                " lane=int intDir=", intDirD, " ka=", ka, " kb=", kb,
                " directD=", directD, " proc=",
                (if theProc != nil: theProc.name else: "<fragment>")
            if intDirD:
              flushCache()
              nregDynIntBin(jit.a, cast[pointer](jitDynOpSlow),
                DynOpId(dynOpId), kindsPacked,
                cached.regDst(pc) + emitOffset,
                aRegD + emitOffset, bRegD + emitOffset, pc, laneTag,
                dstFloatD)
            else:
              # Guarded int lane probe-fails on genuine float bits
              # and the slow bridge would decode them under the
              # baked tyAny tag as huge ints: normalize risky
              # operands in place (direct-singleton operands keep
              # the boxed-retry bail).
              convertRisky(pc, aRegD, false)
              if dynIsBin:
                convertRisky(pc, bRegD, false)
              if not canConvertRisky(pc, aRegD):
                guardFloat(pc, aRegD)
              if dynIsBin and not canConvertRisky(pc, bRegD):
                guardFloat(pc, bRegD)
              flushCache()
              nregDynIntLaneGuarded(jit.a,
                cast[pointer](jitDynOpSlow), DynOpId(dynOpId),
                kindsPacked, cached.regDst(pc) + emitOffset,
                aRegD + emitOffset, bRegD + emitOffset, pc, laneTag,
                dstFloatD)
          elif dynOpId in {dopSub.int32, dopMul.int32, dopDiv.int32,
              dopLt.int32, dopGt.int32, dopMod.int32, dopLe.int32,
              dopGe.int32}:
            when defined(features.vancode.jitLog):
              stderr.writeLine "[jit-register] dynlane pc=", pc,
                " lane=float ka=", ka, " kb=", kb, " directD=", directD,
                " proc=", (if theProc != nil: theProc.name else: "<fragment>")
            # Float lane: slot-direct forms from the encoded masks.
            let laneOp = case DynOpId(dynOpId)
              of dopSub: 0'i32
              of dopMul: 1'i32
              of dopDiv: 2'i32
              of dopLt: 3'i32
              of dopMod: 8'i32
              of dopLe: 9'i32
              of dopGe: 10'i32
              else: 4'i32
            let laneFn = case DynOpId(dynOpId)
              of dopSub: cast[pointer](jitDynOpSub)
              of dopMul: cast[pointer](jitDynOpMul)
              of dopDiv: cast[pointer](jitDynOpDiv)
              of dopLt: cast[pointer](jitDynOpLt)
              of dopMod: cast[pointer](jitDynOpMod)
              of dopLe: cast[pointer](jitDynOpLe)
              of dopGe: cast[pointer](jitDynOpGe)
              else: cast[pointer](jitDynOpGt)
            if directD:
              flushCache()
              nregFloatBin(jit.a, laneOp, cached.regDst(pc) + emitOffset,
                aRegD + emitOffset, bRegD + emitOffset,
                encADV == 1, encBDV == 1, pc, laneTag,
                pinOf.getOrDefault(aRegD, 0),
                pinOf.getOrDefault(bRegD, 0),
                pinOf.getOrDefault(cached.regDst(pc), 0))
            else:
              flushCache()
              nregFloatLaneGuarded(jit.a, laneFn, laneOp, kindsPacked,
                cached.regDst(pc) + emitOffset,
                aRegD + emitOffset, bRegD + emitOffset, pc, laneTag,
                untagD)
          else:
            convertRisky(pc, aRegD, false)
            if dynIsBin:
              convertRisky(pc, bRegD, false)
            if not canConvertRisky(pc, aRegD):
              guardFloat(pc, aRegD)
            if dynIsBin and not canConvertRisky(pc, bRegD):
              guardFloat(pc, bRegD)
            flushCache()
            nregBridge2i2(jit.a, cast[pointer](jitDynOpSlow),
              aRegD + emitOffset,
              (if dynIsBin: bRegD else: aRegD) + emitOffset,
              kindsPacked, dynOpId)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
          if shouldBox(cached.regDst(pc)) and dynOpId in
              {dopSub.int32, dopMul.int32,
              dopDiv.int32, dopMod.int32, dopPow.int32, dopNeg.int32,
              dopPos.int32}:
            nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
              cached.regDst(pc) + emitOffset, tyFloat.int32)
        of opcRPatOp:
          flushCache()
          var kb2 = skInt
          let bPat = cached.regB(pc)
          guardFloat(pc, cached.regA(pc))
          var sbPat = cached.regA(pc)
          if bPat != 0xFFFF:
            guardFloat(pc, bPat)
            kb2 = kindOf(pc, bPat)
            sbPat = bPat
          nregBridge2i2(jit.a, cast[pointer](jitPatOpSlow),
            cached.regA(pc) + emitOffset, sbPat + emitOffset,
            kindOf(pc, cached.regA(pc)).kindToTypeId or
            (kb2.kindToTypeId shl 8), cached.arg2[pc].int32)
          storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRConstrArray:
          flushCache()
          let cntA = cached.arg2[pc].int
          let firstA = cached.regA(pc)
          var ck = newSeq[int32](cntA)
          var slotsA = newSeq[int](cntA)
          for i in 0 ..< cntA:
            ck[i] = kindOf(pc, firstA + i).kindToTypeId
            slotsA[i] = firstA + i + emitOffset
          nregCallFlat(jit.a, cast[pointer](jitConstrArrayFlat),
            cntA.int64, jitImmortalTypes(ck), slotsA)
          storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRConstrObj:
          if irmE.instrs.len > 0 and
             irmE.instrs[pcIter - pcLo].sunkInit:
            for iFi, scFi in irmE.instrs[pcIter - pcLo].sinkFields:
              loadSlot(jit.a, cached.regA(pc) + iFi + emitOffset)
              storeSlot(jit.a, scFi + emitOffset)
          else:
            flushCache()
            let cntO = cached.arg2[pc].int
            let firstO = cached.regA(pc)
            var ck2 = newSeq[int32](cntO)
            var slotsO = newSeq[int](cntO)
            for i in 0 ..< cntO:
              ck2[i] = kindOf(pc, firstO + i).kindToTypeId
              slotsO[i] = firstO + i + emitOffset
            var keys: seq[string]
            for kid in cached.strKeys[pc]:
              keys.add(chunk.strings[kid])
            nregCallFlat(jit.a, cast[pointer](jitConstrObjFlat),
              cntO.int64,
              cast[pointer](jitImmortalConstrMeta(ck2, keys)), slotsO)
            storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRJump:
          flushCache()
          let tgtJ = cached.jumpTargets[pc]
          if tgtJ in exitLblFor:
            nregJumpFwd(jit.a, exitLblFor[tgtJ])
          else:
            let lbl = labelOf(tgtJ)
            if lbl < 0:
              bail("missing label pc=" & $pc & " op=" & $oc &
                " target=" & $tgtJ)
            if tgtJ <= pc:
              if pc in lapBackEdges:
                let lapIdx = lapSlotIndices(cached, inStates, callTps,
                  tgtJ, pc, frameSize, hoistedG)
                if lapIdx.len >= frameSize:
                  nregRingLapCompact(jit.a,
                    cast[pointer](jitRingCompactLap),
                    lapBackEdges[pc], frameSize)
                else:
                  nregRingLapCompactIndexed(jit.a,
                    cast[pointer](jitRingCompactLapIndexed),
                    lapBackEdges[pc], jitImmortalTypes(lapIdx),
                    lapIdx.len)
                if emitOffset == 0 and pinOf.len > 0:
                  # Lap compaction re-roots tagged slots in memory
                  # (new ring tags); pinned registers still hold the
                  # pre-compaction tags. Reload them all.
                  for (pSlot, pReg) in pinOf.pairs:
                    nregPinLoadSlot(jit.a, pSlot, pReg)
              nregJumpBack(jit.a, lbl)
            else: nregJumpFwd(jit.a, lbl)
        of opcRJumpBack:
          flushCache()
          let lbl2 = labelOf(cached.jumpTargets[pc])
          if lbl2 < 0:
            bail("missing label pc=" & $pc & " op=" & $oc &
              " target=" & $cached.jumpTargets[pc])
          if pc in lapBackEdges:
            let lapIdx2 = lapSlotIndices(cached, inStates, callTps,
              cached.jumpTargets[pc], pc, frameSize, hoistedG)
            if lapIdx2.len >= frameSize:
              nregRingLapCompact(jit.a, cast[pointer](jitRingCompactLap),
                lapBackEdges[pc], frameSize)
            else:
              nregRingLapCompactIndexed(jit.a,
                cast[pointer](jitRingCompactLapIndexed),
                lapBackEdges[pc], jitImmortalTypes(lapIdx2), lapIdx2.len)
            if emitOffset == 0 and pinOf.len > 0:
              # Lap compaction re-roots tagged slots in memory
              # (new ring tags); pinned registers still hold the
              # pre-compaction tags. Reload them all.
              for (pSlot, pReg) in pinOf.pairs:
                nregPinLoadSlot(jit.a, pSlot, pReg)
          if rep >= unrollF - 1:
            nregJumpBack(jit.a, lbl2)
        of opcRJumpIfFalse, opcRJumpIfTrue:
          let tgtC = cached.jumpTargets[pc]
          let lbl3 = exitLblFor.getOrDefault(tgtC, labelOf(tgtC))
          if lbl3 < 0 or tgtC <= pc:
            bail("bad conditional jump pc=" & $pc & " op=" & $oc &
              " target=" & $tgtC)
          let condReg = cached.regDst(pc)
          let ck = kindOf(pc, condReg)
          if ck in {skInt, skBool}:
            # Raw condition: test the slot in memory directly.
            # flushCache stores any dirty cached slot home first,
            # so both edges observe memory-consistent state.
            flushCache()
            nregJumpCondFwd(jit.a, condReg + emitOffset, lbl3,
              oc == opcRJumpIfFalse)
          else:
            flushCache()
            nregJumpCondHelperFwd(jit.a, cast[pointer](jitJumpCond),
              condReg + emitOffset, ck.kindToTypeId, lbl3,
              oc == opcRJumpIfFalse)
        of opcRCallI:
          flushCache()
          # Indirect call: callee proc-value slot leads the flat arg
          # array (bridge unroots and resolves it at runtime, then
          # delegates to the flat-call bridge). Result kind is
          # Unknown (transferKinds else-branch); the bridge packs
          # per the resolved callee's return flags like CallD.
          let calleeReg = cached.regA(pc)
          let argBaseI = cached.arg2[pc].int
          let argcI = cached.arg3[pc].int
          var argKindsI = newSeq[int32](argcI + 1)
          argKindsI[0] = kindOf(pc, calleeReg).kindToTypeId
          var slotsI = newSeq[int](argcI + 1)
          slotsI[0] = calleeReg + emitOffset
          for i in 0 ..< argcI:
            slotsI[i + 1] = argBaseI + i + emitOffset
            argKindsI[i + 1] = kindOf(pc, argBaseI + i).kindToTypeId
          nregCallFlat(jit.a, cast[pointer](jitCallIndirectFlat),
            cast[int64](cast[pointer](ownerScript)),
            jitImmortalTypes(argKindsI), slotsI)
          storeSlot(jit.a, cached.regDst(pc) + emitOffset)
        of opcRCallD:
          flushCache()
          let tp = callTps[pc]
          if tp == nil:
            bail("unresolved call pc=" & $pc & " op=" & $oc)
          let argBase = cached.regA(pc)
          let argc = (cached.arg3[pc] and 0xFF).int
          let procId = cached.arg2[pc].int
          var argKinds = newSeq[int32](argc)
          for i in 0 ..< argc:
            argKinds[i] = kindOf(pc, argBase + i).kindToTypeId
          let typesPtr = jitImmortalTypes(argKinds)
          let isTailShape = pc + 1 < cached.opcodes.len and
            cached.opcodes[pc + 1] == opcRReturnVal and
            cached.regDst(pc + 1) == cached.regDst(pc)
          let (shapeOk, inlCached, inlEnd) =
            inlineShapeEligible(vm, tp, theProc)
          var inlOk = shapeOk
          if inlOk and resultKindOf(tp) == skRef:
            # Tagged-return leaf: inline only with a seeded
            # result-kind proof. Unknown stays on the generic
            # bridge below (args are already pushed for it).
            let seedKindsE = callArgKinds(inStates[pc], argBase, argc)
            var leafCallTpsE = newSeq[Proc](inlCached.opcodes.len)
            for lpc in 0 ..< inlEnd:
              if inlCached.opcodes[lpc] == opcRCallD:
                leafCallTpsE[lpc] = resolveCallDirect(vm, tp,
                  inlCached, lpc)
            let stE = analyzeLeaf(inlCached, seedKindsE, leafCallTpsE)
            if kindAt(stE[inlEnd - 1],
                inlCached.regDst(inlEnd - 1)) == skUnknown:
              inlOk = false
          if inlOk:
            when defined(features.vancode.jitLog):
              stderr.writeLine "[jit-register] inlined ", tp.name,
                " at pc=", pc
            # Leaf inlining: load args into callee param slots in the
            # scratch region above the caller frame, emit the callee
            # body straight-line with remapped slots, then leave the
            # result as the caller dst's cached value.
            for ai in 0 ..< argc:
              loadSlot(jit.a, argBase + ai + emitOffset)
              storeSlot(jit.a, inlineBase + ai)
            var seedKinds: seq[SlotKind]
            for i in 0 ..< argc:
              seedKinds.add(kindAt(inStates[pc], argBase + i))
            var inlSeeds: seq[bool]
            for ai in 0 ..< argc:
              let aSlot = argBase + ai
              inlSeeds.add(kindOf(pc, aSlot) == skUnknown and
                aSlot < floatRisky.len and floatRisky[aSlot])
            var leafCallTps = newSeq[Proc](inlCached.opcodes.len)
            for lpc in 0 ..< inlEnd:
              if inlCached.opcodes[lpc] == opcRCallD:
                leafCallTps[lpc] = resolveCallDirect(vm, tp,
                  inlCached, lpc)
            let inlStates = analyzeLeaf(inlCached, seedKinds,
              leafCallTps)
            var inlEncStates = newSeq[seq[EncodedMask]](
              inlCached.opcodes.len)
            block:
              var stEncL = newSeq[EncodedMask](inlCached.frameSize)
              for ai in 0 ..< argc:
                stEncL.setEncoded(ai,
                  encOf(pc, argBase + ai))
              for lpc in 0 ..< inlCached.opcodes.len:
                var snapE = newSeq[EncodedMask](stEncL.len)
                for ei in 0 ..< stEncL.len: snapE[ei] = stEncL[ei]
                inlEncStates[lpc] = snapE
                transferEncodedKinds(inlCached.opcodes[lpc],
                  inlCached, lpc, inlStates[lpc], stEncL,
                  if lpc < leafCallTps.len: leafCallTps[lpc] else: nil,
                  skUnknown, boxedFloats)
            var leafBox = newSeq[bool](0)
            if boxedFloats:
              leafBox = computeBoxSlots(inlCached, 0, inlEnd - 1,
                inlStates, computeFloatRisky(inlCached, 0, inlEnd - 1,
                  leafCallTps, inlCached.frameSize, inlSeeds))
              for ai in 0 ..< argc:
                if ai < leafBox.len and leafBox[ai]:
                  nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
                    inlineBase + ai, tyFloat.int32)
            emitRange(vm, jit, theProc, false, inlCached, tp.chunk,
              ownerScript, frag, exitLblFor, inlStates,
              leafCallTps,
              labelFor, frameSize, inlineBase, inlineBase, "i" & $pc,
              selfHoles,
              skipReturnAt, 0, inlEnd - 1, inlSeeds,
              initTable[int, int32](), initTable[int, int32](),
              boxedFloats, leafBox, hoistedG, inlEncStates)
            if tp.hasResult:
              loadSlot(jit.a,
                inlineBase + inlCached.regDst(inlEnd - 1))
              # Tagged-return convention overridden by the seeded
              # proof: int/bool/float results ride raw and the
              # caller destination carries the proven kind (the
              # dataflow used the same proof), so consumers decode
              # or box by that kind. A seeded ref result already
              # travels tagged.
              storeSlot(jit.a, cached.regDst(pc) + emitOffset)
              if boxedFloats and resultKindOf(tp) == skFloat:
                boxDstFloat(cached.regDst(pc))
          elif tp == theProc and not isMain and isTailShape and
             pc notin labelFor and (pc + 1) notin labelFor:
            # Self tail call: reuse the frame as a loop. Convert args
            # to the declared param convention in place, copy them
            # into the param slots (countdown, so overlapping arg
            # and param ranges stay safe), and jump to the proc top
            # (label 0); the trailing ReturnVal is dead after it.
            nregRingCheckpoint(jit.a, cast[pointer](jitRingCheckpoint))
            let tailPkinds = getProcParamKinds(theProc)
            for ai in countdown(argc - 1, 0):
              let wantT =
                if ai < tailPkinds.len: tailPkinds[ai] else: tyAny.int32
              let haveT = argKinds[ai]
              if wantT != haveT and
                  not convertElidable(encOf(pc, argBase + ai),
                    kindOf(pc, argBase + ai), wantT):
                if wantT == tyAny.int32 and
                    (kindOf(pc, argBase + ai) == skInt or
                     (kindOf(pc, argBase + ai) == skFloat and
                      encOf(pc, argBase + ai).len > 0 and
                      (encOf(pc, argBase + ai) -
                        {efRawInt, efRawFloat,
                         efTaggedFloat}).len == 0)):
                  nregConvertPreferInline(jit.a,
                    cast[pointer](jitConvertSlotIntPrefer),
                    argBase + ai + emitOffset, wantT, haveT,
                    "t" & $pc & "_" & $ai)
                elif intPreferable(encOf(pc, argBase + ai), wantT):
                  nregCallSlot2Imm(jit.a,
                    cast[pointer](jitConvertSlotIntPrefer),
                    argBase + ai + emitOffset, wantT, haveT)
                else:
                  guardFloat(pc, argBase + ai)
                  nregCallSlot2Imm(jit.a, cast[pointer](jitConvertSlot),
                    argBase + ai + emitOffset, wantT, haveT)
                storeSlot(jit.a, argBase + ai + emitOffset)
              loadSlot(jit.a, argBase + ai + emitOffset)
              storeSlot(jit.a, ai + emitOffset)
            if boxedFloats:
              for ai in 0 ..< argc:
                boxDstFloat(ai)
            nregRingCheckpoint(jit.a, cast[pointer](jitRingDropCheckpoint))
            skipReturnAt = pc + 1
            nregJumpBack(jit.a, 0)
          elif tp == theProc and not isMain:
            # Direct self-call (mirrors the stack frontend): ring
            # checkpoint scopes callee roots, args convert to the
            # declared param convention, the flat helper reserves the
            # full frame, and the call goes straight to this buffer
            # (address patched after finish). Tail-shaped self calls
            # stay on the bridge below.
            nregRingCheckpoint(jit.a, cast[pointer](jitRingCheckpoint))
            let selfPkinds = getProcParamKinds(theProc)
            var selfSlots = newSeq[int](argc)
            var selfWants = newSeq[int32](argc)
            var selfHaves = newSeq[int32](argc)
            var selfConvFn = cast[pointer](jitConvertSlot)
            var selfProbe = newSeq[bool](argc)
            for ai in 0 ..< argc:
              let want =
                if ai < selfPkinds.len: selfPkinds[ai] else: tyAny.int32
              let have = argKinds[ai]
              let encA = encOf(pc, argBase + ai)
              if want == have or
                  convertElidable(encA, kindOf(pc, argBase + ai), want):
                # Identity conversion: bake want == have so the
                # flat helper skips the conversion call.
                selfWants[ai] = have
              elif intPreferable(encA, want):
                selfWants[ai] = want
                selfConvFn = cast[pointer](jitConvertSlotIntPrefer)
              else:
                guardFloat(pc, argBase + ai)
                selfWants[ai] = want
              selfSlots[ai] = argBase + ai + emitOffset
              selfHaves[ai] = have
              # Inline raw-int probe-skip applies to proven-int
              # args under tyAny wants (runtime identity proof in
              # nregCallSelfFlat); masked refinements keep the
              # conversion call beneath it for every other form.
              selfProbe[ai] = want == tyAny.int32 and
                (kindOf(pc, argBase + ai) == skInt or
                 (kindOf(pc, argBase + ai) == skFloat and
                  encOf(pc, argBase + ai).len > 0 and
                  (encOf(pc, argBase + ai) -
                    {efRawInt, efRawFloat, efTaggedFloat}).len == 0))
              when defined(features.vancode.jitLog):
                stderr.writeLine "[jit-register] selfarg pc=", pc,
                  " ai=", ai, " want=", want, " have=", have,
                  " argKind=", kindOf(pc, argBase + ai),
                  " enc=", encOf(pc, argBase + ai),
                  " probe=", selfProbe[ai],
                  " wantBaked=", selfWants[ai],
                  " proc=", (if theProc != nil: theProc.name else: "<fragment>")
            selfHoles.add(nregCallSelfFlat(jit.a,
              selfConvFn, selfSlots, selfWants,
              selfHaves, frameSize, selfProbe, $pc))
            nregRingCommit(jit.a, cast[pointer](jitRingCommit))
            if tp.hasResult:
              storeSlot(jit.a, cached.regDst(pc) + emitOffset)
              if boxedFloats and resultKindOf(tp) == skFloat:
                boxDstFloat(cached.regDst(pc))
          elif tp.kind == pkNative and tp.jitForeign != nil and
              tp.chunk != nil and argc == tp.paramCount and
              emitOffset == 0:
            # Direct compiled-to-compiled call: build the callee
            # frame in the scratch region above this frame (sized
            # at prescan from jitMaxLocal), call its native entry
            # directly. Ring checkpoint scopes callee roots like
            # the self-call path; the result rides rax raw.
            nregRingCheckpoint(jit.a, cast[pointer](jitRingCheckpoint))
            let dirPkinds = getProcParamKinds(tp)
            var dirSlots = newSeq[int](argc)
            var dirWants = newSeq[int32](argc)
            var dirHaves = newSeq[int32](argc)
            var dirProbe = newSeq[bool](argc)
            var dirConvFn = cast[pointer](jitConvertSlot)
            for ai in 0 ..< argc:
              let want =
                if ai < dirPkinds.len: dirPkinds[ai] else: tyAny.int32
              let have = argKinds[ai]
              let encA = encOf(pc, argBase + ai)
              let kindA = kindOf(pc, argBase + ai)
              if want == have or convertElidable(encA, kindA, want):
                dirWants[ai] = have
              elif intPreferable(encA, want):
                dirWants[ai] = want
                dirConvFn = cast[pointer](jitConvertSlotIntPrefer)
              else:
                guardFloat(pc, argBase + ai)
                dirWants[ai] = want
              dirSlots[ai] = argBase + ai + emitOffset
              dirHaves[ai] = have
              dirProbe[ai] = want == tyAny.int32 and
                (kindA == skInt or
                 (kindA == skFloat and encA.len > 0 and
                  (encA - {efRawInt, efRawFloat, efTaggedFloat}).len == 0))
            let codePtr = atomicLoadN(addr tp.jitCodePtr, AtomicAcquire)
            nregCallDirect(jit.a, cast[pointer](codePtr), inlineBase,
              dirSlots, dirWants, dirHaves, dirConvFn, dirProbe, $pc)
            nregRingCommit(jit.a, cast[pointer](jitRingCommit))
            if tp.hasResult:
              storeSlot(jit.a, cached.regDst(pc) + emitOffset)
              if boxedFloats and resultKindOf(tp) == skFloat:
                boxDstFloat(cached.regDst(pc))
          else:
            let intr = if tp.kind == pkForeign and tp.hasResult:
              regIntrinsicFor(tp.name) else: (nil, skUnknown)
            let intrArity = regIntrinsicArity(intr.fn)
            if intr.fn != nil and intrArity > 0 and
                argc == intrArity and tp.paramCount == intrArity:
              # Intrinsic host call: slot bridges coerce by baked
              # kinds exactly like the generic bridge's tyAny
              # packing, so the float-risk guard applies as-is.
              for gi in 0 ..< argc:
                normFloatOperand(pc, argBase + gi)
                guardFloat(pc, argBase + gi)
              if intrArity == 2:
                if intr.fn == cast[pointer](jitStrCharCodeAt):
                  nregCharCodeAt(jit.a, intr.fn,
                    argKinds[0] or (argKinds[1] shl 8),
                    cached.regDst(pc) + emitOffset,
                    argBase + emitOffset, argBase + 1 + emitOffset,
                    pc, laneTag)
                elif intr.fn == cast[pointer](jitArithMod) and
                    encOf(pc, argBase) == {efRawFloat} and
                    encOf(pc, argBase + 1).len > 0 and
                    (encOf(pc, argBase + 1) -
                      {efRawInt, efRawBool}).len == 0:
                  nregModFloatInt(jit.a, intr.fn,
                    argKinds[0] or (argKinds[1] shl 8),
                    cached.regDst(pc) + emitOffset,
                    argBase + emitOffset, argBase + 1 + emitOffset,
                    pc, laneTag)
                else:
                  nregBridge2(jit.a, intr.fn,
                    argBase + emitOffset, argBase + 1 + emitOffset,
                    argKinds[0] or (argKinds[1] shl 8))
                  storeSlot(jit.a, cached.regDst(pc) + emitOffset)
              elif intr.fn == cast[pointer](jitMathFloor):
                nregFloorGuarded(jit.a, intr.fn, argKinds[0],
                  cached.regDst(pc) + emitOffset,
                  argBase + emitOffset, pc, laneTag,
                  encodedRawOnly(encOf(pc, argBase)))
              else:
                nregCallSlotImmVal(jit.a, intr.fn,
                  argBase + emitOffset, argKinds[0])
                storeSlot(jit.a, cached.regDst(pc) + emitOffset)
              if boxedFloats and intr.resKind == skFloat:
                boxDstFloat(cached.regDst(pc))
            else:
              for gi in 0 ..< argc:
                normFloatOperand(pc, argBase + gi)
                guardFloat(pc, argBase + gi)
              var argSlots = newSeq[int](argc)
              for i in 0 ..< argc:
                argSlots[i] = argBase + i + emitOffset
              nregCallFlat(jit.a,
                cast[pointer](jitCallProcBridgeFlatProc),
                cast[int64](cast[pointer](tp)), typesPtr, argSlots)
              if tp.hasResult:
                storeSlot(jit.a, cached.regDst(pc) + emitOffset)
                if boxedFloats and resultKindOf(tp) == skFloat:
                  boxDstFloat(cached.regDst(pc))
        of opcRReturnVal:
          if pc == skipReturnAt:
            flushCache()
            skipReturnAt = -1
          else:
            let retReg = cached.regDst(pc)
            let rk = kindOf(pc, retReg)
            let retMask = encOf(pc, retReg)
            let useBoxRet = theProc != nil and
              (rk == skUnknown or rk == skInt) and
              not theProc.jitReturnFloat and not theProc.jitReturnBool and
              efRawFloat in retMask
            # skInt returns take this path too when the mask admits
            # float forms (int-lane overflow fallbacks pack tagged
            # floats into int-kind slots): the publisher reads the
            # result by declared kind, so raw float bits would be
            # misread as a huge int without the conversion.
            if not useBoxRet:
              guardFloat(pc, retReg)
            flushCache()
            if theProc != nil and
               (theProc.jitReturnString or theProc.jitReturnRef):
              if useBoxRet:
                var maskBitsR = 0'i32
                for f in retMask:
                  maskBitsR = maskBitsR or (1'i32 shl f.ord)
                nregCallSlotImm(jit.a, cast[pointer](jitBoxReturnSlotRef),
                  retReg + emitOffset, maskBitsR)
              else:
                nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
                  retReg + emitOffset, rk.kindToTypeId)
            elif theProc != nil and theProc.jitReturnFloat and
                 (rk != skFloat or boxedFloats):
              nregCallSlotImm(jit.a, cast[pointer](jitToFloatBits),
                retReg + emitOffset, rk.kindToTypeId)
            elif useBoxRet:
              var maskBits = 0'i32
              for f in retMask:
                maskBits = maskBits or (1'i32 shl f.ord)
              nregCallSlotImm(jit.a, cast[pointer](jitBoxReturnSlot),
                retReg + emitOffset, maskBits)
            elif theProc != nil and
                 not (theProc.jitReturnBool or theProc.jitReturnFloat) and
                 rk in {skBool, skFloat}:
              nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
                retReg + emitOffset, rk.kindToTypeId)
            if emitOffset == 0 and retReg in pinOf:
              # Boxing conversions above mutated the slot in place;
              # refresh the pin before the pin-aware load.
              nregPinLoadSlot(jit.a, retReg, pinOf[retReg])
            loadSlot(jit.a, retReg + emitOffset)
            nregMoveRet(jit.a)
            nregReturnVal(jit.a, pinCountE)
        of opcRReturnVoid:
          flushCache()
          nregReturnVoid(jit.a, pinCountE)
        of opcRHalt:
          let haltSrc = cached.regDst(pc)
          flushCache()
          if haltSrc != 0xFFFF:
            let hk = kindOf(pc, haltSrc)
            if theProc != nil and
               (theProc.jitReturnString or theProc.jitReturnRef):
              nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
                haltSrc + emitOffset, hk.kindToTypeId)
            elif theProc != nil and theProc.jitReturnFloat and
                 (hk != skFloat or boxedFloats):
              nregCallSlotImm(jit.a, cast[pointer](jitToFloatBits),
                haltSrc + emitOffset, hk.kindToTypeId)
            if emitOffset == 0 and haltSrc in pinOf:
              nregPinLoadSlot(jit.a, haltSrc, pinOf[haltSrc])
            loadSlot(jit.a, haltSrc + emitOffset)
            nregMoveRet(jit.a)
            nregReturnVal(jit.a, pinCountE)
          else:
            nregReturnVoid(jit.a, pinCountE)
        else:
          flushCache()
          # No lowering for this opcode: host branches admitted
          # via jitAllow extend this case and emit above;
          # anything else bails to the interpreter.
          bail("no lowering pc=" & $pc & " op=" & $oc)
      if emitOffset == 0 and pc in intConversions:
        # Back-edge int-canonical conversion: runs right after the
        # defining Move, before any consumer reads the slot.
        for (slotC, maskC) in intConversions[pc]:
          flushCache()
          if slotC.int in gFwd:
            gFwd.del(slotC.int)
          nregCallSlotImm(jit.a, cast[pointer](jitSlotFloatToInt),
            slotC.int, maskC)
      if emitOffset == 0 and pinOf.len > 0:
        # Universal dual-write coherence: reload a pinned slot's
        # register from memory after any defining pc. Covers
        # lane-internal stores and in-place conversions above;
        # memory stays authoritative for every non-pin reader.
        let dP = cached.regDst(pc)
        var defP = false
        case oc
        of opcRStoreG, opcRSetF, opcRSetI, opcRSetJ, opcRJump,
           opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse,
           opcRReturnVal, opcRReturnVoid, opcRHalt, opcRNoop,
           opcRTryBegin, opcRTryEnd, opcRThrow:
          discard
        of opcRCallD:
          defP = callTps[pc] != nil and callTps[pc].hasResult
        else:
          defP = dP >= 0 and dP < frameSize
        if defP and dP in pinOf:
          nregPinLoadSlot(jit.a, dP, pinOf[dP])
      prevPc = pc
      inc pcIter
    let unrollF = block:
      if irmE.instrs.len == 0 or pcHi - pcLo > 512 or pcHi <= pcLo or
         cached.opcodes[pcHi - 1] != opcRJumpBack or
         cached.jumpTargets[pcHi - 1] != pcLo:
        1
      else:
        var internalLbl = false
        for lp in (pcLo + 1) ..< pcHi:
          if lp in labelFor:
            internalLbl = true
            break
        if internalLbl: 1 else: 2
    when defined(features.vancode.jitLog):
      if unrollF > 1:
        stderr.writeLine "[ir] unroll factor=", unrollF,
          " range=", pcLo, "..", pcHi
    var rep = 0
    var pc = pcLo
    var pcIter = pcLo
    while true:
      emitBody()
      if pcIter >= pcHi:
        if unrollF > 1 and rep < unrollF - 1:
          inc rep
          pcIter = pcLo
        else:
          break

proc regFibShape*(vm: Vm, theProc: Proc, cached: CachedOps): bool =
  ## Register-backend fib detector (mirror of the stack frontend's
  ## `isDynamicFibShape` / `hasBinaryRecursiveArith`): strict
  ## def-use match of `return n < 2 ? n : fib(n-1) + fib(n-2)` over
  ## register CachedOps, accepting static-int and dynop spellings
  ## in either call order. Anything looser fails open. Sound
  ## together with the runtime int+range guard at the call site
  ## (see `jit.nim`'s detectRecursiveAndCompile).
  ## Shape-only by design: no proc-name or call-site check, so any
  ## proc with this exact recurrence gets the iterative transform
  ## and every runtime surprise (non-int arg, n >= 93 where int64
  ## would overflow) falls back to the generic compiled proc.
  ## Removal cost measured: fib(34) 12ms with vs ~1700ms generic
  ## self-call path, so it stays. Generalizing to arbitrary linear
  ## recurrences is deferred until overflow/coefficient analysis
  ## exists; the exactness guard is what makes this instance sound.
  if theProc == nil or cached == nil: return false
  if theProc.paramCount != 1: return false
  let oc = cached.opcodes
  if oc.len < 15: return false
  proc defOf(reg, before: int): int =
    result = -1
    if reg < 0 or reg == 0xFFFF: return
    for pc in countdown(min(before, oc.len) - 1, 0):
      if oc[pc] != opcRNoop and cached.regDst(pc) == reg:
        return pc
  proc constOf(reg, before: int): int =
    result = -1
    var r = reg
    var b = before
    for _ in 0 ..< 4:
      let d = defOf(r, b)
      if d < 0: return -1
      if oc[d] == opcRLoadI:
        return cached.arg2[d].int
      if oc[d] == opcRMove:
        r = cached.regA(d); b = d; continue
      return -1
  proc resolveDef(reg, before: int): int =
    var r = reg
    var b = before
    for _ in 0 ..< 4:
      let d = defOf(r, b)
      if d < 0 or oc[d] != opcRMove: return d
      r = cached.regA(d); b = d
    return -1
  var firstRet = -1
  for pc in 0 ..< oc.len:
    if oc[pc] == opcRReturnVal:
      firstRet = pc; break
  if firstRet < 0: return false
  const allowed = {opcRNoop, opcRLoadS, opcRLoadI, opcRLoadF, opcRMove,
    opcRDynOp, opcRSubI, opcRAddI, opcRLessI, opcRJumpIfFalse,
    opcRJumpIfTrue, opcRJump, opcRCallD, opcRReturnVal}
  for pc in 0 .. firstRet:
    if oc[pc] notin allowed: return false
  # Self-calls: exactly two, argc 1, arg = sub(param, 1|2).
  var selfCalls: seq[int] = @[]
  var callConsts: seq[int] = @[]
  var subPcs: seq[int] = @[]
  for pc in 0 .. firstRet:
    if oc[pc] != opcRCallD: continue
    if resolveCallDirect(vm, theProc, cached, pc) != theProc:
      return false
    if (cached.arg3[pc] and 0xFF).int != 1: return false
    let subPc = resolveDef(cached.regA(pc), pc)
    if subPc < 0: return false
    var k = -1
    if oc[subPc] == opcRSubI and cached.regA(subPc) == 0:
      k = constOf(cached.regB(subPc), subPc)
    elif oc[subPc] == opcRDynOp and
        cached.arg2[subPc].int == dopSub.int and
        cached.regA(subPc) == 0:
      k = constOf(cached.regB(subPc), subPc)
    if k != 1 and k != 2: return false
    selfCalls.add(pc)
    callConsts.add(k)
    subPcs.add(subPc)
  if selfCalls.len != 2: return false
  if not ((callConsts[0] == 1 and callConsts[1] == 2) or
      (callConsts[0] == 2 and callConsts[1] == 1)): return false
  # Add combining both call results (either order).
  var addPc = -1
  for pc in 0 .. firstRet:
    let isAdd = oc[pc] == opcRAddI or
      (oc[pc] == opcRDynOp and cached.arg2[pc].int == dopAdd.int)
    if isAdd:
      if addPc >= 0: return false
      addPc = pc
  if addPc < 0 or addPc < selfCalls[1]: return false
  let d1 = resolveDef(cached.regA(addPc), addPc)
  let d2 = resolveDef(cached.regB(addPc), addPc)
  if not ((d1 == selfCalls[0] and d2 == selfCalls[1]) or
      (d1 == selfCalls[1] and d2 == selfCalls[0])): return false
  # Post-add: the returned register must resolve back to the add.
  let resultReg = cached.regDst(firstRet)
  if resolveDef(resultReg, firstRet) != addPc: return false
  # Base compare on param slot 0, before the first self-call arm.
  var cmpPc = -1
  for pc in 0 ..< selfCalls[0]:
    if oc[pc] == opcRDynOp and cached.regA(pc) == 0 and
        cached.arg2[pc].int == dopLt.int:
      if constOf(cached.regB(pc), pc) == 2:
        if cmpPc >= 0: return false
        cmpPc = pc
    elif oc[pc] == opcRDynOp and cached.regA(pc) == 0 and
        cached.arg2[pc].int == dopLe.int:
      if constOf(cached.regB(pc), pc) == 1:
        if cmpPc >= 0: return false
        cmpPc = pc
    elif oc[pc] == opcRLessI and cached.regA(pc) == 0:
      if constOf(cached.regB(pc), pc) == 2:
        if cmpPc >= 0: return false
        cmpPc = pc
  if cmpPc < 0: return false
  let condReg = cached.regDst(cmpPc)
  proc skipNoop(fromPc: int): int =
    result = fromPc
    while result <= firstRet and oc[result] == opcRNoop: inc result
  proc tgtOk(tgt, expect: int): bool =
    tgt == expect or (tgt == expect - 1 and tgt >= 0 and
      oc[tgt] == opcRNoop)
  # Else-arm start: const load feeding the earlier sub.
  proc subConstDefPc(subPc: int): int =
    result = defOf(cached.regB(subPc), subPc)
    if result >= 0 and oc[result] == opcRMove:
      result = defOf(cached.regA(result), result)
  let elseStart = min(subConstDefPc(subPcs[0]),
    subConstDefPc(subPcs[1]))
  if elseStart < 0: return false
  # Conditional jump on the compare, immediately after it.
  var jumpPc = skipNoop(cmpPc + 1)
  if jumpPc > firstRet or oc[jumpPc] notin {opcRJumpIfFalse,
      opcRJumpIfTrue}: return false
  if cached.regDst(jumpPc) != condReg: return false
  if resolveDef(condReg, jumpPc) != cmpPc: return false
  let jTgt = cached.jumpTargets[jumpPc]
  # True arm: `resultReg = param0` then jump to the return.
  proc matchTrueArm(fromPc: int): bool =
    let movePc = skipNoop(fromPc)
    if movePc > firstRet or oc[movePc] != opcRMove or
        cached.regDst(movePc) != resultReg or
        cached.regA(movePc) != 0: return false
    let jmpPc = skipNoop(movePc + 1)
    if jmpPc > firstRet or oc[jmpPc] != opcRJump: return false
    result = tgtOk(cached.jumpTargets[jmpPc], firstRet)
  if oc[jumpPc] == opcRJumpIfFalse:
    # False lands in the else arm; fall-through is the true arm.
    if not tgtOk(jTgt, elseStart): return false
    if not matchTrueArm(jumpPc + 1): return false
  else:
    # True jumps over the else arm; fall-through is the else arm.
    if skipNoop(jumpPc + 1) != elseStart: return false
    var trueMove = -1
    for pc in jumpPc + 1 .. firstRet:
      if oc[pc] == opcRMove and cached.regDst(pc) == resultReg and
          cached.regA(pc) == 0:
        if trueMove >= 0: return false
        trueMove = pc
    if trueMove < 0: return false
    if not matchTrueArm(trueMove): return false
    if not tgtOk(jTgt, trueMove): return false
  when defined(features.vancode.jitLog):
    stderr.writeLine "[jit-register] fibshape MATCH ", theProc.name
  result = true

proc compileFibIterativeRegister*(): pointer =
  ## Emit the register backend's iterative-fib loop (`nregFib`,
  ## same machine code the stack frontend installs behind its
  ## detector guard).
  var jit = initRegJit()
  try:
    nregFib(jit.a)
    var codeBuf = regJitFinish(jit)
    if codeBuf.length == 0:
      codeBuf.destroy()
      return nil
    jitTrackCodeBuf(codeBuf.mem, codeBuf.length)
    jitTrackNimBuf(codeBuf)
    result = codeBuf.mem
  except DynasmError as e:
    when defined(features.vancode.jitLog):
      stderr.writeLine "[jit-register] fib compile failed: ", e.msg
    jit.a.execBuf.destroy()
    return nil

proc compileProcRegisterAttempt(vm: Vm, theProc: Proc,
    isMain: bool, boxedFloats: bool): ForeignProc =
  ## Compile one register-bytecode proc to native code, or nil to
  ## keep interpreting it (unsupported shape/opcode, unresolvable
  ## call). Never raises for ordinary bail-outs.
  if theProc == nil or theProc.kind != pkNative or
     theProc.chunk == nil:
    return nil
  let cached = vm.getCachedOps(theProc.chunk)
  if cached == nil or cached.opcodes.len == 0: return nil
  let n = cached.opcodes.len
  when defined(features.vancode.jitLog):
    for pc in 0 ..< n:
      stderr.writeLine "[jit-register] procop ", theProc.name, " pc=", pc,
        " op=", cached.opcodes[pc], " dst=", cached.regDst(pc), " a=",
        cached.regA(pc), " b=", cached.regB(pc), " arg2=",
        cached.arg2[pc], " arg3=", cached.arg3[pc], " tgt=",
        cached.jumpTargets[pc]
  let frameSize = max(cached.frameSize, theProc.paramCount)
  if frameSize <= 0: return nil
  let chunk = theProc.chunk

  # Pre-scan: unsupported ops, unadmitted custom ops, and
  # unresolvable calls fail wholesale.
  var callTps = newSeq[Proc](n)
  for pc in 0 ..< n:
    let oc = cached.opcodes[pc]
    if oc in unsupportedRegOps:
      logBail("unsupported op " & $oc & " pc=" & $pc & " in " &
        theProc.name)
      return nil
    if oc notin {opcRNoop} and not jitRegAdmitted(oc):
      logBail("opcode not admitted " & $oc & " pc=" & $pc & " in " &
        theProc.name)
      return nil
    if oc == opcRCallD:
      let tp = resolveCallDirect(vm, theProc, cached, pc)
      if tp == nil:
        logBail("unresolved call " & $cached.arg2[pc].int & " pc=" &
          $pc & " op=" & $oc & " in " & theProc.name)
        return nil
      callTps[pc] = tp
    if oc in {opcRJump, opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse} and
       (cached.jumpTargets[pc] < 0 or cached.jumpTargets[pc] >= n):
      logBail("bad jump target " & $cached.jumpTargets[pc] & " pc=" &
        $pc & " op=" & $oc & " in " & theProc.name)
      return nil

  when defined(features.vancode.jitLog):
    block:
      let irm = recordIr(cached, 0, n, frameSize)
      let errs = verifyIr(irm)
      stderr.writeLine "[ir] ", theProc.name, " instrs=", irm.instrs.len,
        " values=", irm.values.len, " verifyErrors=", errs.len
      for e in errs:
        stderr.writeLine "[ir]   ", e

  # Kind dataflow: entry state seeded from declared param kinds,
  # meet at joins, iterate to fixpoint (kinds only degrade upward
  # through meet, so this terminates quickly on proc-sized CFGs).
  # Runs once to discover loop-head entry conversions, then again
  # with them applied on the preheader edges (see below).
  proc successors(pc: int): seq[int] =
    let oc = cached.opcodes[pc]
    case oc
    of opcRJump, opcRJumpBack:
      result.add(cached.jumpTargets[pc])
    of opcRReturnVal, opcRReturnVoid, opcRHalt:
      discard
    of opcRJumpIfTrue, opcRJumpIfFalse:
      result.add(cached.jumpTargets[pc])
      if pc + 1 < n: result.add(pc + 1)
    else:
      if pc + 1 < n:
        result.add(pc + 1)
  var inlineKinds = initTable[int, SlotKind]()
  for pc in 0 ..< n:
    if cached.opcodes[pc] == opcRCallD:
      let ik = inlineResultKind(vm, callTps[pc], theProc)
      if ik != skUnknown:
        inlineKinds[pc] = ik
  proc runDataflow(conv: Table[int, seq[tuple[slot: int32,
      tag: int32]]],
      convI: Table[int, seq[tuple[slot: int32,
      mask: int32]]] = initTable[int, seq[tuple[slot: int32,
      mask: int32]]]()): RegDataflowResult =
    var inStates = newSeq[seq[int]](n)
    var encInStates = newSeq[seq[EncodedMask]](n)
    var reached = newSeq[bool](n)
    var kindOut = newSeq[seq[int]](n)
    var encOut = newSeq[seq[EncodedMask]](n)
    block:
      var entry = newSeq[int](frameSize)
      var encEntry = newSeq[EncodedMask](frameSize)
      for i in 0 ..< frameSize: entry[i] = kBottom
      let pkinds = getProcParamKinds(theProc)
      for i in 0 ..< min(theProc.paramCount, frameSize):
        let pk = if i < pkinds.len: pkinds[i] else: tyAny.int32
        entry[i] = kindFromTypeId(pk).ord
        encEntry[i] = encodedFromParamKind(pk)
      inStates[0] = entry
      encInStates[0] = encEntry
      reached[0] = true
    var changed = true
    var passes = 0
    while changed and passes < 64:
      changed = false
      inc passes
      for pc in 0 ..< n:
        if not reached[pc]: continue
        var outSt = inStates[pc]
        let callTpPc = if cached.opcodes[pc] == opcRCallD: callTps[pc]
          else: nil
        var inlineRkPc = inlineKinds.getOrDefault(pc, skUnknown)
        if callTpPc != nil and inlineRkPc == skUnknown:
          # Seeded proof from the current argument kinds. On the
          # first pass around a loop this still sees the precise
          # entry kinds, so a loop-carried int accumulator keeps an
          # int result kind at the back-edge instead of degrading
          # through the tagged-return convention.
          let argcPc = (cached.arg3[pc] and 0xFF).int
          let seedPc = callArgKinds(inStates[pc], cached.regA(pc), argcPc)
          inlineRkPc = inlineSeededResultKind(vm, callTpPc, theProc, seedPc)
        transferKinds(cached.opcodes[pc], cached, pc, outSt,
          callTpPc, inlineRkPc, encInStates[pc], boxedFloats)
        var outEnc = encInStates[pc]
        transferEncodedKinds(cached.opcodes[pc], cached, pc,
          inStates[pc], outEnc, callTpPc, inlineRkPc, boxedFloats)
        if pc in convI:
          # Back-edge int-canonical conversion applied right after
          # this pc: raw float bits become raw ints (integral) or
          # tagged floats (box-on-failure in jitSlotFloatToInt).
          for (slotC, _) in convI[pc]:
            var m = encodedAt(outEnc, slotC.int)
            m.excl(efRawFloat)
            m.incl(efRawInt)
            m.incl(efTaggedFloat)
            outEnc.setEncoded(slotC.int, m)
            # The slot may now hold raw int bits, so a float kind
            # from the Move source must not survive into typed
            # consumers; the value kind is unknown from here on.
            outSt.setKind(slotC.int, skUnknown)
        kindOut[pc] = outSt
        encOut[pc] = outEnc
        for succ in successors(pc):
          if succ < 0 or succ >= n: continue
          var edgeSt = outSt
          var edgeEnc = outEnc
          if succ == pc + 1 and succ in conv:
            # Loop-head entry conversion on the preheader edge:
            # the slot arrives as raw float bits from here on.
            for (slotC, tagC) in conv[succ]:
              edgeSt.setKind(slotC.int, skFloat)
              edgeEnc.setEncoded(slotC.int, {efRawFloat})
          if not reached[succ]:
            reached[succ] = true
            inStates[succ] = edgeSt
            encInStates[succ] = edgeEnc
            changed = true
          else:
            var merged = inStates[succ]
            var diff = false
            for i in 0 ..< frameSize:
              let m = meetKind(merged[i], edgeSt[i])
              if m != merged[i]:
                merged[i] = m
                diff = true
            if diff:
              inStates[succ] = merged
              changed = true
            var mergedEnc = encInStates[succ]
            if joinEncodedState(mergedEnc, edgeEnc, frameSize):
              encInStates[succ] = mergedEnc
              changed = true
    result = (inStates: inStates, encInStates: encInStates,
      reached: reached, kindOut: kindOut, encOut: encOut)
  let firstRun = runDataflow(initTable[int, seq[tuple[slot: int32,
    tag: int32]]]())
  var inStates = firstRun.inStates
  var encInStates = firstRun.encInStates
  var reached = firstRun.reached
  var headConversions = initTable[int, seq[tuple[slot: int32,
    tag: int32]]]()
  var intConversions = initTable[int, seq[tuple[slot: int32,
    mask: int32]]]()
  # Loop-head entry conversions: a slot whose back-edge value is
  # already a float (raw or tagged) but whose first-entry value may
  # arrive in another encoding converts once on the preheader edge
  # via `jitDynToFloatBits`, after which the slot is raw float at
  # the header every lap. Only single-preheader heads whose sole
  # non-back-edge predecessor is the fallthrough pc qualify, so
  # the conversion placed before the head label runs exactly on
  # loop entry. The `tyAny` tag resolves tagged forms and decodes
  # raw ints through `dynToNumber`; it is only used when the
  # preheader mask excludes raw float bits (which `tyAny` would
  # misread as a huge int). The `tyFloat` tag covers preheader
  # masks that are already float-only.
  block:
    var preds = initTable[int, seq[int]]()
    var backs = initTable[int, seq[int]]()
    for pc in 0 ..< n:
      if not reached[pc]: continue
      for succ in successors(pc):
        if succ >= 0 and succ < n:
          preds.mgetOrPut(succ, @[]).add(pc)
      if cached.opcodes[pc] == opcRJumpBack:
        let h = cached.jumpTargets[pc]
        if h > 0 and h < n:
          backs.mgetOrPut(h, @[]).add(pc)
    for h, blist in backs.pairs:
      var nonBack: seq[int] = @[]
      for p in preds.getOrDefault(h):
        if not (cached.opcodes[p] == opcRJumpBack and
            cached.jumpTargets[p] == h):
          nonBack.add(p)
      if nonBack.len != 1 or nonBack[0] != h - 1: continue
      for s in 0 ..< frameSize:
        var backOk = true
        for pcB in blist:
          let bm = encodedAt(firstRun.encOut[pcB], s)
          if bm.len == 0 or
              (bm - {efRawFloat, efTaggedFloat}).len > 0:
            backOk = false
            break
        if not backOk: continue
        let preMask = encodedAt(firstRun.encOut[h - 1], s)
        let preKind = kindAt(firstRun.kindOut[h - 1], s)
        var tagC = 0'i32
        if preMask.len > 0 and efRawFloat notin preMask:
          tagC = tyAny.int32
        elif preKind == skFloat and preMask.len > 0 and
            (preMask - {efRawFloat, efTaggedFloat}).len == 0:
          tagC = tyFloat.int32
        else:
          continue
        if encodedAt(encInStates[h], s) == {efRawFloat}: continue
        headConversions.mgetOrPut(h, @[]).add((s.int32, tagC))
    # Back-edge int-canonical conversions: the mirror image for a
    # loop-carried unknown-kind slot whose head mask gains raw
    # float bits only from Moves inside the loop (preheader entry
    # is raw-float-free). Every other writer of the slot must
    # already be raw-float-free, the Move source masks must be
    # numeric-only, and converting integral floats to raw ints at
    # the Move (boxing failures tagged) keeps the slot canonical
    # at the header, so int-lane consumers stop bailing.
    for h, blist in backs.pairs:
      var nonBack: seq[int] = @[]
      for p in preds.getOrDefault(h):
        if not (cached.opcodes[p] == opcRJumpBack and
            cached.jumpTargets[p] == h):
          nonBack.add(p)
      if nonBack.len != 1 or nonBack[0] != h - 1: continue
      var backMax = h
      for pb in blist:
        if pb > backMax: backMax = pb
      for s in 0 ..< frameSize:
        # A headconv on this slot already canonicalizes it to raw
        # float at the header; an int conversion on the back-edge
        # would fight it (mixed head mask plus a call per lap).
        var hasHeadConv = false
        for (slotC, _) in headConversions.getOrDefault(h):
          if slotC == s.int32: hasHeadConv = true
        if hasHeadConv: continue
        let headMask = encodedAt(firstRun.encInStates[h], s)
        if efRawFloat notin headMask: continue
        if kindAt(firstRun.inStates[h], s) != skUnknown: continue
        let preMask = encodedAt(firstRun.encOut[h - 1], s)
        if preMask.len == 0 or efRawFloat in preMask: continue
        var found: seq[int] = @[]
        var allClean = true
        for pc2 in 0 ..< n:
          if not reached[pc2]: continue
          let oc2 = cached.opcodes[pc2]
          var isDef = false
          case oc2
          of opcRStoreG, opcRSetF, opcRSetI, opcRSetJ, opcRJump,
             opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse,
             opcRReturnVal, opcRReturnVoid, opcRHalt, opcRNoop,
             opcRTryBegin, opcRTryEnd, opcRThrow:
            discard
          of opcRCallD:
            isDef = callTps[pc2] != nil and callTps[pc2].hasResult
          else:
            let d2 = cached.regDst(pc2)
            isDef = d2 >= 0 and d2 < frameSize
          if not isDef or cached.regDst(pc2) != s: continue
          let wm = encodedAt(firstRun.encOut[pc2], s)
          if efRawFloat notin wm: continue
          if oc2 == opcRMove and h <= pc2 and pc2 <= backMax and
              kindAt(firstRun.kindOut[pc2], s) in {skUnknown, skFloat} and
              (wm - {efRawInt, efRawFloat, efTaggedInt,
                efTaggedFloat}).len == 0:
            found.add(pc2)
          else:
            allClean = false
            break
        if not allClean or found.len == 0: continue
        for pc2 in found:
          let wm = encodedAt(firstRun.encOut[pc2], s)
          var maskBits = 0'i32
          for f in wm:
            maskBits = maskBits or (1'i32 shl f.ord)
          let cand = (s.int32, maskBits)
          if cand notin intConversions.mgetOrPut(pc2, @[]):
            intConversions[pc2].add(cand)
  if headConversions.len > 0 or intConversions.len > 0:
    let rerun = runDataflow(headConversions, intConversions)
    inStates = rerun.inStates
    encInStates = rerun.encInStates
    reached = rerun.reached
  when defined(features.vancode.jitLog):
    for pc in 0 ..< n:
      if reached[pc]:
        stderr.writeLine "[jit-register] encop ", theProc.name, " pc=",
          pc, " op=", cached.opcodes[pc], " dst=",
          cached.regDst(pc), " dstEnc=",
          encodedAt(encInStates[pc], cached.regDst(pc)), " aEnc=",
          encodedAt(encInStates[pc], cached.regA(pc)), " bEnc=",
          encodedAt(encInStates[pc], cached.regB(pc))
    for h, convs in headConversions.pairs:
      stderr.writeLine "[jit-register] headconv ", theProc.name,
        " head=", h, " convs=", convs
    for pcI, convsI in intConversions.pairs:
      stderr.writeLine "[jit-register] intconv ", theProc.name,
        " pc=", pcI, " convs=", convsI

  # Pinned loop-carried slots (generalized dual-write pinning):
  # top-3 loop-carried slots in r13/r14/r15. Memory stays
  # authoritative (post-def reload in emitRange), so any def kind
  # qualifies; selection is by access score weighted by loop depth.
  var pinOf = initTable[int, int]()
  when defined(amd64):
    pinOf = selectPins(cached, 0, n - 1, frameSize,
      fragLiveIn(cached, frameSize))
  when defined(features.vancode.jitLog):
    if pinOf.len > 0:
      stderr.writeLine "[jit-register] pinned ", theProc.name,
        " slots=", pinOf
  let (lapSites, lapBackEdges) = computeLapSites(vm, cached, 0, n - 1,
    inStates, callTps, theProc, chunk, initTable[string, int]())
  let origFrameSize = frameSize
  var allocFrameSize = frameSize
  for pc in 0 ..< n:
    if cached.opcodes[pc] == opcRCallD and callTps[pc] != nil:
      let (okI, ccI, _) = inlineShapeEligible(vm, callTps[pc], theProc)
      if okI:
        allocFrameSize = max(allocFrameSize, origFrameSize + ccI.frameSize)
      if directCallEligible(callTps[pc], (cached.arg3[pc] and 0xFF).int):
        allocFrameSize = max(allocFrameSize,
          origFrameSize + callTps[pc].jitMaxLocal)
  var boxSlots = newSeq[bool](0)
  if boxedFloats:
    boxSlots = computeBoxSlots(cached, 0, n - 1, inStates,
      computeFloatRisky(cached, 0, n - 1, callTps, frameSize, @[]))
  var jit = initRegJit()
  var selfHoles: seq[int] = @[]
  try:
    var labelFor = initTable[int, int]()
    var nextLabel = 0
    var skipReturnAt = -1
    # Reserve label 0 for the proc top when a self tail call will
    # loop back to it (see the CallD tail conversion below).
    for pc in 0 ..< n:
      if cached.opcodes[pc] == opcRCallD and callTps[pc] == theProc and
         not isMain and pc + 1 < n and
         cached.opcodes[pc + 1] == opcRReturnVal and
         cached.regDst(pc + 1) == cached.regDst(pc):
        labelFor[0] = 0
        nextLabel = 1
        break
    for pc in 0 ..< n:
      let oc = cached.opcodes[pc]
      if oc in {opcRJump, opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse}:
        let tgt = cached.jumpTargets[pc]
        if tgt >= 0 and tgt notin labelFor:
          labelFor[tgt] = nextLabel
          inc nextLabel
    var ownerScript: Script = nil
    for _, s in vm.importedModules:
      if s.mainProc == theProc:
        ownerScript = s
        break
      for p in s.procs:
        if p == theProc:
          ownerScript = s
          break
      if ownerScript != nil:
        break
    nregPrologue(jit.a, pinOf.len)
    if boxedFloats:
      # Entry convention: bridge/interpreter packing delivers raw
      # float bits for float-declared params; box them in place so
      # every float slot in a boxed body travels tagged (tagged
      # input passes through jitBoxSlot unchanged).
      let pkinds0 = getProcParamKinds(theProc)
      for i in 0 ..< min(theProc.paramCount, origFrameSize):
        if i < pkinds0.len and pkinds0[i] == tyFloat.int32 and
            i < boxSlots.len and boxSlots[i]:
          nregCallSlotImm(jit.a, cast[pointer](jitBoxSlot),
            i, tyFloat.int32)
    for (sP, rP) in pinOf.pairs:
      nregPinLoadSlot(jit.a, sP, rP)
    var irmPlan = IrModule()
    if n <= 2048 and allocFrameSize <= 512:
      irmPlan = recordIr(cached, 0, n, allocFrameSize)
      if verifyIr(irmPlan).len > 0:
        irmPlan = IrModule()
      else:
        let sinkUsed = sinkObjects(irmPlan, cached, allocFrameSize)
        allocFrameSize += sinkUsed
        for insP in irmPlan.instrs.mitems:
          if insP.op == opcRCallD and insP.pc < callTps.len:
            let tpP = callTps[insP.pc]
            if tpP != nil:
              let intrP = regIntrinsicFor(tpP.name)
              if intrP.fn != nil and regIntrinsicArity(intrP.fn) > 0:
                insP.pureCall = true
        let licmUsed = licmHoist(irmPlan, cached, chunk, allocFrameSize,
          inStates, encInStates)
        allocFrameSize += licmUsed
        let ptrUsed = inductionPtr(irmPlan, cached, chunk, allocFrameSize,
          inStates, encInStates)
        allocFrameSize += ptrUsed
        when defined(features.vancode.jitLog):
          stderr.writeLine "[ir] licm ", theProc.name, " used=", licmUsed
        when defined(features.vancode.jitLog):
          stderr.writeLine "[ir] ptrbump ", theProc.name, " used=", ptrUsed
        when defined(features.vancode.jitLog):
          # SSA decision-gate probe: analysis only, no lowering.
          let ssaT0 = getMonoTime()
          let (ssaOk, ssaM, ssaStats) = convertSsa(irmPlan)
          let ssaUs = (getMonoTime() - ssaT0).inMicroseconds
          stderr.writeLine "[ssa-gate] proc=", theProc.name, " ok=", ssaOk,
            " instrs=", ssaStats.totalInstrs, " blocks=", ssaM.blocks.len,
            " phis=", ssaM.phiCount, " redundant=",
            ssaStats.redundantLoads, " invariant=",
            ssaStats.invariantArith, " loopCarried=",
            ssaStats.loopCarried, " peakLive=", ssaStats.peakLive,
            " sinkEscapes=", ssaStats.sinkEscapes, " us=", ssaUs
        when defined(features.vancode.jitLog):
          stderr.writeLine "[ir] sink ", theProc.name, " used=", sinkUsed
    emitRange(vm, jit, theProc, isMain, cached, chunk, ownerScript,
      nil, initTable[int, int](), inStates,
      callTps, labelFor, allocFrameSize, origFrameSize, 0, "", selfHoles,
      skipReturnAt, 0, n, @[], lapSites, lapBackEdges, boxedFloats,
      boxSlots, initTable[string, int](), encInStates, headConversions,
      intConversions, pinOf,
      initTable[int, tuple[items: int, len: int]](),
      initTable[int, int](), irmPlan)

  except FloatRiskBail:
    jit.a.execBuf.destroy()
    raise
  except RegBail as e:
    logBail(e.msg & " in " & theProc.name)
    jit.a.execBuf.destroy()
    return nil
  except DynasmError as e:
    logBail("dynasm error in " & theProc.name & ": " & e.msg)
    jit.a.execBuf.destroy()
    return nil

  var codeBuf = regJitFinish(jit)
  if selfHoles.len > 0 and codeBuf.length > 0:
    makeWritable(codeBuf.mem, codeBuf.mappedSize)
    for h in selfHoles:
      nregCallSelfPatch(codeBuf.mem, h, codeBuf.mem)
    makeExecutable(codeBuf.mem, codeBuf.mappedSize, codeBuf.length)
  if codeBuf.length == 0:
    logBail("empty code buffer in " & theProc.name)
    codeBuf.destroy()
    return nil
  when defined(features.vancode.jitLog):
    stderr.writeLine "[jit-register] compiled ", theProc.name,
      " frameSize=", frameSize, " instrs=", n
    let bytes = cast[ptr UncheckedArray[uint8]](codeBuf.mem)
    stderr.writeLine "[jit-register] proc code hex=",
      hexBytes(bytes.toOpenArray(0, codeBuf.length - 1), 2048)
  result = publishRegisterCode(theProc, codeBuf, allocFrameSize, vm, isMain,
    boxedFloats)

proc compileProcRegister*(vm: Vm, theProc: Proc,
    isMain = false): ForeignProc =
  ## Attempt ladder mirroring the stack frontend: raw floats first;
  ## a float-risk bridge bail retries boxed (float results travel
  ## tagged, so unknown-kind slots are unambiguous) instead of
  ## abandoning the proc to the interpreter.
  try:
    result = compileProcRegisterAttempt(vm, theProc, isMain, false)
  except FloatRiskBail as e:
    logBail(e.msg & " in " & theProc.name & " (retrying boxed)")
    try:
      result = compileProcRegisterAttempt(vm, theProc, isMain, true)
    except RegBail:
      result = nil

proc compileMainRegister*(vm: Vm, script: Script,
    main: Chunk): ForeignProc =
  ## Register-backend main-chunk compile (see the stack frontend's
  ## `compileMainHookImpl` for the lifetime rationale).
  if vm.jit.getOutput == nil: return nil
  let fake = Proc(name: "$main", kind: pkNative, chunk: main,
    paramCount: 0, hasResult: true, jitReturnString: true)
  fake.procId = -1
  script.mainProc = fake
  compileProcRegister(vm, fake, true)

proc resolveFragmentCall(vm: Vm, script: Script, chunk: Chunk,
    cached: CachedOps, pc: int): Proc =
  ## Callee for a direct call inside a fragment: same resolution as
  ## the register VM's `opcRCallD`, against the fragment's script.
  let procId = cached.arg2[pc].int
  let file = chunk.strings[(cached.arg3[pc] shr 16).uint16]
  var owner: Script = nil
  if file == chunk.file:
    owner = script
  elif file in vm.importedModules:
    owner = vm.importedModules[file]
  else:
    for _, s2 in vm.importedModules:
      if procId >= 0 and procId < s2.procs.len and
         s2.procs[procId].chunk != nil and
         s2.procs[procId].chunk.file == file:
        owner = s2
        break
  if owner != nil and procId >= 0 and procId < owner.procs.len:
    return owner.procs[procId]
  nil


proc fragLiveIn(cached: CachedOps, frameSize: int): seq[seq[bool]] =
  ## Backward liveness over the whole chunk: liveIn[pc][slot] is
  ## true when the slot's value at pc may be read later before
  ## being overwritten. Used to restrict fragment writeback
  ## kind-stability checks to slots live at the exit pc.
  ## Chunks containing try regions are treated conservatively
  ## (everything live everywhere) because handler edges are not
  ## in `jumpTargets`.
  let n = cached.opcodes.len
  result = newSeq[seq[bool]](n)
  for i in 0 ..< n:
    result[i] = newSeq[bool](frameSize)
  for pc in 0 ..< n:
    if cached.opcodes[pc] in {opcRTryBegin, opcRThrow}:
      for row in result.mitems:
        for v in row.mitems: v = true
      return
  var changed = true
  while changed:
    changed = false
    for pc in countdown(n - 1, 0):
      let oc = cached.opcodes[pc]
      let (uses, defs) = fragUsesDefs(oc, cached, pc)
      var liveOut = newSeq[bool](frameSize)
      template addSucc(tt: int) =
        if tt >= 0 and tt < n:
          for i in 0 ..< frameSize:
            if result[tt][i]: liveOut[i] = true
      case oc
      of opcRJump, opcRJumpBack:
        addSucc(cached.jumpTargets[pc])
      of opcRJumpIfTrue, opcRJumpIfFalse:
        addSucc(pc + 1)
        addSucc(cached.jumpTargets[pc])
      of opcRReturnVal, opcRReturnVoid, opcRHalt:
        discard
      else:
        addSucc(pc + 1)
      var newIn = liveOut
      for d in defs:
        if d >= 0 and d < frameSize: newIn[d] = false
      for u in uses:
        if u >= 0 and u < frameSize: newIn[u] = true
      if newIn != result[pc]:
        result[pc] = newIn
        changed = true

proc selectPins(cached: CachedOps, loPc, hiPc: int, frameSize: int,
    liveIn: seq[seq[bool]],
    hoistedAccess: Table[int, seq[int]] = initTable[int, seq[int]]()):
    Table[int, int] =
  ## Generalized dual-write pinning selection (x64 only): top-3
  ## loop-carried slots by access score weighted by loop depth.
  ## Memory stays authoritative (post-def reload in emitRange), so
  ## any slot qualifies; hoisted_global scratch slots pass their
  ## access pcs via hoistedAccess and qualify when accessed inside
  ## a back-edge range.
  result = initTable[int, int]()
  when defined(amd64):
    var backs: seq[tuple[top, back: int]] = @[]
    for pc in loPc .. hiPc:
      case cached.opcodes[pc]
      of opcRJump, opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse:
        let t = cached.jumpTargets[pc]
        if t >= loPc and t <= pc:
          backs.add((t, pc))
      else:
        discard
    proc depthOf(pc: int): int =
      for (t, b) in backs:
        if t <= pc and pc <= b: inc result
    var scores = initTable[int, int]()
    var carried = initTable[int, bool]()
    for pc in loPc .. hiPc:
      let w = 1 + depthOf(pc)
      let ocS = cached.opcodes[pc]
      # Only pin-aware reads benefit (loadSlot template and
      # float-lane pin operands); lane-internal memory reads do
      # not. Defs cost (dual-write + reload per def).
      let pinUse = ocS in {opcRMove, opcRJumpIfTrue, opcRJumpIfFalse,
        opcRReturnVal, opcRDynOp, opcRCallD, opcRAddI, opcRSubI,
        opcRMultI, opcRDivI, opcRModI, opcRNegI, opcREqI, opcRLessI,
        opcRGreaterI, opcREqB}
      let (uses, defs) = fragUsesDefs(ocS, cached, pc)
      if pinUse:
        for s in uses:
          if s >= 0 and s < frameSize:
            scores[s] = scores.getOrDefault(s, 0) + 2 * w
      for s in defs:
        if s >= 0 and s < frameSize:
          scores[s] = scores.getOrDefault(s, 0) - w
    for (t, b) in backs:
      if t < liveIn.len:
        for s in 0 ..< frameSize:
          if s < liveIn[t].len and liveIn[t][s] and
              not carried.getOrDefault(s, false):
            for pc in t .. b:
              if s in fragUsesDefs(cached.opcodes[pc], cached, pc).defs:
                carried[s] = true
                break
    for s, pcs in hoistedAccess.pairs:
      for pc in pcs:
        if depthOf(pc) > 0:
          carried[s] = true
          scores[s] = scores.getOrDefault(s, 0) + 2 * (1 + depthOf(pc))
    var cands: seq[tuple[slot, score: int]] = @[]
    for s, sc in scores.pairs:
      if carried.getOrDefault(s, false) and sc > 0:
        cands.add((s, sc))
    # Insertion sort by (score desc, slot asc); candidate lists are tiny.
    for i in 1 ..< cands.len:
      var j = i
      while j > 0 and (cands[j].score > cands[j - 1].score or
          (cands[j].score == cands[j - 1].score and
           cands[j].slot < cands[j - 1].slot)):
        swap(cands[j], cands[j - 1])
        dec j
    let pinRegs = [13, 14, 15]
    for i in 0 ..< min(pinRegs.len, cands.len):
      result[cands[i].slot] = pinRegs[i]

proc compileFragmentRegisterAttempt(vm: Vm, script: Script, chunk: Chunk,
    fragPtr: pointer, boxedFloats: bool): ForeignProc =
  ## Compile a recorded straight-line loop fragment to native code.
  ## The fragment runs over the caller's frame window: entry guards
  ## check each slot's current TypeId against the kinds sampled at
  ## recording time (mismatch returns int -2 without touching state,
  ## so the VM interprets that lap); otherwise the body loops
  ## natively until the exit conditional fires, stores results back
  ## through the window, and returns the exit pc as int. Fragments
  ## contain no calls or returns by construction (validated at
  ## recording); anything else here is a hard nil.
  var frag = cast[ptr LoopFragment](fragPtr)[]
  if frag.topPc < 0 or frag.backPc < frag.topPc or
     frag.exitPcs.len == 0:
    logBail("fragment shape invalid top=" & $frag.topPc & " back=" &
      $frag.backPc)
    return nil
  for ep in frag.exitPcs:
    if ep <= frag.backPc:
      logBail("fragment exit inside range exit=" & $ep & " back=" &
        $frag.backPc)
      return nil
  let cached = vm.getCachedOps(chunk)
  if cached == nil:
    logBail("fragment without cached ops")
    return nil
  let n = cached.opcodes.len
  if frag.backPc >= n:
    logBail("fragment back pc out of range back=" & $frag.backPc)
    return nil
  for ep in frag.exitPcs:
    if ep >= n:
      logBail("fragment exit out of range exit=" & $ep)
      return nil
  let frameSize = frag.frameSize
  if frameSize <= 0:
    logBail("fragment frame size invalid")
    return nil
  var allocFrameSize = frameSize
    ## Fragment frame plus inline scratch region (sized in the
    ## prescan below; pack/unpack still cover only frameSize).
  var callTps = newSeq[Proc](n)
  template fragReject(msg: string) =
    logBail(msg & " pc=" & $pc & " op=" & $oc & " in fragment " &
      $frag.topPc & ".." & $frag.backPc)
  for pc in frag.topPc .. frag.backPc:
    let oc = cached.opcodes[pc]
    if oc in unsupportedRegOps or
       oc in {opcRReturnVal, opcRReturnVoid, opcRHalt}:
      fragReject("unsupported op")
      return nil
    if not jitRegAdmitted(oc):
      fragReject("op not admitted")
      return nil
    if oc == opcRJump:
      let t = cached.jumpTargets[pc]
      if t == pc or t < frag.topPc:
        fragReject("bad jump target")
        return nil
      if t > frag.backPc and t notin frag.exitPcs:
        fragReject("jump escapes fragment")
        return nil
    if oc in {opcRJumpIfTrue, opcRJumpIfFalse}:
      let t = cached.jumpTargets[pc]
      if t <= pc:
        fragReject("backward conditional")
        return nil
      if t > frag.backPc and t notin frag.exitPcs:
        fragReject("conditional escapes fragment")
        return nil
    if oc == opcRJumpBack:
      let t = cached.jumpTargets[pc]
      if pc == frag.backPc:
        if t != frag.topPc:
          fragReject("back-edge mismatch")
          return nil
      elif t < frag.topPc or t >= pc:
        fragReject("bad inner back-edge")
        return nil
    if oc == opcRCallD:
      let tp = resolveFragmentCall(vm, script, chunk, cached, pc)
      if tp == nil:
        fragReject("unresolved fragment call")
        return nil
      callTps[pc] = tp
      let (okI, ccI, _) = inlineShapeEligible(vm, tp, nil)
      if okI:
        allocFrameSize = max(allocFrameSize, frameSize + ccI.frameSize)
      if directCallEligible(tp, (cached.arg3[pc] and 0xFF).int):
        allocFrameSize = max(allocFrameSize, frameSize + tp.jitMaxLocal)

  # Global hoisting (mirrors the stack trace tier): loop-carried
  # globals travel in scratch slots above the inline region
  # instead of paying a LoadG/StoreG bridge per lap. Skipped
  # when the body makes a non-inlined call (the callee could
  # observe or mutate the live global table behind the slots).
  var hoistedG = initTable[string, int]()
  var hoistedKindOf = initTable[string, SlotKind]()
  var hoistedTypeOf = initTable[string, int32]()
  var hoistedNames: seq[string] = @[]
  var hoistedKinds: seq[int32] = @[]
  var hoistedSlots: seq[int] = @[]
  var mayHoist = true
  for pc in frag.topPc .. frag.backPc:
    if cached.opcodes[pc] == opcRCallD:
      let tp2 = callTps[pc]
      if tp2 != nil:
        if not inlineProvenEligible(vm, tp2, nil): mayHoist = false
    elif cached.opcodes[pc] == opcRCallI:
      mayHoist = false
  if mayHoist:
    # Hoisting is keyed by global name, not chunk-local gid, so
    # globals touched only inside inlined leaf bodies (xrand's
    # xs in montecarlo) hoist too: scan proven-inlined callees'
    # bodies one level down (leaf shapes admit no nested native
    # calls, so one level is exhaustive for inlined code).
    proc addHoisted(gname: string) =
      if gname in vm.globals and gname notin hoistedG:
        hoistedG[gname] = allocFrameSize
        hoistedNames.add(gname)
        let gv = vm.globals[gname]
        let gt = if gv == nil: tyNil.int32 else: gv.typeId.int32
        hoistedKinds.add(gt)
        hoistedKindOf[gname] = kindFromTypeId(gt)
        hoistedTypeOf[gname] = gt
        hoistedSlots.add(allocFrameSize)
        inc allocFrameSize
    for pc in frag.topPc .. frag.backPc:
      let oc2 = cached.opcodes[pc]
      if oc2 in {opcRLoadG, opcRStoreG}:
        addHoisted(chunk.strings[cached.arg2[pc].int.uint16])
      elif oc2 == opcRCallD:
        let tp2 = callTps[pc]
        if tp2 != nil and tp2.chunk != nil and
            inlineProvenEligible(vm, tp2, nil):
          let cc2 = vm.getCachedOps(tp2.chunk)
          for pc3 in 0 ..< cc2.opcodes.len:
            if cc2.opcodes[pc3] in {opcRLoadG, opcRStoreG}:
              addHoisted(tp2.chunk.strings[
                cc2.arg2[pc3].int.uint16])

  # Hoisted-global kind stability (pre-fixpoint producer scan): an
  # in-body StoreG whose producing ops cannot prove the sampled
  # global type corrupts the global at exit writeback (raw float
  # bits read back as huge ints, the phase-change class) and would
  # poison the fixpoint's hoisted-kind override. Drop such globals
  # from hoisting before kind analysis so their LoadG results stay
  # skUnknown and lane selection guards them.
  block:
    proc producerKind(oc: Opcode, a2: int64): SlotKind =
      case oc
      of opcRLoadI, opcRAddI, opcRSubI, opcRMultI, opcRDivI,
         opcRModI, opcRNegI:
        skInt
      of opcRLoadF, opcRAddF, opcRSubF, opcRMultF, opcRDivF,
         opcRNegF:
        skFloat
      of opcREqB, opcREqI, opcRLessI, opcRGreaterI, opcREqF,
         opcRLessF, opcRGreaterF, opcREqS, opcRInvB:
        skBool
      of opcRLoadS, opcRLoadPointer, opcRLoadProc, opcRLoadJNil,
         opcRConstrArray, opcRConstrObj:
        skRef
      of opcRDynOp:
        let dop = DynOpId(a2.int32)
        if dop in {dopEq, dopNe, dopLt, dopGt, dopLe, dopGe, dopNot}:
          skBool
        elif dop in {dopBitAnd, dopBitOr, dopBitXor, dopShl, dopShr,
            dopUshr, dopBitNot}:
          skInt
        elif dop in {dopSub, dopMul, dopDiv, dopMod, dopPow, dopNeg,
            dopPos}:
          # DynOp arith results are always float-kind values (the
          # `dynOpResultKind` audit): a float-sampled global stored
          # from `sign = -sign` stays float across laps and hoists.
          skFloat
        else:
          skUnknown
      else:
        skUnknown
    proc isDefP(cc: CachedOps, q: int): bool =
      case cc.opcodes[q]
      of opcRStoreG, opcRSetF, opcRSetI, opcRSetJ, opcRJump,
         opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse,
         opcRReturnVal, opcRReturnVoid, opcRHalt, opcRNoop,
         opcRTryBegin, opcRTryEnd, opcRThrow:
        false
      else:
        let d0 = cc.regDst(q)
        d0 >= 0 and d0 < frameSize
    proc hoistCompat(gt: int32, vk: SlotKind): bool =
      case gt
      of tyInt.int32: vk == skInt
      of tyBool.int32: vk == skBool
      of tyFloat.int32: vk == skFloat
      of tyNil.int32: vk == skRef
      else: vk in {skInt, skRef}
    proc storeValueOk(pc: int, gt: int32, gid: int, slot: int): bool =
      # Backward last-def scan: the closest preceding def of the
      # value slot decides (temp slots are reused across unrelated
      # computations in the same lap). LoadG of the same global
      # stops the scan compatible (the slot then holds the global's
      # own sampled-kind value); Inc/Dec skip through. With no def
      # before the store, the previous lap's last def (wrap segment)
      # decides; with none at all the entry value carries the
      # sampled kind by construction.
      var q = pc - 1
      while q >= frag.topPc:
        if isDefP(cached, q) and cached.regDst(q) == slot:
          let ocq = cached.opcodes[q]
          if ocq == opcRLoadG and cached.arg2[q].int == gid:
            return true
          if ocq notin {opcRInc, opcRDec}:
            return hoistCompat(gt, producerKind(ocq, cached.arg2[q]))
        dec q
      var q2 = frag.backPc
      while q2 > pc:
        if isDefP(cached, q2) and cached.regDst(q2) == slot:
          let ocq = cached.opcodes[q2]
          if ocq == opcRLoadG and cached.arg2[q2].int == gid:
            return true
          if ocq notin {opcRInc, opcRDec}:
            return hoistCompat(gt, producerKind(ocq, cached.arg2[q2]))
        dec q2
      true
    var unstableH = initTable[string, bool]()
    for pc in frag.topPc .. frag.backPc:
      if cached.opcodes[pc] == opcRStoreG:
        let gn = chunk.strings[cached.arg2[pc].int.uint16]
        if gn in hoistedG and
            not storeValueOk(pc, hoistedTypeOf[gn],
              cached.arg2[pc].int, cached.regDst(pc)):
          unstableH[gn] = true
    # Globals stored from inlined leaf bodies are not scanned: the
    # flow-insensitive producer scan cannot separate reaching defs
    # from temp-slot reuse there (rand's xorshift seed store would
    # misread as unknown and lose montecarlo's leaf hoisting).
    if unstableH.len > 0 and hoistedSlots.len > 0:
      let baseH = hoistedSlots[0]
      var keepNames: seq[string] = @[]
      var keepKinds: seq[int32] = @[]
      for iH, gnH in hoistedNames:
        if gnH in unstableH:
          hoistedKindOf.del(gnH)
          hoistedTypeOf.del(gnH)
          continue
        keepNames.add(gnH)
        keepKinds.add(hoistedKinds[iH])
      hoistedNames = keepNames
      hoistedKinds = keepKinds
      hoistedSlots = @[]
      hoistedG.clear()
      for iH in 0 ..< keepNames.len:
        hoistedG[keepNames[iH]] = baseH + iH
        hoistedSlots.add(baseH + iH)
      allocFrameSize = baseH + keepNames.len

  # Kind analysis over the range, seeded from sampled kinds at the
  # top and merged around the back-edge to a fixpoint.
  var inStates = newSeq[seq[int]](n)
  var encInStates = newSeq[seq[EncodedMask]](n)
  block:
    var entry = newSeq[int](frameSize)
    var encEntry = newSeq[EncodedMask](frameSize)
    for i in 0 ..< frameSize:
      entry[i] = (if i < frag.kinds.len: kindFromTypeId(frag.kinds[i])
                  else: skUnknown).ord
      if i < frag.kinds.len:
        encEntry[i] = encodedFromSampleKind(frag.kinds[i], boxedFloats)
    inStates[frag.topPc] = entry
    encInStates[frag.topPc] = encEntry
  proc fragSuccessors(pc: int): seq[int] =
    let oc = cached.opcodes[pc]
    let tgt = cached.jumpTargets[pc]
    case oc
    of opcRJump:
      if tgt >= frag.topPc and tgt <= frag.backPc: result.add(tgt)
    of opcRJumpBack:
      if tgt >= frag.topPc and tgt <= frag.backPc: result.add(tgt)
    of opcRJumpIfTrue, opcRJumpIfFalse:
      if pc + 1 <= frag.backPc: result.add(pc + 1)
      if tgt >= frag.topPc and tgt <= frag.backPc: result.add(tgt)
    else:
      if pc + 1 <= frag.backPc: result.add(pc + 1)
  var inlineKinds = initTable[int, SlotKind]()
  for pc in frag.topPc .. frag.backPc:
    if cached.opcodes[pc] == opcRCallD:
      let ik = inlineResultKind(vm, callTps[pc], nil)
      if ik != skUnknown:
        inlineKinds[pc] = ik
  var changed = true
  var passes = 0
  while changed and passes < 64:
    changed = false
    inc passes
    for pc in frag.topPc .. frag.backPc:
      if inStates[pc].len == 0: continue
      var st = inStates[pc]
      let fragCallTp = if cached.opcodes[pc] == opcRCallD: callTps[pc]
        else: nil
      var fragInlineRk = inlineKinds.getOrDefault(pc, skUnknown)
      if fragCallTp != nil and fragInlineRk == skUnknown:
        let fragArgc = (cached.arg3[pc] and 0xFF).int
        let fragSeed = callArgKinds(inStates[pc], cached.regA(pc),
          fragArgc)
        fragInlineRk = inlineSeededResultKind(vm, fragCallTp, nil,
          fragSeed)
      transferKinds(cached.opcodes[pc], cached, pc, st,
        fragCallTp, fragInlineRk, encInStates[pc], boxedFloats)
      var outEnc = encInStates[pc]
      transferEncodedKinds(cached.opcodes[pc], cached, pc,
        inStates[pc], outEnc, fragCallTp, fragInlineRk, boxedFloats)
      if cached.opcodes[pc] == opcRLoadG:
        # Hoisted globals carry their sampled kind into the body
        # so lane selection sees the steady-state types.
        let hgName2 = chunk.strings[cached.arg2[pc].int.uint16]
        if hgName2 in hoistedKindOf:
          st.setKind(cached.regDst(pc), hoistedKindOf[hgName2])
          outEnc.setEncoded(cached.regDst(pc),
            encodedFromHoistedKind(hoistedTypeOf[hgName2], boxedFloats))
      for succ in fragSuccessors(pc):
        if inStates[succ].len == 0:
          inStates[succ] = st
          encInStates[succ] = outEnc
          changed = true
        else:
          var merged = inStates[succ]
          for i in 0 ..< frameSize:
            let sv = if i < st.len: st[i] else: kBottom
            let m = meetKind(merged[i], sv)
            if m != merged[i]:
              merged[i] = m
              changed = true
          inStates[succ] = merged
          var mergedEnc = encInStates[succ]
          if joinEncodedState(mergedEnc, outEnc, frameSize):
            encInStates[succ] = mergedEnc
            changed = true

  # Writeback stability: at every exit, slots live at the exit
  # pc must have analysis kinds pack-compatible with their
  # sampled kinds, or the closure's unpack would mis-decode a
  # flipped live slot on resume. Dead slots (temps recycled with
  # other kinds along the lap) are exempt: writeback may corrupt
  # them, but they are overwritten before any read, and the next
  # lap's entry guard rechecks sampled kinds anyway. Tagged
  # content always unroots correctly, so unknown sources
  # (globals, fields) are fine for int/bool slots; precise wrong
  # kinds are not.
  var fragSeeds = newSeq[bool](frameSize)
  for i in 0 ..< min(frag.kinds.len, frameSize):
    fragSeeds[i] = frag.kinds[i] == tyFloat.int32
  let fragRisky = computeFloatRisky(cached, frag.topPc, frag.backPc,
    callTps, frameSize, fragSeeds)
  var fragBox = newSeq[bool](0)
  if boxedFloats:
    fragBox = computeBoxSlots(cached, frag.topPc, frag.backPc,
      inStates, fragRisky)
  when defined(features.vancode.jitLog):
    for pc in frag.topPc .. frag.backPc:
      stderr.writeLine "[jit-register] fragop pc=", pc, " op=",
        cached.opcodes[pc], " dst=", cached.regDst(pc), " a=",
        cached.regA(pc), " b=", cached.regB(pc), " arg2=",
        cached.arg2[pc], " arg3=", cached.arg3[pc], " dstKind=",
        kindAt(inStates[pc], cached.regDst(pc)), " aKind=",
        kindAt(inStates[pc], cached.regA(pc)), " bKind=",
        kindAt(inStates[pc], cached.regB(pc)), " dstEnc=",
        encodedAt(encInStates[pc], cached.regDst(pc)), " aEnc=",
        encodedAt(encInStates[pc], cached.regA(pc)), " bEnc=",
        encodedAt(encInStates[pc], cached.regB(pc))
  let liveIn = fragLiveIn(cached, frameSize)
  # Snapshot-exit (deopt) eligibility per pc: every live-in slot's
  # encoded mask must decode unambiguously (no slot with both raw
  # numeric forms). Modes: 0 = unroot/sampled fallback, 1 = rawInt,
  # 2 = rawFloat, 3 = rawBool.
  var fragDeoptModes = initTable[int, seq[tuple[slot: int, mode: int]]]()
  for pc in frag.topPc .. frag.backPc:
    var modes: seq[tuple[slot: int, mode: int]] = @[]
    var okD = true
    for i in 0 ..< frameSize:
      if i >= liveIn[pc].len or not liveIn[pc][i]: continue
      let m = encodedAt(encInStates[pc], i)
      let rawN = (if efRawInt in m: 1 else: 0) +
        (if efRawBool in m: 1 else: 0) +
        (if efRawFloat in m: 1 else: 0)
      if rawN > 1:
        okD = false
        break
      let mode = if efRawInt in m: 1
        elif efRawFloat in m: 2
        elif efRawBool in m: 3
        else: 0
      modes.add((i, mode))
    if okD:
      fragDeoptModes[pc] = modes
  # Fragment pinning selection (dual-write; see selectPins).
  var hoistedAccess = initTable[int, seq[int]]()
  for (gn, slotH) in hoistedG.pairs:
    var pcsH: seq[int] = @[]
    for pc in frag.topPc .. frag.backPc:
      if cached.opcodes[pc] in {opcRLoadG, opcRStoreG} and
          chunk.strings[cached.arg2[pc].int.uint16] == gn:
        pcsH.add(pc)
    hoistedAccess[slotH] = pcsH
  let fragPinOf = selectPins(cached, frag.topPc, frag.backPc, frameSize,
    liveIn, hoistedAccess)
  when defined(features.vancode.jitLog):
    if fragPinOf.len > 0:
      stderr.writeLine "[jit-register] frag pinned top=", frag.topPc,
        " slots=", fragPinOf
  for pc in frag.topPc .. frag.backPc:
    let oc = cached.opcodes[pc]
    if (oc in {opcRJumpIfTrue, opcRJumpIfFalse} and
        cached.jumpTargets[pc] in frag.exitPcs) or
       (oc == opcRJump and cached.jumpTargets[pc] in frag.exitPcs):
      let st = inStates[pc]
      let live = liveIn[cached.jumpTargets[pc]]
      for i in 0 ..< frameSize:
        if i >= frag.kinds.len or not live[i]: continue
        let sampled = frag.kinds[i]
        let ak = if i < st.len and st[i] >= 0: SlotKind(st[i])
                 else: skUnknown
        var bad = case sampled
          of tyInt.int32: ak in {skBool, skFloat, skRef}
          of tyBool.int32: ak in {skInt, skFloat, skRef}
          of tyFloat.int32: ak in {skInt, skBool, skRef}
          of tyNil.int32: ak notin {skRef}
          else: ak in {skBool, skFloat}
        # Unknown+risky slots may hold raw float bits: writeback by
        # sampled kind would reinterpret them (int/bool/any decode
        # wrong); only a float-sampled slot decodes bits correctly.
        # (Boxed fragments write tagged floats, which unpack by
        # unroot instead, so the clause is skipped there.)
        if not bad and ak == skUnknown and
            sampled != tyFloat.int32 and fragRisky[i] and
            not (boxedFloats and i < fragBox.len and fragBox[i]):
          bad = true
        if bad:
          logBail("fragment stability reject slot=" & $i &
            " sampled=" & $sampled & " ak=" & $ak & " pc=" & $pc)
          return nil

  # Fragment array-receiver specialization (guard-hoisted direct
  # loads): GetDyn receivers whose value is loop-invariant —
  # the entry value (never defined in the lap) or a global loaded
  # by LoadG and never stored in the body — validate once at
  # closure entry (failure returns the -2 guard protocol and the
  # lap interprets); in-loop loads then skip receiver resolution
  # with a per-access bounds check and bridge fallback. Any store
  # op in the body disqualifies all receivers (items may realloc).
  var fragDirect = initTable[int, tuple[items: int, len: int]]()
  var fragSpecSlots: seq[tuple[recv, items, len: int]] = @[]
  var fragSpecGlobals: seq[tuple[gname: string, items, len: int]] = @[]
  if not boxedFloats:
    block:
      proc isDefD(q: int): bool =
        let ocq = cached.opcodes[q]
        case ocq
        of opcRStoreG, opcRSetF, opcRSetI, opcRSetJ, opcRJump,
           opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse,
           opcRReturnVal, opcRReturnVoid, opcRHalt, opcRNoop,
           opcRTryBegin, opcRTryEnd, opcRThrow:
          false
        of opcRCallD:
          callTps[q] != nil and callTps[q].hasResult
        else:
          let d2 = cached.regDst(q)
          d2 >= 0 and d2 < frameSize
      var hasStoreD = false
      var storedGidsD = initTable[int, bool]()
      for q in frag.topPc .. frag.backPc:
        case cached.opcodes[q]
        of opcRSetDyn, opcRSetI, opcRSetJ:
          hasStoreD = true
        of opcRStoreG:
          storedGidsD[cached.arg2[q].int] = true
        else:
          discard
      if not hasStoreD:
        proc specForSlot(recv: int): tuple[items: int, len: int] =
          for t in fragSpecSlots:
            if t.recv == recv: return (t.items, t.len)
          let itemsS = allocFrameSize
          let lenS = allocFrameSize + 1
          allocFrameSize += 2
          fragSpecSlots.add((recv, itemsS, lenS))
          (itemsS, lenS)
        proc specForGlobal(gid: int): tuple[items: int, len: int] =
          let gname = chunk.strings[gid.uint16]
          for t in fragSpecGlobals:
            if t.gname == gname: return (t.items, t.len)
          let itemsS = allocFrameSize
          let lenS = allocFrameSize + 1
          allocFrameSize += 2
          fragSpecGlobals.add((gname, itemsS, lenS))
          (itemsS, lenS)
        for q in frag.topPc .. frag.backPc:
          if cached.opcodes[q] != opcRGetDyn: continue
          let recv = cached.regA(q)
          let keyS = cached.arg2[q].int
          if recv < 0 or recv >= frameSize or keyS < 0 or
              keyS >= frameSize: continue
          if kindAt(inStates[q], keyS) != skInt: continue
          var defCount = 0
          var loadGGid = -1
          var qualifies = true
          for qq in frag.topPc .. frag.backPc:
            if not isDefD(qq) or cached.regDst(qq) != recv: continue
            inc defCount
            if cached.opcodes[qq] == opcRLoadG:
              let g = cached.arg2[qq].int
              if loadGGid < 0:
                loadGGid = g
              elif loadGGid != g:
                qualifies = false
            else:
              qualifies = false
          if not qualifies: continue
          if defCount == 0:
            # Entry value: sampled array kind required.
            if recv >= frag.kinds.len or
                frag.kinds[recv] != tyArrayObject.int32: continue
            fragDirect[q] = specForSlot(recv)
          elif loadGGid >= 0 and
              loadGGid notin storedGidsD:
            fragDirect[q] = specForGlobal(loadGGid)
  let (fragLapSites, fragLapBacks) = computeLapSites(vm, cached,
    frag.topPc, frag.backPc, inStates, callTps, nil, chunk, hoistedG)
  var jit = initRegJit()
  var sinkFieldsF: seq[SunkField] = @[]
  var elemSpecF: seq[tuple[recv: int, gname: string]] = @[]
  try:
    var labelFor = initTable[int, int]()
    labelFor[frag.topPc] = 0
    var nextLbl = 1
    for q in frag.topPc .. frag.backPc:
      let qoc = cached.opcodes[q]
      if qoc in {opcRJump, opcRJumpIfTrue, opcRJumpIfFalse,
                 opcRJumpBack}:
        let t = cached.jumpTargets[q]
        if t >= frag.topPc and t <= frag.backPc and t notin labelFor:
          labelFor[t] = nextLbl
          inc nextLbl
    var exitLblFor = initTable[int, int]()
    for ep in frag.exitPcs:
      exitLblFor[ep] = nextLbl
      inc nextLbl
    var deoptLblFor = initTable[int, int]()
    for pc in frag.topPc .. frag.backPc:
      if pc in fragDeoptModes:
        deoptLblFor[pc] = nextLbl
        inc nextLbl
    proc labelOf(t: int): int =
      labelFor.getOrDefault(t, -1)
    nregPrologue(jit.a, fragPinOf.len)
    for (sP, rP) in fragPinOf.pairs:
      nregPinLoadSlot(jit.a, sP, rP)
    var irmPlanF = IrModule()
    if frag.backPc - frag.topPc + 1 <= 2048 and allocFrameSize <= 512:
      irmPlanF = recordIr(cached, frag.topPc, frag.backPc + 1, allocFrameSize)
      if verifyIr(irmPlanF).len > 0:
        irmPlanF = IrModule()
      else:
        let (usedF, fieldsF) = sinkFragmentObjects(irmPlanF, allocFrameSize,
          inStates, encInStates, liveIn[frag.topPc])
        allocFrameSize += usedF
        sinkFieldsF = fieldsF
        when defined(features.vancode.jitLog):
          stderr.writeLine "[ir] fragment sink top=", frag.topPc,
            " used=", usedF, " fields=", fieldsF.len
        for insP in irmPlanF.instrs.mitems:
          if insP.op == opcRCallD and insP.pc < callTps.len:
            let tpP = callTps[insP.pc]
            if tpP != nil:
              let intrP = regIntrinsicFor(tpP.name)
              if intrP.fn != nil and regIntrinsicArity(intrP.fn) > 0:
                insP.pureCall = true
        let licmUsedF = licmHoist(irmPlanF, cached, chunk, allocFrameSize,
          inStates, encInStates)
        allocFrameSize += licmUsedF
        let ptrUsedF = inductionPtr(irmPlanF, cached, chunk,
          allocFrameSize, inStates, encInStates)
        allocFrameSize += ptrUsedF
        when defined(features.vancode.jitLog):
          stderr.writeLine "[ir] fragment licm top=", frag.topPc,
            " used=", licmUsedF
        when defined(features.vancode.jitLog):
          stderr.writeLine "[ir] fragment ptrbump top=", frag.topPc,
            " used=", ptrUsedF
        when defined(features.vancode.jitLog):
          # SSA decision-gate probe: analysis only, no lowering.
          let ssaT0 = getMonoTime()
          let (ssaOkF, ssaMF, ssaStatsF) = convertSsa(irmPlanF)
          let ssaUsF = (getMonoTime() - ssaT0).inMicroseconds
          stderr.writeLine "[ssa-gate] fragment top=", frag.topPc,
            " ok=", ssaOkF, " instrs=", ssaStatsF.totalInstrs,
            " blocks=", ssaMF.blocks.len, " phis=", ssaMF.phiCount,
            " redundant=", ssaStatsF.redundantLoads, " invariant=",
            ssaStatsF.invariantArith, " loopCarried=",
            ssaStatsF.loopCarried, " peakLive=", ssaStatsF.peakLive,
            " sinkEscapes=", ssaStatsF.sinkEscapes, " us=", ssaUsF
        elemSpecF = elemIntSpec(irmPlanF, cached, chunk, inStates)
        when defined(features.vancode.jitLog):
          stderr.writeLine "[ir] fragment elemspec top=", frag.topPc,
            " specs=", elemSpecF.len
    var fragHoles: seq[int] = @[]
    var fragSkip = -1
    emitRangeTrace(vm, jit, nil, false, cached, chunk, script,
      addr frag, exitLblFor, inStates, callTps, labelFor,
      allocFrameSize, frameSize, 0, "", fragHoles, fragSkip,
      frag.topPc, frag.backPc + 1, fragSeeds, fragLapSites, fragLapBacks,
      boxedFloats, fragBox, hoistedG, encInStates,
      fragDirect = fragDirect, fragDeopt = deoptLblFor,
      pinOf = fragPinOf, irmIn = irmPlanF)
    # Side-exit stubs: each exit edge jumps to its stub with any
    # condition consumed; report that exit pc and return.
    for ep in frag.exitPcs:
      nregLabel(jit.a, exitLblFor[ep])
      nregPopPins(jit.a, fragPinOf.len)
      nregReturnImm(jit.a, ep.int64)
    # Snapshot-exit (deopt) stubs: report `-jitDeoptBase - pc`; the
    # closure materializes live slots at pc and the VM resumes
    # interpreting there.
    for pcD, lblD in deoptLblFor:
      nregLabel(jit.a, lblD)
      nregPopPins(jit.a, fragPinOf.len)
      nregReturnImm(jit.a, (-jitDeoptBase - pcD).int64)
  except FloatRiskBail:
    jit.a.execBuf.destroy()
    raise
  except RegBail as e:
    logBail(e.msg & " in fragment " & $frag.topPc & ".." & $frag.backPc)
    jit.a.execBuf.destroy()
    return nil
  except DynasmError as e:
    logBail("dynasm error in fragment " & $frag.topPc & ".." &
      $frag.backPc & ": " & e.msg)
    jit.a.execBuf.destroy()
    return nil

  var codeBuf = regJitFinish(jit)
  if codeBuf.length == 0:
    logBail("empty code buffer in fragment " & $frag.topPc & ".." &
      $frag.backPc)
    codeBuf.destroy()
    return nil
  jitTrackCodeBuf(codeBuf.mem, codeBuf.length)
  jitTrackNimBuf(codeBuf)
  let codePtr = cast[pointer](codeBuf.mem)
  when defined(features.vancode.jitLog):
    stderr.writeLine "[jit-register] fragment code len=",
      codeBuf.length, " ptr=", cast[int](codePtr)
    let bytes = cast[ptr UncheckedArray[uint8]](codePtr)
    stderr.writeLine "[jit-register] fragment code hex=",
      hexBytes(bytes.toOpenArray(0, codeBuf.length - 1), 512)
  let kindsCopy = frag.kinds
  let boxedF = boxedFloats
  let fragBoxF = fragBox
  let liveInTopF = liveIn[frag.topPc]
  let hoistedNamesF = hoistedNames
  let hoistedKindsF = hoistedKinds
  let hoistedSlotsF = hoistedSlots
  let fragSpecSlotsF = fragSpecSlots
  let fragSpecGlobalsF = fragSpecGlobals
  let sinkFieldsF2 = sinkFieldsF
  let elemSpecF2 = elemSpecF
  let vmPtrF = cast[pointer](vm)
  let frameSizeF = frameSize
  let allocFrameSizeF = allocFrameSize
  let exitPcsF = frag.exitPcs
  let fragDeoptModesF = fragDeoptModes
  result = proc (args: StackView, argc: int): Value {.closure.} =
    # Entry guard + pack, by sampled kind per slot. The buffer is
    # allocFrameSizeF wide (fragment window + inline scratch);
    # only the window slots are packed/unpacked.
    var flat = newSeq[int64](allocFrameSizeF)
    when defined(features.vancode.jitLog):
      inc fragEntries
      if fragEntries mod 1_000_000 == 0:
        stderr.writeLine "[jit-register] fragments entries=",
          fragEntries, " guardFails=", fragGuardFails, " runs=",
          fragRuns, " deopts=", fragDeopts
    for i in 0 ..< frameSizeF:
      let v = args[i]
      let actual = if v == nil: tyNil.int32 else: v.typeId.int32
      let want = if i < kindsCopy.len: kindsCopy[i] else: tyAny.int32
      # Entry guard covers live-in slots only: dead temps hold
      # stale values whose kinds vary lap to lap, and the body
      # overwrites them before any read.
      if actual != want and i < liveInTopF.len and liveInTopF[i]:
        when defined(features.vancode.jitLog):
          inc fragGuardFails
          if fragGuardFails mod 1_000_000 == 0:
            stderr.writeLine "[jit-register] fragment guardFails=",
              fragGuardFails, " entries=", fragEntries
        return initValue(-2'i64)
      flat[i] =
        if v == nil: jitRootValue(nil)
        else:
          # Mismatched slots reach here only when dead at loop top
          # (guard above returns -2 for live-in mismatches); pack
          # them by actual kind -- the body overwrites them before
          # any read, so the bits are never decoded.
          case (if actual == want: want else: actual)
          of tyInt.int32: v.intVal
          of tyBool.int32: v.boolVal.ord.int64
          of tyFloat.int32:
            if boxedF and actual == want and i < fragBoxF.len and
                fragBoxF[i]:
              jitRootValue(v)
            else: cast[int64](v.floatVal)
          else: jitRootValue(v)
    let vxF = cast[Vm](vmPtrF)
    for h in 0 ..< hoistedSlotsF.len:
      let gv = if hoistedNamesF[h] in vxF.globals:
        vxF.globals[hoistedNamesF[h]] else: nil
      let actualH = if gv == nil: tyNil.int32 else: gv.typeId.int32
      if actualH != hoistedKindsF[h]:
        return initValue(-2'i64)
      flat[hoistedSlotsF[h]] = case hoistedKindsF[h]
        of tyInt.int32: gv.intVal
        of tyBool.int32: gv.boolVal.ord.int64
        of tyFloat.int32:
          if boxedF: jitRootValue(gv)
          else: cast[int64](gv.floatVal)
        else: jitRootValue(gv)
    # Array-receiver specialization validation (guard-hoisted
    # direct loads): cache items pointer + length per validated
    # receiver; any non-array makes the whole entry guard fail
    # and the lap interprets.
    for (recvS, itemsS, lenS) in fragSpecSlotsF:
      let rv = args[recvS]
      if rv == nil or rv.typeId != tyArrayObject:
        return initValue(-2'i64)
      let arrObj = rv.objectVal
      if arrObj == nil or arrObj.isForeign or arrObj.fields.len == 0:
        return initValue(-2'i64)
      flat[itemsS] = cast[int64](addr arrObj.fields[0])
      flat[lenS] = arrObj.fields.len.int64
    for (gnameS, itemsS, lenS) in fragSpecGlobalsF:
      let gv = if gnameS in vxF.globals: vxF.globals[gnameS] else: nil
      if gv == nil or gv.typeId != tyArrayObject:
        return initValue(-2'i64)
      let arrObj = gv.objectVal
      if arrObj == nil or arrObj.isForeign or arrObj.fields.len == 0:
        return initValue(-2'i64)
      flat[itemsS] = cast[int64](addr arrObj.fields[0])
      flat[lenS] = arrObj.fields.len.int64
    # Sunk-object entry materialization: pack fields as tagged
    # roots into scratch slots (guarded consumers only, per the
    # sink eligibility checks). Any shape mismatch guard-fails
    # the lap to the interpreter, object untouched.
    for (recvS, posS, scratchS, decK) in sinkFieldsF2:
      discard decK
      let rvS = args[recvS]
      if rvS == nil or rvS.typeId != tyArrayObject:
        return initValue(-2'i64)
      let objS = rvS.objectVal
      if objS == nil or objS.isForeign or posS >= objS.fields.len:
        return initValue(-2'i64)
      flat[scratchS] = jitRootValue(objS.fields[posS].toValue)
    # Element-kind specialization validation: storage must be
    # int-only at entry, or the lap interprets (guard -2).
    for (recvE, gnameE) in elemSpecF2:
      let rvE = if gnameE.len > 0:
        (if gnameE in vxF.globals: vxF.globals[gnameE] else: nil)
      else:
        args[recvE]
      if rvE == nil or rvE.typeId != tyArrayObject:
        return initValue(-2'i64)
      let objE = rvE.objectVal
      if objE == nil or objE.isForeign or objE.arrKind != arrIntOnly:
        return initValue(-2'i64)
    type JitFn = proc (flatArgs: ptr int64, argc: int): int64 {.cdecl.}
    let r = cast[JitFn](codePtr)(addr flat[0], frameSizeF.cint)
    if r <= -jitDeoptBase:
      # Snapshot exit: materialize live slots at the deopt pc (per-pc
      # decode modes) and flush hoisted globals, then report the code;
      # the VM resumes interpreting at that pc.
      when defined(features.vancode.jitLog):
        inc fragDeopts
      let dpc = (-jitDeoptBase - r).int
      if dpc in fragDeoptModesF:
        for (slotI, modeI) in fragDeoptModesF[dpc]:
          let (uv, uok) = jitTryUnroot(flat[slotI])
          args[slotI] = if uok: uv
            elif modeI == 1: initValue(flat[slotI])
            elif modeI == 2: initValue(cast[float64](flat[slotI]))
            elif modeI == 3:
              Value(typeId: tyBool, boolVal: flat[slotI] != 0)
            else:
              let want = if slotI < kindsCopy.len: kindsCopy[slotI]
                else: tyAny.int32
              if want == tyInt.int32: initValue(flat[slotI])
              elif want == tyBool.int32:
                Value(typeId: tyBool, boolVal: flat[slotI] != 0)
              elif want == tyFloat.int32:
                initValue(cast[float64](flat[slotI]))
              elif want == tyNil.int32: Value(typeId: tyNil)
              else: initValue(flat[slotI])
        for h in 0 ..< hoistedSlotsF.len:
          let slotH = flat[hoistedSlotsF[h]]
          let (hv, hok) = jitTryUnroot(slotH)
          vxF.globals[hoistedNamesF[h]] = if hok: hv
            elif hoistedKindsF[h] == tyInt.int32: initValue(slotH)
            elif hoistedKindsF[h] == tyBool.int32:
              Value(typeId: tyBool, boolVal: slotH != 0)
            elif hoistedKindsF[h] == tyFloat.int32:
              initValue(cast[float64](slotH))
            elif hoistedKindsF[h] == tyNil.int32: Value(typeId: tyNil)
            else: initValue(slotH)
      for (recvS, posS, scratchS, decK) in sinkFieldsF2:
        if decK == -1:
          continue
        let rvS = args[recvS]
        if rvS == nil or rvS.typeId != tyArrayObject:
          continue
        let objS = rvS.objectVal
        if objS == nil or posS >= objS.fields.len:
          continue
        let bitsS = flat[scratchS]
        let (uvS, uokS) = jitTryUnroot(bitsS)
        if uokS:
          objS.fields[posS] = uvS.toStorage
        elif decK == skInt.ord:
          objS.fields[posS] = initValue(bitsS).toStorage
        elif decK == skFloat.ord:
          objS.fields[posS] =
            initValue(cast[float64](bitsS)).toStorage
        elif decK == skBool.ord:
          objS.fields[posS] =
            Value(typeId: tyBool, boolVal: bitsS != 0).toStorage
        else:
          let ftS = objS.fields[posS].typeId
          if ftS == tyFloat:
            objS.fields[posS] =
              initValue(cast[float64](bitsS)).toStorage
          elif ftS == tyBool:
            objS.fields[posS] =
              Value(typeId: tyBool, boolVal: bitsS != 0).toStorage
          else:
            objS.fields[posS] = initValue(bitsS).toStorage
      return initValue(r)
    if r.int notin exitPcsF:
      return initValue(-2'i64)
    when defined(features.vancode.jitLog):
      inc fragRuns
      if fragRuns mod 1_000_000 == 0:
        stderr.writeLine "[jit-register] fragment runs=", fragRuns
    # Write the frame window back through the view. Tagged
    # content unroots first (bridge-packed refs/numerics are
    # exact); raw slots decode by sampled kind (stability-checked
    # at compile time for every exit point).
    for i in 0 ..< frameSizeF:
      let want = if i < kindsCopy.len: kindsCopy[i] else: tyAny.int32
      let (uv, uok) = jitTryUnroot(flat[i])
      args[i] = if uok: uv
        elif want == tyInt.int32: initValue(flat[i])
        elif want == tyBool.int32:
          Value(typeId: tyBool, boolVal: flat[i] != 0)
        elif want == tyFloat.int32: initValue(cast[float64](flat[i]))
        elif want == tyNil.int32: Value(typeId: tyNil)
        else: initValue(flat[i])
    for h in 0 ..< hoistedSlotsF.len:
      let slotH = flat[hoistedSlotsF[h]]
      let (hv, hok) = jitTryUnroot(slotH)
      vxF.globals[hoistedNamesF[h]] = if hok: hv
        elif hoistedKindsF[h] == tyInt.int32: initValue(slotH)
        elif hoistedKindsF[h] == tyBool.int32:
          Value(typeId: tyBool, boolVal: slotH != 0)
        elif hoistedKindsF[h] == tyFloat.int32:
          initValue(cast[float64](slotH))
        elif hoistedKindsF[h] == tyNil.int32: Value(typeId: tyNil)
        else: initValue(slotH)
    for (recvS, posS, scratchS, decK) in sinkFieldsF2:
      if decK == -1:
        continue
      let rvS = args[recvS]
      if rvS == nil or rvS.typeId != tyArrayObject:
        continue
      let objS = rvS.objectVal
      if objS == nil or posS >= objS.fields.len:
        continue
      let bitsS = flat[scratchS]
      let (uvS, uokS) = jitTryUnroot(bitsS)
      if uokS:
        objS.fields[posS] = uvS.toStorage
      elif decK == skInt.ord:
        objS.fields[posS] = initValue(bitsS).toStorage
      elif decK == skFloat.ord:
        objS.fields[posS] =
          initValue(cast[float64](bitsS)).toStorage
      elif decK == skBool.ord:
        objS.fields[posS] =
          Value(typeId: tyBool, boolVal: bitsS != 0).toStorage
      else:
        let ftS = objS.fields[posS].typeId
        if ftS == tyFloat:
          objS.fields[posS] =
            initValue(cast[float64](bitsS)).toStorage
        elif ftS == tyBool:
          objS.fields[posS] =
            Value(typeId: tyBool, boolVal: bitsS != 0).toStorage
        else:
          objS.fields[posS] = initValue(bitsS).toStorage
    initValue(r)

proc compileFragmentRegister*(vm: Vm, script: Script, chunk: Chunk,
    fragPtr: pointer): ForeignProc =
  ## Raw attempt first; a float-risk bail retries boxed (tagged
  ## float slots unpack by unroot, so writeback stays exact).
  try:
    result = compileFragmentRegisterAttempt(vm, script, chunk, fragPtr,
      false)
  except FloatRiskBail as e:
    logBail(e.msg & " in fragment (retrying boxed)")
    try:
      result = compileFragmentRegisterAttempt(vm, script, chunk, fragPtr,
        true)
    except RegBail:
      result = nil

