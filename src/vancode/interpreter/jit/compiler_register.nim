# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Whole-proc JIT compiler for the register backend. Consumes
## register `CachedOps` directly and emits native code through the
## shared `emit_nim` stack-machine emitter: each instruction pushes
## its source register slots, emits the same primitive the stack
## frontend emits for the corresponding opcode, and pops the result
## into the destination slot. Register indexes are the JIT frame
## slots directly (slot i = register i), which the published
## closure sizes from `frameSize`.
##
## Soundness discipline mirrors the stack frontend: a per-register
## kind dataflow (meet at joins, bottom = unassigned) decides
## inline-vs-bridge lowering per instruction. Anything the analysis
## cannot prove (operand kinds outside the lane's set, opcodes with
## no native lowering) fails the whole proc to the interpreter,
## exactly like the stack compiler's bail-outs. Never emits wrong
## code: bail is always available. Host-defined opcodes compile
## only when a `vmJitNimAllowCase` branch admits them and a
## `vmJitNimEmitCase` branch emits them (see `jitRegAdmitted`).
import std/[tables, sysatomics]
import pkg/voodoo/extensibles
import dynasm

import ../[chunk, value, vm]
import ./compiler_bridge, ./emit_nim

type
  RegBail = object of CatchableError
    ## Internal control flow: abandon this compile attempt.

template bail() =
  raise newException(RegBail, "register JIT bail")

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

proc resultKindOf(tp: Proc): SlotKind =
  ## Callee result kind from its static return flags (mirrors the
  ## stack frontend's `procResultKind`).
  if tp == nil: return skUnknown
  if tp.jitReturnBool: skBool
  elif tp.jitReturnString or tp.jitReturnRef: skRef
  elif tp.jitReturnFloat: skFloat
  else: skInt

proc jitRegAdmitted(oc: Opcode): bool =
  ## Allowlist for the register JIT frontend: core register opcodes
  ## plus host-defined ones admitted via
  ## `extendCaseStmt "vmJitNimAllowCase"` (same anchor as the stack
  ## frontend; in a register binary only this frontend is compiled,
  ## so the injected branches see register opcodes).
  extendableCase "vmJitNimAllowCase":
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

proc transferKinds(oc: Opcode, cached: CachedOps, pc: int,
    st: var seq[int], callTarget: Proc = nil) =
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
    st.setKind(dst(), dynOpResultKind(DynOpId(cached.arg2[pc].int)))
  of opcRPatOp:
    st.setKind(dst(), patOpResultKind(PatOpId(cached.arg2[pc].int),
                                     srcK(cached.regA(pc))))
  of opcRSetDyn:
    st.setKind(dst(), skUnknown)
  of opcRCallD:
    if callTarget != nil and callTarget.hasResult:
      st.setKind(dst(), resultKindOf(callTarget))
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
    frameLocals: int, vm: Vm, isMain: bool): ForeignProc =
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
        if args[i].typeId == tyInt:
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
        if args[i].typeId == tyInt:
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

proc inlineEligible(vm: Vm, tp: Proc, theProc: Proc):
    tuple[ok: bool, cached: CachedOps, endPc: int] =
  ## Whether `tp` can inline at a call site in `theProc`: a small
  ## native leaf (<= 24 body ops) ending in a single return, with
  ## no calls or control flow. `endPc` is the index just past the
  ## final return (trailing noops excluded from the count).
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
  if firstRet < 0 or firstRet > 24: return (false, nil, 0)
  for pc in 0 ..< firstRet:
    if cc.opcodes[pc] notin inlineLeafRegOps:
      return (false, nil, 0)
  (true, cc, firstRet + 1)

proc analyzeLeaf(cc: CachedOps, seed: seq[SlotKind]): seq[seq[int]] =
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
    transferKinds(cc.opcodes[pc], cc, pc, st, nil)

