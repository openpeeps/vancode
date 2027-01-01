## Generic execution context, host hooks, and handler-stack contracts.
##
## The VM loop and JIT tiers are built on these structures. ExecContext is
## the canonical resumable state: a compiled tier must be able to rebuild
## it at a safepoint, and deoptimization resumes by restoring it and
## dispatching at `pc` in the interpreter or Baseline tier.
##
## Host hooks are plain C function pointers with an opaque context. They
## never capture Nim closures and never carry Nim managed values across an
## allocation or callback boundary except through rooted Value slots.

import std/math
import ../abi/value
import ../abi/instr
import ./heap
import ./feedback
import ./code

export instr

type
  HostCallProc* = proc (ctx: pointer, rt: Runtime, callee: Value,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint {.cdecl.}
    ## Generic host operation hook. Returns nonzero on success. The
    ## `outValue` slot must be written before returning success.

  HostFunctionProc* = proc (ctx: pointer, rt: Runtime, thisValue: Value,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint {.cdecl.}
    ## Per-function host entry for host-function cells (native
    ## addons). Return contract matches `HostCallProc`
    ## (`hostCallHandled`/`hostCallThrow`/`hostCallUnhandled`).

  HostFastProc* = proc (rt: Runtime, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.cdecl.}
    ## Resolved fast host entry, without the generic callee/context
    ## arguments. Used by JIT host-call inline caches.

  HostResolveProc* = proc (ctx: pointer, rt: Runtime, callee: Value,
      argc: int32): HostFastProc {.cdecl.}
    ## Resolve a host builtin value to a fast entry. Returns nil when no
    ## fast entry exists; callers fall back to `callHost`.

  HostFastProc2* = proc (ctx: pointer, rt: Runtime,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint {.cdecl.}
    ## Fast host entry with an opaque context pointer (the resolver's
    ## `outCtx`, stored in the call site's inline cache).

  HostResolveProc2* = proc (ctx: pointer, rt: Runtime, callee: Value,
      argc: int32, outCtx: ptr pointer): HostFastProc2 {.cdecl.}
    ## Resolve a host-callable value to a ctx-carrying fast entry.
    ## On success `*outCtx` receives the context for the entry (may be
    ## nil). Returns nil when no fast entry exists.

  HostIntrinsic* = distinct int32
    ## Language-neutral pure numeric intrinsics the optimizing tier can
    ## lower inline after the host adapter maps a builtin to one.
  HostIntrinsicProc* = proc (ctx: pointer, rt: Runtime, callee: Value,
      argc: int32): HostIntrinsic {.cdecl.}
    ## Resolve a host builtin value to an inline numeric intrinsic.
    ## Returns hiNone when the builtin has no intrinsic lowering.

  ExtensionProc* = proc (ctx: pointer, rt: Runtime, execCtx: pointer,
      instr: ptr Instr, outValue: ptr Value): cint {.cdecl.}
    ## Language-adapter opcode hook. `execCtx` points to an ExecContext.
    ## Returns nonzero when the instruction was handled and `outValue`
    ## contains the result for the destination slot, if any. Returning
    ## `hostCallThrow` instead signals a language-level throw with the
    ## thrown value in `outValue`; the VM routes it through normal
    ## exception handling (see dispatchExtension).

  JitCallProc* = proc (jitThread: pointer, rt: Runtime, cb: CodeBlock,
      callee: Value, thisValue: Value, args: ptr UncheckedArray[Value],
      argc: int32, outResult: ptr Value): cint {.cdecl.}
    ## Compiled-tier call hook. Returns `runReturn` with `outResult` set,
    ## `runUncaughtThrow` with the thrown value in `outResult`, `runError`,
    ## or `runRunning` when the call was not handled.

  JitEnterProc* = proc (jitThread: pointer, rt: Runtime, cb: CodeBlock,
      frame: Frame, pc: int32, callee: Value, thisValue: Value,
      argc: int32, isNewTarget: bool, outResult: ptr Value): cint {.cdecl.}
    ## Enter compiled code on an existing canonical frame at `pc`.

  JitCompileProc* = proc (jitThread: pointer, rt: Runtime,
      cb: CodeBlock): cint {.cdecl.}
    ## Ensure a Baseline compilation exists for `cb`. Returns nonzero when
    ## `cb.jitCode` is available afterwards.

  JitEnsureCompiledProc* = proc (jitThread: pointer, rt: Runtime,
      cb: CodeBlock): cint {.cdecl.}

  AsyncMintProc* = proc (ctx: pointer, rt: Runtime,
      outValue: ptr Value): cint {.cdecl.}
    ## Mint the promise-like value handed to the caller of an async
    ## function (and stored on its exec context for settlement).
    ## Nonzero with `outValue` written on success; zero fails the call
    ## with `runError`.

  AsyncSettleProc* = proc (ctx: pointer, rt: Runtime, promise: Value,
      rejected: int32, val: Value): cint {.cdecl.}
    ## Settle a previously minted async value: `rejected == 0` with
    ## the fulfillment `val`, otherwise the rejection reason. Called
    ## exactly once per minted value, when its root first reaches a
    ## terminal status. Return value ignored.

  SuspendedProc* = proc (ctx: pointer, rt: Runtime,
      suspended: ExecContext): cint {.cdecl.}
    ## An async root detached at an await point (`runSuspended`).
    ## The host takes ownership of the preserved context tree (keyed
    ## by its pointer bits) and resumes it later; the VM never touches
    ## it again. Return value ignored.
    ## Charge one execution to `cb` and compile it when its tier threshold
    ## is reached. Returns nonzero when compiled code is available.

  VmHooks* = object
    ## Hook table for one execution: host/extension dispatch, property
    ## interception, JIT entry points, and async support. Nil hooks mean
    ## "not handled" (the VM core semantics apply or the op errors).
    callHost*: HostCallProc
      ## Generic host-call dispatch (`opCallHost`).
    execExtension*: ExtensionProc
      ## Extension-opcode dispatch (nonzero return = handled).
    getProperty*: HostCallProc
      ## Property-read interception hook (nil = core semantics).
    setProperty*: HostCallProc
      ## Property-write interception hook (nil = core semantics).
    throwValue*: HostCallProc
      ## Throw-value interception/normalization hook (nil = core semantics).
    resolveHostCall*: HostResolveProc
      ## Resolve fast host entries for JIT inline caches.
    resolveHostCall2*: HostResolveProc2
      ## Resolve ctx-carrying fast entries (preferred over
      ## `resolveHostCall` when both are installed).
    resolveHostIntrinsic*: HostIntrinsicProc
      ## Classify callee values as pure intrinsics for the optimizing tier.
    jitThread*: pointer
      ## Opaque JIT thread state passed to the `jit*` hooks.
    jitCall*: JitCallProc
      ## Call a compiled callee directly from the interpreter.
    jitEnter*: JitEnterProc
      ## Enter compiled code for the current context at a pc.
    jitCompile*: JitCompileProc
      ## Compile a code block when its tier threshold is reached.
    jitEnsureCompiled*: JitEnsureCompiledProc
      ## Charge + compile-if-due probe used on call sites.
    stringAddConcat*: bool
      ## Language policy: opAddNumber on two string cells concatenates.
    asyncMint*: AsyncMintProc
      ## Async-function support (see `AsyncMintProc`). Nil makes calls
      ## to async functions fail loudly with `runError`.
    asyncSettle*: AsyncSettleProc
    onSuspended*: SuspendedProc

  ExecContextObj* = object
    ## One activation record: code + frame + pc + call state, chained to
    ## its nested child call while that call runs. Allocated/freed as a
    ## tree (`destroyExecContextTree`); the top frame stays caller-owned.
    rt*: Runtime
      ## Owning runtime.
    code*: CodeBlock
      ## Code being executed.
    frame*: Frame
      ## Activation frame (slots).
    hooks*: VmHooks
      ## Hook table for this run (copied from the parent for children).
    hookCtx*: pointer
      ## Opaque host context echoed to hooks.
    handlers*: HandlerStack
      ## Exception handler stack (created lazily by `opPushHandler`).
    child*: ExecContext
      ## Nested call currently driven by this context (nil = none).
    pendingDst*: int32
      ## Destination slot for the pending child call's result.
    pendingSite*: int32
      ## Call site pc of the pending child call (feedback).
    pendingTarget*: uint32
      ## Target id of the pending child call (feedback).
    pc*: int32
      ## Current program counter (next instruction to execute).
    callee*: Value
      ## Function value being executed (empty for top-level code).
    thisValue*: Value
      ## Receiver (`this`) for this activation.
    isNewTarget*: bool
      ## Whether this activation was invoked via `new`
      ## (`callee` is then the `new.target` value).
    result*: Value
      ## Return/thrown value once the context finishes.
    asyncPromise*: Value
      ## Promise-like value minted for this context when it is the
      ## root of an async function call; empty for ordinary calls.
      ## The parent loop (or the top-level/resume driver) settles it
      ## instead of delivering `result` when non-empty.
    awaitDst*: int32
      ## Destination slot an await instruction suspended on; the
      ## resume path writes the fulfilled value there. -1 when the
      ## context is not suspended on an await.
    resumeReturn*: bool
      ## A generator `return(v)` resume is unwinding: catches are
      ## skipped, finally blocks run, then the context finishes
      ## with `runReturn`. Cleared by a throw resume.
    resumeReturnValue*: Value
      ## Completion value for the pending return unwind.
    status*: int32
      ## Current `VANCODE_RUN_*` status.
    argc*: int32
      ## Arguments this activation was entered with.
    returnPc*: int32
      ## Caller pc to resume at on return (-1 = top-level run).

  ExecContext* = ptr ExecContextObj
    ## Handle to an execution context object.

  NativeEntryProc* = proc (ctx: ExecContext): int32 {.cdecl.}
    ## Future compiled-tier entry. The return value is a bytecode pc or a
    ## negative status defined by the tier contract.

  Handler* = object
    ## One pushed exception handler (catch landing pad).
    catchPc*: int32
      ## Pc to jump to when a throw is caught.
    catchSlot*: int32
      ## Frame slot receiving the thrown value (-1 = discard).
    frameDepth*: int32
      ## Frame depth at push time (unwind validation).
    stackDepth*: int32
      ## Value-stack depth at push time (unwind validation).
    codeId*: uint32
      ## Owning code id (cross-function throws do not catch here).
    isFinally*: bool
      ## Finally landing pad (catchSlot holds the save slot whose
      ## trailing rethrow continues an unwind); generator return
      ## completion skips catch handlers but enters these.

  HandlerStackObj = object
    handlers*: ptr UncheckedArray[Handler]
    len*: int
    cap*: int

  HandlerStack* = ptr HandlerStackObj
    ## Handle to a handler stack object.

const
  hiNone* = HostIntrinsic(0)
    ## Not a pure intrinsic.
  hiFloorDouble* = HostIntrinsic(1)
    ## `floor(x: double): double`.
  hiCeilDouble* = HostIntrinsic(2)
    ## `ceil(x: double): double`.
  hiAbsDouble* = HostIntrinsic(3)
    ## `abs(x: double): double`.
  hiSqrtDouble* = HostIntrinsic(4)
    ## `sqrt(x: double): double`.
  hiStringCharCodeAt* = HostIntrinsic(5)
    ## `charCodeAt(s, idx): int` on a string cell.
  hiStringCharAt* = HostIntrinsic(6)
    ## `charAt(s, idx): string` (one-unit cell).
  hiRoundDouble* = HostIntrinsic(7)
    ## `round(x: double): double`, half away from zero (C `round`).
  hiTruncDouble* = HostIntrinsic(8)
    ## `trunc(x: double): double`, toward zero.

## `==` for intrinsic classifications (raw comparison).
proc `==`*(a, b: HostIntrinsic): bool {.inline.} =
  int32(a) == int32(b)

proc checkAlloc(p: pointer) {.inline.} =
  if p == nil:
    assert false
    quit(1)

## Initialize an existing context allocation in place (does not allocate).
proc initExecContext*(ctx: ExecContext, rt: Runtime, code: CodeBlock,
    frame: Frame, pc: int32, callee: Value, thisValue: Value, argc: int32,
    returnPc: int32, isNewTarget: bool = false) =
  assert rt != nil
  assert frame != nil
  ctx.rt = rt
  ctx.code = code
  ctx.frame = frame
  ctx.hookCtx = nil
  ctx.handlers = nil
  ctx.child = nil
  ctx.pendingDst = -1
  ctx.pendingSite = -1
  ctx.pendingTarget = 0
  ctx.pc = pc
  ctx.callee = callee
  ctx.thisValue = thisValue
  ctx.isNewTarget = isNewTarget
  ctx.result = emptyValue()
  ctx.asyncPromise = emptyValue()
  ctx.awaitDst = -1
  ctx.status = runRunning
  ctx.argc = argc
  ctx.returnPc = returnPc

## Allocate and initialize a fresh execution context.
proc newExecContext*(rt: Runtime, code: CodeBlock, frame: Frame,
    pc: int32, callee: Value, thisValue: Value, argc: int32,
    returnPc: int32, isNewTarget: bool = false): ExecContext =
  let mem = alloc0(sizeof(ExecContextObj))
  checkAlloc(mem)
  result = cast[ExecContext](mem)
  initExecContext(result, rt, code, frame, pc, callee, thisValue,
    argc, returnPc, isNewTarget)

## Free one context object (not its frame or children).
proc destroyExecContext*(ctx: ExecContext) =
  if ctx != nil:
    dealloc(cast[pointer](ctx))

## Allocate a handler stack with `initialCap` slots (grows on demand).
proc newHandlerStack*(initialCap: int = 16): HandlerStack =
  assert initialCap > 0
  let mem = alloc0(sizeof(HandlerStackObj))
  checkAlloc(mem)
  result = cast[HandlerStack](mem)
  let handlersMem = alloc0(initialCap * sizeof(Handler))
  checkAlloc(handlersMem)
  result.handlers = cast[ptr UncheckedArray[Handler]](handlersMem)
  result.len = 0
  result.cap = initialCap

## Free a handler stack and its handler array (nil-safe).
proc destroyHandlerStack*(stack: HandlerStack) =
  if stack == nil:
    return
  if stack.handlers != nil:
    dealloc(cast[pointer](stack.handlers))
  dealloc(cast[pointer](stack))

proc growHandlerStack(stack: HandlerStack) =
  let newCap = if stack.cap == 0: 16 else: stack.cap * 2
  let mem = if stack.handlers == nil:
    alloc0(newCap * sizeof(Handler))
  else:
    realloc(cast[pointer](stack.handlers), newCap * sizeof(Handler))
  checkAlloc(mem)
  stack.handlers = cast[ptr UncheckedArray[Handler]](mem)
  stack.cap = newCap

## Push a handler (grows the stack when full).
proc pushHandler*(stack: HandlerStack, handler: Handler) =
  assert stack != nil
  if stack.len >= stack.cap:
    growHandlerStack(stack)
  stack.handlers[stack.len] = handler
  inc stack.len

## Pop the innermost handler (asserts non-empty).
proc popHandler*(stack: HandlerStack): Handler =
  assert stack != nil
  assert stack.len > 0
  dec stack.len
  result = stack.handlers[stack.len]

## Innermost handler by pointer (asserts non-empty).
proc topHandler*(stack: HandlerStack): ptr Handler {.inline.} =
  assert stack != nil
  assert stack.len > 0
  addr stack.handlers[stack.len - 1]

## Number of pushed handlers (0 for nil stack).
proc handlerCount*(stack: HandlerStack): int {.inline.} =
  if stack == nil: 0 else: stack.len

proc destroyExecContextTree*(ctx: ExecContext) =
  ## Destroy a context and descendant child contexts. Descendant frames
  ## are owned by their parent call and are freed; the top frame remains
  ## owned by the caller that allocated it. Handler stacks created for
  ## contexts in the tree are freed.
  if ctx == nil:
    return
  if ctx.child != nil:
    let childFrame = ctx.child.frame
    let childRt = ctx.rt
    destroyExecContextTree(ctx.child)
    if childFrame != nil and childRt != nil:
      freeFrame(childRt, childFrame)
    ctx.child = nil
  if ctx.handlers != nil:
    destroyHandlerStack(ctx.handlers)
    ctx.handlers = nil
  dealloc(cast[pointer](ctx))

var currentCtxThread {.threadvar.}: ExecContext
  ## Exec context currently executing on this thread (innermost).
  ## Maintained by `runInterpreter`; lets host hooks reenter the VM
  ## via `callFunctionValue` without a signature change.

when defined(windows):
  const maxInterpreterDepth* = 512
else:
  const maxInterpreterDepth* = 4096
  ## Maximum nested `runInterpreter` activations on one thread.
  ## Script-to-script calls run as nested interpreter activations
  ## (parent ctx drives `ctx.child`), so unbounded cold recursion
  ## (many distinct functions, each called once, never tiering up)
  ## would exhaust the C stack and crash the host process. Past
  ## this depth the innermost run refuses to start and unwinds as
  ## a catchable "call stack overflow" throw instead. Hot code
  ## compiles to native calls and is bound by the OS stack as in
  ## any engine; self tail-calls never nest at all (frontend
  ## lowering turns them into jumps). The Windows limit is lower:
  ## its default main-thread stack is 1MB (vs 8MB on common
  ## macOS/Linux defaults), and interpreter activations are fat —
  ## 4096 levels overflow it before the guard can trip (observed
  ## as a silent process crash in CI, 2026-12-23).

var interpreterDepthThread {.threadvar.}: int32
  ## Live `runInterpreter` nesting depth on this thread (includes
  ## host-hook reentrancy via `callFunctionValue`).

proc interpreterDepth*(): int32 {.inline.} =
  ## Current `runInterpreter` nesting depth on this thread (see
  ## `maxInterpreterDepth`; compiled-entry stack guards read it to
  ## cap interpreted fallback nesting).
  interpreterDepthThread

proc currentExecContext*(rt: Runtime): ExecContext =
  ## The exec context currently executing on this thread for `rt`,
  ## or nil when no run is active on this thread. Host hooks called
  ## from `runInterpreter` (including via JIT entry inside it) always
  ## observe their caller's context here.
  if rt != nil and currentCtxThread != nil and
      currentCtxThread.rt == rt:
    currentCtxThread
  else:
    nil

proc asIndex(v: Value): tuple[idx: int32, ok: bool] {.inline.} =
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

proc slotOk(ctx: ExecContext, idx: int32): bool {.inline.} =
  ctx != nil and ctx.frame != nil and idx >= 0 and int(idx) < ctx.frame.count

proc callThisValue(ctx: ExecContext, instr: Instr): Value {.inline.} =
  ## `this` for a call: the receiver slot before the argument block
  ## when `instrFlagThisBeforeArgs` is set, else the caller's own
  ## `thisValue` (plain calls).
  if (instr.flags and instrFlagThisBeforeArgs) != 0 and
      slotOk(ctx, instr.b - 1):
    ctx.frame.slots[int(instr.b - 1)]
  else:
    ctx.thisValue

proc slotValue(ctx: ExecContext, idx: int32): Value {.inline.} =
  if slotOk(ctx, idx):
    ctx.frame.slots[int(idx)]
  else:
    emptyValue()

proc callTargetId(rt: Runtime, v: Value): uint32 {.inline.} =
  ## Call-profile target identity: the callee's code block id for
  ## script functions (fresh closures of one proc are monomorphic),
  ## matching the id the optimizing dynamic-call helper records;
  ## value-bits hash for everything else (host cells).
  let cb = codeBlockOfFunction(rt, v)
  if cb != nil and cb.id != 0:
    return cb.id
  let bits = bitsOf(v)
  result = uint32(bits xor (bits shr 32))
  if result == 0:
    result = 1

proc chargeTier(ctx: ExecContext, amount: int32): bool {.inline.} =
  addExecution(ctx.code.tier, amount)

proc raiseThrown(ctx: ExecContext, thrown: Value): bool

proc invokeCallableValue*(ctx: ExecContext, fn: Value,
  args: ptr UncheckedArray[Value], argc: int32, thisValue: Value,
  outValue: var Value): tuple[completed: bool, threw: bool]
  ## Forward declaration: defined after `callFunctionValue` below.

proc jitEnterIfCompiled(ctx: ExecContext, pc: int32): bool =
  ## Enter the compiled Baseline tier on the current canonical frame.
  ## Returns false when no compiled entry is available.
  if ctx == nil or ctx.hooks.jitEnter == nil or ctx.code == nil or
      ctx.code.jitCode == nil or ctx.frame == nil or
      isAsyncCode(ctx.code):
    return false
  var outValue = emptyValue()
  let status = ctx.hooks.jitEnter(ctx.hooks.jitThread, ctx.rt, ctx.code,
    ctx.frame, pc, ctx.callee, ctx.thisValue, ctx.argc, ctx.isNewTarget,
    addr outValue)
  ctx.result = outValue
  ctx.status = status
  ctx.pc = pc
  if status == runUncaughtThrow:
    # The compiled handler stack had no entry for this frame (for
    # example, the push executed in the interpreter before OSR entry).
    # Unwind through the interpreter handler stack instead: when it
    # catches, resume interpreting at the catch pc.
    if raiseThrown(ctx, outValue):
      ctx.status = runRunning
      return false
  true

proc tierUpAtBoundary(ctx: ExecContext): bool =
  ## Handle a due tier counter after `ctx.pc` has advanced past the current
  ## instruction. With JIT hooks this compiles and enters Baseline directly;
  ## without hooks it preserves the legacy `runTierCheck` contract. Returns
  ## true when the interpreter loop must stop.
  if isAsyncCode(ctx.code):
    return false
  if ctx.hooks.jitCompile == nil:
    ctx.status = runTierCheck
    return true
  if ctx.code.jitCode == nil and not ctx.code.tier.failed:
    discard ctx.hooks.jitCompile(ctx.hooks.jitThread, ctx.rt, ctx.code)
  if ctx.code.jitCode != nil and jitEnterIfCompiled(ctx, ctx.pc):
    return true
  false

proc storeDest(ctx: ExecContext, instr: Instr, v: Value): bool =
  if not slotOk(ctx, instr.dst):
    return false
  ctx.frame.slots[int(instr.dst)] = v
  recordSiteValue(ctx.code, int(instr.site), v)
  true

proc storeSlotFast(slots: ptr UncheckedArray[Value], slotCount: int,
    code: CodeBlock, dst: int32, site: int32, v: Value): bool {.inline.} =
  ## Hot-path `storeDest` against cached frame locals: one unsigned
  ## bounds test plus the fast feedback record.
  if uint32(dst) >= uint32(slotCount):
    return false
  slots[int(dst)] = v
  recordSiteValueFast(code, int(site), v)
  true

proc dispatchExtension(ctx: ExecContext, instr: Instr,
    storeResult: bool): int32 =
  ## Dispatch one instruction to the extension hook.
  ## Returns 0 = declined, 1 = handled (result stored), 2 = the hook
  ## signalled hostCallThrow: the thrown value has been routed through
  ## raiseThrown, so ctx.status is runRunning with pc at the catch
  ## landing pad when caught, or runUncaughtThrow otherwise. Callers
  ## must not store a result or advance pc on the 2 path.
  if ctx.hooks.execExtension == nil:
    return 0
  var outValue = emptyValue()
  let ok = ctx.hooks.execExtension(ctx.hookCtx, ctx.rt, cast[pointer](ctx), addr instr, addr outValue)
  if ok == 0:
    return 0
  if ok == hostCallThrow:
    discard raiseThrown(ctx, outValue)
    return 2
  if storeResult and instr.dst >= 0:
    discard storeDest(ctx, instr, outValue)
  1

proc fusedDynamicFallback(ctx: ExecContext, instr: Instr, a: Value,
    b: Value, scratchRes: int32, scratchBound: int32):
    tuple[code: int32, taken: bool] =
  ## Dynamic fused-jump fallback (`instrFlagDynFallback`): replicate
  ## the corresponding value-compare arm's extension-first semantics
  ## for non-number operands. `b` is the right operand value (for the
  ## immediate form the caller passes the reconstructed bound value
  ## and `scratchBound` >= 0 materializes it into a slot for the
  ## synthetic instruction; slot form passes -1). Returns code 1 =
  ## handled (`taken` = relation held), 2 = hook threw (routed
  ## through raiseThrown by dispatchExtension), 0 = declined.
  let rel = fusedJumpRelation(instr.op)
  let synthOp = case rel
    of 0: opEq
    of 1: opNe
    of 2: opLt
    of 3: opLe
    of 4: opGt
    else: opGe
  var synth = instr
  synth.op = synthOp
  synth.dst = scratchRes
  if scratchBound >= 0:
    ctx.frame.slots[int(scratchBound)] = b
    synth.b = scratchBound
  let stringPair = isCell(a) and isCell(b) and
    kindOfCell(a) == cellString and kindOfCell(b) == cellString
  if rel <= 1 and not stringPair:
    let objectPair = isCell(a) and isCell(b) and
      kindOfCell(a) == cellObject and kindOfCell(b) == cellObject
    if not objectPair:
      let eq = valueEquals(a, b)
      return (1'i32, if rel == 0: eq else: not eq)
  let extRes = dispatchExtension(ctx, synth, true)
  if extRes == 1:
    return (1'i32, isTruthyValue(ctx.frame.slots[int(scratchRes)]))
  if extRes == 2:
    return (2'i32, false)
  if rel <= 1 and isCell(a) and isCell(b):
    let eq = if stringPair: stringEquals(a, b) else: valueEquals(a, b)
    return (1'i32, if rel == 0: eq else: not eq)
  (0'i32, false)

proc intArith(kind: int32, a, b: int32, overflow: var bool): Value =
  let ia = int64(a)
  let ib = int64(b)
  var r: int64 = 0
  case kind
  of 0: r = ia + ib
  of 1: r = ia - ib
  of 2: r = ia * ib
  of 3:
    if ib == 0:
      return doubleValue(0.0 / 0.0)
    r = ia div ib
  of 4:
    if ib == 0:
      return doubleValue(0.0 / 0.0)
    r = ia mod ib
  else:
    r = 0
  if r >= int64(low(int32)) and r <= int64(high(int32)):
    result = int32Value(cast[int32](r))
  else:
    overflow = true
    result = doubleValue(float64(r))

proc numberArith(kind: int32, a, b: float64): float64 {.inline.} =
  case kind
  of 0: a + b
  of 1: a - b
  of 2: a * b
  of 3: a / b
  of 4:
    if b == 0.0:
      0.0 / 0.0
    else:
      # Truncated remainder with the dividend's sign, preserving
      # -0.0 (the bare trunc formula returns +0.0 for exact
      # divisions of negative dividends).
      let r = a - trunc(a / b) * b
      if r == 0.0 and (cast[uint64](a) shr 63) == 1:
        -0.0
      else:
        r
  else:
    0.0

proc toInt32Number(d: float64): int32 {.inline.} =
  ## Truncate toward zero and wrap modulo 2^32 (two's complement).
  if d != d or d == 0.0 or d == Inf or d == -Inf:
    return 0
  let t = d - trunc(d / 4294967296.0) * 4294967296.0
  let r = int64(t) and 0xffffffff'i64
  cast[int32](uint32(r))

proc immNumberValue(imm: int64): Value {.inline.} =
  ## Reconstruct the literal value a number-immediate operand stands
  ## for (float64 bits in `imm`): int32-tagged when the double is an
  ## in-range integer (matching literal loads), else double-tagged.
  ## Used for feedback masks; the arithmetic itself uses the double.
  let d = cast[float64](uint64(imm))
  if d == trunc(d) and d >= -2147483648.0 and d <= 2147483647.0 and
      uint64(imm) != 0x8000_0000_0000_0000'u64:
    int32Value(cast[int32](int64(d)))
  else:
    doubleValue(d)

proc fusedRelHolds(rel: int32, fa, fb: float64): bool {.inline.} =
  ## Numeric relation test for fused jumps (NaN makes every relation
  ## false except Ne, via ordinary IEEE comparisons).
  case rel
  of 0: fa == fb
  of 1: fa != fb
  of 2: fa < fb
  of 3: fa <= fb
  of 4: fa > fb
  else: fa >= fb

proc toInt32Value(v: Value): int32 {.inline.} =
  if isInt32(v):
    asInt32(v)
  elif isDouble(v):
    toInt32Number(asDouble(v))
  else:
    0

proc raiseThrown(ctx: ExecContext, thrown: Value): bool =
  ## Unwind through the current handler stack. Returns true when a handler
  ## in this code block caught the value.
  if ctx.resumeReturn:
    # Generator return completion: skip catch handlers, enter finally
    # blocks (their trailing rethrow re-enters here with the flag
    # still set; the rethrown save-slot value is ignored).
    while ctx.handlers != nil and handlerCount(ctx.handlers) > 0:
      let handler = popHandler(ctx.handlers)
      if handler.codeId != 0 and ctx.code != nil and
          handler.codeId != ctx.code.id:
        break
      if handler.isFinally:
        if handler.catchSlot >= 0:
          if not slotOk(ctx, handler.catchSlot):
            ctx.status = runError
            ctx.resumeReturn = false
            return false
          ctx.frame.slots[int(handler.catchSlot)] =
            ctx.resumeReturnValue
        ctx.pc = handler.catchPc
        ctx.status = runRunning
        return true
    ctx.result = ctx.resumeReturnValue
    ctx.resumeReturn = false
    ctx.status = runReturn
    return false
  if ctx.handlers == nil or handlerCount(ctx.handlers) == 0:
    ctx.result = thrown
    ctx.status = runUncaughtThrow
    return false
  let handler = popHandler(ctx.handlers)
  if handler.codeId != 0 and ctx.code != nil and handler.codeId != ctx.code.id:
    ctx.result = thrown
    ctx.status = runUncaughtThrow
    return false
  if handler.catchSlot >= 0:
    if not slotOk(ctx, handler.catchSlot):
      ctx.status = runError
      return false
    ctx.frame.slots[int(handler.catchSlot)] = thrown
  ctx.pc = handler.catchPc
  true

proc resumeWithValue*(ctx: ExecContext, v: Value): bool =
  ## Resume preparation for a fulfilled await: deliver `v` into the
  ## slot the await instruction targeted (`awaitDst`) and clear the
  ## suspension marker. False when the context cannot accept it.
  ## The caller then drives `runInterpreter` again.
  if ctx == nil:
    return false
  if ctx.awaitDst >= 0:
    if not slotOk(ctx, ctx.awaitDst):
      return false
    ctx.frame.slots[int(ctx.awaitDst)] = v
  ctx.awaitDst = -1
  ctx.status = runRunning
  true

proc resumeWithThrow*(ctx: ExecContext, thrown: Value): bool =
  ## Resume preparation for a rejected await: unwind `thrown`
  ## through the suspended context's handler stack. Returns true
  ## when a handler in this context caught it (`pc` now at the catch
  ## block); false leaves `runUncaughtThrow` on the context for the
  ## caller's terminal handling. Clears the suspension marker either
  ## way; the caller drives `runInterpreter` again only on true.
  if ctx == nil:
    return false
  ctx.awaitDst = -1
  ctx.resumeReturn = false
  if raiseThrown(ctx, thrown):
    ctx.status = runRunning
    return true
  false

proc resumeWithReturn*(ctx: ExecContext, v: Value): bool =
  ## Resume preparation for a generator `return(v)`: unwind through
  ## the suspended context's handler stack running finally blocks
  ## (catches skipped) and finish with `runReturn` holding `v`.
  ## Returns true when a finally block was entered (`pc` now at the
  ## finally copy; the caller drives `runInterpreter`); false leaves
  ## the terminal `runReturn` status on the context.
  if ctx == nil:
    return false
  ctx.awaitDst = -1
  ctx.resumeReturn = true
  ctx.resumeReturnValue = v
  ctx.status = runRunning
  raiseThrown(ctx, v)

proc settleAsync*(ctx: ExecContext, rejected: bool, val: Value) =
  ## Settle this context's async promise through its hooks, when it
  ## has one. Called by the terminal-status drivers (parent loop,
  ## top-level run, resume) exactly once per async root.
  if ctx == nil or isEmpty(ctx.asyncPromise):
    return
  if ctx.hooks.asyncSettle != nil:
    discard ctx.hooks.asyncSettle(ctx.hookCtx, ctx.rt,
      ctx.asyncPromise, if rejected: 1'i32 else: 0'i32, val)

proc notifySuspended*(ctx: ExecContext) =
  ## Hand a suspended async root to the host (`onSuspended` hook).
  ## Ownership of the whole context tree passes to the host, which
  ## keys it by pointer bits and resumes it later.
  if ctx == nil:
    return
  if ctx.hooks.onSuspended != nil:
    discard ctx.hooks.onSuspended(ctx.hookCtx, ctx.rt, ctx)

proc startNestedCallWithCode(ctx: ExecContext, instr: Instr, callee: Value,
    cb: CodeBlock): bool =
  if cb == nil or not codeBlockValid(cb) or cb.unlinked == nil:
    return false
  let frameSize = int(cb.unlinked.frameSize)
  let paramCount = int(cb.unlinked.paramCount)
  if paramCount > frameSize:
    return false
  let argc = int(instr.imm)
  if argc < 0:
    return false
  if argc > 0 and (not slotOk(ctx, instr.b) or
      int(instr.b) + argc > ctx.frame.count):
    return false
  # Extras beyond paramCount stash past the canonical frame (see
  # heap.fillCallArgs) so `arguments` materialization stays correct
  # without colliding with locals. Missing parameters read as
  # `undefined` (JS semantics), not the frame's empty sentinel.
  let allocSize = callFrameAllocSize(int32(frameSize), int32(paramCount),
    int32(argc))
  let childFrame = allocFrame(ctx.rt, allocSize)
  fillCallArgs(childFrame, int32(frameSize), int32(paramCount),
    if argc > 0:
      cast[ptr UncheckedArray[Value]](
        addr ctx.frame.slots[int(instr.b)])
    else:
      cast[ptr UncheckedArray[Value]](nil),
    int32(argc))
  let child = newExecContext(ctx.rt, cb, childFrame, 0, callee,
    callThisValue(ctx, instr), int32(argc), ctx.pc + 1)
  child.hooks = ctx.hooks
  child.hookCtx = ctx.hookCtx
  ctx.child = child
  ctx.pendingDst = instr.dst
  ctx.pendingSite = instr.site
  ctx.pendingTarget = callTargetId(ctx.rt, callee)
  true

proc runInterpreter*(ctx: ExecContext, maxSteps: int = 1000000): int32

proc runInterpreterInner(ctx: ExecContext, maxSteps: int): int32 =
  ## Execute generic core bytecode until a status boundary.
  ##
  ## Language-specific operations dispatch to `hooks.execExtension`.
  ## Host calls dispatch to `hooks.callHost` with consecutive frame slots
  ## as the argument array. Successful core operations update per-site
  ## feedback. Loop hints and host calls charge the tier counter and may
  ## return `runTierCheck` at the next bytecode boundary.
  if ctx == nil:
    return runError
  if ctx.status == runTierCheck:
    if ctx.child != nil and ctx.child.code != nil:
      resetTierCounter(ctx.child.code.tier, thresholdForOptimizing)
      ctx.child.status = runRunning
    elif ctx.code != nil:
      resetTierCounter(ctx.code.tier, thresholdForOptimizing)
    ctx.status = runRunning
  elif ctx.status != runRunning:
    return ctx.status
  if ctx.rt == nil or ctx.code == nil or ctx.code.unlinked == nil or ctx.frame == nil:
    ctx.status = runError
    return ctx.status

  if ctx.child == nil and ctx.hooks.jitEnter != nil and
      ctx.code.jitCode != nil and ctx.pc >= 0:
    if jitEnterIfCompiled(ctx, ctx.pc):
      return ctx.status

  # Cached hot-loop locals (Phase 1): instruction array, frame slots,
  # and the code block pointer. Hooks receive the ExecContext and may
  # reenter, so `refreshLoopLocals` must run after any hook, host, or
  # JIT call that could swap code/frame state on this context.
  var code = ctx.code
  var instrs = code.unlinked.instrs
  var instrCount = code.unlinked.instrCount
  var slotCount = ctx.frame.count
  var slots: ptr UncheckedArray[Value] =
    if slotCount > 0: cast[ptr UncheckedArray[Value]](addr ctx.frame.slots[0])
    else: cast[ptr UncheckedArray[Value]](nil)
  template refreshLoopLocals() =
    code = ctx.code
    instrs = code.unlinked.instrs
    instrCount = code.unlinked.instrCount
    slotCount = ctx.frame.count
    slots = if slotCount > 0:
      cast[ptr UncheckedArray[Value]](addr ctx.frame.slots[0])
    else:
      cast[ptr UncheckedArray[Value]](nil)

  var steps = 0
  while ctx.status == runRunning:
    if steps >= maxSteps:
      ctx.status = runError
      break
    inc steps
    if not codeBlockValid(ctx.code):
      ctx.status = runError
      break
    if ctx.child != nil:
      let child = ctx.child
      let childStatus = runInterpreter(child, maxSteps)
      if childStatus == runSuspended and
          not isEmpty(child.asyncPromise):
        # Async callee suspended at an await: detach its whole
        # subtree for later resumption, hand the promise to this
        # caller, and keep executing here.
        let promise = child.asyncPromise
        ctx.child = nil
        notifySuspended(child)
        if not slotOk(ctx, ctx.pendingDst):
          ctx.status = runError
          break
        ctx.frame.slots[int(ctx.pendingDst)] = promise
        recordSiteValue(ctx.code, int(ctx.pendingSite), promise)
        recordCallAt(ctx.code, int(ctx.pendingSite), ctx.pendingTarget)
        ctx.pendingDst = -1
        ctx.pendingSite = -1
        ctx.pendingTarget = 0
        if chargeTier(ctx, 15):
          if tierUpAtBoundary(ctx):
            break
        continue
      elif childStatus == runReturn:
        let isAsyncChild = not isEmpty(child.asyncPromise)
        var childResult = child.result
        if isAsyncChild:
          settleAsync(child, false, childResult)
          childResult = child.asyncPromise
        let childFrame = child.frame
        ctx.child = nil
        destroyExecContextTree(child)
        if childFrame != nil:
          freeFrame(ctx.rt, childFrame)
        if not slotOk(ctx, ctx.pendingDst):
          ctx.status = runError
          break
        ctx.frame.slots[int(ctx.pendingDst)] = childResult
        recordSiteValue(ctx.code, int(ctx.pendingSite), childResult)
        recordCallAt(ctx.code, int(ctx.pendingSite), ctx.pendingTarget)
        ctx.pendingDst = -1
        ctx.pendingSite = -1
        ctx.pendingTarget = 0
        if chargeTier(ctx, 15):
          if tierUpAtBoundary(ctx):
            break
        continue
      elif childStatus == runUncaughtThrow:
        let isAsyncChild = not isEmpty(child.asyncPromise)
        let thrown = child.result
        let promise = child.asyncPromise
        let childFrame = child.frame
        ctx.child = nil
        if isAsyncChild:
          settleAsync(child, true, thrown)
        destroyExecContextTree(child)
        if childFrame != nil:
          freeFrame(ctx.rt, childFrame)
        if isAsyncChild:
          # Async calls never throw into the caller: the rejection
          # is settled and the promise itself is delivered.
          if not slotOk(ctx, ctx.pendingDst):
            ctx.status = runError
            break
          ctx.frame.slots[int(ctx.pendingDst)] = promise
          recordSiteValue(ctx.code, int(ctx.pendingSite), promise)
          recordCallAt(ctx.code, int(ctx.pendingSite), ctx.pendingTarget)
          ctx.pendingDst = -1
          ctx.pendingSite = -1
          ctx.pendingTarget = 0
          if chargeTier(ctx, 15):
            if tierUpAtBoundary(ctx):
              break
          continue
        if raiseThrown(ctx, thrown):
          continue
        break
      else:
        ctx.status = childStatus
        break
    let pc = int(ctx.pc)
    if pc < 0 or pc >= ctx.code.unlinked.instrCount:
      ctx.status = runError
      break
    let instrPtr = addr instrs[pc]

    case instrPtr.op
    of opNop:
      inc ctx.pc
    of opLoadEmpty:
      if not storeDest(ctx, instrPtr[], emptyValue()):
        ctx.status = runError
        break
      inc ctx.pc
    of opMove:
      if uint32(instrPtr.a) >= uint32(slotCount) or
          not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, slots[int(instrPtr.a)]):
        ctx.status = runError
        break
      inc ctx.pc
    of opLoadInt32:
      if instrPtr.imm < int64(low(int32)) or instrPtr.imm > int64(high(int32)) or
          not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, int32Value(cast[int32](instrPtr.imm))):
        ctx.status = runError
        break
      inc ctx.pc
    of opLoadConst:
      if instrPtr.imm < 0 or instrPtr.imm >= int64(code.constantCount) or
          not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, constantAt(code, int(instrPtr.imm))):
        ctx.status = runError
        break
      inc ctx.pc
    of opAddInt32, opSubInt32, opMulInt32, opDivInt32, opModInt32:
      if uint32(max(instrPtr.a, instrPtr.b)) >= uint32(slotCount):
        ctx.status = runError
        break
      let a = slots[int(instrPtr.a)]
      let b = slots[int(instrPtr.b)]
      if isInt32(a) and isInt32(b):
        var overflow = false
        let kind = case instrPtr.op
          of opAddInt32: 0'i32
          of opSubInt32: 1'i32
          of opMulInt32: 2'i32
          of opDivInt32: 3'i32
          else: 4'i32
        let computed = intArith(kind, asInt32(a), asInt32(b), overflow)
        recordBinaryArithNumericAt(code, int(instrPtr.site), a, b, computed,
          overflow)
        if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, computed):
          ctx.status = runError
          break
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          recordSiteExit(code, int(instrPtr.site), exitBadType)
          ctx.status = runUnhandledOp
          break
    of opAddNumber, opSubNumber, opMulNumber, opDivNumber, opModNumber:
      if uint32(max(instrPtr.a, instrPtr.b)) >= uint32(slotCount):
        ctx.status = runError
        break
      let a = slots[int(instrPtr.a)]
      let b = slots[int(instrPtr.b)]
      if isNumber(a) and isNumber(b):
        let kind = case instrPtr.op
          of opAddNumber: 0'i32
          of opSubNumber: 1'i32
          of opMulNumber: 2'i32
          of opDivNumber: 3'i32
          else: 4'i32
        let computed = doubleValue(numberArith(kind, asNumber(a), asNumber(b)))
        recordBinaryArithNumericAt(code, int(instrPtr.site), a, b, computed,
          false)
        if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, computed):
          ctx.status = runError
          break
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          recordSiteExit(code, int(instrPtr.site), exitBadType)
          ctx.status = runUnhandledOp
          break
    of opAddNumberImm, opSubNumberImm, opMulNumberImm, opDivNumberImm,
        opModNumberImm:
      if uint32(instrPtr.a) >= uint32(slotCount):
        ctx.status = runError
        break
      let a = slots[int(instrPtr.a)]
      if isNumber(a):
        let immD = cast[float64](uint64(instrPtr.imm))
        let computed = doubleValue(numberArith(numberImmKind(instrPtr.op),
          asNumber(a), immD))
        recordBinaryArithNumericAt(code, int(instrPtr.site), a,
          immNumberValue(instrPtr.imm), computed, false)
        if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, computed):
          ctx.status = runError
          break
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          recordSiteExit(code, int(instrPtr.site), exitBadType)
          ctx.status = runUnhandledOp
          break
    of opBitAnd, opBitOr, opBitXor, opShl, opShr, opUShr:
      if uint32(max(instrPtr.a, instrPtr.b)) >= uint32(slotCount):
        ctx.status = runError
        break
      let a = slots[int(instrPtr.a)]
      let b = slots[int(instrPtr.b)]
      if isNumber(a) and isNumber(b):
        let ia = toInt32Value(a)
        let ib = toInt32Value(b)
        let sh = uint32(ib) and 31'u32
        let computed = case instrPtr.op
          of opBitAnd: int32Value(ia and ib)
          of opBitOr: int32Value(ia or ib)
          of opBitXor: int32Value(ia xor ib)
          of opShl: int32Value(cast[int32](cast[uint32](ia) shl sh))
          of opShr: int32Value(ashr(ia, int(sh)))
          else: doubleValue(float64(cast[uint32](ia) shr sh))
        recordBinaryArithNumericAt(code, int(instrPtr.site), a, b, computed,
          false)
        if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, computed):
          ctx.status = runError
          break
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        elif instrPtr.op == opBitAnd and isCell(a) and isCell(b) and
            kindOfCell(a) == cellString and kindOfCell(b) == cellString:
          # No extension handled it: bare-frontend `&` on strings
          # concatenates (the legacy surface). Host frontends with
          # an extension hook get JS bitwise-& with coercion from
          # the dispatch above instead.
          if not storeDest(ctx, instrPtr[], stringConcat(ctx.rt, a, b)):
            ctx.status = runError
            break
          inc ctx.pc
        else:
          recordSiteExit(code, int(instrPtr.site), exitBadType)
          ctx.status = runUnhandledOp
          break
    of opIsNumber:
      if uint32(instrPtr.a) >= uint32(slotCount):
        ctx.status = runError
        break
      if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
          instrPtr.site, boolValue(isNumber(slots[int(instrPtr.a)]))):
        ctx.status = runError
        break
      inc ctx.pc
    of opNegNumber:
      if uint32(instrPtr.a) >= uint32(slotCount):
        ctx.status = runError
        break
      let a = slots[int(instrPtr.a)]
      if isNumber(a):
        let computed = if isInt32(a):
          let r = -int64(asInt32(a))
          if r == 0:
            # Negated zero is -0.0 (double), never int32 0: JS
            # Object.is(0, -0) must stay false.
            doubleValue(cast[float64](0x8000000000000000'u64))
          elif r >= int64(low(int32)) and r <= int64(high(int32)):
            int32Value(cast[int32](r))
          else:
            doubleValue(float64(r))
        else:
          doubleValue(-asDouble(a))
        if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, computed):
          ctx.status = runError
          break
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          ctx.status = runUnhandledOp
          break
    of opNot:
      if uint32(instrPtr.a) >= uint32(slotCount):
        ctx.status = runError
        break
      let computed = boolValue(not isTruthyValue(slots[int(instrPtr.a)]))
      if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
          instrPtr.site, computed):
        ctx.status = runError
        break
      inc ctx.pc
    of opTypeof:
      if uint32(instrPtr.a) >= uint32(slotCount):
        ctx.status = runError
        break
      let computed = typeofStringValue(ctx.rt, slots[int(instrPtr.a)])
      if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
          instrPtr.site, computed):
        ctx.status = runError
        break
      inc ctx.pc
    of opCustom:
      # Frontend-defined operation by identifier. Registered
      # kinds are core-implemented pure loads; anything else
      # falls through to the extension hook below (the else
      # branch re-dispatches there via dispatchExtension).
      let (found, kind) = findCustomOp(ctx.rt, instrPtr.key)
      if found and kind == ckEntryThis:
        if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, ctx.thisValue):
          ctx.status = runError
          break
        inc ctx.pc
      elif found and kind == ckEntryCallee:
        # `new.target`: the activation callee only when invoked
        # via `new`, else undefined.
        if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site,
            if ctx.isNewTarget: ctx.callee else: undefinedValue()):
          ctx.status = runError
          break
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], false)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          ctx.status = runUnhandledOp
          break
    of opBitNot:
      if uint32(instrPtr.a) >= uint32(slotCount):
        ctx.status = runError
        break
      let a = slots[int(instrPtr.a)]
      if isNumber(a):
        let computed = int32Value(not toInt32Value(a))
        if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, computed):
          ctx.status = runError
          break
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          recordSiteExit(code, int(instrPtr.site), exitBadType)
          ctx.status = runUnhandledOp
          break
    of opEq, opNe, opLt, opLe, opGt, opGe:
      if uint32(max(instrPtr.a, instrPtr.b)) >= uint32(slotCount):
        ctx.status = runError
        break
      let a = slots[int(instrPtr.a)]
      let b = slots[int(instrPtr.b)]
      # Record every compare's operand types (not just numeric):
      # the optimizing tier's specialization gate needs the
      # string/object observations to avoid guard churn at
      # string-compare sites.
      if isNumber(a) and isNumber(b):
        recordCompareNumericAt(code, int(instrPtr.site), a, b)
      else:
        recordCompareAt(code, int(instrPtr.site), a, b)
      var handled = true
      var cmpResult = false
      if instrPtr.op == opEq or instrPtr.op == opNe:
        if isNumber(a) and isNumber(b):
          let eq = asNumber(a) == asNumber(b)
          cmpResult = if instrPtr.op == opEq: eq else: not eq
        elif isCell(a) and isCell(b) and kindOfCell(a) == cellString and
            kindOfCell(b) == cellString:
          # Extension hook decides first (JS strict/loose semantics
          # live there); the fallback below compares by content.
          handled = false
        elif isCell(a) and isCell(b) and kindOfCell(a) == cellObject and
            kindOfCell(b) == cellObject:
          # Plain-object pairs consult the extension hook first (guests
          # may equate distinct payload objects by value); the bits
          # fallback below keeps bare-frontend semantics.
          handled = false
        else:
          let eq = valueEquals(a, b)
          cmpResult = if instrPtr.op == opEq: eq else: not eq
      elif isNumber(a) and isNumber(b):
        let fa = asNumber(a)
        let fb = asNumber(b)
        case instrPtr.op
        of opLt: cmpResult = fa < fb
        of opLe: cmpResult = fa <= fb
        of opGt: cmpResult = fa > fb
        else: cmpResult = fa >= fb
      else:
        handled = false
      if handled:
        if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
            instrPtr.site, boolValue(cmpResult)):
          ctx.status = runError
          break
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        elif (instrPtr.op == opEq or instrPtr.op == opNe) and
            isCell(a) and isCell(b):
          # No extension handled it: bare-frontend equality (string
          # content for string pairs, bits otherwise).
          let eq = if kindOfCell(a) == cellString and
              kindOfCell(b) == cellString:
            stringEquals(a, b)
          else:
            valueEquals(a, b)
          if not storeSlotFast(slots, slotCount, code, instrPtr.dst,
              instrPtr.site, boolValue(if instrPtr.op == opEq: eq else: not eq)):
            ctx.status = runError
            break
          inc ctx.pc
        else:
          recordSiteExit(code, int(instrPtr.site), exitBadType)
          ctx.status = runUnhandledOp
          break
    of opJumpIfLtImm, opJumpIfLeImm, opJumpIfGtImm, opJumpIfGeImm,
        opJumpIfEqImm, opJumpIfNeImm:
      # Fused compare-and-branch (immediate bound in `imm`, target pc
      # in `dst`). Without `instrFlagDynFallback` the contract is
      # statically numeric: non-numbers record an exit and return
      # runUnhandledOp. With the flag, non-numbers take the dynamic
      # fallback (extension-first compare replication into the
      # scratch slots in `b`/`key`).
      if uint32(instrPtr.a) >= uint32(slotCount):
        ctx.status = runError
        break
      let a = slots[int(instrPtr.a)]
      let immD = cast[float64](uint64(instrPtr.imm))
      if isNumber(a):
        recordCompareNumericAt(code, int(instrPtr.site), a,
          immNumberValue(instrPtr.imm))
        if fusedRelHolds(fusedJumpRelation(instrPtr.op), asNumber(a), immD):
          ctx.pc = instrPtr.dst
        else:
          inc ctx.pc
      else:
        recordCompareAt(code, int(instrPtr.site), a, doubleValue(immD))
        if (instrPtr.flags and instrFlagDynFallback) == 0 or
            uint32(instrPtr.b) >= uint32(slotCount) or
            uint32(instrPtr.key) >= uint32(slotCount):
          if (instrPtr.flags and instrFlagDynFallback) != 0:
            ctx.status = runError
          else:
            recordSiteExit(code, int(instrPtr.site), exitBadType)
            ctx.status = runUnhandledOp
          break
        let fb = fusedDynamicFallback(ctx, instrPtr[], a,
          immNumberValue(instrPtr.imm), instrPtr.b, int32(instrPtr.key))
        refreshLoopLocals()
        if fb.code == 1:
          if fb.taken:
            ctx.pc = instrPtr.dst
          else:
            inc ctx.pc
        elif fb.code == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          recordSiteExit(code, int(instrPtr.site), exitBadType)
          ctx.status = runUnhandledOp
          break
    of opJumpIfLt, opJumpIfLe, opJumpIfGt, opJumpIfGe, opJumpIfEq,
        opJumpIfNe:
      if uint32(max(instrPtr.a, instrPtr.b)) >= uint32(slotCount):
        ctx.status = runError
        break
      let a = slots[int(instrPtr.a)]
      let b = slots[int(instrPtr.b)]
      if isNumber(a) and isNumber(b):
        recordCompareNumericAt(code, int(instrPtr.site), a, b)
        if fusedRelHolds(fusedJumpRelation(instrPtr.op),
            asNumber(a), asNumber(b)):
          ctx.pc = instrPtr.dst
        else:
          inc ctx.pc
      else:
        recordCompareAt(code, int(instrPtr.site), a, b)
        if (instrPtr.flags and instrFlagDynFallback) == 0 or
            instrPtr.imm < 0 or instrPtr.imm >= int64(slotCount):
          if (instrPtr.flags and instrFlagDynFallback) != 0:
            ctx.status = runError
          else:
            recordSiteExit(code, int(instrPtr.site), exitBadType)
            ctx.status = runUnhandledOp
          break
        let fb = fusedDynamicFallback(ctx, instrPtr[], a, b,
          int32(instrPtr.imm), -1)
        refreshLoopLocals()
        if fb.code == 1:
          if fb.taken:
            ctx.pc = instrPtr.dst
          else:
            inc ctx.pc
        elif fb.code == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          recordSiteExit(code, int(instrPtr.site), exitBadType)
          ctx.status = runUnhandledOp
          break
    of opJump:
      ctx.pc = int32(instrPtr.imm)
    of opJumpIfFalse:
      if uint32(instrPtr.a) >= uint32(slotCount):
        ctx.status = runError
        break
      if isTruthyValue(slots[int(instrPtr.a)]):
        inc ctx.pc
      else:
        ctx.pc = int32(instrPtr.imm)
    of opJumpIfTrue:
      if uint32(instrPtr.a) >= uint32(slotCount):
        ctx.status = runError
        break
      if isTruthyValue(slots[int(instrPtr.a)]):
        ctx.pc = int32(instrPtr.imm)
      else:
        inc ctx.pc
    of opReturn:
      ctx.result = if uint32(instrPtr.a) < uint32(slotCount): slots[int(instrPtr.a)] else: emptyValue()
      ctx.status = runReturn
      inc ctx.pc
    of opThrow:
      if uint32(instrPtr.a) >= uint32(slotCount):
        ctx.status = runError
        break
      discard raiseThrown(ctx, slots[int(instrPtr.a)])
    of opLoopHint:
      let amount = if instrPtr.imm > 0: int32(instrPtr.imm) else: 1'i32
      let due = chargeTier(ctx, amount)
      inc ctx.pc
      if due:
        if tierUpAtBoundary(ctx):
          break
    of opHalt:
      ctx.result = emptyValue()
      ctx.status = runDone
      inc ctx.pc
    of opCall:
      if not slotOk(ctx, instrPtr.a) or instrPtr.imm < 0:
        ctx.status = runError
        break
      let callee = slotValue(ctx, instrPtr.a)
      if isCell(callee) and kindOfCell(callee) == cellFunction:
        # Host-function cell (native addon export): invoke its C
        # entry directly; JIT tiers fall back here for such callees.
        let fc = functionCell(callee)
        if fc.hostFn != nil:
          let hargc = int(instrPtr.imm)
          var hargs: ptr UncheckedArray[Value] = nil
          if hargc > 0:
            if not slotOk(ctx, instrPtr.b) or
                int(instrPtr.b) + hargc > ctx.frame.count:
              ctx.status = runError
              break
            hargs = cast[ptr UncheckedArray[Value]](
              addr ctx.frame.slots[int(instrPtr.b)])
          var hout = emptyValue()
          let hok = cast[HostFunctionProc](fc.hostFn)(fc.hostCtx, ctx.rt,
            callThisValue(ctx, instrPtr[]), hargs, int32(hargc), addr hout)
          if hok == hostCallThrow:
            if raiseThrown(ctx, hout):
              continue
            break
          if hok == hostCallUnhandled:
            recordSiteExit(code, int(instrPtr.site), exitOther)
            ctx.status = runError
            break
          recordCallAt(code, int(instrPtr.site), callTargetId(ctx.rt, callee))
          if not storeDest(ctx, instrPtr[], hout):
            ctx.status = runError
            break
          inc ctx.pc
          if chargeTier(ctx, 15):
            if tierUpAtBoundary(ctx):
              break
          continue
      var cb = callIcLookup(code, int(instrPtr.site), callee)
      if cb == nil:
        cb = codeBlockOfFunction(ctx.rt, callee)
        if cb != nil:
          discard learnCallIc(code, int(instrPtr.site), callee, cb)
      if cb != nil and isAsyncCode(cb):
        # Async callee: interpreter only. Mint its promise up front;
        # the child runs its first segment inline and either settles
        # here (parent-loop handling), suspends and detaches, or is
        # resumed later by the host. The caller always receives the
        # promise value, never a synchronous throw.
        if ctx.hooks.asyncMint == nil:
          ctx.status = runError
          break
        var promise = emptyValue()
        if ctx.hooks.asyncMint(ctx.hookCtx, ctx.rt, addr promise) == 0 or
            isEmpty(promise):
          ctx.status = runError
          break
        if startNestedCallWithCode(ctx, instrPtr[], callee, cb):
          ctx.child.asyncPromise = promise
          inc ctx.pc
        else:
          ctx.status = runError
          break
        continue
      if cb != nil and ctx.hooks.jitEnsureCompiled != nil:
        discard ctx.hooks.jitEnsureCompiled(ctx.hooks.jitThread, ctx.rt, cb)
      if cb != nil and cb.jitCode != nil and ctx.hooks.jitCall != nil:
        let argc = int(instrPtr.imm)
        var args: ptr UncheckedArray[Value] = nil
        if argc > 0:
          if not slotOk(ctx, instrPtr.b) or
              int(instrPtr.b) + argc > ctx.frame.count:
            ctx.status = runError
            break
          args = cast[ptr UncheckedArray[Value]](
            addr ctx.frame.slots[int(instrPtr.b)])
        var outValue = emptyValue()
        let callStatus = ctx.hooks.jitCall(ctx.hooks.jitThread, ctx.rt, cb,
          callee, callThisValue(ctx, instrPtr[]), args, int32(argc),
          addr outValue)
        if callStatus == runReturn:
          if not slotOk(ctx, instrPtr.dst):
            ctx.status = runError
            break
          ctx.frame.slots[int(instrPtr.dst)] = outValue
          recordSiteValue(code, int(instrPtr.site), outValue)
          recordCallAt(code, int(instrPtr.site), callTargetId(ctx.rt, callee))
          inc ctx.pc
          if chargeTier(ctx, 15):
            if tierUpAtBoundary(ctx):
              break
          continue
        elif callStatus == runUncaughtThrow:
          if raiseThrown(ctx, outValue):
            continue
          break
        elif callStatus != runRunning:
          ctx.status = callStatus
          break
      if cb != nil and startNestedCallWithCode(ctx, instrPtr[], callee, cb):
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          recordSiteExit(code, int(instrPtr.site), exitBadType)
          ctx.status = runUnhandledOp
          break
    of opCallHost:
      if ctx.hooks.callHost == nil or not slotOk(ctx, instrPtr.a) or instrPtr.imm < 0:
        ctx.status = runError
        break
      let argc = int32(instrPtr.imm)
      let callee = slotValue(ctx, instrPtr.a)
      var outValue = emptyValue()
      var args: ptr UncheckedArray[Value] = nil
      if argc > 0:
        if not slotOk(ctx, instrPtr.b) or int(instrPtr.b) + int(argc) > ctx.frame.count:
          ctx.status = runError
          break
        args = cast[ptr UncheckedArray[Value]](addr ctx.frame.slots[int(instrPtr.b)])
      let ok = ctx.hooks.callHost(ctx.hookCtx, ctx.rt, callee, args, argc, addr outValue)
      if ok == hostCallThrow:
        if raiseThrown(ctx, outValue):
          continue
        break
      if ok == hostCallUnhandled:
        recordSiteExit(code, int(instrPtr.site), exitOther)
        ctx.status = runError
        break
      recordCallAt(code, int(instrPtr.site), callTargetId(ctx.rt, callee))
      if not storeDest(ctx, instrPtr[], outValue):
        ctx.status = runError
        break
      inc ctx.pc
      if chargeTier(ctx, 15):
        if tierUpAtBoundary(ctx):
          break
    of opGetLength:
      if not slotOk(ctx, instrPtr.a):
        ctx.status = runError
        break
      let base = slotValue(ctx, instrPtr.a)
      if isCell(base) and kindOfCell(base) == cellString:
        if not storeDest(ctx, instrPtr[], int32Value(cast[int32](stringLength(base)))):
          ctx.status = runError
          break
        inc ctx.pc
      elif isCell(base) and kindOfCell(base) == cellArray:
        if not storeDest(ctx, instrPtr[], int32Value(cast[int32](arrayLength(base)))):
          ctx.status = runError
          break
        inc ctx.pc
      elif isCell(base) and kindOfCell(base) == cellUint8Array:
        if not storeDest(ctx, instrPtr[], int32Value(cast[int32](bytesLength(base)))):
          ctx.status = runError
          break
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          ctx.status = runUnhandledOp
          break
    of opGetIndex:
      if not slotOk(ctx, instrPtr.a) or not slotOk(ctx, instrPtr.b):
        ctx.status = runError
        break
      let base = slotValue(ctx, instrPtr.a)
      let index = slotValue(ctx, instrPtr.b)
      let (idx32, idxOk) = asIndex(index)
      var handled = true
      var computed = undefinedValue()
      if isCell(base) and kindOfCell(base) == cellArray and idxOk:
        let idx = int(idx32)
        let found = idx >= 0 and idx < arrayLength(base) and
          not isEmpty(arrayGet(base, idx))
        recordArrayAccessAt(code, int(instrPtr.site), base, idx, found)
        if found:
          computed = arrayGet(base, idx)
        else:
          # Hole / out-of-bounds reads consult the extension first:
          # it may supply a virtual element (e.g. an accessor
          # defined at a hole index). Declined means the core
          # fallback below (undefined).
          let extRes = dispatchExtension(ctx, instrPtr[], true)
          refreshLoopLocals()
          if extRes == 1:
            inc ctx.pc
            continue
          elif extRes == 2:
            if ctx.status == runRunning:
              continue
            break
      elif isCell(base) and kindOfCell(base) == cellString and idxOk:
        let idx = int(idx32)
        recordArrayAccessAt(code, int(instrPtr.site), base, idx,
          idx >= 0 and idx < stringLength(base))
        if idx >= 0 and idx < stringLength(base):
          let flat = flattenString(ctx.rt, base)
          computed = singleCharString(ctx.rt, stringUnitAt(flat, idx))
      else:
        handled = false
      if handled:
        if not storeDest(ctx, instrPtr[], computed):
          ctx.status = runError
          break
        inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          ctx.status = runUnhandledOp
          break
    of opSetIndex:
      if not slotOk(ctx, instrPtr.a) or not slotOk(ctx, instrPtr.b) or not slotOk(ctx, instrPtr.dst):
        ctx.status = runError
        break
      let base = slotValue(ctx, instrPtr.a)
      let index = slotValue(ctx, instrPtr.b)
      let value = slotValue(ctx, instrPtr.dst)
      let (idx32, idxOk) = asIndex(index)
      if isCell(base) and kindOfCell(base) == cellArray and idxOk:
        let idx = int(idx32)
        let found = idx >= 0 and idx < arrayLength(base)
        recordArrayAccessAt(code, int(instrPtr.site), base, idx, found)
        if found and not isEmpty(arrayGet(base, idx)):
          arraySet(base, idx, value)
          inc ctx.pc
        elif found:
          # Hole slot: the extension may intercept the write (e.g.
          # an accessor setter defined at this index); declined
          # means the plain core store.
          let extRes = dispatchExtension(ctx, instrPtr[], false)
          refreshLoopLocals()
          if extRes == 1:
            inc ctx.pc
          elif extRes == 2:
            if ctx.status == runRunning:
              continue
            break
          else:
            arraySet(base, idx, value)
            inc ctx.pc
        else:
          let extRes = dispatchExtension(ctx, instrPtr[], false)
          refreshLoopLocals()
          if extRes == 1:
            inc ctx.pc
          elif extRes == 2:
            if ctx.status == runRunning:
              continue
            break
          else:
            ctx.status = runUnhandledOp
            break
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], false)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          ctx.status = runUnhandledOp
          break
    of opGetProperty:
      if not slotOk(ctx, instrPtr.a):
        ctx.status = runError
        break
      let base = slotValue(ctx, instrPtr.a)
      if isCell(base) and kindOfCell(base) == cellObject:
        let siteFb = feedbackAt(code, int(instrPtr.site))
        let shapeId = objectShapeId(base)
        var completed = false
        if shapeId != 0 and siteFb.propIcShape == shapeId:
          let icOffset = int(siteFb.propIcOffset)
          if icOffset >= 0 and icOffset < objectSlotCount(base) and
              not shapeSlotIsAccessor(ctx.rt, shapeId, icOffset) and
              not isAccessorValue(objectGet(base, icOffset)):
            inc siteFb.propIcHits
            recordPropertyHitAt(code, int(instrPtr.site), shapeId, icOffset)
            if not storeDest(ctx, instrPtr[], objectGet(base, icOffset)):
              ctx.status = runError
              break
            completed = true
          else:
            inc siteFb.propIcMisses
        else:
          inc siteFb.propIcMisses
        if not completed:
          let foundOwn = objectLookupOwn(ctx.rt, base, instrPtr.key)
          if foundOwn.found and isAccessorValue(foundOwn.value):
            # Accessor read: invoke the getter with the receiver as
            # `this` (never the holder object). The IC is not learned
            # for accessor slots: fast paths must stay data-only.
            let getter = accessorGet(foundOwn.value)
            if isUndefined(getter) or isEmpty(getter):
              if not storeDest(ctx, instrPtr[], undefinedValue()):
                ctx.status = runError
                break
            else:
              var outV = emptyValue()
              let (done, threw) = invokeCallableValue(ctx, getter, nil, 0,
                base, outV)
              if threw:
                if raiseThrown(ctx, outV):
                  continue
                break
              if not done:
                ctx.status = runError
                break
              if not storeDest(ctx, instrPtr[], outV):
                ctx.status = runError
                break
          elif foundOwn.found:
            let offset = objectOffsetOfKey(ctx.rt, base, instrPtr.key)
            if not shapeSlotIsAccessor(ctx.rt, shapeId, offset):
              siteFb.propIcShape = shapeId
              siteFb.propIcOffset = int32(offset)
            recordPropertyHitAt(code, int(instrPtr.site), shapeId, offset)
            if not storeDest(ctx, instrPtr[], foundOwn.value):
              ctx.status = runError
              break
          else:
            let inherited = objectLookup(ctx.rt, base, instrPtr.key)
            if inherited.found and isAccessorValue(inherited.value):
              let getter = accessorGet(inherited.value)
              recordPropertyHitAt(code, int(instrPtr.site), shapeId, -1)
              if isUndefined(getter) or isEmpty(getter):
                if not storeDest(ctx, instrPtr[], undefinedValue()):
                  ctx.status = runError
                  break
              else:
                var outV = emptyValue()
                let (done, threw) = invokeCallableValue(ctx, getter, nil, 0,
                  base, outV)
                if threw:
                  if raiseThrown(ctx, outV):
                    continue
                  break
                if not done:
                  ctx.status = runError
                  break
                if not storeDest(ctx, instrPtr[], outV):
                  ctx.status = runError
                  break
            elif inherited.found:
              recordPropertyHitAt(code, int(instrPtr.site), shapeId, -1)
              if not storeDest(ctx, instrPtr[], inherited.value):
                ctx.status = runError
                break
            else:
              recordPropertyMissAt(code, int(instrPtr.site), shapeId)
              if not storeDest(ctx, instrPtr[], undefinedValue()):
                ctx.status = runError
                break
          completed = true
        if completed:
          inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], true)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          ctx.status = runUnhandledOp
          break
    of opDefineAccessor:
      # a.key := accessor{get: b, set: dst}; baked key when flag 0 is
      # set, else the key value lives in slot `imm`. An undefined
      # getter/setter slot means "absent side": redefinition keeps
      # the previous side, a fresh key leaves it undefined.
      if not slotOk(ctx, instrPtr.a) or not slotOk(ctx, instrPtr.b) or
          not slotOk(ctx, instrPtr.dst):
        ctx.status = runError
        break
      let base = slotValue(ctx, instrPtr.a)
      if not (isCell(base) and kindOfCell(base) == cellObject):
        ctx.status = runError
        break
      var key = instrPtr.key
      if (instrPtr.flags and instrFlagHasKey) == 0:
        if not slotOk(ctx, int32(instrPtr.imm)):
          ctx.status = runError
          break
        key = internKeyFromValue(ctx.rt, slotValue(ctx, int32(instrPtr.imm)))
        if uint32(key) == 0:
          ctx.status = runError
          break
      var getter = slotValue(ctx, instrPtr.b)
      var setter = slotValue(ctx, instrPtr.dst)
      let existing = objectOwnAccessor(ctx.rt, base, key)
      if existing.found and existing.isAccessor:
        if isUndefined(getter) or isEmpty(getter):
          getter = existing.get
        if isUndefined(setter) or isEmpty(setter):
          setter = existing.set
      discard objectDefineAccessor(ctx.rt, base, key, getter, setter)
      inc ctx.pc
    of opSetProperty:
      if not slotOk(ctx, instrPtr.a) or not slotOk(ctx, instrPtr.dst):
        ctx.status = runError
        break
      let base = slotValue(ctx, instrPtr.a)
      if isCell(base) and kindOfCell(base) == cellObject:
        let acc = objectLookupAccessor(ctx.rt, base, instrPtr.key)
        if acc.found and acc.isAccessor:
          # Accessor write: invoke the setter with the receiver as
          # `this`; a missing setter silently drops the write
          # (sloppy-mode guest semantics live in the frontend).
          if isUndefined(acc.set) or isEmpty(acc.set):
            inc ctx.pc
          else:
            var argArr: array[1, Value]
            argArr[0] = slotValue(ctx, instrPtr.dst)
            var outV = emptyValue()
            let (done, threw) = invokeCallableValue(ctx, acc.set,
              cast[ptr UncheckedArray[Value]](addr argArr), 1, base, outV)
            if threw:
              if raiseThrown(ctx, outV):
                continue
              break
            if not done:
              ctx.status = runError
              break
            recordPropertyHitAt(code, int(instrPtr.site),
              objectShapeId(base),
              objectOffsetOfKey(ctx.rt, base, instrPtr.key))
            inc ctx.pc
        else:
          let lk = objectLookupSlotKind(ctx.rt, base, instrPtr.key)
          if lk.found and (lk.kind and 1'u8) == 0 and
              (lk.kind and 4'u8) != 0:
            # Non-writable data slot: the write is dropped (sloppy
            # guest semantics; strict frontends check beforehand).
            inc ctx.pc
          else:
            discard objectAddProperty(ctx.rt, base, instrPtr.key, slotValue(ctx, instrPtr.dst))
            recordPropertyHitAt(code, int(instrPtr.site), objectShapeId(base),
              objectOffsetOfKey(ctx.rt, base, instrPtr.key))
            inc ctx.pc
      else:
        let extRes = dispatchExtension(ctx, instrPtr[], false)
        refreshLoopLocals()
        if extRes == 1:
          inc ctx.pc
        elif extRes == 2:
          if ctx.status == runRunning:
            continue
          break
        else:
          ctx.status = runUnhandledOp
          break
    else:
      let extRes = dispatchExtension(ctx, instrPtr[], true)
      refreshLoopLocals()
      if extRes == 1:
        inc ctx.pc
      elif extRes == 2:
        if ctx.status == runRunning:
          continue
        break
      else:
        ctx.status = runUnhandledOp
        break

  result = ctx.status

proc runInterpreter*(ctx: ExecContext, maxSteps: int = 1000000): int32 =
  ## `runInterpreterInner` plus current-context tracking for host
  ## reentrancy (`currentExecContext` / `callFunctionValue`) and the
  ## nesting-depth guard (`maxInterpreterDepth`). Nested runs (child
  ## contexts and host callbacks) save/restore the outer context, so
  ## hooks always observe their own caller.
  if ctx == nil:
    return runError
  if interpreterDepthThread >= maxInterpreterDepth:
    # Refuse to nest further: unwind as a catchable throw carrying
    # the overflow message (script handlers see the string; hosts
    # without handlers observe `runUncaughtThrow`).
    ctx.result = if ctx.rt != nil:
      newStringValueZ(ctx.rt, "call stack overflow")
    else:
      emptyValue()
    ctx.status = runUncaughtThrow
    return runUncaughtThrow
  inc interpreterDepthThread
  # Record the shallowest interpreter stack address seen on this
  # runtime (root entries are shallower than nested activations):
  # compiled-entry stack guards compare against stackLimit derived
  # from it (R2: hot recursion tiers to native calls that never
  # re-enter the interpreter, so the depth guard above never trips
  # and the OS stack overflows instead). The probe's address sits
  # just below the live SP; the budget leaves headroom for the
  # interpreter guard's own unwinding.
  if ctx.rt != nil:
    var spProbe = 0
    let sp = cast[uint64](addr(spProbe))
    if sp > ctx.rt.stackBase:
      ctx.rt.stackBase = sp
      when defined(windows):
        const stackBudget = 512_000'u64
      else:
        const stackBudget = 6_000_000'u64
      ctx.rt.stackLimit =
        if sp > stackBudget: sp - stackBudget else: 1'u64
  let prev = currentCtxThread
  currentCtxThread = ctx
  try:
    result = runInterpreterInner(ctx, maxSteps)
  finally:
    currentCtxThread = prev
    dec interpreterDepthThread

proc callFunctionValue*(parent: ExecContext, fn: Value,
    args: openArray[Value], thisValue: Value = emptyValue(),
    maxSteps: int = 1000000,
    isNewTarget: bool = false): tuple[result: Value, status: int32] =
  ## Invoke a function value reentrantly from a host hook running on
  ## `parent` (the context `currentExecContext` reports there).
  ##
  ## The child context copies the parent's hooks and hookCtx (same
  ## setup as `startNestedCallWithCode`), is linked as `parent.child`
  ## for the duration (GC rooting + teardown), receives
  ## `min(argc, paramCount)` argument slots, and runs to a status
  ## boundary. Language-agnostic: any frontend compiled to function
  ## cells can be called this way from any host proc.
  ##
  ## Returns `runReturn`/`runDone` with the result value, or
  ## `runUncaughtThrow` with the thrown value in `result` (the host
  ## should convert that to its throw channel so the caller's own
  ## handlers see it). Other statuses (`runError`, step exhaustion)
  ## also return in `status`. `maxSteps <= 0` means 100M steps.
  if parent == nil or parent.rt == nil:
    return (emptyValue(), runError)
  if isCell(fn) and kindOfCell(fn) == cellFunction:
    # Host-function cells have no code block: invoke their C entry
    # directly (mirrors the interpreter `opCall` host branch), so
    # host reentrancy (`f.call(...)` on builtin methods, callback
    # trampolines) works for native callees too.
    let fc = functionCell(fn)
    if fc.hostFn != nil:
      var hout = emptyValue()
      let hok = cast[HostFunctionProc](fc.hostFn)(fc.hostCtx, parent.rt,
        thisValue,
        if args.len > 0:
          cast[ptr UncheckedArray[Value]](unsafeAddr args[0])
        else:
          cast[ptr UncheckedArray[Value]](nil),
        int32(args.len), addr hout)
      if hok == hostCallThrow:
        return (hout, runUncaughtThrow)
      if hok == hostCallUnhandled:
        return (emptyValue(), runError)
      return (hout, runReturn)
  let cb = codeBlockOfFunction(parent.rt, fn)
  if cb == nil or not codeBlockValid(cb) or cb.unlinked == nil:
    return (emptyValue(), runError)
  let frameSize = int(cb.unlinked.frameSize)
  let paramCount = int(cb.unlinked.paramCount)
  if paramCount > frameSize:
    return (emptyValue(), runError)
  let budget = if maxSteps > 0: maxSteps else: 100_000_000
  let argc = args.len
  let allocSize = callFrameAllocSize(int32(frameSize), int32(paramCount),
    int32(argc))
  let frame = allocFrame(parent.rt, allocSize)
  fillCallArgs(frame, int32(frameSize), int32(paramCount),
    if argc > 0:
      cast[ptr UncheckedArray[Value]](unsafeAddr args[0])
    else:
      cast[ptr UncheckedArray[Value]](nil),
    int32(argc))
  let child = newExecContext(parent.rt, cb, frame, 0, fn, thisValue,
    int32(argc), -1, isNewTarget)
  child.hooks = parent.hooks
  child.hookCtx = parent.hookCtx
  let isAsync = isAsyncCode(cb)
  if isAsync:
    if parent.hooks.asyncMint == nil:
      freeFrame(parent.rt, frame)
      destroyExecContext(child)
      return (emptyValue(), runError)
    var promise = emptyValue()
    if parent.hooks.asyncMint(parent.hookCtx, parent.rt,
        addr promise) == 0 or isEmpty(promise):
      freeFrame(parent.rt, frame)
      destroyExecContext(child)
      return (emptyValue(), runError)
    child.asyncPromise = promise
  let prevChild = parent.child
  parent.child = child
  var status = runInterpreter(child, budget)
  while status == runTierCheck:
    status = runInterpreter(child, budget)
  parent.child = prevChild
  if isAsync:
    let promise = child.asyncPromise
    if status == runSuspended:
      # Detach: the host owns the tree now (registered through the
      # hook); frame and contexts stay allocated for resumption.
      notifySuspended(child)
      return (promise, runSuspended)
    if status == runReturn or status == runDone:
      settleAsync(child, false, child.result)
    elif status == runUncaughtThrow:
      settleAsync(child, true, child.result)
    let childFrame = child.frame
    destroyExecContextTree(child)
    if childFrame != nil:
      freeFrame(parent.rt, childFrame)
    # Host callers always receive the promise for async callees,
    # never a synchronous throw.
    return (promise, runReturn)
  let res = child.result
  let childFrame = child.frame
  destroyExecContextTree(child)
  if childFrame != nil:
    freeFrame(parent.rt, childFrame)
  (res, status)

proc invokeCallableValue*(ctx: ExecContext, fn: Value,
    args: ptr UncheckedArray[Value], argc: int32, thisValue: Value,
    outValue: var Value): tuple[completed: bool, threw: bool] =
  ## Invoke a callable value (script function cell or host-function
  ## cell) reentrantly on `ctx`, for accessor get/set across tiers.
  ## `completed` (with `outValue` set) on normal return (an async
  ## callee yields its promise), `threw` (with the thrown value in
  ## `outValue`) on an uncaught throw, and neither for non-callables,
  ## host-declined calls, and infrastructure failures.
  if ctx == nil or ctx.rt == nil or not isCell(fn) or
      kindOfCell(fn) != cellFunction:
    return (false, false)
  let fc = functionCell(fn)
  if fc.hostFn != nil:
    var hout = emptyValue()
    let hok = cast[HostFunctionProc](fc.hostFn)(fc.hostCtx, ctx.rt,
      thisValue, args, argc, addr hout)
    if hok == hostCallThrow:
      outValue = hout
      return (false, true)
    if hok == hostCallUnhandled:
      return (false, false)
    outValue = hout
    return (true, false)
  var noArgs: array[0, Value]
  let (res, status) =
    if argc > 0:
      callFunctionValue(ctx, fn, toOpenArray(args, 0, int(argc) - 1),
        thisValue)
    else:
      callFunctionValue(ctx, fn, noArgs, thisValue)
  if isRunOkOrSuspended(status):
    outValue = res
    (true, false)
  elif status == runUncaughtThrow:
    outValue = res
    (false, true)
  else:
    (false, false)
