# Interpreter-only benchmark (Phase 0 of the VM speed plan): drives
# `runInterpreter` directly with default hooks, so `jitEnter`/`jitCompile`
# are nil and tier-up cannot happen (a due tier counter returns
# `runTierCheck`, which the driver simply re-enters).
#
# Two bytecode shapes of the same sum loop (0 + 1 + ... + (n-1)):
# - hand: dst-directed, constants loaded once (6 dispatches/iteration)
# - frontend: generic-frontend shape with temp Moves and per-iteration
#   literal loads via opAddNumber (14 dispatches/iteration)
#
#   clue build tests/bench_interp.nim -d:release && ./bench_interp [n] [runs]
import std/[algorithm, monotimes, os, strutils, times]
import vancode

const defaultN = 2_000_000
const defaultRuns = 11

proc ins(op: OpcodeId, dst, a, b: int32, imm: int64, site: int32): Instr =
  Instr(op: op, dst: dst, a: a, b: b, imm: imm, site: site)

proc buildHand(n: int32): tuple[cb: CodeBlock, unlinked: ptr UnlinkedCode,
    frameSize: int, perIter: int] =
  # slots: 0=s, 1=i, 2=n, 3=one, 4=cond
  var code: seq[Instr] = @[
    ins(opLoadInt32, 0, -1, -1, 0, 0),
    ins(opLoadInt32, 1, -1, -1, 0, 1),
    ins(opLoadInt32, 2, -1, -1, int64(n), 2),
    ins(opLoadInt32, 3, -1, -1, 1, 3),
    ins(opLoopHint, -1, -1, -1, 1, 4),
    ins(opLt, 4, 1, 2, 0, 5),
    ins(opJumpIfFalse, -1, 4, -1, 10, 6),
    ins(opAddNumber, 0, 0, 1, 0, 7),
    ins(opAddNumber, 1, 1, 3, 0, 8),
    ins(opJump, -1, -1, -1, 4, 9),
    ins(opReturn, -1, 0, -1, 0, 10),
  ]
  let unlinked = newUnlinkedCode(
    cast[ptr UncheckedArray[Instr]](addr code[0]), code.len, 0, 5)
  (newCodeBlock(1, unlinked), unlinked, 5, 6)

proc buildFrontend(n: int32): tuple[cb: CodeBlock, unlinked: ptr UnlinkedCode,
    frameSize: int, perIter: int] =
  # slots: 0=s, 1=i, 2..4 temps (mirrors frontend/codegen.nim shapes:
  # ident loads as opMove, literal loads per iteration, trailing Moves)
  var code: seq[Instr] = @[
    ins(opLoadInt32, 0, -1, -1, 0, 0),
    ins(opLoadInt32, 1, -1, -1, 0, 1),
    ins(opLoopHint, -1, -1, -1, 1, 2),
    ins(opMove, 2, 1, -1, 0, 3),
    ins(opLoadInt32, 3, -1, -1, int64(n), 4),
    ins(opLt, 4, 2, 3, 0, 5),
    ins(opJumpIfFalse, -1, 4, -1, 16, 6),
    ins(opMove, 2, 0, -1, 0, 7),
    ins(opMove, 3, 1, -1, 0, 8),
    ins(opAddNumber, 4, 2, 3, 0, 9),
    ins(opMove, 0, 4, -1, 0, 10),
    ins(opMove, 2, 1, -1, 0, 11),
    ins(opLoadInt32, 3, -1, -1, 1, 12),
    ins(opAddNumber, 4, 2, 3, 0, 13),
    ins(opMove, 1, 4, -1, 0, 14),
    ins(opJump, -1, -1, -1, 2, 15),
    ins(opReturn, -1, 0, -1, 0, 16),
  ]
  let unlinked = newUnlinkedCode(
    cast[ptr UncheckedArray[Instr]](addr code[0]), code.len, 0, 5)
  (newCodeBlock(2, unlinked), unlinked, 5, 14)