proc emitRange(vm: Vm, jit: var NimJit, theProc: Proc, isMain: bool,
    cached: CachedOps, chunk: Chunk, ownerScript: Script,
    inStates: seq[seq[int]],
    callTps: seq[Proc], labelFor: Table[int, int],
    frameSize: int, inlineBase: int, emitOffset: int, laneTag: string,
    selfHoles: var seq[int], skipReturnAt: var int,
    pcLo: int, pcHi: int) =
  ## Emit native code for pcs pcLo..<pcHi of `cached`. Slot indexes
  ## are remapped by `emitOffset` (0 for the compiled proc body,
  ## the inline scratch base for inlined leaf bodies). The operand
  ## cache is TOS-in-register (mirrors the stack frontend's B1/B2
  ## discipline): when cachedSlot >= 0 that register's value sits
  ## in rax/x9 with the native stack at depth 0, so straight-line
  ## lane chains avoid stack push/pop traffic. flushCache stores
  ## it home; every bridge/call/label/jump boundary flushes.
  template kindOf(pc: int, slot: int): SlotKind =
    kindAt(inStates[pc], slot)
  template requireKinds(pc: int, slot: int, allowed: set[SlotKind]) =
    if kindOf(pc, slot) notin allowed:
      raise newException(RegBail, "kind " & $kindOf(pc, slot) &
        " slot " & $slot & " pc " & $pc &
        " op " & $cached.opcodes[pc])
  proc labelOf(t: int): int =
    labelFor.getOrDefault(t, -1)
  var cachedSlot = -1
  for pc in pcLo ..< pcHi:
    let oc = cached.opcodes[pc]
    template pushReg(r: int) =
      npushL(jit.a, r + emitOffset)
    template popReg(r: int) =
      npopL(jit.a, r + emitOffset)
    template flushCache() =
      if cachedSlot >= 0:
        ntosStoreLocal(jit.a, cachedSlot + emitOffset)
        cachedSlot = -1
    template refillCache(dst: int) =
      ntosRefill(jit.a)
      cachedSlot = dst
    template loadTos(r: int) =
      ntosLoadLocal(jit.a, r + emitOffset)
    if emitOffset == 0 and pc in labelFor:
      flushCache()
      ndefLabel(jit.a, labelFor[pc])
    extendableCase "vmJitNimEmitCase":
      case oc
      of opcRNoop:
        discard
      of opcRLoadTrue:
        flushCache()
        ntosLoadTrue(jit.a)
        cachedSlot = cached.regDst(pc)
      of opcRLoadFalse:
        flushCache()
        ntosLoadFalse(jit.a)
        cachedSlot = cached.regDst(pc)
      of opcRLoadNil:
        flushCache()
        npushNil(jit.a, cast[pointer](jitNilTag))
        refillCache(cached.regDst(pc))
      of opcRLoadJNil:
        flushCache()
        npushG(jit.a, nil, cast[pointer](jitBridgeJNil))
        refillCache(cached.regDst(pc))
      of opcRLoadPointer:
        flushCache()
        npushG(jit.a, nil, cast[pointer](jitBridgeNilPointer))
        refillCache(cached.regDst(pc))
      of opcRLoadProc:
        flushCache()
        npushI(jit.a,
          cast[int](jitImmortalStr(
            chunk.strings[cached.arg2[pc].uint16])))
        npushI(jit.a, cached.arg3[pc].int)
        nbridge2(jit.a, cast[pointer](jitPushProcSlow))
        refillCache(cached.regDst(pc))
      of opcRLoadI:
        flushCache()
        let immI = cached.arg2[pc]
        if immI >= int32.low.int64 and immI <= int32.high.int64:
          ntosLoadImm(jit.a, immI.int)
        else:
          npushI(jit.a, immI.int)
          ntosRefill(jit.a)
        cachedSlot = cached.regDst(pc)
      of opcRLoadF:
        flushCache()
        npushF(jit.a, cached.arg2[pc])
        refillCache(cached.regDst(pc))
      of opcRLoadS:
        flushCache()
        npushS(jit.a,
          jitImmortalStr(chunk.strings[cached.arg2[pc].uint16]),
          cast[pointer](jitBridgePushStr))
        refillCache(cached.regDst(pc))
      of opcRLoadG:
        flushCache()
        npushG(jit.a,
          jitImmortalStr(chunk.strings[cached.arg2[pc].uint16]),
          cast[pointer](jitBridgePushG))
        refillCache(cached.regDst(pc))
      of opcRMove:
        let dstM = cached.regDst(pc)
        let srcM = cached.regA(pc)
        if dstM != srcM:
          if cachedSlot == srcM:
            cachedSlot = dstM
          else:
            flushCache()
            loadTos(srcM)
            cachedSlot = dstM
      of opcRStoreG:
        flushCache()
        pushReg(cached.regDst(pc))
        npopG(jit.a,
          jitImmortalStr(chunk.strings[cached.arg2[pc].uint16]),
          cast[pointer](jitBridgePopG),
          kindOf(pc, cached.regDst(pc)).kindToTypeId)
      of opcRInc:
        flushCache()
        requireKinds(pc, cached.regDst(pc), {skInt})
        nincL(jit.a, cached.regDst(pc) + emitOffset)
      of opcRDec:
        flushCache()
        requireKinds(pc, cached.regDst(pc), {skInt})
        ndecL(jit.a, cached.regDst(pc) + emitOffset)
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
        # TOS holds b: push a, TOS op pops it. TOS holds a: push
        # rax out, reload b into TOS (same single pop). Neither:
        # flush, push a, load b. a == b with TOS live falls in the
        # second arm (push rax copy, TOS already holds b == a).
        template emitTosOp() =
          case oc
          of opcRAddI: ntosAdd(jit.a)
          of opcRSubI: ntosSub(jit.a)
          of opcRMultI: ntosMul(jit.a)
          of opcRDivI: ntosDiv(jit.a)
          of opcRModI: ntosMod(jit.a)
          of opcREqB, opcREqI: ntosEq(jit.a)
          of opcRLessI: ntosLess(jit.a)
          else: ntosGreater(jit.a)
        if cachedSlot == bRegI and aRegI != bRegI:
          pushReg(aRegI)
          emitTosOp()
        elif cachedSlot == aRegI:
          ntosFlush(jit.a)
          if aRegI != bRegI:
            loadTos(bRegI)
          emitTosOp()
        else:
          flushCache()
          pushReg(aRegI)
          loadTos(bRegI)
          emitTosOp()
        cachedSlot = cached.regDst(pc)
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
        if cachedSlot == bRegF and aRegF != bRegF:
          pushReg(aRegF)
          emitDynFloatLane(jit.a, laneOpF, laneFnF, kindsF, pc,
            laneTag, topInReg = true)
        elif cachedSlot == aRegF:
          ntosFlush(jit.a)
          if aRegF != bRegF:
            loadTos(bRegF)
          emitDynFloatLane(jit.a, laneOpF, laneFnF, kindsF, pc,
            laneTag, topInReg = true)
        else:
          flushCache()
          pushReg(aRegF)
          pushReg(bRegF)
          emitDynFloatLane(jit.a, laneOpF, laneFnF, kindsF, pc, laneTag)
        refillCache(cached.regDst(pc))
      of opcRNegI:
        requireKinds(pc, cached.regA(pc), {skInt, skBool, skUnknown})
        if cachedSlot != cached.regA(pc):
          flushCache()
          loadTos(cached.regA(pc))
        ntosNeg(jit.a)
        cachedSlot = cached.regDst(pc)
      of opcRNegF:
        requireKinds(pc, cached.regA(pc),
          {skInt, skBool, skFloat, skUnknown})
        if cachedSlot != cached.regA(pc):
          flushCache()
          loadTos(cached.regA(pc))
        nfloatNeg(jit.a, cast[pointer](jitFloatNeg),
                  kindOf(pc, cached.regA(pc)).kindToTypeId,
                  topInReg = true)
        refillCache(cached.regDst(pc))
      of opcRInvB:
        requireKinds(pc, cached.regA(pc), {skInt, skBool, skUnknown})
        if cachedSlot != cached.regA(pc):
          flushCache()
          loadTos(cached.regA(pc))
        ntosInv(jit.a)
        cachedSlot = cached.regDst(pc)
      of opcREqS:
        flushCache()
        pushReg(cached.regA(pc))
        pushReg(cached.regB(pc))
        npushI(jit.a, (kindOf(pc, cached.regA(pc)).kindToTypeId or
          (kindOf(pc, cached.regB(pc)).kindToTypeId shl 8)).int)
        nbridge3(jit.a, cast[pointer](jitEqStrSlow))
        refillCache(cached.regDst(pc))
      of opcRConcatStr:
        flushCache()
        pushReg(cached.regA(pc))
        pushReg(cached.regB(pc))
        npushI(jit.a, (kindOf(pc, cached.regA(pc)).kindToTypeId or
          (kindOf(pc, cached.regB(pc)).kindToTypeId shl 8)).int)
        nbridge3(jit.a, cast[pointer](jitConcatStrSlow))
        refillCache(cached.regDst(pc))
      of opcRGetJ:
        flushCache()
        pushReg(cached.regA(pc))
        pushReg(cached.arg2[pc].int)
        npushI(jit.a, (kindOf(pc, cached.regA(pc)).kindToTypeId or
          (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8)).int)
        nbridge3(jit.a, cast[pointer](jitGetJsonSlow))
        refillCache(cached.regDst(pc))
      of opcRSetJ:
        flushCache()
        pushReg(cached.regDst(pc))
        pushReg(cached.regA(pc))
        pushReg(cached.arg2[pc].int)
        npushI(jit.a, (kindOf(pc, cached.regDst(pc)).kindToTypeId or
          (kindOf(pc, cached.regA(pc)).kindToTypeId shl 8) or
          (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 16)).int)
        nbridge4(jit.a, cast[pointer](jitSetJsonSlow))
        ndiscard(jit.a, 1)
      of opcRGetF:
        flushCache()
        pushReg(cached.regA(pc))
        ngetF(jit.a, jitGetFieldSlow,
              kindOf(pc, cached.regA(pc)).kindToTypeId,
              cached.arg2[pc].int, pc)
        refillCache(cached.regDst(pc))
      of opcRSetF:
        flushCache()
        pushReg(cached.regDst(pc))
        pushReg(cached.regA(pc))
        nsetF(jit.a, jitSetFieldSlow,
              kindOf(pc, cached.regDst(pc)).kindToTypeId or
              (kindOf(pc, cached.regA(pc)).kindToTypeId shl 8),
              cached.arg2[pc].int, pc)
      of opcRGetI:
        flushCache()
        pushReg(cached.regA(pc))
        pushReg(cached.arg2[pc].int)
        ngetI(jit.a, jitGetItemSlow,
              kindOf(pc, cached.regA(pc)).kindToTypeId or
              (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8), pc)
        refillCache(cached.regDst(pc))
      of opcRSetI:
        flushCache()
        pushReg(cached.regDst(pc))
        pushReg(cached.regA(pc))
        pushReg(cached.arg2[pc].int)
        nsetI(jit.a, jitSetItemSlow,
              kindOf(pc, cached.regDst(pc)).kindToTypeId or
              (kindOf(pc, cached.regA(pc)).kindToTypeId shl 8) or
              (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 16), pc)
      of opcRGetDyn:
        flushCache()
        pushReg(cached.regA(pc))
        pushReg(cached.arg2[pc].int)
        ngetDyn(jit.a, jitGetDynSlow,
                kindOf(pc, cached.regA(pc)).kindToTypeId or
                (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8), pc,
                cast[pointer](jitBoxByteStr))
        refillCache(cached.regDst(pc))
      of opcRSetDyn:
        flushCache()
        pushReg(cached.regA(pc))
        pushReg(cached.regB(pc))
        pushReg(cached.arg2[pc].int)
        nsetDyn(jit.a, jitSetDynSlow,
                kindOf(pc, cached.regA(pc)).kindToTypeId or
                (kindOf(pc, cached.regB(pc)).kindToTypeId shl 8) or
                (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 16), pc)
        refillCache(cached.regDst(pc))
      of opcRDynOp:
        flushCache()
        let dynOpId = cached.arg2[pc].int32
        let dynIsBin = dynOpId < dopNeg.int32
        let aRegD = cached.regA(pc)
        let bRegD = cached.regB(pc)
        var kb = skInt
        pushReg(aRegD)
        if dynIsBin:
          kb = kindOf(pc, bRegD)
          pushReg(bRegD)
        let ka = kindOf(pc, aRegD)
        let kindsPacked = ka.kindToTypeId or (kb.kindToTypeId shl 8)
        if dynIsBin and dynOpId == dopAdd.int32 and
           (ka == skRef or kb == skRef):
          # String-add lane (mirrors the stack frontend).
          nfloatBinop(jit.a, cast[pointer](jitDynStrAdd), kindsPacked)
        elif dynIsBin and dynOpId == dopAdd.int32 and
             ka == skFloat and kb == skFloat:
          # Float-add lane: both operands proven float, but the
          # dopAdd result kind is Unknown and the slow bridge packs
          # floats tagged (jitPackSlotValue), so box the lane's raw
          # bits back to tagged before the common refill. Anything
          # non-numeric at runtime falls back to jitDynOpSlow via
          # the 3-arg wrapper — bit-identical.
          when defined(vancodeJitLog):
            stderr.writeLine "[jit-register] dynop float-add lane pc=", pc
          emitDynFloatLane(jit.a, 5'i32,
            cast[pointer](jitDynOpAddBridge), kindsPacked, pc, laneTag)
          nboxSlot(jit.a, cast[pointer](jitBoxSlot), tyFloat.int32)
        elif dynIsBin and dynIntLaneOp(dynOpId) and
             dynIntLaneKindOk(ka.kindToTypeId) and
             dynIntLaneKindOk(kb.kindToTypeId):
          emitDynOpIntLane(jit.a, dynOpId,
            cast[pointer](jitDynOpSlow), kindsPacked, pc, laneTag)
        elif dynOpId in {dopSub.int32, dopMul.int32, dopDiv.int32,
            dopLt.int32, dopGt.int32, dopMod.int32}:
          # Guarded float lane (mirrors the stack frontend; no
          # provenance/TOS shortcuts in this frontend).
          let laneOp = case DynOpId(dynOpId)
            of dopSub: 0'i32
            of dopMul: 1'i32
            of dopDiv: 2'i32
            of dopLt: 3'i32
            of dopMod: 8'i32
            else: 4'i32
          let laneFn = case DynOpId(dynOpId)
            of dopSub: cast[pointer](jitDynOpSub)
            of dopMul: cast[pointer](jitDynOpMul)
            of dopDiv: cast[pointer](jitDynOpDiv)
            of dopLt: cast[pointer](jitDynOpLt)
            of dopMod: cast[pointer](jitDynOpMod)
            else: cast[pointer](jitDynOpGt)
          emitDynFloatLane(jit.a, laneOp, laneFn, kindsPacked, pc, laneTag)
        else:
          nDynOp(jit.a, jitDynOpSlow, dynOpId, kindsPacked, pc)
        refillCache(cached.regDst(pc))
      of opcRPatOp:
        flushCache()
        pushReg(cached.regA(pc))
        var kb2 = skInt
        let bPat = cached.regB(pc)
        if bPat != 0xFFFF:
          kb2 = kindOf(pc, bPat)
          pushReg(bPat)
        nPatOp(jit.a, jitPatOpSlow, cached.arg2[pc].int32,
               kindOf(pc, cached.regA(pc)).kindToTypeId or
               (kb2.kindToTypeId shl 8), pc)
        refillCache(cached.regDst(pc))
      of opcRConstrArray:
        flushCache()
        let cntA = cached.arg2[pc].int
        let firstA = cached.regA(pc)
        var ck = newSeq[int32](cntA)
        for i in 0 ..< cntA:
          pushReg(firstA + i)
          ck[i] = kindOf(pc, firstA + i).kindToTypeId
        if cntA > 0:
          emitCallArgsNim(jit.a, cntA)
        else:
          ncallAlloc(jit.a, 0)
        ncallInvokeTyped(jit.a, cntA, cntA,
          cast[pointer](jitConstrArrayFlat), jitImmortalTypes(ck), nil)
        ncallFinish(jit.a, jitCallDropBytes(cntA))
        refillCache(cached.regDst(pc))
      of opcRConstrObj:
        flushCache()
        let cntO = cached.arg2[pc].int
        let firstO = cached.regA(pc)
        var ck2 = newSeq[int32](cntO)
        for i in 0 ..< cntO:
          pushReg(firstO + i)
          ck2[i] = kindOf(pc, firstO + i).kindToTypeId
        var keys: seq[string]
        for kid in cached.strKeys[pc]:
          keys.add(chunk.strings[kid])
        if cntO > 0:
          emitCallArgsNim(jit.a, cntO)
        else:
          ncallAlloc(jit.a, 0)
        ncallInvokeTyped(jit.a, cntO, cntO,
          cast[pointer](jitConstrObjFlat),
          cast[pointer](jitImmortalConstrMeta(ck2, keys)), nil)
        ncallFinish(jit.a, jitCallDropBytes(cntO))
        refillCache(cached.regDst(pc))
      of opcRJump:
        flushCache()
        let lbl = labelOf(cached.jumpTargets[pc])
        if lbl < 0: bail()
        if cached.jumpTargets[pc] <= pc: njumpBack(jit.a, lbl)
        else: njumpFwd(jit.a, lbl)
      of opcRJumpBack:
        flushCache()
        let lbl2 = labelOf(cached.jumpTargets[pc])
        if lbl2 < 0: bail()
        njumpBack(jit.a, lbl2)
      of opcRJumpIfFalse, opcRJumpIfTrue:
        let tgtC = cached.jumpTargets[pc]
        let lbl3 = labelOf(tgtC)
        if lbl3 < 0 or tgtC <= pc: bail()
        let condReg = cached.regDst(pc)
        let ck = kindOf(pc, condReg)
        if ck in {skInt, skBool} and cachedSlot == condReg:
          # Condition is TOS-live: test the register directly, no
          # stack traffic. The slot goes stale (condition temps
          # are dead after the jump by codegen discipline, same
          # contract as the previous stack-top cache).
          cachedSlot = -1
          if oc == opcRJumpIfFalse:
            ntosJumpFwdF(jit.a, lbl3)
          else:
            ntosJumpFwdT(jit.a, lbl3)
        else:
          if cachedSlot == condReg:
            ntosFlush(jit.a)
            cachedSlot = -1
          else:
            flushCache()
            pushReg(condReg)
          if oc == opcRJumpIfFalse:
            if ck in {skInt, skBool}:
              njumpFwdF(jit.a, lbl3)
            else:
              njumpFwdF(jit.a, lbl3, cast[pointer](jitJumpCond),
                        ck.kindToTypeId)
          else:
            if ck in {skInt, skBool}:
              njumpFwdT(jit.a, lbl3)
            else:
              njumpFwdT(jit.a, lbl3, cast[pointer](jitJumpCond),
                        ck.kindToTypeId)
          ndiscard(jit.a, 1)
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
        pushReg(calleeReg)
        for i in 0 ..< argcI:
          pushReg(argBaseI + i)
          argKindsI[i + 1] = kindOf(pc, argBaseI + i).kindToTypeId
        emitCallArgsNim(jit.a, argcI + 1)
        ncallInvokeTyped(jit.a, argcI + 1, 0,
          cast[pointer](jitCallIndirectFlat),
          jitImmortalTypes(argKindsI), cast[pointer](ownerScript))
        ncallFinish(jit.a, jitCallDropBytes(argcI + 1))
        refillCache(cached.regDst(pc))
      of opcRCallD:
        flushCache()
        let tp = callTps[pc]
        if tp == nil: bail()
        let argBase = cached.regA(pc)
        let argc = (cached.arg3[pc] and 0xFF).int
        let procId = cached.arg2[pc].int
        var argKinds = newSeq[int32](argc)
        for i in 0 ..< argc:
          pushReg(argBase + i)
          argKinds[i] = kindOf(pc, argBase + i).kindToTypeId
        let typesPtr = jitImmortalTypes(argKinds)
        let isTailShape = pc + 1 < cached.opcodes.len and
          cached.opcodes[pc + 1] == opcRReturnVal and
          cached.regDst(pc + 1) == cached.regDst(pc)
        let (inlOk, inlCached, inlEnd) =
          inlineEligible(vm, tp, theProc)
        if inlOk:
          when defined(vancodeJitLog):
            stderr.writeLine "[jit-register] inlined ", tp.name,
              " at pc=", pc
          # Leaf inlining: pop args into callee param slots in the
          # scratch region above the caller frame, emit the callee
          # body straight-line with remapped slots, then leave the
          # result as the caller dst's cached value.
          for ai in countdown(argc - 1, 0):
            npopL(jit.a, inlineBase + ai)
          var seedKinds: seq[SlotKind]
          for i in 0 ..< argc:
            seedKinds.add(kindAt(inStates[pc], argBase + i))
          let inlStates = analyzeLeaf(inlCached, seedKinds)
          emitRange(vm, jit, theProc, false, inlCached, tp.chunk,
            ownerScript, inlStates, newSeq[Proc](inlCached.opcodes.len),
            labelFor, frameSize, inlineBase, inlineBase, "i" & $pc,
            selfHoles,
            skipReturnAt, 0, inlEnd - 1)
          if tp.hasResult:
            ntosLoadLocal(jit.a,
              inlineBase + inlCached.regDst(inlEnd - 1))
            cachedSlot = cached.regDst(pc)
        elif tp == theProc and not isMain and isTailShape and
           pc notin labelFor and (pc + 1) notin labelFor:
          # Self tail call: reuse the frame as a loop. Convert args
          # to the declared param convention, pop them into the
          # param slots, and jump to the proc top (label 0); the
          # trailing ReturnVal is dead after the jump.
          nringCheckpoint(jit.a, cast[pointer](jitRingCheckpoint))
          let tailPkinds = getProcParamKinds(theProc)
          for ai in 0 ..< argc:
            let wantT =
              if ai < tailPkinds.len: tailPkinds[ai] else: tyAny.int32
            let haveT = argKinds[ai]
            if wantT != haveT:
              when jitArm64:
                nconvertArgAt(jit.a, (argc - 1 - ai) * 16,
                  cast[pointer](jitConvertSlot), wantT, haveT)
              else:
                nconvertArgAt(jit.a, (argc - 1 - ai) * 8,
                  cast[pointer](jitConvertSlot), wantT, haveT)
          for ai in countdown(argc - 1, 0):
            npopL(jit.a, ai + emitOffset)
          nringCheckpoint(jit.a, cast[pointer](jitRingDropCheckpoint))
          skipReturnAt = pc + 1
          njumpBack(jit.a, 0)
        elif tp == theProc and not isMain:
          # Direct self-call (mirrors the stack frontend): ring
          # checkpoint scopes callee roots, args convert to the
          # declared param convention, emitCallArgs reserves the
          # full frame, and the call goes straight to this buffer
          # (address patched after finish). Tail-shaped self calls
          # stay on the bridge below.
          nringCheckpoint(jit.a, cast[pointer](jitRingCheckpoint))
          let selfPkinds = getProcParamKinds(theProc)
          for ai in 0 ..< argc:
            let want =
              if ai < selfPkinds.len: selfPkinds[ai] else: tyAny.int32
            let have = argKinds[ai]
            if want != have:
              when jitArm64:
                nconvertArgAt(jit.a, (argc - 1 - ai) * 16,
                  cast[pointer](jitConvertSlot), want, have)
              else:
                nconvertArgAt(jit.a, (argc - 1 - ai) * 8,
                  cast[pointer](jitConvertSlot), want, have)
          if argc > 0:
            emitCallArgsNim(jit.a, argc, frameSize)
          selfHoles.add(ncallSelfHole(jit.a, argc))
          nringCommit(jit.a, cast[pointer](jitRingCommit))
          if tp.hasResult:
            ncallFinish(jit.a,
              if argc > 0: jitCallFrameDropBytes(frameSize, argc)
              else: 0)
            refillCache(cached.regDst(pc))
          else:
            ncallFinishVoid(jit.a,
              if argc > 0: jitCallFrameDropBytes(frameSize, argc)
              else: 0)
        else:
          if argc > 0:
            emitCallArgsNim(jit.a, argc)
          else:
            ncallAlloc(jit.a, 0)
          ncallInvokeTyped(jit.a, argc, procId,
            cast[pointer](jitCallProcBridgeFlatProc), typesPtr,
            cast[pointer](tp))
          if tp.hasResult:
            ncallFinish(jit.a, jitCallDropBytes(argc))
            refillCache(cached.regDst(pc))
          else:
            ncallFinishVoid(jit.a, jitCallDropBytes(argc))
      of opcRReturnVal:
        if pc == skipReturnAt:
          flushCache()
          skipReturnAt = -1
        else:
          let retReg = cached.regDst(pc)
          if cachedSlot == retReg:
            ntosFlush(jit.a)
            cachedSlot = -1
          else:
            flushCache()
            pushReg(retReg)
          let rk = kindOf(pc, retReg)
          if theProc.jitReturnString or theProc.jitReturnRef:
            nboxSlot(jit.a, cast[pointer](jitBoxSlot), rk.kindToTypeId)
          elif theProc.jitReturnFloat and rk != skFloat:
            ntoFloatBits(jit.a, cast[pointer](jitToFloatBits),
                         rk.kindToTypeId)
          elif not (theProc.jitReturnBool or theProc.jitReturnFloat) and
               rk in {skBool, skFloat}:
            nboxSlot(jit.a, cast[pointer](jitBoxSlot), rk.kindToTypeId)
          nreturnVal(jit.a)
      of opcRReturnVoid:
        flushCache()
        nreturnVoid(jit.a)
      of opcRHalt:
        let haltSrc = cached.regDst(pc)
        if haltSrc != 0xFFFF:
          if cachedSlot == haltSrc:
            ntosFlush(jit.a)
            cachedSlot = -1
          else:
            flushCache()
            pushReg(haltSrc)
        else:
          flushCache()
        if haltSrc != 0xFFFF:
          let hk = kindOf(pc, haltSrc)
          if theProc.jitReturnString or theProc.jitReturnRef:
            nboxSlot(jit.a, cast[pointer](jitBoxSlot), hk.kindToTypeId)
          elif theProc.jitReturnFloat and hk != skFloat:
            ntoFloatBits(jit.a, cast[pointer](jitToFloatBits),
                         hk.kindToTypeId)
          nreturnVal(jit.a)
        else:
          nreturnVoid(jit.a)
      else:
        flushCache()
        # No lowering for this opcode: host branches admitted
        # via vmJitNimAllowCase extend this case and emit above;
        # anything else bails to the interpreter.
        bail()
  if cachedSlot >= 0:
    ntosStoreLocal(jit.a, cachedSlot + emitOffset)


