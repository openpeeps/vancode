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
    outResult: ptr Value): cint =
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
  let allocSize = max(frameSize, int(argc))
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
  if args != nil and argc > 0:
    for i in 0 ..< min(int(argc), allocSize):
      frame.slots[i] = args[i]
  # Missing parameters read as `undefined`, not the empty sentinel
  # the frame was zero-filled with (see vm.startNestedCallWithCode).
  for i in int(argc) ..< paramCount:
    frame.slots[i] = undefinedValue()
  linkFrame(exec.rt, frame)
  var entryArgs = JitEntryArgs(
    exec: cast[pointer](exec),
    cb: cb,
    frame: frame,
    pc: 0,
    callee: callee,
    thisValue: thisValue,
    outResult: outResult,
    frameLinked: true,
    argc: argc)
  let entry = cast[JitEntryProc](jitCode.codeBuf.mem)
  result = entry(addr entryArgs)
  unlinkFrame(exec.rt, frame)

