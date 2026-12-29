## Runtime helpers called by Baseline JIT slow paths.
##
## These functions use the C ABI and only receive raw pointers/values. Fast
## paths in generated code stay allocation-free; anything that can allocate,
## call a host hook, or enter the interpreter comes through here and re-reads
## operands from the canonical frame slots.

import std/math
import ../../abi/value, ../../abi/types, ../heap, ../feedback, ../code,
  ../vm
import ./layout
import ./entry
import ./state
import ./opt/policy
import ./opt/deopt

when defined(features.vancode.jitLog):
  var debugCallCount {.global.}: int
  var profArithSlow {.global.}: int64
  var profCmpSlow {.global.}: int64
  var profExtensionSlow {.global.}: int64
  var profFallback {.global.}: int64
  var profTruthy {.global.}: int64
  var profGetPropSlow {.global.}: int64
  var profSetPropSlow {.global.}: int64
  var profCallOp {.global.}: int64
  var profCallOpCompiled {.global.}: int64
  var profCallOpInterpreted {.global.}: int64
  var profCallOpFallback {.global.}: int64
  var profCallHost {.global.}: int64
  var profInvokeCompiled {.global.}: int64
  var profRunInterpreted {.global.}: int64
  var profEnter {.global.}: int64
  var profCallHook {.global.}: int64
  var profOptDeopt {.global.}: int64
  var profOptEnter {.global.}: int64

  proc reportJitProfile*() =
    stderr.writeLine("jit profile: enter=" & $profEnter &
      " callHook=" & $profCallHook &
      " invokeCompiled=" & $profInvokeCompiled &
      " runInterpreted=" & $profRunInterpreted &
      " callOp=" & $profCallOp &
      " callOpCompiled=" & $profCallOpCompiled &
      " callOpInterpreted=" & $profCallOpInterpreted &
      " callOpFallback=" & $profCallOpFallback &
      " callHost=" & $profCallHost &
      " arithSlow=" & $profArithSlow &
      " cmpSlow=" & $profCmpSlow &
      " extSlow=" & $profExtensionSlow &
      " fallback=" & $profFallback &
      " truthy=" & $profTruthy &
      " getPropSlow=" & $profGetPropSlow &
      " setPropSlow=" & $profSetPropSlow &
      " optEnter=" & $profOptEnter &
      " optDeopt=" & $optDeoptTotal() &
      " optSlow=" & $optStringSlowTotals() &
      " optDynCall=" & $optDynCallTotals() &
      " cellsAlloc=" & $gcAllocTotal &
      " cellsSwept=" & $gcSweptTotal &
      " gc=" & $gcCollectTotal &
      " allocKinds=" & $gcAllocByKind[
        int(uint8(cellString))] & "/" &
      $gcAllocByKind[int(uint8(cellArray))] & "/" &
      $gcAllocByKind[int(uint8(cellObject))] & "/" &
      $gcAllocByKind[int(uint8(cellFunction))] & "/" &
      $gcAllocByKind[int(uint8(cellAccessor))] & "/" &
      $gcAllocByKind[int(uint8(cellBuilder))])

proc valueTargetId(rt: Runtime, v: Value): uint32 {.inline.} =
  ## Same identity scheme as the interpreter's `callTargetId`:
  ## code block id for script functions, value-bits hash otherwise.
  let cb = codeBlockOfFunction(rt, v)
  if cb != nil and cb.id != 0:
    return cb.id
  let bits = bitsOf(v)
  result = uint32(bits xor (bits shr 32))
  if result == 0:
    result = 1

proc validSlot(frame: Frame, idx: int32): bool {.inline.} =
  frame != nil and idx >= 0 and int(idx) < frame.count

proc clearJitHooks(hooks: var VmHooks) =
  hooks.jitThread = nil
  hooks.jitCall = nil
  hooks.jitEnter = nil
  hooks.jitCompile = nil
  hooks.jitEnsureCompiled = nil

proc runInterpreted(exec: JitExec, cb: CodeBlock, callee: Value,
    thisValue: Value, args: ptr UncheckedArray[Value], argc: int32,
    outResult: ptr Value): cint =
  when defined(features.vancode.jitLog):
    inc profRunInterpreted
  if exec == nil or exec.rt == nil or cb == nil or cb.unlinked == nil:
    return runError
  let allocSize = callFrameAllocSize(int32(cb.unlinked.frameSize),
    int32(cb.unlinked.paramCount), argc)
  let frame = allocFrame(exec.rt, allocSize)
  fillCallArgs(frame, int32(cb.unlinked.frameSize),
    int32(cb.unlinked.paramCount),
    args, argc)
  let ctx = newExecContext(exec.rt, cb, frame, 0, callee, thisValue, argc, -1)
  ctx.hooks = exec.hooks
  ctx.hookCtx = exec.hookCtx
  var status = runInterpreter(ctx, 0x3fffffff)
  while status == runTierCheck:
    status = runInterpreter(ctx, 0x3fffffff)
  if status == runSuspended:
    # Safety net: an async target reached the generic interpreted
    # path. Preserve the tree for the host instead of freeing it
    # under a live resume reaction; report the promise.
    if outResult != nil:
      outResult[] = ctx.asyncPromise
    notifySuspended(ctx)
    return status
  if outResult != nil:
    outResult[] = ctx.result
  destroyExecContextTree(ctx)
  freeFrame(exec.rt, frame)
  result = status