proc buildFrontendP2(n: int32): tuple[cb: CodeBlock, unlinked: ptr UnlinkedCode,
    frameSize: int, perIter: int] =
  # Post-Phase-2 generic frontend shape for proc locals: leaf operands
  # slot-direct, assignments dst-directed, literals still loaded per
  # iteration. slots: 0=s, 1=i, 2=cond/temp, 3=temp.
  var code: seq[Instr] = @[
    ins(opLoadInt32, 0, -1, -1, 0, 0),
    ins(opLoadInt32, 1, -1, -1, 0, 1),
    ins(opLoopHint, -1, -1, -1, 1, 2),
    ins(opLoadInt32, 3, -1, -1, int64(n), 3),
    ins(opLt, 2, 1, 3, 0, 4),
    ins(opJumpIfFalse, -1, 2, -1, 10, 5),
    ins(opAddNumber, 0, 0, 1, 0, 6),
    ins(opLoadInt32, 3, -1, -1, 1, 7),
    ins(opAddNumber, 1, 1, 3, 0, 8),
    ins(opJump, -1, -1, -1, 2, 9),
    ins(opReturn, -1, 0, -1, 0, 10),
  ]
  let unlinked = newUnlinkedCode(
    cast[ptr UncheckedArray[Instr]](addr code[0]), code.len, 0, 5)
  (newCodeBlock(3, unlinked), unlinked, 5, 8)

proc buildFused(n: int32): tuple[cb: CodeBlock, unlinked: ptr UnlinkedCode,
    frameSize: int, perIter: int] =
  # Post-Phase-3 typed frontend shape: fused compare-branch to body,
  # fallthrough jump to exit, immediate add in body.
  # slots: 0=s, 1=i. Per iteration: hint, fused, add, add-imm, jump.
  let nBits = int64(cast[uint64](float64(n)))
  let oneBits = int64(cast[uint64](1.0))
  var code: seq[Instr] = @[
    ins(opLoadInt32, 0, -1, -1, 0, 0),
    ins(opLoadInt32, 1, -1, -1, 0, 1),
    ins(opLoopHint, -1, -1, -1, 1, 2),
    ins(opJumpIfLtImm, 5, 1, -1, nBits, 3),
    ins(opJump, -1, -1, -1, 8, 4),
    ins(opAddNumber, 0, 0, 1, 0, 5),
    ins(opAddNumberImm, 1, 1, -1, oneBits, 6),
    ins(opJump, -1, -1, -1, 2, 7),
    ins(opReturn, -1, 0, -1, 0, 8),
  ]
  let unlinked = newUnlinkedCode(
    cast[ptr UncheckedArray[Instr]](addr code[0]), code.len, 0, 5)
  (newCodeBlock(4, unlinked), unlinked, 5, 5)

proc buildInverted(n: int32): tuple[cb: CodeBlock, unlinked: ptr UnlinkedCode,
    frameSize: int, perIter: int] =
  # Post-Phase-4 inverted fused shape: guard fused -> bodyStart(hint),
  # fallthrough jump to exit, body, bottom fused -> bodyStart.
  # Per iteration: hint, add, add-imm, fused. No backedge jump.
  let nBits = int64(cast[uint64](float64(n)))
  let oneBits = int64(cast[uint64](1.0))
  var code: seq[Instr] = @[
    ins(opLoadInt32, 0, -1, -1, 0, 0),
    ins(opLoadInt32, 1, -1, -1, 0, 1),
    ins(opJumpIfLtImm, 4, 1, -1, nBits, 2),
    ins(opJump, -1, -1, -1, 8, 3),
    ins(opLoopHint, -1, -1, -1, 1, 4),
    ins(opAddNumber, 0, 0, 1, 0, 5),
    ins(opAddNumberImm, 1, 1, -1, oneBits, 6),
    ins(opJumpIfLtImm, 4, 1, -1, nBits, 7),
    ins(opReturn, -1, 0, -1, 0, 8),
  ]
  let unlinked = newUnlinkedCode(
    cast[ptr UncheckedArray[Instr]](addr code[0]), code.len, 0, 5)
  (newCodeBlock(5, unlinked), unlinked, 5, 4)

