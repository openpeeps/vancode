# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Whole-proc JIT compiler for the register backend. Consumes the
## backend-neutral IR (`ir.nim`, lowered from register `CachedOps`)
## and emits native code through the shared `emit_nim` stack-machine
## emitter: each IR instruction pushes its source slots, emits the
## same primitive the stack frontend emits for the corresponding
## opcode, and pops the result into the destination slot. Register
## indexes are the JIT frame slots directly (slot i = register i),
## which the published closure sizes from `frameSize`.
##
## Soundness discipline mirrors the stack frontend: a per-register
## kind dataflow (meet at joins, bottom = unassigned) decides
## inline-vs-bridge lowering per instruction. Anything the analysis
## cannot prove (operand kinds outside the lane's set, opcodes with
## no native lowering) fails the whole proc to the interpreter,
## exactly like the stack compiler's bail-outs. Never emits wrong
## code: bail is always available.
import std/[tables, sysatomics]
import pkg/voodoo/extensibles
import dynasm

import ../[chunk, value, vm]
import ./compiler_bridge, ./emit_nim, ./ir

type
  RegBail = object of CatchableError
    ## Internal control flow: abandon this compile attempt.

template bail() =
  raise newException(RegBail, "register JIT bail")

const
  kBottom = -1
    ## Dataflow code for "no predecessor has reached this slot yet".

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

proc transferKinds(ins: IrInstr, st: var seq[int],
    callTarget: Proc = nil) =
  ## One IR instruction's effect on register kinds.
  template srcKind(r: int): SlotKind = kindAt(st, r)
  case ins.op
  of irLoadBool: st.setKind(ins.dst, skBool)
  of irLoadInt: st.setKind(ins.dst, skInt)
  of irLoadFloat: st.setKind(ins.dst, skFloat)
  of irLoadNil, irLoadString, irLoadProc, irLoadJNil, irConstrArray,
     irConstrObj, irCreateCoro:
    st.setKind(ins.dst, skRef)
  of irLoadGlobal, irLoadPointer, irGetField, irGetIndex, irGetJson,
     irGetDyn, irCatchValue, irCoroResume:
    st.setKind(ins.dst, skUnknown)
  of irMove:
    st.setKind(ins.dst, srcKind(ins.a))
  of irInc, irDec, irNegI, irAddI, irSubI, irMulI, irDivI, irModI:
    st.setKind(ins.dst, skInt)
  of irAddF, irSubF, irMulF, irDivF, irNegF:
    st.setKind(ins.dst, skFloat)
  of irInvB, irEqB, irEqI, irLessI, irGreaterI, irEqF, irLessF,
     irGreaterF, irEqS:
    st.setKind(ins.dst, skBool)
  of irConcatStr:
    st.setKind(ins.dst, skRef)
  of irDynOp:
    st.setKind(ins.dst, dynOpResultKind(DynOpId(ins.aux)))
  of irPatOp:
    st.setKind(ins.dst, patOpResultKind(PatOpId(ins.aux), srcKind(ins.a)))
  of irSetDyn, irCustom:
    st.setKind(ins.dst, skUnknown)
  of irCallDirect:
    if callTarget != nil and callTarget.hasResult:
      st.setKind(ins.dst, resultKindOf(callTarget))
  else:
    discard

proc resolveCallDirect(vm: Vm, theProc: Proc,
    ins: IrInstr): Proc =
  ## Callee `Proc` for a direct call, mirroring the register VM's
  ## `opcRCallD` resolution (own chunk, then imported modules).
  if theProc != nil and theProc.chunk != nil and
     ins.aux == theProc.procId and ins.str == theProc.chunk.file:
    return theProc
  var owner: Script = nil
  if ins.str in vm.importedModules:
    owner = vm.importedModules[ins.str]
  if owner == nil:
    for _, s in vm.importedModules:
      if ins.aux >= 0 and ins.aux < s.procs.len and
         s.procs[ins.aux].chunk != nil and
         s.procs[ins.aux].chunk.file == ins.str:
        owner = s
        break
  if owner != nil and ins.aux >= 0 and ins.aux < owner.procs.len:
    return owner.procs[ins.aux]
  nil