proc runAsyncInterpreted(exec: JitExec, cb: CodeBlock, callee: Value,
    thisValue: Value, args: ptr UncheckedArray[Value], argc: int32,
    outResult: ptr Value): cint =
  ## First segment of an async callee invoked from compiled code:
  ## mint the promise, run interpreter-only, then settle (terminal)
  ## or detach (suspended). The caller always receives the promise
  ## as its call result; only infrastructure statuses propagate.
  if exec == nil or exec.rt == nil or cb == nil or cb.unlinked == nil:
    return runError
  if exec.hooks.asyncMint == nil:
    return runError
  var promise = emptyValue()
  if exec.hooks.asyncMint(exec.hookCtx, exec.rt, addr promise) == 0 or
      isEmpty(promise):
    return runError
  let allocSize = callFrameAllocSize(int32(cb.unlinked.frameSize),
    int32(cb.unlinked.paramCount), argc)
  let frame = allocFrame(exec.rt, allocSize)
  fillCallArgs(frame, int32(cb.unlinked.frameSize),
    int32(cb.unlinked.paramCount),
    args, argc)
  let ctx = newExecContext(exec.rt, cb, frame, 0, callee, thisValue,
    argc, -1)
  ctx.hooks = exec.hooks
  ctx.hookCtx = exec.hookCtx
  ctx.asyncPromise = promise
  var status = runInterpreter(ctx, 0x3fffffff)
  while status == runTierCheck:
    status = runInterpreter(ctx, 0x3fffffff)
  if outResult != nil:
    outResult[] = promise
  if status == runSuspended:
    notifySuspended(ctx)
    return runReturn
  settleAsync(ctx, status != runReturn and status != runDone,
    ctx.result)
  destroyExecContextTree(ctx)
  freeFrame(exec.rt, frame)
  if status in {runReturn, runDone, runUncaughtThrow}:
    return runReturn
  status

## VmHooks.jitCall adapter: invoke compiled `cb` and return its status.
proc jitCallHook*(jitThread: pointer, rt: Runtime, cb: CodeBlock,
    callee: Value, thisValue: Value, args: ptr UncheckedArray[Value],
    argc: int32, outResult: ptr Value): cint {.cdecl.} =
  if jitThread == nil or cb == nil:
    return runRunning
  if isAsyncCode(cb):
    return runAsyncInterpreted(cast[JitExec](jitThread), cb, callee,
      thisValue, args, argc, outResult)
  if cb.jitCode == nil:
    return runRunning
  when defined(features.vancode.jitLog):
    inc profCallHook
    if debugCallCount < 8:
      inc debugCallCount
      stderr.writeLine("jitCallHook cb=" & $cb.id)
  let exec = cast[JitExec](jitThread)
  maybeOptimizeOnCall(exec, cb)
  invokeCompiled(exec, cb, callee, thisValue, args, argc, outResult)

## VmHooks.jitEnter adapter: enter compiled code for the current context at `pc`.
proc jitEnterHook*(jitThread: pointer, rt: Runtime, cb: CodeBlock,
    frame: Frame, pc: int32, callee: Value, thisValue: Value,
    argc: int32, isNewTarget: bool, outResult: ptr Value): cint {.cdecl.} =
  if jitThread == nil or cb == nil or cb.unlinked == nil or
      cb.jitCode == nil or frame == nil:
    return runRunning
  let exec = cast[JitExec](jitThread)
  if refreshOptimizingPolicy(cb):
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt invalidate cb=" & $cb.id & " feedback=" &
        $cb.feedbackVersion)
  # Entry-called functions (server handlers invoked by host code) never
  # pass a JS call site, so drive tier promotion here like jitCallHook
  # does; otherwise they stay Baseline forever.
  maybeOptimizeOnCall(exec, cb)
  var jitCode = cast[JitCode](cb.jitCode)
  let opt = activeOptimizingCode(cb)
  if opt != nil:
    if pc >= 0 and pc < int(opt.pcCount) and opt.pcTable != nil and
        opt.pcTable[int(pc)] != nil:
      jitCode = opt
      when defined(features.vancode.jitLog):
        inc profOptEnter
  when defined(features.vancode.jitLog):
    inc profEnter
    if profEnter <= 16:
      stderr.writeLine("jit enter cb=" & $cb.id & " pc=" & $pc &
        " base=" & $cast[int](jitCode.codeBuf.mem) &
        " table=" & $cast[int](jitCode.pcTable) &
        " target=" & (if pc >= 0 and pc < int(jitCode.pcCount) and
            jitCode.pcTable != nil:
          $cast[int](jitCode.pcTable[pc]) else: "bad"))
  var entryArgs = JitEntryArgs(
    exec: cast[pointer](exec),
    cb: cb,
    frame: frame,
    pc: pc,
    callee: callee,
    isNew: isNewTarget,
    thisValue: thisValue,
    outResult: outResult,
    frameLinked: true,
    argc: argc)
  let entry = cast[JitEntryProc](jitCode.codeBuf.mem)
  result = entry(addr entryArgs)

## Deopt/resume helper: materialize the canonical frame from JIT state and resume interpretation at `pc`.
proc jitFallbackHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, argsPtr: pointer): cint {.cdecl.} =
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil or
      argsPtr == nil:
    return runError
  let exec = cast[JitExec](execPtr)
  let args = cast[ptr JitEntryArgs](argsPtr)
  when defined(features.vancode.jitLog):
    inc profFallback
    if profFallback <= 16:
      stderr.writeLine("jit fallback cb=" & $cb.id & " pc=" & $pc)
  let ctx = newExecContext(exec.rt, cb, frame, pc, args.callee,
    args.thisValue, args.argc, -1, args.isNew)
  ctx.hooks = exec.hooks
  ctx.hooks.clearJitHooks()
  ctx.hookCtx = exec.hookCtx
  var status = runInterpreter(ctx, 0x3fffffff)
  while status == runTierCheck:
    status = runInterpreter(ctx, 0x3fffffff)
  if args.outResult != nil:
    args.outResult[] = ctx.result
  destroyExecContextTree(ctx)
  result = status

## Truthiness slow helper for compiled branches (returns 1/0).
proc jitTruthyHelper*(v: Value): cint {.cdecl.} =
  when defined(features.vancode.jitLog):
    inc profTruthy
  result = if isTruthyValue(v): 1 else: 0

proc jitTypeofHelper*(rt: Runtime, v: Value): Value {.cdecl.} =
  ## Baseline `opTypeof` fast path: typeof result cell (allocates;
  ## the operand stays rooted in the caller's frame slots).
  typeofStringValue(rt, v)