proc buildDynFused(n: int32): tuple[cb: CodeBlock, unlinked: ptr UnlinkedCode,
    frameSize: int, perIter: int] =
  # Dynamic-mode fused shape (Phase 3b): inverted guard/bottom fused
  # jumps carry instrFlagDynFallback (scratch slots 4/5 unused on the
  # numeric path); no immediate arith (dynamic gate is static-only).
  # Per iteration: hint, add, load, add, fused.
  let nBits = int64(cast[uint64](float64(n)))
  var code: seq[Instr] = @[
    ins(opLoadInt32, 0, -1, -1, 0, 0),
    ins(opLoadInt32, 1, -1, -1, 0, 1),
    ins(opJumpIfLtImm, 4, 1, 4, nBits, 2),
    ins(opJump, -1, -1, -1, 9, 3),
    ins(opLoopHint, -1, -1, -1, 1, 4),
    ins(opAddNumber, 0, 0, 1, 0, 5),
    ins(opLoadInt32, 2, -1, -1, 1, 6),
    ins(opAddNumber, 1, 1, 2, 0, 7),
    ins(opJumpIfLtImm, 4, 1, 4, nBits, 8),
    ins(opReturn, -1, 0, -1, 0, 9),
  ]
  code[2].flags = instrFlagDynFallback
  code[2].key = KeyId(5)
  code[8].flags = instrFlagDynFallback
  code[8].key = KeyId(5)
  let unlinked = newUnlinkedCode(
    cast[ptr UncheckedArray[Instr]](addr code[0]), code.len, 0, 6)
  (newCodeBlock(6, unlinked), unlinked, 6, 5)

proc runOnce(rt: Runtime, built: tuple[cb: CodeBlock,
    unlinked: ptr UnlinkedCode, frameSize: int, perIter: int],
    expect: float64): float64 =
  let frame = allocFrame(rt, built.frameSize)
  let ctx = newExecContext(rt, built.cb, frame, 0, emptyValue(),
    emptyValue(), 0, -1)
  var status = runInterpreter(ctx, 2_000_000_000)
  while status == runTierCheck:
    status = runInterpreter(ctx, 2_000_000_000)
  if status != runReturn or asNumber(ctx.result) != expect:
    echo "ERROR: status=", status, " value=", asNumber(ctx.result),
      " expect=", expect
    quit(1)
  destroyExecContext(ctx)
  freeFrame(rt, frame)
  result = expect

proc checkEdge(rt: Runtime, n: int32, which: int) =
  let built = case which
    of 0: buildHand(n)
    of 1: buildFrontend(n)
    of 2: buildFrontendP2(n)
    of 3: buildFused(n)
    of 4: buildInverted(n)
    else: buildDynFused(n)
  discard runOnce(rt, built, float64(n) * float64(n - 1) / 2.0)
  destroyCodeBlock(built.cb)
  destroyUnlinkedCode(built.unlinked)

proc median(xs: openArray[float64]): float64 =
  var sorted = @xs
  sorted.sort()
  sorted[sorted.len div 2]

proc main() =
  let n = if paramCount() >= 1: parseInt(paramStr(1)).int32 else: defaultN.int32
  let runs = if paramCount() >= 2: parseInt(paramStr(2)) else: defaultRuns
  let rt = newRuntime()
  for e in [0'i32, 1, 2, 5]:
    for which in 0 .. 5:
      checkEdge(rt, e, which)
  echo "edge cases n=0/1/2/5 exact for all shapes"
  let expect = float64(n) * float64(n - 1) / 2.0
  let built = [buildHand(n), buildFrontend(n), buildFrontendP2(n),
    buildFused(n), buildInverted(n), buildDynFused(n)]
  let names = ["hand    ", "frontend", "front-p2", "fused   ", "inverted", "dynfused"]
  echo "sum 0..<", n, " (expect ", expect, ") runs=", runs
  var times: seq[seq[float64]] = @[@[], @[], @[], @[], @[], @[]]
  for r in 0 ..< runs:
    for k in 0 .. 5:
      let idx = (r + k) mod 6
      let t0 = getMonoTime()
      discard runOnce(rt, built[idx], expect)
      let ms = float64(inMilliseconds(getMonoTime() - t0))
      times[idx].add(ms)
  for idx in 0 .. 5:
    echo "  ", names[idx], " (", built[idx].perIter,
      " disp/iter): median ", median(times[idx]), " ms"
    destroyCodeBlock(built[idx].cb)
    destroyUnlinkedCode(built[idx].unlinked)
  destroyRuntime(rt)

when isMainModule:
  main()
