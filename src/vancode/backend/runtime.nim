## Generic backend execution runtime.
##
## Owns the runtime-side execution state (runtime pointer plus JIT code
## cache), implements the standard ops emitted by the generic compiler, and
## exposes the execution entry used by the C ABI. No Nim managed types.

import ../abi/value
import ../abi/types
import ../abi/instr
import ./heap
import ./code
import ./vm
import ./jit

type
  VanCodeRunStateObj* = object
    ## Backend execution state: runtime pointer, JIT thread state, and
    ## the per-state hook/policy configuration (`VanCodeRunState`).
    rt*: Runtime
      ## Owning runtime.
    jit*: JitRuntime
      ## JIT thread state (code caches).
    resolveHostIntrinsic*: HostIntrinsicProc
      ## Intrinsic classifier hook (nil = no intrinsics).
    resolveHostCall2*: HostResolveProc2
      ## Ctx-carrying fast-entry resolver hook (nil = none).
    stringAddConcat*: bool
      ## Enable the string-add concat fast path for this state.
    asyncMint*: AsyncMintProc
      ## Async-function hooks registered for this state (see
      ## `setAsyncHooks`); nil disables async calls loudly.
    asyncSettle*: AsyncSettleProc
    asyncSuspended*: SuspendedProc
    asyncHookCtx*: pointer
      ## Opaque context handed to the async hooks above (the host's
      ## per-session state, e.g. a process/run record).

  VanCodeRunState* = ptr VanCodeRunStateObj
    ## Handle to a run-state object.

  VanCodeHookCtx = object
    state: VanCodeRunState
    languageExt: ExtensionProc
    languageHost: HostCallProc
    languageResolve: HostResolveProc
    externalHookCtx: pointer

## Create execution state for `rt` (fresh JIT thread state); nil on allocation failure.
proc newVanCodeRunState*(rt: Runtime): VanCodeRunState =
  let mem = alloc0(sizeof(VanCodeRunStateObj))
  if mem == nil:
    return nil
  result = cast[VanCodeRunState](mem)
  result.rt = rt
  result.jit = newJitRuntime()

## Install the intrinsic-classifier hook on a run state (nil clears it).
proc setHostIntrinsic*(state: VanCodeRunState, fn: HostIntrinsicProc) =
  if state != nil:
    state.resolveHostIntrinsic = fn

## Install the ctx-carrying fast-entry resolver hook on a run state (nil clears it).
proc setHostResolve2*(state: VanCodeRunState, fn: HostResolveProc2) =
  if state != nil:
    state.resolveHostCall2 = fn

## Enable/disable the string-add concat fast path on a run state.
proc setStringAddConcat*(state: VanCodeRunState, enabled: bool) =
  if state != nil:
    state.stringAddConcat = enabled

proc setAsyncHooks*(state: VanCodeRunState, hookCtx: pointer,
    mint: AsyncMintProc, settle: AsyncSettleProc,
    suspended: SuspendedProc) =
  ## Register the async-function hooks for every run on this state.
  ## `hookCtx` is passed through verbatim as the hooks' first
  ## argument (the host's per-session handle).
  if state != nil:
    state.asyncHookCtx = hookCtx
    state.asyncMint = mint
    state.asyncSettle = settle
    state.asyncSuspended = suspended

proc destroyVanCodeRunState*(state: VanCodeRunState) =
  ## Destroy execution state and JIT code buffers. Code blocks and unlinked
  ## programs are owned by the caller/loader and must be destroyed separately.
  if state == nil:
    return
  if state.jit != nil:
    destroyJitRuntime(state.jit)
    state.jit = nil
  dealloc(cast[pointer](state))

proc genericSlot(ctx: ExecContext, idx: int32): Value =
  if ctx.frame != nil and idx >= 0 and int(idx) < ctx.frame.count:
    ctx.frame.slots[int(idx)]
  else:
    emptyValue()