proc jitStringEqHelper*(rt: Runtime, a, b: Value, cb: CodeBlock,
    site: int32): cint {.cdecl.} =
  ## String-content equality for the Baseline `opEq`/`opNe` fast
  ## path (both operands already checked string cells by the
  ## caller). Mirrors the VM core fallback (and the optimizing
  ## tier's generic compare): flatten ropes, compare length and
  ## units. Returns 1 when equal. Records the compare profile so
  ## the optimizing tier can fall back to the generic compare at
  ## string-compare sites instead of guard-churning on ioEqD.
  if rt == nil:
    return 0
  if cb != nil and site >= 0:
    recordCompareAt(cb, int(site), a, b)
  if bitsOf(a) == bitsOf(b):
    return 1
  let fa = flattenString(rt, a)
  discard pushRoot(rt, fa)
  let fb = flattenString(rt, b)
  discard pushRoot(rt, fb)
  var r: cint = 1
  if stringLength(fa) != stringLength(fb):
    r = 0
  else:
    for i in 0 ..< stringLength(fa):
      if stringUnitAt(fa, i) != stringUnitAt(fb, i):
        r = 0
        break
  discard popRoot(rt)
  discard popRoot(rt)
  r

proc execExtensionOp(exec: JitExec, cb: CodeBlock, frame: Frame,
    pc: int32, instr: Instr, callee: Value = emptyValue(),
    thisValue: Value = emptyValue(), argc: int32 = 0):
    tuple[ok: bool, value: Value, threw: bool] =
  ## Run the extension hook for one instruction. `threw` marks the
  ## hostCallThrow channel (value = thrown value); callers with an
  ## entry-out slot (jitExtensionSlowHelper) propagate it as
  ## runUncaughtThrow, callers without one (arith/property slow
  ## paths) keep the historical handled-with-value treatment.
  if exec.hooks.execExtension == nil:
    return (false, emptyValue(), false)
  var ctxObj {.noinit.}: ExecContextObj
  let ctx = cast[ExecContext](addr ctxObj)
  initExecContext(ctx, exec.rt, cb, frame, pc, callee, thisValue, argc, -1)
  ctx.hooks = exec.hooks
  ctx.hookCtx = exec.hookCtx
  var outValue = emptyValue()
  let ok = exec.hooks.execExtension(exec.hookCtx, exec.rt,
    cast[pointer](ctx), unsafeAddr instr, addr outValue)
  if ok == 0:
    return (false, emptyValue(), false)
  (true, outValue, ok == hostCallThrow)

proc storeHelperResult(cb: CodeBlock, frame: Frame, instr: Instr,
    v: Value): cint {.inline.} =
  if not validSlot(frame, instr.dst):
    return runError
  frame.slots[int(instr.dst)] = v
  recordSiteValue(cb, int(instr.site), v)
  0

## Extension-op slow path from Baseline code (synthesized exec context).
proc jitExtensionSlowHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, argsPtr: pointer): cint {.cdecl.} =
  when defined(features.vancode.jitLog):
    inc profExtensionSlow
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil or
      argsPtr == nil:
    return runError
  let exec = cast[JitExec](execPtr)
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let args = cast[ptr JitEntryArgs](argsPtr)
  let instr = instrAt(cb.unlinked, int(pc))
  let res = execExtensionOp(exec, cb, frame, pc, instr, args.callee,
    args.thisValue, args.argc)
  if res.threw:
    if args.outResult != nil:
      args.outResult[] = res.value
    return runUncaughtThrow
  if not res.ok:
    return 0
  if instr.dst >= 0:
    let st = storeHelperResult(cb, frame, instr, res.value)
    if st != 0:
      return st
  1

## Arithmetic slow path: extension hook first, then the bare string-concat fallback for `&`.
proc jitArithSlowHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32): cint {.cdecl.} =
  when defined(features.vancode.jitLog):
    inc profArithSlow
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil:
    return runError
  let exec = cast[JitExec](execPtr)
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let instr = instrAt(cb.unlinked, int(pc))
  if instr.op in {opEq, opNe, opLt, opLe, opGt, opGe} and
      instr.site >= 0 and validSlot(frame, instr.a) and
      validSlot(frame, instr.b):
    recordCompareAt(cb, int(instr.site), frame.slots[int(instr.a)],
      frame.slots[int(instr.b)])
  let res = execExtensionOp(exec, cb, frame, pc, instr)
  if not res.ok:
    # Bare-frontend `&` on two strings concatenates (mirrors the
    # interpreter fallback); host frontends handle it in their
    # extension hook above and never reach here for string pairs.
    if instr.op == opBitAnd and validSlot(frame, instr.a) and
        validSlot(frame, instr.b) and instr.dst >= 0:
      let a = frame.slots[int(instr.a)]
      let b = frame.slots[int(instr.b)]
      if isCell(a) and kindOfCell(a) == cellString and
          isCell(b) and kindOfCell(b) == cellString:
        let v = stringConcat(exec.rt, a, b)
        if isEmpty(v):
          return runError
        return storeHelperResult(cb, frame, instr, v)
    return runUnhandledOp
  if instr.dst >= 0:
    let st = storeHelperResult(cb, frame, instr, res.value)
    if st != 0:
      return st
  0

proc jitStringConcatHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32): cint {.cdecl.} =
  ## Baseline fast path for opAddNumber on two string cells. Returns 0 when
  ## handled, or runUnhandledOp so the caller can take the extension path.
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil:
    return runError
  let exec = cast[JitExec](execPtr)
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let instr = instrAt(cb.unlinked, int(pc))
  if instr.op != opAddNumber or not validSlot(frame, instr.a) or
      not validSlot(frame, instr.b) or not validSlot(frame, instr.dst):
    return runError
  let a = frame.slots[int(instr.a)]
  let b = frame.slots[int(instr.b)]
  if not (isCell(a) and kindOfCell(a) == cellString and
      isCell(b) and kindOfCell(b) == cellString):
    return runUnhandledOp
  let v = stringConcat(exec.rt, a, b)
  if isEmpty(v):
    return runError
  frame.slots[int(instr.dst)] = v
  recordBinaryArithAt(cb, int(instr.site), a, b, v, false)
  recordSiteValue(cb, int(instr.site), v)
  0