const unsupportedOps* = {irLoadJNil, irLoadProc, irLoadPointer,
  irGetJson, irSetJson, irCallIndirect,
  irTryBegin, irTryEnd, irThrow, irCatchValue, irImportModule,
  irCreateCoro, irCoroResume, irCoroYield, irEqS, irConcatStr}
  ## IR ops with no native lowering yet: presence anywhere in the
  ## proc fails the compile to the interpreter (the stack frontend
  ## bails the same shapes). Grows as lanes land.

proc jitRegAdmitted(oc: Opcode): bool =
  ## Allowlist for the register JIT frontend: core register opcodes
  ## plus host-defined ones admitted via
  ## `extendCaseStmt "vmJitNimAllowCase"` (same anchor as the stack
  ## frontend; in a register binary only this frontend is compiled,
  ## so the injected branches see register opcodes).
  extendableCase "vmJitNimAllowCase":
    case oc
    of opcRNoop, opcRLoadTrue, opcRLoadFalse, opcRLoadNil, opcRLoadI,
       opcRLoadF, opcRLoadS, opcRLoadG, opcRMove, opcRStoreG,
       opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI, opcRNegI,
       opcRAddF, opcRSubF, opcRMultF, opcRDivF, opcRNegF, opcRInvB,
       opcRInc, opcRDec, opcREqB, opcREqI, opcRLessI, opcRGreaterI,
       opcREqF, opcRLessF, opcRGreaterF,
       opcRGetF, opcRSetF, opcRGetI, opcRSetI, opcRGetDyn, opcRSetDyn,
       opcRDynOp, opcRPatOp, opcRConstrArray, opcRConstrObj,
       opcRJump, opcRJumpIfTrue, opcRJumpIfFalse, opcRJumpBack,
       opcRCallD, opcRReturnVal, opcRReturnVoid, opcRHalt:
      result = true
    else:
      result = false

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
  let prog = lowerRegister(cached, theProc.chunk)
  let instrs = prog.instrs
  let n = instrs.len
  let frameSize = max(prog.frameSize, theProc.paramCount)
  if frameSize <= 0: return nil

  # Pre-scan: unsupported ops and unresolvable calls fail wholesale.
  var callTps = newSeq[Proc](n)
  for pc in 0 ..< n:
    let ins = instrs[pc]
    if ins.op in unsupportedOps:
      when defined(vancodeJitLog):
        stderr.writeLine "[jit-register] bail unsupported ", ins.op,
          " in ", theProc.name
      return nil
    if ins.op == irCustom and
       not jitRegAdmitted(cached.opcodes[pc]):
      when defined(vancodeJitLog):
        stderr.writeLine "[jit-register] bail custom opcode not ",
          "admitted in ", theProc.name
      return nil
    if ins.op == irCallDirect:
      let tp = resolveCallDirect(vm, theProc, ins)
      if tp == nil:
        when defined(vancodeJitLog):
          stderr.writeLine "[jit-register] bail unresolved call ",
            ins.aux, " in ", theProc.name
        return nil
      callTps[pc] = tp
    if ins.op in {irJump, irJumpBack, irJumpIfTrue, irJumpIfFalse} and
       (ins.target < 0 or ins.target >= n):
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
    let ins = instrs[pc]
    case ins.op
    of irJump, irJumpBack:
      if ins.target >= 0:
        result.add(ins.target)
    of irReturnVal, irReturnVoid, irHalt, irThrow:
      discard
    of irJumpIfTrue, irJumpIfFalse:
      result.add(ins.target)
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
      transferKinds(instrs[pc], outSt,
        if instrs[pc].op == irCallDirect: callTps[pc] else: nil)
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

  var jit = initNimJit()
  template kindOf(pc, slot: int): SlotKind =
    kindAt(inStates[pc], slot)
  template requireKinds(pc: int, slot: int, allowed: set[SlotKind]) =
    if kindOf(pc, slot) notin allowed:
      raise newException(RegBail, "kind " & $kindOf(pc, slot) &
        " slot " & $slot & " pc " & $pc &
        " op " & $instrs[pc].op)
  try:
    var labelFor = initTable[int, int]()
    var nextLabel = 0
    for pc in 0 ..< n:
      let ins = instrs[pc]
      if ins.op in {irJump, irJumpBack, irJumpIfTrue, irJumpIfFalse} and
         ins.target >= 0 and ins.target notin labelFor:
        labelFor[ins.target] = nextLabel
        inc nextLabel
    proc labelOf(t: int): int =
      labelFor.getOrDefault(t, -1)

    nprologue(jit.a)
    for pc in 0 ..< n:
      let ins = instrs[pc]
      let oc = cached.opcodes[pc]
      if pc in labelFor:
        ndefLabel(jit.a, labelFor[pc])
      template pushReg(r: int) =
        npushL(jit.a, r)
      template popReg(r: int) =
        npopL(jit.a, r)
      case ins.op
      of irNop:
        discard
      of irLoadBool:
        if ins.immI != 0: npushTrue(jit.a) else: npushFalse(jit.a)
        popReg(ins.dst)
      of irLoadNil:
        npushNil(jit.a, cast[pointer](jitNilTag))
        popReg(ins.dst)
      of irLoadInt:
        npushI(jit.a, ins.immI.int)
        popReg(ins.dst)
      of irLoadFloat:
        npushF(jit.a, cast[int64](ins.immF))
        popReg(ins.dst)
      of irLoadString:
        npushS(jit.a, jitImmortalStr(ins.str),
               cast[pointer](jitBridgePushStr))
        popReg(ins.dst)
      of irLoadGlobal:
        npushG(jit.a, jitImmortalStr(ins.str),
               cast[pointer](jitBridgePushG))
        popReg(ins.dst)
      of irMove:
        if ins.dst != ins.a:
          pushReg(ins.a)
          popReg(ins.dst)
      of irStoreGlobal:
        pushReg(ins.a)
        npopG(jit.a, jitImmortalStr(ins.str),
              cast[pointer](jitBridgePopG),
              kindOf(pc, ins.a).kindToTypeId)
      of irInc:
        requireKinds(pc, ins.dst, {skInt})
        nincL(jit.a, ins.dst)
      of irDec:
        requireKinds(pc, ins.dst, {skInt})
        ndecL(jit.a, ins.dst)
      of irAddI, irSubI, irMulI, irDivI, irModI,
         irEqB, irEqI, irLessI, irGreaterI:
        requireKinds(pc, ins.a, {skInt, skBool})
        requireKinds(pc, ins.b, {skInt, skBool})
        pushReg(ins.a)
        pushReg(ins.b)
        case ins.op
        of irAddI: naddI(jit.a)
        of irSubI: nsubI(jit.a)
        of irMulI: nmulI(jit.a)
        of irDivI: ndivI(jit.a)
        of irModI: nmodI(jit.a)
        of irEqB, irEqI: neqI(jit.a)
        of irLessI: nlessI(jit.a)
        else: ngreaterI(jit.a)
        popReg(ins.dst)
      of irAddF, irSubF, irMulF, irDivF, irEqF, irLessF, irGreaterF:
        requireKinds(pc, ins.a, {skInt, skBool, skFloat})
        requireKinds(pc, ins.b, {skInt, skBool, skFloat})
        pushReg(ins.a)
        pushReg(ins.b)
        let fn = case ins.op
          of irAddF: cast[pointer](jitFloatAdd)
          of irSubF: cast[pointer](jitFloatSub)
          of irMulF: cast[pointer](jitFloatMul)
          of irDivF: cast[pointer](jitFloatDiv)
          of irEqF: cast[pointer](jitFloatEq)
          of irLessF: cast[pointer](jitFloatLess)
          else: cast[pointer](jitFloatGreater)
        nfloatBinop(jit.a, fn,
          kindOf(pc, ins.a).kindToTypeId or
          (kindOf(pc, ins.b).kindToTypeId shl 8))
        popReg(ins.dst)
      of irNegI:
        requireKinds(pc, ins.a, {skInt, skBool})
        pushReg(ins.a)
        nnegI(jit.a)
        popReg(ins.dst)
      of irNegF:
        requireKinds(pc, ins.a, {skInt, skBool, skFloat})
        pushReg(ins.a)
        nfloatNeg(jit.a, cast[pointer](jitFloatNeg),
                  kindOf(pc, ins.a).kindToTypeId)
        popReg(ins.dst)
      of irInvB:
        requireKinds(pc, ins.a, {skInt, skBool})
        pushReg(ins.a)
        ninvB(jit.a)
        popReg(ins.dst)
      of irGetField:
        pushReg(ins.a)
        ngetF(jit.a, jitGetFieldSlow,
              kindOf(pc, ins.a).kindToTypeId, ins.aux, pc)
        popReg(ins.dst)
      of irSetField:
        pushReg(ins.a)
        pushReg(ins.b)
        nsetF(jit.a, jitSetFieldSlow,
              kindOf(pc, ins.a).kindToTypeId or
              (kindOf(pc, ins.b).kindToTypeId shl 8), ins.aux, pc)
      of irGetIndex:
        pushReg(ins.a)
        pushReg(ins.b)
        ngetI(jit.a, jitGetItemSlow,
              kindOf(pc, ins.a).kindToTypeId or
              (kindOf(pc, ins.b).kindToTypeId shl 8), pc)
        popReg(ins.dst)
      of irSetIndex:
        pushReg(ins.a)
        pushReg(ins.b)
        pushReg(ins.c)
        nsetI(jit.a, jitSetItemSlow,
              kindOf(pc, ins.a).kindToTypeId or
              (kindOf(pc, ins.b).kindToTypeId shl 8) or
              (kindOf(pc, ins.c).kindToTypeId shl 16), pc)
      of irGetDyn:
        pushReg(ins.a)
        pushReg(ins.b)
        ngetDyn(jit.a, jitGetDynSlow,
                kindOf(pc, ins.a).kindToTypeId or
                (kindOf(pc, ins.b).kindToTypeId shl 8), pc,
                cast[pointer](jitBoxByteStr))
        popReg(ins.dst)
      of irSetDyn:
        pushReg(ins.a)
        pushReg(ins.b)
        pushReg(ins.c)
        nsetDyn(jit.a, jitSetDynSlow,
                kindOf(pc, ins.a).kindToTypeId or
                (kindOf(pc, ins.b).kindToTypeId shl 8) or
                (kindOf(pc, ins.c).kindToTypeId shl 16), pc)
        popReg(ins.dst)
      of irDynOp:
        pushReg(ins.a)
        var kb = skInt
        if ins.b >= 0:
          kb = kindOf(pc, ins.b)
          pushReg(ins.b)
        nDynOp(jit.a, jitDynOpSlow, ins.aux.int32,
               kindOf(pc, ins.a).kindToTypeId or
               (kb.kindToTypeId shl 8), pc)
        popReg(ins.dst)
      of irPatOp:
        pushReg(ins.a)
        var kb2 = skInt
        if ins.b >= 0:
          kb2 = kindOf(pc, ins.b)
          pushReg(ins.b)
        nPatOp(jit.a, jitPatOpSlow, ins.aux.int32,
               kindOf(pc, ins.a).kindToTypeId or
               (kb2.kindToTypeId shl 8), pc)
        popReg(ins.dst)
      of irJump:
        let lbl = labelOf(ins.target)
        if lbl < 0: bail()
        if ins.target <= pc: njumpBack(jit.a, lbl)
        else: njumpFwd(jit.a, lbl)
      of irJumpBack:
        let lbl2 = labelOf(ins.target)
        if lbl2 < 0: bail()
        njumpBack(jit.a, lbl2)
      of irJumpIfFalse, irJumpIfTrue:
        let lbl3 = labelOf(ins.target)
        if lbl3 < 0 or ins.target <= pc: bail()
        pushReg(ins.a)
        let ck = kindOf(pc, ins.a)
        if ins.op == irJumpIfFalse:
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
      of irConstrArray:
        var ck = newSeq[int32](ins.ops.len)
        for i in 0 ..< ins.ops.len:
          pushReg(ins.ops[i])
          ck[i] = kindOf(pc, ins.ops[i]).kindToTypeId
        if ins.ops.len > 0:
          emitCallArgsNim(jit.a, ins.ops.len)
        else:
          ncallAlloc(jit.a, 0)
        ncallInvokeTyped(jit.a, ins.ops.len, ins.aux,
          cast[pointer](jitConstrArrayFlat), jitImmortalTypes(ck), nil)
        ncallFinish(jit.a, jitCallDropBytes(ins.ops.len))
        popReg(ins.dst)
      of irConstrObj:
        var ck2 = newSeq[int32](ins.ops.len)
        for i in 0 ..< ins.ops.len:
          pushReg(ins.ops[i])
          ck2[i] = kindOf(pc, ins.ops[i]).kindToTypeId
        if ins.ops.len > 0:
          emitCallArgsNim(jit.a, ins.ops.len)
        else:
          ncallAlloc(jit.a, 0)
        ncallInvokeTyped(jit.a, ins.ops.len, ins.aux,
          cast[pointer](jitConstrObjFlat),
          cast[pointer](jitImmortalConstrMeta(ck2, ins.keys)), nil)
        ncallFinish(jit.a, jitCallDropBytes(ins.ops.len))
        popReg(ins.dst)
      of irCallDirect:
        let tp = callTps[pc]
        if tp == nil: bail()
        var argKinds = newSeq[int32](ins.argc)
        for i in 0 ..< ins.argc:
          pushReg(ins.ops[i])
          argKinds[i] = kindOf(pc, ins.ops[i]).kindToTypeId
        let typesPtr = jitImmortalTypes(argKinds)
        if ins.argc > 0:
          emitCallArgsNim(jit.a, ins.argc)
        else:
          ncallAlloc(jit.a, 0)
        ncallInvokeTyped(jit.a, ins.argc, ins.aux,
          cast[pointer](jitCallProcBridgeFlatProc), typesPtr,
          cast[pointer](tp))
        if tp.hasResult:
          ncallFinish(jit.a, jitCallDropBytes(ins.argc))
          popReg(ins.dst)
        else:
          ncallFinishVoid(jit.a, jitCallDropBytes(ins.argc))
      of irReturnVal:
        pushReg(ins.a)
        let rk = kindOf(pc, ins.a)
        if theProc.jitReturnString or theProc.jitReturnRef:
          nboxSlot(jit.a, cast[pointer](jitBoxSlot), rk.kindToTypeId)
        elif theProc.jitReturnFloat and rk != skFloat:
          ntoFloatBits(jit.a, cast[pointer](jitToFloatBits),
                       rk.kindToTypeId)
        elif not (theProc.jitReturnBool or theProc.jitReturnFloat) and
             rk in {skBool, skFloat}:
          nboxSlot(jit.a, cast[pointer](jitBoxSlot), rk.kindToTypeId)
        nreturnVal(jit.a)
      of irReturnVoid:
        nreturnVoid(jit.a)
      of irHalt:
        if ins.a >= 0:
          pushReg(ins.a)
          let hk = kindOf(pc, ins.a)
          if theProc.jitReturnString or theProc.jitReturnRef:
            nboxSlot(jit.a, cast[pointer](jitBoxSlot), hk.kindToTypeId)
          elif theProc.jitReturnFloat and hk != skFloat:
            ntoFloatBits(jit.a, cast[pointer](jitToFloatBits),
                         hk.kindToTypeId)
          nreturnVal(jit.a)
        else:
          nreturnVoid(jit.a)
      else:
        # Host-defined opcodes (and anything not lowered above):
        # hosts inject native emission here via
        # `extendCaseStmt "vmJitNimEmitCase"`, with `oc`, `ins`,
        # `pc`, `cached` and the `jit` session in scope. The branch
        # must set `handled = true` after emitting; otherwise the
        # compile bails to the interpreter (never emits wrong code).
        var handled = false
        extendableCase "vmJitNimEmitCase":
          case oc
          else: discard
        if not handled: bail()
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
  if codeBuf.length == 0:
    codeBuf.destroy()
    return nil
  when defined(vancodeJitLog):
    stderr.writeLine "[jit-register] compiled ", theProc.name,
      " frameSize=", frameSize, " instrs=", n
  result = publishRegisterCode(theProc, codeBuf, frameSize, vm, isMain)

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