proc currentModule(ctx: ExecContext): RuntimeModule {.inline.} =
  if ctx.code != nil and ctx.code.module != nil:
    return ctx.code.module
  if ctx.rt != nil:
    return findRuntimeModule(ctx.rt, 0'u32)
  nil

proc genericExtensionHook(state: VanCodeRunState, ctx: ExecContext,
    instr: Instr, outValue: ptr Value): cint =
  ## Standard vancode-backend ops. Returns nonzero when handled.
  let runtime = ctx.rt
  case instr.op
  of opLoadGlobal:
    let idx = int(instr.a)
    let module = currentModule(ctx)
    if module == nil or idx < 0 or idx >= int(module.globalCount):
      return 0
    outValue[] = module.globals[idx]
    return 1
  of opStoreGlobal:
    let idx = int(instr.a)
    let module = currentModule(ctx)
    if module == nil or idx < 0 or idx >= int(module.globalCount):
      return 0
    module.globals[idx] = genericSlot(ctx, instr.dst)
    outValue[] = genericSlot(ctx, instr.dst)
    return 1
  of opLoadModuleGlobal:
    let idx = int(instr.a)
    let module = findRuntimeModule(runtime, uint32(instr.imm))
    if module == nil or idx < 0 or idx >= int(module.globalCount):
      return 0
    outValue[] = module.globals[idx]
    return 1
  of opStoreModuleGlobal:
    let idx = int(instr.a)
    let module = findRuntimeModule(runtime, uint32(instr.imm))
    if module == nil or idx < 0 or idx >= int(module.globalCount):
      return 0
    module.globals[idx] = genericSlot(ctx, instr.dst)
    outValue[] = genericSlot(ctx, instr.dst)
    return 1
  of opNewArray:
    let count = int(instr.imm)
    if count < 0 or instr.a < 0 or ctx.frame == nil or
        int(instr.a) + count > ctx.frame.count:
      return 0
    let arr = newArrayValue(runtime, count)
    for i in 0 ..< count:
      arrayPush(arr, ctx.frame.slots[int(instr.a) + i])
    outValue[] = arr
    return 1
  of opNewObject:
    outValue[] = newObjectValue(runtime)
    return 1
  of opPushHandler:
    if ctx.handlers == nil:
      ctx.handlers = newHandlerStack()
    let rawSlot = instr.a
    let isFin = rawSlot < -1
    pushHandler(ctx.handlers, Handler(catchPc: int32(instr.imm),
      catchSlot: if isFin:
        int32(uint32(rawSlot) and 0x7FFF_FFFF'u32) else: rawSlot,
      frameDepth: 0, stackDepth: 0,
      codeId: if ctx.code != nil: ctx.code.id else: 0'u32,
      isFinally: isFin))
    return 1
  of opPopHandler:
    if ctx.handlers != nil and handlerCount(ctx.handlers) > 0:
      discard popHandler(ctx.handlers)
    return 1
  of opNewFunction:
    let cb = findCodeBlock(runtime, uint32(instr.imm))
    if cb == nil:
      return 0
    var envVal = emptyValue()
    if instr.a >= 0:
      envVal = genericSlot(ctx, instr.a)
    elif isCell(ctx.callee) and kindOfCell(ctx.callee) == cellFunction:
      envVal = functionEnv(ctx.callee)
    outValue[] = newFunctionValue(runtime, cast[pointer](cb), cb.id, envVal)
    return 1
  of opNewEnvScope:
    var proto = emptyValue()
    if isCell(ctx.callee) and kindOfCell(ctx.callee) == cellFunction:
      proto = functionEnv(ctx.callee)
    let shape = if isCell(proto) and kindOfCell(proto) == cellObject:
      shapeWithPrototype(runtime, emptyShape(runtime), proto)
    else:
      emptyShape(runtime)
    outValue[] = newObjectValue(runtime, shape)
    return 1
  of opLoadCapture:
    let envObj = genericSlot(ctx, instr.a)
    if not isCell(envObj) or kindOfCell(envObj) != cellObject:
      outValue[] = undefinedValue()
      return 1
    let found = objectLookup(runtime, envObj, instr.key)
    outValue[] = if found.found: found.value else: undefinedValue()
    return 1
  of opStoreCapture:
    let envObj = genericSlot(ctx, instr.a)
    if not isCell(envObj) or kindOfCell(envObj) != cellObject:
      return 0
    var current = envObj
    for step in 0 ..< 10000:
      discard step
      if not isCell(current) or kindOfCell(current) != cellObject:
        break
      let offset = objectOffsetOfKey(runtime, current, instr.key)
      if offset >= 0:
        objectSet(current, offset, genericSlot(ctx, instr.dst))
        return 1
      current = shapePrototype(runtime, objectShapeId(current))
    discard objectAddProperty(runtime, envObj, instr.key,
      genericSlot(ctx, instr.dst))
    return 1
  else:
    return 0

proc combinedHostResolve2Hook(ctx: pointer, rt: Runtime, callee: Value,
    argc: int32, outCtx: ptr pointer): HostFastProc2 {.cdecl.} =
  ## Unwrap the runtime hook context to the caller's external context
  ## before invoking the run state's ctx-carrying fast-entry resolver.
  if outCtx != nil:
    outCtx[] = nil
  if ctx == nil:
    return nil
  let hc = cast[ptr VanCodeHookCtx](ctx)
  if hc.state == nil or hc.state.resolveHostCall2 == nil:
    return nil
  hc.state.resolveHostCall2(hc.externalHookCtx, rt, callee, argc, outCtx)

proc combinedIntrinsicHook(ctx: pointer, rt: Runtime, callee: Value,
    argc: int32): HostIntrinsic {.cdecl.} =
  ## Unwrap the runtime hook context to the caller's external context
  ## (mirroring the combined host/extension hooks) before invoking
  ## the run state's intrinsic classifier.
  if ctx == nil:
    return hiNone
  let hc = cast[ptr VanCodeHookCtx](ctx)
  if hc.state == nil or hc.state.resolveHostIntrinsic == nil:
    return hiNone
  hc.state.resolveHostIntrinsic(hc.externalHookCtx, rt, callee, argc)

proc combinedExtensionHook(hookCtx: pointer, rt: Runtime,
    execCtxPtr: pointer, instrPtr: ptr Instr,
    outValue: ptr Value): cint {.cdecl.} =
  if hookCtx == nil or execCtxPtr == nil or instrPtr == nil:
    return 0
  let hc = cast[ptr VanCodeHookCtx](hookCtx)
  let ctx = cast[ExecContext](execCtxPtr)
  let instr = instrPtr[]
  if hc.state != nil:
    let handled = genericExtensionHook(hc.state, ctx, instr, outValue)
    if handled != 0:
      return handled
  if hc.languageExt != nil:
    return hc.languageExt(hc.externalHookCtx,
      if rt != nil: rt else: ctx.rt, execCtxPtr, instrPtr, outValue)
  return 0

proc combinedHostHook(hookCtx: pointer, rt: Runtime, callee: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  if hookCtx == nil:
    return 0
  let hc = cast[ptr VanCodeHookCtx](hookCtx)
  if hc.languageHost == nil:
    return 0
  hc.languageHost(hc.externalHookCtx, rt, callee, args, argc, outValue)

proc combinedHostResolveHook(hookCtx: pointer, rt: Runtime, callee: Value,
    argc: int32): HostFastProc {.cdecl.} =
  if hookCtx == nil:
    return nil
  let hc = cast[ptr VanCodeHookCtx](hookCtx)
  if hc.languageResolve == nil:
    return nil
  hc.languageResolve(hc.externalHookCtx, rt, callee, argc)

proc combinedAsyncMintHook(hookCtx: pointer, rt: Runtime,
    outValue: ptr Value): cint {.cdecl.} =
  if hookCtx == nil:
    return 0
  let hc = cast[ptr VanCodeHookCtx](hookCtx)
  if hc.state == nil or hc.state.asyncMint == nil:
    return 0
  hc.state.asyncMint(hc.state.asyncHookCtx, rt, outValue)

proc combinedAsyncSettleHook(hookCtx: pointer, rt: Runtime,
    promise: Value, rejected: int32, val: Value): cint {.cdecl.} =
  if hookCtx == nil:
    return 0
  let hc = cast[ptr VanCodeHookCtx](hookCtx)
  if hc.state == nil or hc.state.asyncSettle == nil:
    return 0
  hc.state.asyncSettle(hc.state.asyncHookCtx, rt, promise, rejected, val)

proc combinedSuspendedHook(hookCtx: pointer, rt: Runtime,
    suspended: ExecContext): cint {.cdecl.} =
  if hookCtx == nil:
    return 0
  let hc = cast[ptr VanCodeHookCtx](hookCtx)
  if hc.state == nil or hc.state.asyncSuspended == nil:
    return 0
  hc.state.asyncSuspended(hc.state.asyncHookCtx, rt, suspended)

proc installSegmentHooks(state: VanCodeRunState, ctx: ExecContext,
    hc: ptr VanCodeHookCtx, languageExt: ExtensionProc,
    languageHost: HostCallProc, languageHostResolve: HostResolveProc,
    externalHookCtx: pointer): auto =
  ## Point `ctx` at a fresh combined-hooks + JIT segment rooted at
  ## `hc` (caller-owned storage, valid for the segment). Returns the
  ## JitExec handle; the caller destroys it at the segment boundary.
  ## Suspended contexts have their hooks reinstalled by every resume
  ## segment before running, so the previous segment's JitExec may
  ## be destroyed while the context is parked.
  hc.state = state
  hc.languageExt = languageExt
  hc.languageHost = languageHost
  hc.languageResolve = languageHostResolve
  hc.externalHookCtx = externalHookCtx
  ctx.hookCtx = cast[pointer](hc)
  ctx.hooks = default(VmHooks)
  ctx.hooks.execExtension = combinedExtensionHook
  if languageHost != nil:
    ctx.hooks.callHost = combinedHostHook
  if languageHostResolve != nil:
    ctx.hooks.resolveHostCall = combinedHostResolveHook
  ctx.hooks.resolveHostIntrinsic = combinedIntrinsicHook
  ctx.hooks.resolveHostCall2 = combinedHostResolve2Hook
  ctx.hooks.stringAddConcat = state.stringAddConcat
  ctx.hooks.asyncMint = combinedAsyncMintHook
  ctx.hooks.asyncSettle = combinedAsyncSettleHook
  ctx.hooks.onSuspended = combinedSuspendedHook
  let jitExec = newJitExec(ctx.rt, ctx.hooks, cast[pointer](hc), state.jit)
  ctx.hooks = installJitHooks(jitExec)
  jitExec

proc runTopLevelEx(state: VanCodeRunState, cb: CodeBlock, frame: Frame,
    callee: Value, thisValue: Value, argc: int32,
    languageExt: ExtensionProc, languageHost: HostCallProc,
    languageHostResolve: HostResolveProc,
    externalHookCtx: pointer,
    maxSteps: int,
    asyncPromise: Value): tuple[result: Value, status: int32,
    handle: uint64] =
  ## Shared top-level segment: fresh context with combined hooks +
  ## JIT, tier-check resume loop. Caller owns `frame` and frees it
  ## unless the returned `handle` is non-zero (a suspended tree:
  ## ownership of the frame and contexts moved to the host through
  ## the `onSuspended` hook, keyed by `handle`).
  let rt = state.rt
  let ctx = newExecContext(rt, cb, frame, 0, callee, thisValue, argc, -1)
  ctx.asyncPromise = asyncPromise
  var hookCtx = VanCodeHookCtx()
  let jitExec = installSegmentHooks(state, ctx, addr hookCtx,
    languageExt, languageHost, languageHostResolve, externalHookCtx)
  let budget = if maxSteps > 0: maxSteps else: 100_000_000
  var status = runInterpreter(ctx, budget)
  while status == runTierCheck:
    status = runInterpreter(ctx, budget)
  if status == runSuspended:
    notifySuspended(ctx)
    destroyJitExec(jitExec)
    let suspendedResult =
      if not isEmpty(asyncPromise): asyncPromise else: ctx.result
    return (suspendedResult, status, cast[uint64](ctx))
  if not isEmpty(asyncPromise):
    settleAsync(ctx, status != runReturn and status != runDone,
      ctx.result)
  let res = if not isEmpty(asyncPromise): asyncPromise else: ctx.result
  destroyExecContextTree(ctx)
  destroyJitExec(jitExec)
  (res, status, 0'u64)

proc runTopLevel(state: VanCodeRunState, cb: CodeBlock, frame: Frame,
    callee: Value, thisValue: Value, argc: int32,
    languageExt: ExtensionProc, languageHost: HostCallProc,
    languageHostResolve: HostResolveProc,
    externalHookCtx: pointer,
    maxSteps: int): tuple[result: Value, status: int32] =
  ## Shared top-level run (legacy shape): discards any suspended
  ## handle. The `onSuspended` hook still fired, so a host that
  ## registered async hooks owns the parked tree; callers that
  ## drive scripts should use the Ex path via `executeVanCode`.
  let r = runTopLevelEx(state, cb, frame, callee, thisValue, argc,
    languageExt, languageHost, languageHostResolve, externalHookCtx,
    maxSteps, emptyValue())
  (r.result, r.status)

proc executeVanCode*(state: VanCodeRunState, cb: CodeBlock, frameSize: int,
    languageExt: ExtensionProc = nil,
    languageHost: HostCallProc = nil,
    languageHostResolve: HostResolveProc = nil,
    externalHookCtx: pointer = nil): tuple[result: Value, status: int32] =
  ## Run a compiled top-level code block to completion on the canonical
  ## frame. The caller owns the state, runtime, code blocks, and result.
  if state == nil or state.rt == nil or cb == nil:
    return (emptyValue(), runError)
  let frame = allocFrame(state.rt, frameSize)
  let r = runTopLevelEx(state, cb, frame, emptyValue(), emptyValue(), 0,
    languageExt, languageHost, languageHostResolve, externalHookCtx, 0,
    emptyValue())
  if r.handle == 0:
    freeFrame(state.rt, frame)
  (r.result, r.status)

proc executeFunctionSuspended*(state: VanCodeRunState, fn: Value,
    args: openArray[Value], thisValue: Value = emptyValue(),
    languageExt: ExtensionProc = nil,
    languageHost: HostCallProc = nil,
    languageHostResolve: HostResolveProc = nil,
    externalHookCtx: pointer = nil,
    maxSteps: int = 0): tuple[result: Value, status: int32,
    handle: uint64] =
  ## `executeFunctionValue` plus the suspended handle: when the
  ## function is async and its first segment suspends, `status` is
  ## `runSuspended`, `result` is the minted promise, and `handle`
  ## keys the parked tree for `resumeSuspended`/`destroySuspended`
  ## (the `onSuspended` hook fires as well). Async functions always
  ## report the promise as `result`, terminal or not.
  if state == nil or state.rt == nil:
    return (emptyValue(), runError, 0'u64)
  let cb = codeBlockOfFunction(state.rt, fn)
  if cb == nil or cb.unlinked == nil:
    return (emptyValue(), runError, 0'u64)
  let frameSize = int(cb.unlinked.frameSize)
  let paramCount = int(cb.unlinked.paramCount)
  if paramCount > frameSize:
    return (emptyValue(), runError, 0'u64)
  var promise = emptyValue()
  if isAsyncCode(cb):
    if state.asyncMint == nil:
      return (emptyValue(), runError, 0'u64)
    if state.asyncMint(state.asyncHookCtx, state.rt, addr promise) == 0 or
        isEmpty(promise):
      return (emptyValue(), runError, 0'u64)
  let argc = args.len
  let allocSize = callFrameAllocSize(int32(frameSize), int32(paramCount),
    int32(argc))
  let frame = allocFrame(state.rt, allocSize)
  fillCallArgs(frame, int32(frameSize), int32(paramCount),
    if argc > 0:
      cast[ptr UncheckedArray[Value]](unsafeAddr args[0])
    else:
      cast[ptr UncheckedArray[Value]](nil),
    int32(argc))
  result = runTopLevelEx(state, cb, frame, fn, thisValue, int32(argc),
    languageExt, languageHost, languageHostResolve, externalHookCtx,
    maxSteps, promise)
  if result.handle == 0:
    freeFrame(state.rt, frame)

proc executeFunctionValue*(state: VanCodeRunState, fn: Value,
    args: openArray[Value], thisValue: Value = emptyValue(),
    languageExt: ExtensionProc = nil,
    languageHost: HostCallProc = nil,
    languageHostResolve: HostResolveProc = nil,
    externalHookCtx: pointer = nil,
    maxSteps: int = 0): tuple[result: Value, status: int32] =
  ## Invoke a function value out-of-VM (event loops, embedded drivers)
  ## on a fresh top-level context with the caller's hooks. Mirrors
  ## `executeVanCode` (same combined hooks + JIT setup); arguments
  ## fill `min(argc, paramCount)` frame slots like a normal call.
  ## On `runUncaughtThrow` the result holds the thrown value. Async
  ## functions report their promise as the result (status
  ## `runSuspended` when the first segment parked; the host owns the
  ## tree through the `onSuspended` hook).
  let r = executeFunctionSuspended(state, fn, args, thisValue,
    languageExt, languageHost, languageHostResolve, externalHookCtx,
    maxSteps)
  (r.result, r.status)

proc resumeSuspended*(state: VanCodeRunState, handle: uint64,
    mode: int32, v: Value,
    languageExt: ExtensionProc, languageHost: HostCallProc,
    languageHostResolve: HostResolveProc,
    externalHookCtx: pointer,
    maxSteps: int): tuple[result: Value, status: int32,
    handle: uint64] =
  ## Drive one more segment of a parked async root (`handle` from
  ## `executeFunctionSuspended` or the `onSuspended` hook). `mode`
  ## 0 delivers `v` as the awaited value, 1 unwinds it as the awaited
  ## rejection. Hooks are reinstalled fresh for the segment.
  ## Returns the same handle (with `runSuspended`) when the root
  ## parks again, else handle 0 with the root settled, its tree and
  ## frame destroyed, and `result` holding the promise (async roots)
  ## or the segment result.
  if state == nil or state.rt == nil or handle == 0:
    return (emptyValue(), runError, 0'u64)
  let ctx = cast[ExecContext](handle)
  if ctx == nil or ctx.rt != state.rt:
    return (emptyValue(), runError, 0'u64)
  let rt = state.rt
  var hookCtx = VanCodeHookCtx()
  let jitExec = installSegmentHooks(state, ctx, addr hookCtx,
    languageExt, languageHost, languageHostResolve, externalHookCtx)
  var status: int32
  var injectOk = true
  if mode == 1:
    injectOk = resumeWithThrow(ctx, v)
  elif mode == 2:
    injectOk = resumeWithReturn(ctx, v)
  else:
    injectOk = resumeWithValue(ctx, v)
  if injectOk:
    let budget = if maxSteps > 0: maxSteps else: 100_000_000
    status = runInterpreter(ctx, budget)
    while status == runTierCheck:
      status = runInterpreter(ctx, budget)
  elif ctx.status == runUncaughtThrow:
    status = runUncaughtThrow
  elif ctx.status == runReturn:
    status = runReturn
  else:
    status = runError
  if status == runSuspended:
    notifySuspended(ctx)
    destroyJitExec(jitExec)
    let suspendedResult =
      if not isEmpty(ctx.asyncPromise): ctx.asyncPromise else: ctx.result
    return (suspendedResult, status, handle)
  let promise = ctx.asyncPromise
  let resVal = ctx.result
  settleAsync(ctx, status != runReturn and status != runDone, resVal)
  let frame = ctx.frame
  destroyExecContextTree(ctx)
  if frame != nil:
    freeFrame(rt, frame)
  destroyJitExec(jitExec)
  let outVal = if not isEmpty(promise): promise else: resVal
  (outVal, status, 0'u64)

proc destroySuspended*(handle: uint64) =
  ## Release a parked async root without settling it (run teardown
  ## with abandoned tasks). Frees the root frame and context tree.
  if handle == 0:
    return
  let ctx = cast[ExecContext](handle)
  if ctx == nil:
    return
  let rt = ctx.rt
  let frame = ctx.frame
  destroyExecContextTree(ctx)
  if frame != nil and rt != nil:
    freeFrame(rt, frame)
