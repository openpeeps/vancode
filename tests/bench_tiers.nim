# Execution-tier micro-benchmark (successor to the legacy
# stack-vs-register bench_backends): one sum loop
# (0 + 1 + ... + (n-1)) compiled once into a persistent session,
# then executed repeatedly. The first execution includes tier-up
# (interpreter -> Baseline OSR -> optimizing), later executions
# run fully JIT-compiled code in the same session.
#
#   clue build tests/bench_tiers.nim -d:release && ./bench_tiers
import std/[monotimes, options, times]

import vancode/abi/value
import vancode/frontend/[ast, script, symbols]
import vancode/ffi/loader

const n = 2_000_000
const runs = 6

proc sumProgram(): Ast =
  let body = newTree(nkBlock,
    newTree(nkInfix, newIdent("="), newIdent("s"),
      newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
    newTree(nkInfix, newIdent("="), newIdent("i"),
      newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))
  Ast(sourcePath: "bench", nodes: @[
    newTree(nkLet, newTree(nkBlock,
      newIdentDefs([newIdent("s")], newEmpty(), newIntLit(0)))),
    newTree(nkLet, newTree(nkBlock,
      newIdentDefs([newIdent("i")], newEmpty(), newIntLit(0)))),
    newTree(nkWhile,
      newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(n)),
      body),
    newIdent("s")])

proc main() =
  let script = newScript()
  let module = newModule("bench", some("bench"))
  module.initSystemTypes()
  let session = newRuntimeSession(script)
  if session == nil:
    echo "ERROR: session creation failed"
    quit(1)
  let loaded = compileAndLoadModule(session, module, sumProgram())
  let expect = float64(n) * float64(n - 1) / 2.0
  echo "sum 0..<", n, " (expect ", expect, ")"
  for r in 1 .. runs:
    let t0 = getMonoTime()
    let (value, status) = session.executeModule(loaded)
    let ms = float64(inMilliseconds(getMonoTime() - t0))
    if status notin {1'i32, 2'i32} or asNumber(value) != expect:
      echo "ERROR: run ", r, " status=", status, " value=", asNumber(value)
      quit(1)
    echo "  run ", r, ": ", ms, " ms", (if r == 1: "  (first: interpreter + tier-up)" else: "  (JIT steady state)")
  closeRuntimeSession(session)

when isMainModule:
  main()