## Comparison slow path (extension-first semantics for compiled comparisons).
proc jitCmpSlowHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32): cint {.cdecl.} =
  when defined(features.vancode.jitLog):
    inc profCmpSlow
  jitArithSlowHelper(execPtr, cb, frame, pc)

proc invokeAccessorBaseline(exec: JitExec, cb: CodeBlock, frame: Frame,
    pc: int32, fn: Value, args: ptr UncheckedArray[Value], argc: int32,
    thisValue: Value, entryArgsPtr: pointer,
    outValue: var Value): cint =
  ## Invoke an accessor side from a Baseline slow helper on a
  ## temporary exec context carrying the JitExec hooks. Returns 0 on
  ## completion (`outValue` set), `runUncaughtThrow` on a throw (the
  ## entry out slot is written; the Baseline epilogue routes it
  ## through the compiled handler stack), `runUnhandledOp` when the
  ## callable cannot run (the interpreter re-encounters the access).
  var ctxObj {.noinit.}: ExecContextObj
  let ctx = cast[ExecContext](addr ctxObj)
  initExecContext(ctx, exec.rt, cb, frame, pc, emptyValue(),
    emptyValue(), 0, -1)
  ctx.hooks = exec.hooks
  ctx.hookCtx = exec.hookCtx
  let (done, threw) = invokeCallableValue(ctx, fn, args, argc,
    thisValue, outValue)
  if threw:
    if entryArgsPtr != nil:
      let ea = cast[ptr JitEntryArgs](entryArgsPtr)
      if ea.outResult != nil:
        ea.outResult[] = outValue
    return runUncaughtThrow
  if done: 0 else: runUnhandledOp

proc jitAccessorCallHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, entryArgsPtr: pointer): cint {.cdecl.} =
  ## Invoke a feedback-verified getter for the Baseline accessor
  ## fast path: the emitted guard already matched receiver
  ## shape, prototype slot, and getter identity, and stored the
  ## getter cell in the dst slot. The receiver is slot `a`.
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil:
    return runError
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let exec = cast[JitExec](execPtr)
  let instr = instrAt(cb.unlinked, int(pc))
  if not validSlot(frame, instr.a) or not validSlot(frame, instr.dst):
    return runError
  let getter = frame.slots[int(instr.dst)]
  if not (isCell(getter) and kindOfCell(getter) == cellFunction):
    return runUnhandledOp
  var result = undefinedValue()
  let stAcc = invokeAccessorBaseline(exec, cb, frame, pc, getter,
    nil, 0, frame.slots[int(instr.a)], entryArgsPtr, result)
  if stAcc != 0:
    return stAcc
  let st = storeHelperResult(cb, frame, instr, result)
  if st != 0:
    return st
  0

## Property-read slow path for compiled code (own/prototype/hooks).
proc jitGetPropertySlowHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, entryArgsPtr: pointer): cint {.cdecl.} =
  when defined(features.vancode.jitLog):
    inc profGetPropSlow
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil:
    return runError
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let exec = cast[JitExec](execPtr)
  let instr = instrAt(cb.unlinked, int(pc))
  if not validSlot(frame, instr.a) or not validSlot(frame, instr.dst):
    return runError
  let base = frame.slots[int(instr.a)]
  if isCell(base) and kindOfCell(base) == cellObject:
    let acc = objectLookupAccessor(exec.rt, base, instr.key)
    if acc.found and acc.isAccessor:
      # Teach the emitted accessor guard: receiver shape +
      # owning-object slot offset + getter identity. The guard
      # re-verifies all three (getter bits compared, never
      # dereferenced from feedback) before calling directly.
      if isCell(acc.get) and kindOfCell(acc.get) == cellFunction:
        var cur = base
        var accOffset = -1
        for step in 0 ..< 10000:
          discard step
          if not isCell(cur) or kindOfCell(cur) != cellObject:
            break
          let ownAcc = objectOwnAccessor(exec.rt, cur, instr.key)
          if ownAcc.found:
            accOffset = objectOffsetOfKey(exec.rt, cur, instr.key)
            break
          cur = shapePrototype(exec.rt, objectShapeId(cur))
        if accOffset >= 0:
          let fbAcc = feedbackAt(cb, int(instr.site))
          fbAcc.propIcShape = objectShapeId(base)
          fbAcc.propIcOffset = int32(accOffset)
          fbAcc.propIcGetter = acc.get
          fbAcc.propIcProtoShape = 0
      var result = undefinedValue()
      if not isUndefined(acc.get) and not isEmpty(acc.get):
        let stAcc = invokeAccessorBaseline(exec, cb, frame, pc, acc.get,
          nil, 0, base, entryArgsPtr, result)
        if stAcc != 0:
          return stAcc
      let st = storeHelperResult(cb, frame, instr, result)
      if st != 0:
        return st
      return 0
    let siteFb = feedbackAt(cb, int(instr.site))
    let shapeId = objectShapeId(base)
    var completed = false
    var result = undefinedValue()
    if shapeId != 0 and siteFb.propIcShape == shapeId:
      let icOffset = int(siteFb.propIcOffset)
      if icOffset >= 0 and icOffset < objectSlotCount(base):
        let icVal = objectGet(base, icOffset)
        if isAccessorValue(icVal):
          inc siteFb.propIcMisses
        else:
          inc siteFb.propIcHits
          recordPropertyHitAt(cb, int(instr.site), shapeId, icOffset)
          result = icVal
          completed = true
      else:
        inc siteFb.propIcMisses
    else:
      inc siteFb.propIcMisses
    if not completed:
      let foundOwn = objectLookupOwn(exec.rt, base, instr.key)
      if foundOwn.found:
        let offset = objectOffsetOfKey(exec.rt, base, instr.key)
        if not shapeSlotIsAccessor(exec.rt, shapeId, offset):
          siteFb.propIcShape = shapeId
          siteFb.propIcOffset = int32(offset)
          siteFb.propIcGetter = emptyValue()
          siteFb.propIcProtoShape = 0
        recordPropertyHitAt(cb, int(instr.site), shapeId, offset)
        result = foundOwn.value
      else:
        let inherited = objectLookup(exec.rt, base, instr.key)
        if inherited.found:
          # Teach the emitted inherited guard when the direct
          # prototype owns the slot (deeper owners keep taking
          # this slow path; the guard loads the direct
          # prototype's slot only).
          let directProto = shapePrototype(exec.rt, shapeId)
          if isCell(directProto) and
              kindOfCell(directProto) == cellObject:
            let pOff = objectOffsetOfKey(exec.rt, directProto,
              instr.key)
            if pOff >= 0 and
                not shapeSlotIsAccessor(exec.rt,
                  objectShapeId(directProto), pOff):
              siteFb.propIcShape = shapeId
              siteFb.propIcOffset = -1
              siteFb.propIcGetter = emptyValue()
              siteFb.propIcProtoShape = objectShapeId(directProto)
              siteFb.propIcProtoOffset = int32(pOff)
          recordPropertyHitAt(cb, int(instr.site), shapeId, -1)
          result = inherited.value
        else:
          recordPropertyMissAt(cb, int(instr.site), shapeId)
          result = undefinedValue()
    let st = storeHelperResult(cb, frame, instr, result)
    if st != 0:
      return st
    return 0
  let res = execExtensionOp(exec, cb, frame, pc, instr)
  if res.ok:
    let st = storeHelperResult(cb, frame, instr, res.value)
    if st != 0:
      return st
    return 0
  recordSiteExit(cb, int(instr.site), exitBadType)
  runUnhandledOp

