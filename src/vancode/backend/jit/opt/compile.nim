# Optimizing-tier compilation entry: IR build, code emission, JitCode setup.

import std/strutils
import dynasm/exec
import ../../code
import ../layout
import ../state
import ./ir
import ./emit

proc compileOptimizing*(exec: JitExec, cb: CodeBlock): JitCode =
  ## Compile one code block to the optimizing tier. Returns nil when the
  ## block is outside the supported typed subset or emission fails.
  if cb == nil or cb.unlinked == nil or cb.tier.optDisabled:
    return nil
  var built = buildOptimizedIr(cb, exec)
  if not built.ok:
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt ir build failed cb=" & $cb.id)
    return nil
  var fn = built.fn
  when defined(features.vancode.jitLog):
    dumpIr(fn)
  var em = emitOptimized(fn)
  if not em.ok:
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt emit failed cb=" & $cb.id)
    freeIrFunction(fn)
    return nil
  when defined(features.vancode.jitLog):
    if cb.id == 103:
      var hexs = "OPNOTHEX "
      let bp = cast[ptr UncheckedArray[byte]](em.buf.mem)
      for qi in 0 ..< em.buf.size:
        hexs.add(toHex(int(bp[qi]), 2))
      stderr.writeLine(hexs)
  let instrCount = int(fn.instrCount)
  let tableMem = alloc0(max(instrCount, 1) * sizeof(pointer))
  if tableMem == nil:
    destroy(em.buf)
    if em.osrOffsets != nil:
      dealloc(cast[pointer](em.osrOffsets))
    if em.rootBlock != nil:
      dealloc(em.rootBlock)
    freeIrFunction(fn)
    return nil
  let table = cast[ptr UncheckedArray[pointer]](tableMem)
  let base = cast[int](em.buf.mem)
  for i in 0 ..< instrCount:
    let off = int(em.osrOffsets[i])
    if off >= 0:
      table[i] = cast[pointer](base + off)
  dealloc(cast[pointer](em.osrOffsets))
  let jcMem = alloc0(sizeof(JitCodeObj))
  if jcMem == nil:
    dealloc(tableMem)
    destroy(em.buf)
    if em.rootBlock != nil:
      dealloc(em.rootBlock)
    freeIrFunction(fn)
    return nil
  result = cast[JitCode](jcMem)
  result.entry = em.buf.mem
  if em.fastEntryOffset >= 0:
    result.fastEntry = cast[pointer](base + int(em.fastEntryOffset))
  else:
    result.fastEntry = nil
  result.fastEntryAbi = em.fastEntryAbi
  result.pcTable = table
  result.pcCount = int32(instrCount)
  result.frameSize = fn.frameSize
  result.instrCount = fn.instrCount
  result.hasHandlers = false
  result.snapBlock = em.snapBlock
  result.rootBlock = em.rootBlock
  result.codeBuf = em.buf
  freeIrFunction(fn)