proc compileProcRegister*(vm: Vm, theProc: Proc,
    isMain = false): ForeignProc =
  ## Compile one register-bytecode proc to native code, or nil to
  ## keep interpreting it (unsupported shape/opcode, unresolvable
  ## call). Never raises for ordinary bail-outs.
  if theProc == nil or theProc.kind != pkNative or
     theProc.chunk == nil:
    return nil
  let cached = vm.getCachedOps(theProc.chunk)
  if cached == nil or cached.opcodes.len == 0: return nil
  let n = cached.opcodes.len
  let frameSize = max(cached.frameSize, theProc.paramCount)
  if frameSize <= 0: return nil
  let chunk = theProc.chunk

  # Pre-scan: unsupported ops, unadmitted custom ops, and
  # unresolvable calls fail wholesale.
  var callTps = newSeq[Proc](n)
  for pc in 0 ..< n:
    let oc = cached.opcodes[pc]
    if oc in unsupportedRegOps:
      when defined(vancodeJitLog):
        stderr.writeLine "[jit-register] bail unsupported ", oc,
          " in ", theProc.name
      return nil
    if oc notin {opcRNoop} and not jitRegAdmitted(oc):
      when defined(vancodeJitLog):
        stderr.writeLine "[jit-register] bail opcode not admitted ",
          oc, " in ", theProc.name
      return nil
    if oc == opcRCallD:
      let tp = resolveCallDirect(vm, theProc, cached, pc)
      if tp == nil:
        when defined(vancodeJitLog):
          stderr.writeLine "[jit-register] bail unresolved call ",
            cached.arg2[pc].int, " in ", theProc.name
        return nil
      callTps[pc] = tp
    if oc in {opcRJump, opcRJumpBack, opcRJumpIfTrue, opcRJumpIfFalse} and
       (cached.jumpTargets[pc] < 0 or cached.jumpTargets[pc] >= n):
      when defined(vancodeJitLog):
        stderr.writeLine "[jit-register] bail bad jump target in ",
          theProc.name
      return nil

  # Kind dataflow: entry state seeded from declared param kinds,
  # meet at joins, iterate to fixpoint (kinds only degrade upward
  # through meet, so this terminates quickly on proc-sized CFGs).
  var inStates = newSeq[seq[int]](n)
  var reached = newSeq[bool](n)
  block:
    var entry = newSeq[int](frameSize)
    for i in 0 ..< frameSize: entry[i] = kBottom
    let pkinds = getProcParamKinds(theProc)
    for i in 0 ..< min(theProc.paramCount, frameSize):
      entry[i] = (if i < pkinds.len: kindFromTypeId(pkinds[i])
                  else: skUnknown).ord
    inStates[0] = entry
    reached[0] = true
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
  var changed = true
  var passes = 0
  while changed and passes < 64:
    changed = false
    inc passes
    for pc in 0 ..< n:
      if not reached[pc]: continue
      var outSt = inStates[pc]
      transferKinds(cached.opcodes[pc], cached, pc, outSt,
        if cached.opcodes[pc] == opcRCallD: callTps[pc] else: nil)
      for succ in successors(pc):
        if succ < 0 or succ >= n: continue
        if not reached[succ]:
          reached[succ] = true
          inStates[succ] = outSt
          changed = true
        else:
          var merged = inStates[succ]
          var diff = false
          for i in 0 ..< frameSize:
            let m = meetKind(merged[i], outSt[i])
            if m != merged[i]:
              merged[i] = m
              diff = true
          if diff:
            inStates[succ] = merged
            changed = true

  let origFrameSize = frameSize
  var allocFrameSize = frameSize
  for pc in 0 ..< n:
    if cached.opcodes[pc] == opcRCallD and callTps[pc] != nil:
      let (okI, ccI, _) = inlineEligible(vm, callTps[pc], theProc)
      if okI:
        allocFrameSize = max(allocFrameSize, origFrameSize + ccI.frameSize)
  var jit = initNimJit()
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
    nprologue(jit.a)
    emitRange(vm, jit, theProc, isMain, cached, chunk, ownerScript,
      inStates,
      callTps, labelFor, allocFrameSize, origFrameSize, 0, "", selfHoles,
      skipReturnAt, 0, n)

  except RegBail as e:
    when defined(vancodeJitLog):
      stderr.writeLine "[jit-register] bail ", e.msg, " in ",
        theProc.name
    jit.a.execBuf.destroy()
    return nil
  except DynasmError:
    when defined(vancodeJitLog):
      stderr.writeLine "[jit-register] proc compile failed: ",
        theProc.name
    jit.a.execBuf.destroy()
    return nil

  var codeBuf = nimJitFinish(jit)
  if selfHoles.len > 0 and codeBuf.length > 0:
    makeWritable(codeBuf.mem, codeBuf.mappedSize)
    for h in selfHoles:
      ncallSelfPatch(codeBuf.mem, h, codeBuf.mem)
    makeExecutable(codeBuf.mem, codeBuf.mappedSize, codeBuf.length)
  if codeBuf.length == 0:
    codeBuf.destroy()
    return nil
  when defined(vancodeJitLog):
    stderr.writeLine "[jit-register] compiled ", theProc.name,
      " frameSize=", frameSize, " instrs=", n
  result = publishRegisterCode(theProc, codeBuf, allocFrameSize, vm, isMain)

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