proc jitLoadCaptureHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, entryArgsPtr: pointer): cint {.cdecl.} =
  ## Capture-read slow path for compiled code, replicating the
  ## generic hook's `opLoadCapture` semantics exactly (env
  ## prototype-chain lookup; non-object env or missing key read
  ## as undefined). Own-slot hits teach the inline shape guard.
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil:
    return runError
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let exec = cast[JitExec](execPtr)
  let instr = instrAt(cb.unlinked, int(pc))
  if not validSlot(frame, instr.a) or not validSlot(frame, instr.dst):
    return runError
  let env = frame.slots[int(instr.a)]
  var result = undefinedValue()
  if isCell(env) and kindOfCell(env) == cellObject:
    let foundOwn = objectLookupOwn(exec.rt, env, instr.key)
    if foundOwn.found:
      let shapeId = objectShapeId(env)
      let offset = objectOffsetOfKey(exec.rt, env, instr.key)
      if offset >= 0 and not shapeSlotIsAccessor(exec.rt, shapeId, offset):
        let siteFb = feedbackAt(cb, int(instr.site))
        siteFb.propIcShape = shapeId
        siteFb.propIcOffset = int32(offset)
      result = foundOwn.value
    else:
      let inherited = objectLookup(exec.rt, env, instr.key)
      if inherited.found:
        result = inherited.value
  let st = storeHelperResult(cb, frame, instr, result)
  if st != 0:
    return st
  0

## Named-op direct helpers (opNewObject/opNewArray/opNewFunction/
## opNewEnvScope/opStoreCapture): heap construction semantics
## identical to the generic runtime hook bodies, without the
## synthesized-context hook round-trip. Decline conditions
## mirror the hook's (runUnhandledOp replays through the
## interpreter, which reports the same error).
proc jitNamedOpCommon(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32): tuple[exec: JitExec, instr: Instr, ok: bool] =
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil:
    return (nil, Instr(), false)
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return (nil, Instr(), false)
  let exec = cast[JitExec](execPtr)
  let instr = instrAt(cb.unlinked, int(pc))
  (exec, instr, true)

proc jitNewObjectHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, entryArgsPtr: pointer): cint {.cdecl.} =
  let (exec, instr, ok) = jitNamedOpCommon(execPtr, cb, frame, pc)
  if not ok:
    return runError
  storeHelperResult(cb, frame, instr, newObjectValue(exec.rt))

proc jitNewArrayHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, entryArgsPtr: pointer): cint {.cdecl.} =
  let (exec, instr, ok) = jitNamedOpCommon(execPtr, cb, frame, pc)
  if not ok:
    return runError
  let count = int(instr.imm)
  if count < 0 or instr.a < 0 or int(instr.a) + count > frame.count:
    return runUnhandledOp
  let arr = newArrayValue(exec.rt, count)
  for i in 0 ..< count:
    arrayPush(arr, frame.slots[int(instr.a) + i])
  storeHelperResult(cb, frame, instr, arr)

proc jitNewFunctionHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, entryArgsPtr: pointer): cint {.cdecl.} =
  let (exec, instr, ok) = jitNamedOpCommon(execPtr, cb, frame, pc)
  if not ok:
    return runError
  let calleeCb = findCodeBlock(exec.rt, uint32(instr.imm))
  if calleeCb == nil:
    return runUnhandledOp
  var envVal = emptyValue()
  if instr.a >= 0:
    if validSlot(frame, instr.a):
      envVal = frame.slots[int(instr.a)]
  elif entryArgsPtr != nil:
    let args = cast[ptr JitEntryArgs](entryArgsPtr)
    if isCell(args.callee) and kindOfCell(args.callee) == cellFunction:
      envVal = functionEnv(args.callee)
  storeHelperResult(cb, frame, instr,
    newFunctionValue(exec.rt, cast[pointer](calleeCb), calleeCb.id,
      envVal))

proc jitNewEnvScopeHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, entryArgsPtr: pointer): cint {.cdecl.} =
  let (exec, instr, ok) = jitNamedOpCommon(execPtr, cb, frame, pc)
  if not ok:
    return runError
  var proto = emptyValue()
  if entryArgsPtr != nil:
    let args = cast[ptr JitEntryArgs](entryArgsPtr)
    if isCell(args.callee) and kindOfCell(args.callee) == cellFunction:
      proto = functionEnv(args.callee)
  let shape = if isCell(proto) and kindOfCell(proto) == cellObject:
    shapeWithPrototype(exec.rt, emptyShape(exec.rt), proto)
  else:
    emptyShape(exec.rt)
  storeHelperResult(cb, frame, instr, newObjectValue(exec.rt, shape))

