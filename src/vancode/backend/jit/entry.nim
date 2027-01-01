## Compiled-target invocation shared by Baseline/optimizing helpers.
## No Nim managed types.

import ../../abi/value
import ../heap
import ../code
import ../vm
import ./layout

when defined(windows):
  proc alloca(size: csize_t): pointer {.importc: "_alloca",
    header: "<malloc.h>".}
else:
  proc alloca(size: csize_t): pointer {.importc: "alloca",
    header: "<alloca.h>".}

proc activeOptimizingCode*(cb: CodeBlock): JitCode =
  ## Return the optimizing code only when it is enabled and matches the
  ## feedback version it was compiled from.
  if cb == nil or cb.optCode == nil or cb.tier.optDisabled:
    return nil
  if cb.feedbackVersion != cb.tier.optFeedbackVersion:
    return nil
  cast[JitCode](cb.optCode)

## Invoke compiled code for `cb` (optimizing code when active and version-current, else Baseline) on a stack-allocated frame; returns the run status.
proc invokeCompiled*(exec: JitExec, cb: CodeBlock, callee: Value,
    thisValue: Value, args: ptr UncheckedArray[Value], argc: int32,
    outResult: ptr Value, isNew: bool = false): cint =
  when defined(features.vancode.jitLog):
    discard
  if exec == nil or exec.rt == nil or cb == nil or cb.unlinked == nil or
      cb.jitCode == nil:
    return runError
  let opt = activeOptimizingCode(cb)
  let jitCode = if opt != nil: opt else: cast[JitCode](cb.jitCode)
  let frameSize = int(cb.unlinked.frameSize)
  let paramCount = int(cb.unlinked.paramCount)
  if frameSize < 0 or paramCount < 0 or paramCount > frameSize:
    return runError
  # Stack-depth guard: hot recursion reaches compiled entries via
  # helper calls that never re-enter the interpreter, so the
  # interpreter nesting guard cannot trip and the OS stack would
  # overflow first. When the live stack pointer is below the
  # runtime floor recorded by runInterpreter, run the callee
  # interpreted instead: each level then costs an interpreter
  # activation and the depth guard unwinds as a catchable throw.
  var spProbe = 0
  if exec.rt.stackLimit != 0 and
      cast[uint64](addr(spProbe)) < exec.rt.stackLimit:
    if interpreterDepth() > 256:
      # Already deep in interpreted-fallback territory: further
      # declined activations would overflow the OS stack before
      # the interpreter depth guard trips, so throw here instead
      # (same catchable overflow shape as the interpreter guard).
      if outResult != nil:
        outResult[] = newStringValueZ(exec.rt, "call stack overflow")
      return runUncaughtThrow
    let fbAlloc = callFrameAllocSize(int32(frameSize),
      int32(paramCount), argc)
    let fbFrame = allocFrame(exec.rt, fbAlloc)
    fillCallArgs(fbFrame, int32(frameSize), int32(paramCount),
      args, argc)
    let fbCtx = newExecContext(exec.rt, cb, fbFrame, 0, callee,
      thisValue, argc, -1)
    fbCtx.hooks = exec.hooks
    fbCtx.hookCtx = exec.hookCtx
    var fbStatus = runInterpreter(fbCtx, 0x3fffffff)
    while fbStatus == runTierCheck:
      fbStatus = runInterpreter(fbCtx, 0x3fffffff)
    if fbStatus == runSuspended:
      if outResult != nil:
        outResult[] = fbCtx.asyncPromise
      notifySuspended(fbCtx)
      return fbStatus
    if outResult != nil:
      outResult[] = fbCtx.result
    destroyExecContextTree(fbCtx)
    freeFrame(exec.rt, fbFrame)
    return fbStatus
  let allocSize = callFrameAllocSize(int32(frameSize), int32(paramCount),
    argc)
  let bytes = frameObjSize + allocSize * valueSize
  let mem = alloca(csize_t(bytes))
  if mem == nil:
    return runError
  let frame = cast[Frame](mem)
  frame.next = nil
  frame.count = allocSize
  if allocSize > 0:
    frame.slots = cast[ptr UncheckedArray[Value]](
      cast[pointer](cast[int](mem) + frameObjSize))
    for i in 0 ..< allocSize:
      frame.slots[i] = emptyValue()
  else:
    frame.slots = nil
  # Params, missing-param undefined fills, and extras past the
  # canonical frame (see heap.fillCallArgs).
  if allocSize > 0:
    fillCallArgs(frame, int32(frameSize), int32(paramCount), args, argc)
  linkFrame(exec.rt, frame)
  var entryArgs = JitEntryArgs(
    exec: cast[pointer](exec),
    cb: cb,
    frame: frame,
    pc: 0,
    callee: callee,
    isNew: isNew,
    thisValue: thisValue,
    outResult: outResult,
    frameLinked: true,
    argc: argc)
  let entry = cast[JitEntryProc](jitCode.codeBuf.mem)
  result = entry(addr entryArgs)
  unlinkFrame(exec.rt, frame)

proc jitStackDeclineEntry*(argsPtr: pointer): cint {.cdecl.} =
  ## Stack-depth guard slow path (called from compiled prologues
  ## when the live SP is below the runtime floor): run the callee
  ## interpreted instead of entering compiled code, so deep
  ## recursion costs interpreter activations and the interpreter
  ## depth guard unwinds as a catchable throw. Past a capped
  ## interpreted nesting depth, throw immediately (further
  ## declined activations would overflow the OS stack first).
  ## Returns the run status for the epilogue; result lands in
  ## `entryArgs.outResult`.
  if argsPtr == nil:
    return runError
  let entryArgs = cast[ptr JitEntryArgs](argsPtr)
  let exec = cast[JitExec](entryArgs.exec)
  if exec == nil or exec.rt == nil or entryArgs.cb == nil or
      entryArgs.cb.unlinked == nil:
    return runError
  let rt = exec.rt
  if interpreterDepth() > 256:
    if entryArgs.outResult != nil:
      entryArgs.outResult[] =
        newStringValueZ(rt, "call stack overflow")
    return runUncaughtThrow
  let cb = entryArgs.cb
  let frameSize = int(cb.unlinked.frameSize)
  let paramCount = int(cb.unlinked.paramCount)
  let arc = if entryArgs.argc > 0: int(entryArgs.argc) else: paramCount
  let allocSize = callFrameAllocSize(int32(frameSize),
    int32(paramCount), int32(arc))
  let frame = allocFrame(rt, allocSize)
  var argsArr: ptr UncheckedArray[Value] = nil
  if entryArgs.frame != nil and arc > 0:
    argsArr = cast[ptr UncheckedArray[Value]](entryArgs.frame.slots)
  fillCallArgs(frame, int32(frameSize), int32(paramCount),
    argsArr, int32(arc))
  let ictx = newExecContext(rt, cb, frame, 0, entryArgs.callee,
    entryArgs.thisValue, int32(arc), -1)
  ictx.hooks = exec.hooks
  ictx.hookCtx = exec.hookCtx
  var status = runInterpreter(ictx, 0x3fffffff)
  while status == runTierCheck:
    status = runInterpreter(ictx, 0x3fffffff)
  if status == runSuspended:
    if entryArgs.outResult != nil:
      entryArgs.outResult[] = ictx.asyncPromise
    notifySuspended(ictx)
    return status
  if entryArgs.outResult != nil:
    entryArgs.outResult[] = ictx.result
  destroyExecContextTree(ictx)
  freeFrame(rt, frame)
  status