proc fragUsesDefs(oc: Opcode, cached: CachedOps, pc: int):
    tuple[uses: seq[int], defs: seq[int]] =
  ## Register use/def sets for liveness (see `fragLiveIn`).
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

proc compileFragmentRegister*(vm: Vm, script: Script, chunk: Chunk,
    fragPtr: pointer): ForeignProc =
  ## Compile a recorded straight-line loop fragment to native code.
  ## The fragment runs over the caller's frame window: entry guards
  ## check each slot's current TypeId against the kinds sampled at
  ## recording time (mismatch returns int -2 without touching state,
  ## so the VM interprets that lap); otherwise the body loops
  ## natively until the exit conditional fires, stores results back
  ## through the window, and returns the exit pc as int. Fragments
  ## contain no calls or returns by construction (validated at
  ## recording); anything else here is a hard nil.
  let frag = cast[ptr LoopFragment](fragPtr)[]
  if frag.topPc < 0 or frag.backPc < frag.topPc or
     frag.exitPcs.len == 0:
    return nil
  for ep in frag.exitPcs:
    if ep <= frag.backPc:
      return nil
  let cached = vm.getCachedOps(chunk)
  if cached == nil: return nil
  let n = cached.opcodes.len
  if frag.backPc >= n: return nil
  for ep in frag.exitPcs:
    if ep >= n: return nil
  let frameSize = frag.frameSize
  if frameSize <= 0: return nil
  var allocFrameSize = frameSize
    ## Fragment frame plus inline scratch region (sized in the
    ## prescan below; pack/unpack still cover only frameSize).
  var callTps = newSeq[Proc](n)
  for pc in frag.topPc .. frag.backPc:
    let oc = cached.opcodes[pc]
    if oc in unsupportedRegOps or
       oc in {opcRReturnVal, opcRReturnVoid, opcRHalt}:
      return nil
    if not jitRegAdmitted(oc): return nil
    if oc == opcRJump:
      let t = cached.jumpTargets[pc]
      if t == pc or t < frag.topPc: return nil
      if t > frag.backPc and t notin frag.exitPcs: return nil
    if oc in {opcRJumpIfTrue, opcRJumpIfFalse}:
      let t = cached.jumpTargets[pc]
      if t <= pc: return nil
      if t > frag.backPc and t notin frag.exitPcs: return nil
    if oc == opcRJumpBack:
      let t = cached.jumpTargets[pc]
      if pc == frag.backPc:
        if t != frag.topPc: return nil
      elif t < frag.topPc or t >= pc: return nil
    if oc == opcRCallD:
      let tp = resolveFragmentCall(vm, script, chunk, cached, pc)
      if tp == nil: return nil
      callTps[pc] = tp
      let (okI, ccI, _) = inlineEligible(vm, tp, nil)
      if okI:
        allocFrameSize = max(allocFrameSize, frameSize + ccI.frameSize)

  # Kind analysis over the range, seeded from sampled kinds at the
  # top and merged around the back-edge to a fixpoint.
  var inStates = newSeq[seq[int]](n)
  block:
    var entry = newSeq[int](frameSize)
    for i in 0 ..< frameSize:
      entry[i] = (if i < frag.kinds.len: kindFromTypeId(frag.kinds[i])
                  else: skUnknown).ord
    inStates[frag.topPc] = entry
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
  var changed = true
  var passes = 0
  while changed and passes < 64:
    changed = false
    inc passes
    for pc in frag.topPc .. frag.backPc:
      if inStates[pc].len == 0: continue
      var st = inStates[pc]
      transferKinds(cached.opcodes[pc], cached, pc, st,
        if cached.opcodes[pc] == opcRCallD: callTps[pc] else: nil)
      for succ in fragSuccessors(pc):
        if inStates[succ].len == 0:
          inStates[succ] = st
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
  let liveIn = fragLiveIn(cached, frameSize)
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
        let bad = case sampled
          of tyInt.int32: ak in {skBool, skFloat, skRef}
          of tyBool.int32: ak in {skInt, skFloat, skRef}
          of tyFloat.int32: ak in {skInt, skBool, skRef}
          of tyNil.int32: ak notin {skRef}
          else: ak in {skBool, skFloat}
        if bad: return nil

  var jit = initNimJit()
  let theProc: Proc = nil
    ## Anchor-scope compatibility: host emit branches may reference
    ## `theProc` (nil in fragment scope; no calls exist here).
  template kindOf(pc: int, slot: int): SlotKind =
    kindAt(inStates[pc], slot)
  template requireKinds(pc: int, slot: int, allowed: set[SlotKind]) =
    if kindOf(pc, slot) notin allowed:
      raise newException(RegBail, "kind " & $kindOf(pc, slot) &
        " slot " & $slot & " pc " & $pc &
        " op " & $cached.opcodes[pc])
  try:
    var cachedSlot = -1
    var inlHoles: seq[int] = @[]
    var inlSkipReturn = -1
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
    proc labelOf(t: int): int =
      labelFor.getOrDefault(t, -1)
    nprologue(jit.a)
    for pc in frag.topPc .. frag.backPc:
      let oc = cached.opcodes[pc]
      template pushReg(r: int) =
        npushL(jit.a, r)
      template popReg(r: int) =
        npopL(jit.a, r)
      template flushCache() =
        if cachedSlot >= 0:
          ntosStoreLocal(jit.a, cachedSlot)
          cachedSlot = -1
      template refillCache(dst: int) =
        ntosRefill(jit.a)
        cachedSlot = dst
      template loadTos(r: int) =
        ntosLoadLocal(jit.a, r)
      if pc in labelFor:
        flushCache()
        ndefLabel(jit.a, labelFor[pc])
      extendableCase "vmJitNimTraceEmitCase":
        case oc
        of opcRNoop:
          discard
        of opcRLoadTrue:
          flushCache()
          ntosLoadTrue(jit.a)
          cachedSlot = cached.regDst(pc)
        of opcRLoadFalse:
          flushCache()
          ntosLoadFalse(jit.a)
          cachedSlot = cached.regDst(pc)
        of opcRLoadNil:
          flushCache()
          npushNil(jit.a, cast[pointer](jitNilTag))
          refillCache(cached.regDst(pc))
        of opcRLoadJNil:
          flushCache()
          npushG(jit.a, nil, cast[pointer](jitBridgeJNil))
          refillCache(cached.regDst(pc))
        of opcRLoadPointer:
          flushCache()
          npushG(jit.a, nil, cast[pointer](jitBridgeNilPointer))
          refillCache(cached.regDst(pc))
        of opcRLoadProc:
          flushCache()
          npushI(jit.a,
            cast[int](jitImmortalStr(
              chunk.strings[cached.arg2[pc].uint16])))
          npushI(jit.a, cached.arg3[pc].int)
          nbridge2(jit.a, cast[pointer](jitPushProcSlow))
          refillCache(cached.regDst(pc))
        of opcRLoadI:
          flushCache()
          let immI = cached.arg2[pc]
          if immI >= int32.low.int64 and immI <= int32.high.int64:
            ntosLoadImm(jit.a, immI.int)
          else:
            npushI(jit.a, immI.int)
            ntosRefill(jit.a)
          cachedSlot = cached.regDst(pc)
        of opcRLoadF:
          flushCache()
          npushF(jit.a, cached.arg2[pc])
          refillCache(cached.regDst(pc))
        of opcRLoadS:
          flushCache()
          npushS(jit.a,
            jitImmortalStr(chunk.strings[cached.arg2[pc].uint16]),
            cast[pointer](jitBridgePushStr))
          refillCache(cached.regDst(pc))
        of opcRLoadG:
          flushCache()
          npushG(jit.a,
            jitImmortalStr(chunk.strings[cached.arg2[pc].uint16]),
            cast[pointer](jitBridgePushG))
          refillCache(cached.regDst(pc))
        of opcRMove:
          let dstM = cached.regDst(pc)
          let srcM = cached.regA(pc)
          if dstM != srcM:
            if cachedSlot == srcM:
              cachedSlot = dstM
            else:
              flushCache()
              loadTos(srcM)
              cachedSlot = dstM
        of opcRStoreG:
          flushCache()
          pushReg(cached.regDst(pc))
          npopG(jit.a,
            jitImmortalStr(chunk.strings[cached.arg2[pc].uint16]),
            cast[pointer](jitBridgePopG),
            kindOf(pc, cached.regDst(pc)).kindToTypeId)
        of opcRInc:
          flushCache()
          requireKinds(pc, cached.regDst(pc), {skInt})
          nincL(jit.a, cached.regDst(pc))
        of opcRDec:
          flushCache()
          requireKinds(pc, cached.regDst(pc), {skInt})
          ndecL(jit.a, cached.regDst(pc))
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
          template emitTosOp() =
            case oc
            of opcRAddI: ntosAdd(jit.a)
            of opcRSubI: ntosSub(jit.a)
            of opcRMultI: ntosMul(jit.a)
            of opcRDivI: ntosDiv(jit.a)
            of opcRModI: ntosMod(jit.a)
            of opcREqB, opcREqI: ntosEq(jit.a)
            of opcRLessI: ntosLess(jit.a)
            else: ntosGreater(jit.a)
          if cachedSlot == bRegI and aRegI != bRegI:
            pushReg(aRegI)
            emitTosOp()
          elif cachedSlot == aRegI:
            ntosFlush(jit.a)
            if aRegI != bRegI:
              loadTos(bRegI)
            emitTosOp()
          else:
            flushCache()
            pushReg(aRegI)
            loadTos(bRegI)
            emitTosOp()
          cachedSlot = cached.regDst(pc)
        of opcRAddF, opcRSubF, opcRMultF, opcRDivF,
           opcREqF, opcRLessF, opcRGreaterF:
          requireKinds(pc, cached.regA(pc),
            {skInt, skBool, skFloat, skUnknown})
          requireKinds(pc, cached.regB(pc),
            {skInt, skBool, skFloat, skUnknown})
          let aRegF = cached.regA(pc)
          let bRegF = cached.regB(pc)
          let laneOpT = case oc
            of opcRAddF: 5'i32
            of opcRSubF: 0'i32
            of opcRMultF: 1'i32
            of opcRDivF: 2'i32
            of opcREqF: 6'i32
            of opcRLessF: 3'i32
            else: 4'i32
          let laneFnT = case oc
            of opcRAddF: cast[pointer](jitFloatAdd)
            of opcRSubF: cast[pointer](jitFloatSub)
            of opcRMultF: cast[pointer](jitFloatMul)
            of opcRDivF: cast[pointer](jitFloatDiv)
            of opcREqF: cast[pointer](jitFloatEq)
            of opcRLessF: cast[pointer](jitFloatLess)
            else: cast[pointer](jitFloatGreater)
          let kindsF = kindOf(pc, aRegF).kindToTypeId or
            (kindOf(pc, bRegF).kindToTypeId shl 8)
          if cachedSlot == bRegF and aRegF != bRegF:
            pushReg(aRegF)
            emitDynFloatLane(jit.a, laneOpT, laneFnT, kindsF, pc,
              "", topInReg = true)
          elif cachedSlot == aRegF:
            ntosFlush(jit.a)
            if aRegF != bRegF:
              loadTos(bRegF)
            emitDynFloatLane(jit.a, laneOpT, laneFnT, kindsF, pc,
              "", topInReg = true)
          else:
            flushCache()
            pushReg(aRegF)
            pushReg(bRegF)
            emitDynFloatLane(jit.a, laneOpT, laneFnT, kindsF, pc)
          refillCache(cached.regDst(pc))
        of opcRNegI:
          requireKinds(pc, cached.regA(pc), {skInt, skBool, skUnknown})
          if cachedSlot != cached.regA(pc):
            flushCache()
            loadTos(cached.regA(pc))
          ntosNeg(jit.a)
          cachedSlot = cached.regDst(pc)
        of opcRNegF:
          requireKinds(pc, cached.regA(pc),
            {skInt, skBool, skFloat, skUnknown})
          if cachedSlot != cached.regA(pc):
            flushCache()
            loadTos(cached.regA(pc))
          nfloatNeg(jit.a, cast[pointer](jitFloatNeg),
                    kindOf(pc, cached.regA(pc)).kindToTypeId,
                    topInReg = true)
          refillCache(cached.regDst(pc))
        of opcRInvB:
          requireKinds(pc, cached.regA(pc), {skInt, skBool, skUnknown})
          if cachedSlot != cached.regA(pc):
            flushCache()
            loadTos(cached.regA(pc))
          ntosInv(jit.a)
          cachedSlot = cached.regDst(pc)
        of opcREqS:
          flushCache()
          pushReg(cached.regA(pc))
          pushReg(cached.regB(pc))
          npushI(jit.a, (kindOf(pc, cached.regA(pc)).kindToTypeId or
            (kindOf(pc, cached.regB(pc)).kindToTypeId shl 8)).int)
          nbridge3(jit.a, cast[pointer](jitEqStrSlow))
          refillCache(cached.regDst(pc))
        of opcRConcatStr:
          flushCache()
          pushReg(cached.regA(pc))
          pushReg(cached.regB(pc))
          npushI(jit.a, (kindOf(pc, cached.regA(pc)).kindToTypeId or
            (kindOf(pc, cached.regB(pc)).kindToTypeId shl 8)).int)
          nbridge3(jit.a, cast[pointer](jitConcatStrSlow))
          refillCache(cached.regDst(pc))
        of opcRGetJ:
          flushCache()
          pushReg(cached.regA(pc))
          pushReg(cached.arg2[pc].int)
          npushI(jit.a, (kindOf(pc, cached.regA(pc)).kindToTypeId or
            (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8)).int)
          nbridge3(jit.a, cast[pointer](jitGetJsonSlow))
          refillCache(cached.regDst(pc))
        of opcRSetJ:
          flushCache()
          pushReg(cached.regDst(pc))
          pushReg(cached.regA(pc))
          pushReg(cached.arg2[pc].int)
          npushI(jit.a, (kindOf(pc, cached.regDst(pc)).kindToTypeId or
            (kindOf(pc, cached.regA(pc)).kindToTypeId shl 8) or
            (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 16)).int)
          nbridge4(jit.a, cast[pointer](jitSetJsonSlow))
          ndiscard(jit.a, 1)
        of opcRGetF:
          flushCache()
          pushReg(cached.regA(pc))
          ngetF(jit.a, jitGetFieldSlow,
                kindOf(pc, cached.regA(pc)).kindToTypeId,
                cached.arg2[pc].int, pc)
          refillCache(cached.regDst(pc))
        of opcRSetF:
          flushCache()
          pushReg(cached.regDst(pc))
          pushReg(cached.regA(pc))
          nsetF(jit.a, jitSetFieldSlow,
                kindOf(pc, cached.regDst(pc)).kindToTypeId or
                (kindOf(pc, cached.regA(pc)).kindToTypeId shl 8),
                cached.arg2[pc].int, pc)
        of opcRGetI:
          flushCache()
          pushReg(cached.regA(pc))
          pushReg(cached.arg2[pc].int)
          ngetI(jit.a, jitGetItemSlow,
                kindOf(pc, cached.regA(pc)).kindToTypeId or
                (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8), pc)
          refillCache(cached.regDst(pc))
        of opcRSetI:
          flushCache()
          pushReg(cached.regDst(pc))
          pushReg(cached.regA(pc))
          pushReg(cached.arg2[pc].int)
          nsetI(jit.a, jitSetItemSlow,
                kindOf(pc, cached.regDst(pc)).kindToTypeId or
                (kindOf(pc, cached.regA(pc)).kindToTypeId shl 8) or
                (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 16), pc)
        of opcRGetDyn:
          flushCache()
          pushReg(cached.regA(pc))
          pushReg(cached.arg2[pc].int)
          ngetDyn(jit.a, jitGetDynSlow,
                  kindOf(pc, cached.regA(pc)).kindToTypeId or
                  (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 8), pc,
                  cast[pointer](jitBoxByteStr))
          refillCache(cached.regDst(pc))
        of opcRSetDyn:
          flushCache()
          pushReg(cached.regA(pc))
          pushReg(cached.regB(pc))
          pushReg(cached.arg2[pc].int)
          nsetDyn(jit.a, jitSetDynSlow,
                  kindOf(pc, cached.regA(pc)).kindToTypeId or
                  (kindOf(pc, cached.regB(pc)).kindToTypeId shl 8) or
                  (kindOf(pc, cached.arg2[pc].int).kindToTypeId shl 16), pc)
          refillCache(cached.regDst(pc))
        of opcRCallI:
          flushCache()
          let calleeRegF = cached.regA(pc)
          let argBaseF = cached.arg2[pc].int
          let argcF = cached.arg3[pc].int
          var argKindsF = newSeq[int32](argcF + 1)
          argKindsF[0] = kindOf(pc, calleeRegF).kindToTypeId
          pushReg(calleeRegF)
          for i in 0 ..< argcF:
            pushReg(argBaseF + i)
            argKindsF[i + 1] = kindOf(pc, argBaseF + i).kindToTypeId
          emitCallArgsNim(jit.a, argcF + 1)
          ncallInvokeTyped(jit.a, argcF + 1, 0,
            cast[pointer](jitCallIndirectFlat),
            jitImmortalTypes(argKindsF), cast[pointer](script))
          ncallFinish(jit.a, jitCallDropBytes(argcF + 1))
          refillCache(cached.regDst(pc))
        of opcRCallD:
          flushCache()
          let tp = callTps[pc]
          if tp == nil: bail()
          let argBase = cached.regA(pc)
          let argc = (cached.arg3[pc] and 0xFF).int
          let procId = cached.arg2[pc].int
          var argKinds = newSeq[int32](argc)
          for i in 0 ..< argc:
            pushReg(argBase + i)
            argKinds[i] = kindOf(pc, argBase + i).kindToTypeId
          let typesPtr = jitImmortalTypes(argKinds)
          let (inlOk, inlCached, inlEnd) = inlineEligible(vm, tp, nil)
          if inlOk:
            when defined(vancodeJitLog):
              stderr.writeLine "[jit-register] inlined ", tp.name,
                " in fragment at pc=", pc
            # Leaf inlining inside the fragment: args pop into the
            # scratch region above the fragment frame, the leaf
            # body emits via the shared emitRange (its return is
            # excluded by the range), result lands as the call
            # dst's cached value. Scratch never publishes: the
            # closure packs/unpacks only the fragment window.
            for ai in countdown(argc - 1, 0):
              npopL(jit.a, frameSize + ai)
            var seedKinds: seq[SlotKind]
            for i in 0 ..< argc:
              seedKinds.add(kindAt(inStates[pc], argBase + i))
            let inlStates = analyzeLeaf(inlCached, seedKinds)
            emitRange(vm, jit, nil, false, inlCached, tp.chunk, nil,
              inlStates, newSeq[Proc](inlCached.opcodes.len),
              labelFor, allocFrameSize, frameSize, frameSize,
              "i" & $pc, inlHoles, inlSkipReturn, 0, inlEnd - 1)
            if tp.hasResult:
              ntosLoadLocal(jit.a,
                frameSize + inlCached.regDst(inlEnd - 1))
              cachedSlot = cached.regDst(pc)
          else:
            if argc > 0:
              emitCallArgsNim(jit.a, argc)
            else:
              ncallAlloc(jit.a, 0)
            ncallInvokeTyped(jit.a, argc, procId,
              cast[pointer](jitCallProcBridgeFlatProc), typesPtr,
              cast[pointer](tp))
            if tp.hasResult:
              ncallFinish(jit.a, jitCallDropBytes(argc))
              refillCache(cached.regDst(pc))
            else:
              ncallFinishVoid(jit.a, jitCallDropBytes(argc))
        of opcRDynOp:
          flushCache()
          let dynOpId = cached.arg2[pc].int32
          let dynIsBin = dynOpId < dopNeg.int32
          let aRegD = cached.regA(pc)
          let bRegD = cached.regB(pc)
          var kb = skInt
          pushReg(aRegD)
          if dynIsBin:
            kb = kindOf(pc, bRegD)
            pushReg(bRegD)
          let ka = kindOf(pc, aRegD)
          let kindsPacked = ka.kindToTypeId or (kb.kindToTypeId shl 8)
          if dynIsBin and dynOpId == dopAdd.int32 and
             (ka == skRef or kb == skRef):
            # String-add lane (mirrors the stack frontend).
            nfloatBinop(jit.a, cast[pointer](jitDynStrAdd), kindsPacked)
          elif dynIsBin and dynOpId == dopAdd.int32 and
               ka == skFloat and kb == skFloat:
            when defined(vancodeJitLog):
              stderr.writeLine "[jit-register] dynop float-add lane " &
                "in fragment pc=", pc
            emitDynFloatLane(jit.a, 5'i32,
              cast[pointer](jitDynOpAddBridge), kindsPacked, pc)
            nboxSlot(jit.a, cast[pointer](jitBoxSlot), tyFloat.int32)
          elif dynIsBin and dynIntLaneOp(dynOpId) and
               dynIntLaneKindOk(ka.kindToTypeId) and
               dynIntLaneKindOk(kb.kindToTypeId):
            emitDynOpIntLane(jit.a, dynOpId,
              cast[pointer](jitDynOpSlow), kindsPacked, pc)
          elif dynOpId in {dopSub.int32, dopMul.int32, dopDiv.int32,
              dopLt.int32, dopGt.int32, dopMod.int32}:
            # Guarded float lane (mirrors the stack frontend; no
            # provenance shortcuts in this frontend).
            let laneOp = case DynOpId(dynOpId)
              of dopSub: 0'i32
              of dopMul: 1'i32
              of dopDiv: 2'i32
              of dopLt: 3'i32
              of dopMod: 8'i32
              else: 4'i32
            let laneFn = case DynOpId(dynOpId)
              of dopSub: cast[pointer](jitDynOpSub)
              of dopMul: cast[pointer](jitDynOpMul)
              of dopDiv: cast[pointer](jitDynOpDiv)
              of dopLt: cast[pointer](jitDynOpLt)
              of dopMod: cast[pointer](jitDynOpMod)
              else: cast[pointer](jitDynOpGt)
            emitDynFloatLane(jit.a, laneOp, laneFn, kindsPacked, pc)
          else:
            nDynOp(jit.a, jitDynOpSlow, dynOpId, kindsPacked, pc)
          refillCache(cached.regDst(pc))
        of opcRPatOp:
          flushCache()
          pushReg(cached.regA(pc))
          var kb2 = skInt
          let bPat = cached.regB(pc)
          if bPat != 0xFFFF:
            kb2 = kindOf(pc, bPat)
            pushReg(bPat)
          nPatOp(jit.a, jitPatOpSlow, cached.arg2[pc].int32,
                 kindOf(pc, cached.regA(pc)).kindToTypeId or
                 (kb2.kindToTypeId shl 8), pc)
          refillCache(cached.regDst(pc))
        of opcRConstrArray:
          flushCache()
          let cntA = cached.arg2[pc].int
          let firstA = cached.regA(pc)
          var ck = newSeq[int32](cntA)
          for i in 0 ..< cntA:
            pushReg(firstA + i)
            ck[i] = kindOf(pc, firstA + i).kindToTypeId
          if cntA > 0:
            emitCallArgsNim(jit.a, cntA)
          else:
            ncallAlloc(jit.a, 0)
          ncallInvokeTyped(jit.a, cntA, cntA,
            cast[pointer](jitConstrArrayFlat), jitImmortalTypes(ck), nil)
          ncallFinish(jit.a, jitCallDropBytes(cntA))
          refillCache(cached.regDst(pc))
        of opcRConstrObj:
          flushCache()
          let cntO = cached.arg2[pc].int
          let firstO = cached.regA(pc)
          var ck2 = newSeq[int32](cntO)
          for i in 0 ..< cntO:
            pushReg(firstO + i)
            ck2[i] = kindOf(pc, firstO + i).kindToTypeId
          var keys: seq[string]
          for kid in cached.strKeys[pc]:
            keys.add(chunk.strings[kid])
          if cntO > 0:
            emitCallArgsNim(jit.a, cntO)
          else:
            ncallAlloc(jit.a, 0)
          ncallInvokeTyped(jit.a, cntO, cntO,
            cast[pointer](jitConstrObjFlat),
            cast[pointer](jitImmortalConstrMeta(ck2, keys)), nil)
          ncallFinish(jit.a, jitCallDropBytes(cntO))
          refillCache(cached.regDst(pc))
        of opcRJump:
          flushCache()
          let tgtJ = cached.jumpTargets[pc]
          if tgtJ in exitLblFor:
            njumpFwd(jit.a, exitLblFor[tgtJ])
          else:
            let lblJ = labelOf(tgtJ)
            if lblJ < 0: bail()
            if tgtJ <= pc: njumpBack(jit.a, lblJ)
            else: njumpFwd(jit.a, lblJ)
        of opcRJumpBack:
          flushCache()
          let lbl2 = labelOf(cached.jumpTargets[pc])
          if lbl2 < 0: bail()
          njumpBack(jit.a, lbl2)
        of opcRJumpIfFalse, opcRJumpIfTrue:
          let tgtC = cached.jumpTargets[pc]
          let lbl3 = exitLblFor.getOrDefault(tgtC, labelOf(tgtC))
          if lbl3 < 0 or tgtC <= pc: bail()
          let condReg = cached.regDst(pc)
          let ck = kindOf(pc, condReg)
          if ck in {skInt, skBool} and cachedSlot == condReg:
            cachedSlot = -1
            if oc == opcRJumpIfFalse:
              ntosJumpFwdF(jit.a, lbl3)
            else:
              ntosJumpFwdT(jit.a, lbl3)
          else:
            if cachedSlot == condReg:
              ntosFlush(jit.a)
              cachedSlot = -1
            else:
              flushCache()
              pushReg(condReg)
            if oc == opcRJumpIfFalse:
              if ck in {skInt, skBool}:
                njumpFwdF(jit.a, lbl3)
              else:
                njumpFwdF(jit.a, lbl3, cast[pointer](jitJumpCond),
                          ck.kindToTypeId)
            else:
              if ck in {skInt, skBool}:
                njumpFwdT(jit.a, lbl3)
              else:
                njumpFwdT(jit.a, lbl3, cast[pointer](jitJumpCond),
                          ck.kindToTypeId)
            ndiscard(jit.a, 1)
        else:
          flushCache()
          # No lowering for this opcode: host branches admitted
          # via vmJitNimAllowCase extend this case and emit above;
          # anything else bails to the interpreter.
          bail()

    # Side-exit stubs: each exit edge jumps to its stub with any
    # condition consumed; report that exit pc and return.
    if cachedSlot >= 0:
      ntosStoreLocal(jit.a, cachedSlot)
    for ep in frag.exitPcs:
      ndefLabel(jit.a, exitLblFor[ep])
      npushI(jit.a, ep)
      nreturnVal(jit.a)
  except RegBail as e:
    when defined(vancodeJitLog):
      stderr.writeLine "[jit-register] fragment bail ", e.msg
    jit.a.execBuf.destroy()
    return nil
  except DynasmError:
    when defined(vancodeJitLog):
      stderr.writeLine "[jit-register] fragment compile failed"
    jit.a.execBuf.destroy()
    return nil

  var codeBuf = nimJitFinish(jit)
  if codeBuf.length == 0:
    codeBuf.destroy()
    return nil
  jitTrackCodeBuf(codeBuf.mem, codeBuf.length)
  jitTrackNimBuf(codeBuf)
  let codePtr = cast[pointer](codeBuf.mem)
  let kindsCopy = frag.kinds
  let frameSizeF = frameSize
  let allocFrameSizeF = allocFrameSize
  let exitPcsF = frag.exitPcs
  result = proc (args: StackView, argc: int): Value {.closure.} =
    # Entry guard + pack, by sampled kind per slot. The buffer is
    # allocFrameSizeF wide (fragment window + inline scratch);
    # only the window slots are packed/unpacked.
    var flat = newSeq[int64](allocFrameSizeF)
    for i in 0 ..< frameSizeF:
      let v = args[i]
      let actual = if v == nil: tyNil.int32 else: v.typeId.int32
      let want = if i < kindsCopy.len: kindsCopy[i] else: tyAny.int32
      if actual != want:
        return initValue(-2'i64)
      flat[i] = case want
        of tyInt.int32: v.intVal
        of tyBool.int32: v.boolVal.ord.int64
        of tyFloat.int32: cast[int64](v.floatVal)
        else: jitRootValue(v)
    type JitFn = proc (flatArgs: ptr int64, argc: int): int64 {.cdecl.}
    let r = cast[JitFn](codePtr)(addr flat[0], frameSizeF.cint)
    if r.int notin exitPcsF:
      return initValue(-2'i64)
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
    initValue(r)