proc jitStoreCaptureHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, entryArgsPtr: pointer): cint {.cdecl.} =
  let (exec, instr, ok) = jitNamedOpCommon(execPtr, cb, frame, pc)
  if not ok:
    return runError
  if not validSlot(frame, instr.a) or not validSlot(frame, instr.dst):
    return runError
  let stored = jitOptStoreCapture(exec.rt, frame.slots[int(instr.a)],
    instr.key, frame.slots[int(instr.dst)])
  if stored == 1: 0 else: runUnhandledOp

## Property-write slow path for compiled code.
proc jitSetPropertySlowHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, entryArgsPtr: pointer): cint {.cdecl.} =
  when defined(features.vancode.jitLog):
    inc profSetPropSlow
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil:
    return runError
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let exec = cast[JitExec](execPtr)
  let instr = instrAt(cb.unlinked, int(pc))
  if not validSlot(frame, instr.a) or not validSlot(frame, instr.dst):
    return runError
  let base = frame.slots[int(instr.a)]
  let value = frame.slots[int(instr.dst)]
  if isCell(base) and kindOfCell(base) == cellObject:
    let acc = objectLookupAccessor(exec.rt, base, instr.key)
    if acc.found and acc.isAccessor:
      if isUndefined(acc.set) or isEmpty(acc.set):
        return 0
      var argArr: array[1, Value]
      argArr[0] = value
      var ignored = emptyValue()
      return invokeAccessorBaseline(exec, cb, frame, pc, acc.set,
        cast[ptr UncheckedArray[Value]](addr argArr), 1, base,
        entryArgsPtr, ignored)
    let siteFb = feedbackAt(cb, int(instr.site))
    let shapeId0 = objectShapeId(base)
    let offset0 = objectOffsetOfKey(exec.rt, base, instr.key)
    if offset0 >= 0:
      # Existing own slot: accessor slots were handled above, so
      # only the non-writable bit can still reject the write.
      if (shapeSlotKind(exec.rt, shapeId0, offset0) and 4'u8) != 0:
        return 0
      objectSet(base, offset0, value)
      siteFb.propIcShape = shapeId0
      siteFb.propIcOffset = int32(offset0)
      recordPropertyHitAt(cb, int(instr.site), shapeId0, offset0)
      return 0
    # Absent key: learned parent->child transition fast path
    # (verified against the child shape's key at the offset).
    if siteFb.propIcParentShape == shapeId0 and
        siteFb.propIcParentShape != 0 and siteFb.propIcShape != 0 and
        siteFb.propIcOffset >= 0:
      let child = shapeOf(exec.rt, siteFb.propIcShape)
      if child != nil and
          int(child.count) == int(siteFb.propIcOffset) + 1 and
          uint32(shapeKeyAt(child, int(siteFb.propIcOffset))) ==
            uint32(instr.key):
        if objectTransitionAppend(exec.rt, base, siteFb.propIcShape,
            value):
          recordPropertyHitAt(cb, int(instr.site), siteFb.propIcShape,
            int(siteFb.propIcOffset))
          return 0
    # General path: transition via the heap, then learn both the
    # after-shape IC and the parent->child transition pair.
    let oldCount = objectSlotCount(base)
    discard objectAddProperty(exec.rt, base, instr.key, value)
    let shapeId = objectShapeId(base)
    if objectSlotCount(base) == oldCount + 1:
      let offset = oldCount
      let kind = shapeSlotKind(exec.rt, shapeId, offset)
      if (kind and 5'u8) == 0:
        siteFb.propIcShape = shapeId
        siteFb.propIcOffset = int32(offset)
        siteFb.propIcParentShape = shapeId0
      recordPropertyHitAt(cb, int(instr.site), shapeId, offset)
    else:
      # Sealed (or otherwise unchanged): nothing appended.
      recordPropertyHitAt(cb, int(instr.site), shapeId, -1)
    return 0
  if exec.hooks.execExtension != nil:
    var ctxObj {.noinit.}: ExecContextObj
    let ctx = cast[ExecContext](addr ctxObj)
    initExecContext(ctx, exec.rt, cb, frame, pc, emptyValue(),
      emptyValue(), 0, -1)
    ctx.hooks = exec.hooks
    ctx.hookCtx = exec.hookCtx
    var outValue = emptyValue()
    let ok = exec.hooks.execExtension(exec.hookCtx, exec.rt,
      cast[pointer](ctx), unsafeAddr instr, addr outValue)
    if ok != 0:
      return 0
  recordSiteExit(cb, int(instr.site), exitBadType)
  runUnhandledOp

proc indexFromValue(v: Value): tuple[idx: int32, ok: bool] {.inline.} =
  if isInt32(v):
    result = (asInt32(v), true)
  elif isDouble(v):
    let d = asDouble(v)
    if d == d and d == trunc(d) and d >= float64(low(int32)) and
        d <= float64(high(int32)):
      result = (cast[int32](int64(d)), true)
    else:
      result = (0'i32, false)
  else:
    result = (0'i32, false)

proc bracketKeyOf*(rt: Runtime, index: Value): tuple[found: bool,
    key: uint32] =
  ## Allocation-free bracket-index key probe: ASCII string-cell
  ## contents are staged into a stack buffer (rope traversal via
  ## stringUnitAt, no flatten/copy) and looked up in the intern
  ## table. Non-string or non-ASCII indexes report not-found and
  ## keep the extension path.
  if rt == nil or not isCell(index) or
      kindOfCell(index) != cellString:
    return (false, 0'u32)
  let klen = stringLength(index)
  if klen > 128:
    return (false, 0'u32)
  var buf: array[128, char]
  for i in 0 ..< klen:
    let u = stringUnitAt(index, i)
    if u < 0 or u > 127:
      return (false, 0'u32)
    buf[i] = char(u)
  let key = findKey(rt, cast[ptr UncheckedArray[char]](addr buf[0]), klen)
  (uint32(key) != 0, uint32(key))

proc jitGetIndexSlowHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32): cint {.cdecl.} =
  ## Handle array/string indexing in Baseline without leaving compiled code.
  ## Returns 0 when handled, or runUnhandledOp to fall back to the interpreter.
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil:
    return runError
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let exec = cast[JitExec](execPtr)
  let instr = instrAt(cb.unlinked, int(pc))
  if instr.op != opGetIndex or not validSlot(frame, instr.a) or
      not validSlot(frame, instr.b) or not validSlot(frame, instr.dst):
    return runError
  let base = frame.slots[int(instr.a)]
  let index = frame.slots[int(instr.b)]
  let (idx32, idxOk) = indexFromValue(index)
  if isCell(base) and kindOfCell(base) == cellArray and idxOk:
    let idx = int(idx32)
    if idx >= 0 and idx < arrayLength(base):
      let elem = arrayGet(base, idx)
      if not isEmpty(elem):
        frame.slots[int(instr.dst)] = elem
        return 0
    # Hole / out-of-bounds: the extension may supply a virtual
    # element (e.g. an accessor at a hole index, mirroring the
    # interpreter). A throwing hook falls back so the interpreter
    # replay routes the throw through the handler stack.
    let res = execExtensionOp(exec, cb, frame, pc, instr)
    if res.ok and not res.threw:
      frame.slots[int(instr.dst)] = res.value
      return 0
    if res.threw:
      return runUnhandledOp
    frame.slots[int(instr.dst)] = undefinedValue()
    return 0
  if isCell(base) and kindOfCell(base) == cellString and idxOk:
    let idx = int(idx32)
    if idx >= 0 and idx < stringLength(base):
      let flat = flattenString(exec.rt, base)
      frame.slots[int(instr.dst)] =
        singleCharString(exec.rt, stringUnitAt(flat, idx))
    else:
      frame.slots[int(instr.dst)] = undefinedValue()
    return 0
  if isCell(base) and kindOfCell(base) == cellObject:
    # Own/prototype data-slot fast path (mirrors the prop-IC
    # semantics): only plain data slots are read here; accessor
    # slots and absent keys keep the extension-first behavior
    # below (getter invocation, virtual props).
    let (kFound, bkey) = bracketKeyOf(exec.rt, index)
    if kFound:
      let shapeId = objectShapeId(base)
      let off = objectOffsetOfKey(exec.rt, base, KeyId(bkey))
      if off >= 0:
        if not shapeSlotIsAccessor(exec.rt, shapeId, off):
          frame.slots[int(instr.dst)] = objectGet(base, off)
          return 0
      else:
        let proto = shapePrototype(exec.rt, shapeId)
        if isCell(proto) and kindOfCell(proto) == cellObject:
          let pOff = objectOffsetOfKey(exec.rt, proto, KeyId(bkey))
          if pOff >= 0 and not shapeSlotIsAccessor(exec.rt,
              objectShapeId(proto), pOff):
            frame.slots[int(instr.dst)] = objectGet(proto, pOff)
            return 0
    # Object bracket reads are extension-decided in the VM (accessor
    # invocation, virtual props); try the hook before falling back
    # so compiled code does not abandon the rest of the function to
    # the interpreter on every object index read.
    let res = execExtensionOp(exec, cb, frame, pc, instr)
    if res.ok and not res.threw:
      frame.slots[int(instr.dst)] = res.value
      return 0
    # Threw or declined: interpreter replay matches VM sequencing
    # (throw routing, then runUnhandledOp when declined everywhere).
    return runUnhandledOp
  runUnhandledOp

proc jitSetIndexSlowHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, entryArgsPtr: pointer): cint {.cdecl.} =
  ## Set-index slow path: own data-slot writes on objects take
  ## the bracket fast path (ASCII string index, writable data
  ## slot); everything else delegates to the extension slow
  ## helper verbatim (accessor setters, array holes/OOB,
  ## prototype setters, sealed transitions).
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil:
    return runError
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let exec = cast[JitExec](execPtr)
  let instr = instrAt(cb.unlinked, int(pc))
  if instr.op == opSetIndex and validSlot(frame, instr.a) and
      validSlot(frame, instr.b) and validSlot(frame, instr.dst):
    let base = frame.slots[int(instr.a)]
    if isCell(base) and kindOfCell(base) == cellObject:
      let (kFound, bkey) = bracketKeyOf(exec.rt,
        frame.slots[int(instr.b)])
      if kFound:
        let shapeId = objectShapeId(base)
        let off = objectOffsetOfKey(exec.rt, base, KeyId(bkey))
        if off >= 0 and
            (shapeSlotKind(exec.rt, shapeId, off) and 5'u8) == 0:
          objectSet(base, off, frame.slots[int(instr.dst)])
          return 1
  jitExtensionSlowHelper(execPtr, cb, frame, pc, entryArgsPtr)

## Throw from compiled code through the handler stack.
proc jitThrowCatchHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    thrown: Value): cint {.cdecl.} =
  discard cb
  if execPtr == nil or frame == nil:
    return -1
  let exec = cast[JitExec](execPtr)
  if exec.handlerLen <= 0:
    return -1
  let top = exec.handlers[exec.handlerLen - 1]
  if top.frame != frame:
    return -1
  dec exec.handlerLen
  if top.catchSlot >= 0:
    if top.catchSlot >= frame.count:
      return -1
    frame.slots[int(top.catchSlot)] = thrown
  result = top.catchPc

## Compiled `opCall` slow path (call-IC aware dispatch).
proc jitCallOpHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, argsPtr: pointer): cint {.cdecl.} =
  when defined(features.vancode.jitLog):
    inc profCallOp
    if debugCallCount < 8:
      inc debugCallCount
      stderr.writeLine("jitCallOpHelper cb=" & $cb.id & " pc=" & $pc)
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil or
      argsPtr == nil:
    return runError
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let exec = cast[JitExec](execPtr)
  let entryArgs = cast[ptr JitEntryArgs](argsPtr)
  let instr = instrAt(cb.unlinked, int(pc))
  if instr.op != opCall or not validSlot(frame, instr.a) or instr.imm < 0:
    return jitFallbackHelper(execPtr, cb, frame, pc, argsPtr)
  let argc = int(instr.imm)
  let callee = frame.slots[int(instr.a)]
  var target = callIcLookup(cb, int(instr.site), callee)
  if target == nil:
    target = codeBlockOfFunction(exec.rt, callee)
    if target != nil:
      discard learnCallIc(cb, int(instr.site), callee, target)
  if target == nil or target.unlinked == nil:
    when defined(features.vancode.jitLog):
      inc profCallOpFallback
      stderr.writeLine("jit call fallback cb=" & $cb.id & " pc=" & $pc &
        " calleeKind=" & $uint8(kindOfCell(callee)))
    return jitFallbackHelper(execPtr, cb, frame, pc, argsPtr)
  when defined(features.vancode.jitLog):
    if debugCallCount < 16:
      inc debugCallCount
      stderr.writeLine("jit call target=" & $target.id & " jit=" &
        $(target.jitCode != nil) & " failed=" & $target.tier.failed &
        " hook=" & $(exec.hooks.jitEnsureCompiled != nil) &
        " counter=" & $target.tier.counter)
  if target.jitCode == nil and exec.hooks.jitEnsureCompiled != nil:
    discard exec.hooks.jitEnsureCompiled(execPtr, exec.rt, target)
  if target.jitCode != nil:
    maybeOptimizeOnCall(exec, target)
  var args: ptr UncheckedArray[Value] = nil
  if argc > 0:
    if not validSlot(frame, instr.b) or
        int(instr.b) + argc > frame.count:
      return runError
    args = cast[ptr UncheckedArray[Value]](
      addr frame.slots[int(instr.b)])
  var outValue = emptyValue()
  var thisVal = entryArgs.thisValue
  if (instr.flags and instrFlagThisBeforeArgs) != 0:
    if not validSlot(frame, instr.b - 1):
      return runError
    thisVal = frame.slots[int(instr.b - 1)]
  let status =
    if isAsyncCode(target):
      runAsyncInterpreted(exec, target, callee, thisVal,
        args, int32(argc), addr outValue)
    elif target.jitCode != nil:
      when defined(features.vancode.jitLog):
        inc profCallOpCompiled
      invokeCompiled(exec, target, callee, thisVal, args,
        int32(argc), addr outValue)
    else:
      when defined(features.vancode.jitLog):
        inc profCallOpInterpreted
      runInterpreted(exec, target, callee, thisVal, args,
        int32(argc), addr outValue)
  if status == runReturn:
    if not validSlot(frame, instr.dst):
      return runError
    frame.slots[int(instr.dst)] = outValue
    recordSiteValue(cb, int(instr.site), outValue)
    recordCallAt(cb, int(instr.site), valueTargetId(exec.rt, callee))
    return 0
  if status == runUncaughtThrow:
    if entryArgs.outResult != nil:
      entryArgs.outResult[] = outValue
    return runUncaughtThrow
  if status == runDone:
    if entryArgs.outResult != nil:
      entryArgs.outResult[] = outValue
    return runDone
  return status

## Compiled `opCallHost` slow path (host hook dispatch).
proc jitCallHostOpHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, argsPtr: pointer): cint {.cdecl.} =
  when defined(features.vancode.jitLog):
    inc profCallHost
  if execPtr == nil or cb == nil or cb.unlinked == nil or frame == nil or
      argsPtr == nil:
    return runError
  if pc < 0 or pc >= cb.unlinked.instrCount:
    return runError
  let exec = cast[JitExec](execPtr)
  let entryArgs = cast[ptr JitEntryArgs](argsPtr)
  let instr = instrAt(cb.unlinked, int(pc))
  if instr.op != opCallHost or not validSlot(frame, instr.a) or
      instr.imm < 0:
    return jitFallbackHelper(execPtr, cb, frame, pc, argsPtr)
  let argc = int32(instr.imm)
  let callee = frame.slots[int(instr.a)]
  var args: ptr UncheckedArray[Value] = nil
  if argc > 0:
    if not validSlot(frame, instr.b) or
        int(instr.b) + int(argc) > frame.count:
      return runError
    args = cast[ptr UncheckedArray[Value]](
      addr frame.slots[int(instr.b)])
  var outValue = emptyValue()
  var ok: cint = 0
  let fb = feedbackAt(cb, int(instr.site))
  var fastFn: HostFastProc2 = nil
  if fb.hostIcFn != nil and fb.hostIcCallee == callee:
    fastFn = cast[HostFastProc2](fb.hostIcFn)
    inc fb.hostIcHits
  else:
    var learnCtx: pointer = nil
    if exec.hooks.resolveHostCall2 != nil:
      fastFn = exec.hooks.resolveHostCall2(exec.hookCtx, exec.rt,
        callee, argc, addr learnCtx)
      if fastFn != nil:
        fb.hostIcCtx = learnCtx
    elif exec.hooks.resolveHostCall != nil:
      let oldFn = exec.hooks.resolveHostCall(exec.hookCtx, exec.rt,
        callee, argc)
      if oldFn != nil:
        fastFn = cast[HostFastProc2](cast[pointer](hostFast2Trampoline))
        fb.hostIcCtx = cast[pointer](oldFn)
    if fastFn != nil:
      fb.hostIcFn = cast[pointer](fastFn)
      fb.hostIcCallee = callee
      inc fb.hostIcMisses
      inc cb.feedbackVersion
  if fastFn != nil:
    ok = fastFn(fb.hostIcCtx, exec.rt, args, argc, addr outValue)
  if ok == 0:
    if exec.hooks.callHost == nil:
      return runError
    ok = exec.hooks.callHost(exec.hookCtx, exec.rt, callee, args, argc,
      addr outValue)
  if ok == hostCallThrow:
    if entryArgs != nil and entryArgs.outResult != nil:
      entryArgs.outResult[] = outValue
    return runUncaughtThrow
  if ok == hostCallUnhandled:
    recordSiteExit(cb, int(instr.site), exitOther)
    return runError
  recordCallAt(cb, int(instr.site), valueTargetId(exec.rt, callee))
  if not validSlot(frame, instr.dst):
    return runError
  frame.slots[int(instr.dst)] = outValue
  recordSiteValue(cb, int(instr.site), outValue)
  0
