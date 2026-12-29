# Baseline -> optimizing tier transition and loop OSR entry.

import ../../../abi/value
import ../../../abi/instr
import ../../heap
import ../../code
import ../../feedback
import ../../vm
import ../layout
import ../entry
import ../state
import ./policy

proc jitOptTierCheckHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    pc: int32, argsPtr: pointer): cint {.cdecl.} =
  ## Called from Baseline loop hints once the optimizing-tier counter is
  ## due. Compiles the block if needed, then attempts OSR entry at `pc`.
  ## Returns 0 when Baseline should continue, or a status to propagate.
  if execPtr == nil or cb == nil or frame == nil or argsPtr == nil:
    return 0
  if refreshOptimizingPolicy(cb):
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt invalidate cb=" & $cb.id & " feedback=" &
        $cb.feedbackVersion)
  if cb.tier.optDisabled:
    if advanceOptBackoff(cb):
      when defined(features.vancode.jitLog):
        stderr.writeLine("opt reenable cb=" & $cb.id)
    else:
      return 0
  if cb.tier.counter < 0:
    return 0
  cb.tier.counter = -thresholdForOptimizing
  when defined(features.vancode.jitLog):
    stderr.writeLine("opt tier check cb=" & $cb.id & " pc=" & $pc)
  let exec = cast[JitExec](execPtr)
  if activeOptimizingCode(cb) == nil:
    let ok = installOptimizing(exec, cb)
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt compile cb=" & $cb.id & " ok=" & $ok)
    if not ok:
      return 0
  let opt = activeOptimizingCode(cb)
  if opt == nil or pc < 0 or pc >= opt.pcCount or opt.pcTable == nil or
      opt.pcTable[int(pc)] == nil:
    return 0
  let args = cast[ptr JitEntryArgs](argsPtr)
  var entryArgs = JitEntryArgs(
    exec: execPtr,
    cb: cb,
    frame: frame,
    pc: pc,
    callee: args.callee,
    isNew: args.isNew,
    thisValue: args.thisValue,
    outResult: args.outResult,
    frameLinked: true,
    argc: args.argc)
  let entry = cast[JitEntryProc](opt.codeBuf.mem)
  let status = entry(addr entryArgs)
  when defined(features.vancode.jitLog):
    stderr.writeLine("opt osr entry cb=" & $cb.id & " pc=" & $pc &
      " status=" & $status)
  if status == runRunning:
    return 0
  status
