# Fresh JIT-tier scenario coverage, mined from the legacy
# test_jit_comprehensive / test_jit_register / test_jit_items
# scenario lists and re-pinned by execution outcome on the new
# tiers (interpreter -> Baseline -> optimizing). Every program
# loops far past the tier-up thresholds so OSR/deopt paths run;
# results must stay exact across kind flips and shape changes.

import std/[math, options, strutils, unittest]

import vancode/abi/value
import vancode/backend/vm
import vancode/frontend/[ast, script, symbols]
import vancode/ffi/[client, loader]

proc runProg(nodes: seq[Node]): Value =
  ## Friendly pipeline; returns the (immediate) completion value.
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  let gen = initCompiler(script, module)
  gen.genScript(Ast(sourcePath: "test", nodes: nodes))
  interpret(script)

proc classifyRoundTrunc(ctx: pointer, rt: client.Runtime, callee: Value,
    argc: int32): client.HostIntrinsic {.cdecl.} =
  ## Session intrinsic classifier for the round/trunc scenario:
  ## maps registered host proc ids named "round"/"trunc" to the
  ## hiRoundDouble/hiTruncDouble classifications.
  if argc != 1 or not isInt32(callee):
    return client.hiNone
  let script = cast[Script](ctx)
  let id = asInt32(callee)
  if script == nil or id < 0 or id >= script.hostProcs.len:
    return client.hiNone
  case script.hostProcs[int(id)].name
  of "round": client.hiRoundDouble
  of "trunc": client.hiTruncDouble
  else: client.hiNone

proc runProgWithRoundTrunc(nodes: seq[Node]): Value =
  ## Like runProg, but registers `round`/`trunc` host procs and runs
  ## in a session whose intrinsic classifier maps them to the
  ## round/trunc intrinsic codes.
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  script.addProc(module, "round", @[p("x", ttyFloat)], ttyFloat,
    proc (rt: client.Runtime, args: StackView, argc: int): Value =
      initValue(round(args[0].floatVal)))
  script.addProc(module, "trunc", @[p("x", ttyFloat)], ttyFloat,
    proc (rt: client.Runtime, args: StackView, argc: int): Value =
      initValue(trunc(args[0].floatVal)))
  let session = newRuntimeSession(script,
    intrinsic = cast[pointer](classifyRoundTrunc),
    externalHookCtx = cast[pointer](script))
  check session != nil
  let loaded = session.compileAndLoadModule(module,
    Ast(sourcePath: "test", nodes: nodes))
  let res = session.executeModule(loaded)
  let outVal = res.result
  let status = res.status
  closeRuntimeSession(session)
  check status == runReturn or status == runDone
  outVal

proc declVar(name: string, init: Node): Node =
  newTree(nkVar, newTree(nkBlock,
    newIdentDefs([newIdent(name)], newEmpty(), init)))

proc assign(name: string, expr: Node): Node =
  newTree(nkInfix, newIdent("="), newIdent(name), expr)

proc binOp(op: string, a, b: Node): Node =
  newTree(nkInfix, newIdent(op), a, b)

proc blk(stmts: varargs[Node]): Node =
  newTree(nkBlock, stmts)

proc assign2(lhs, expr: Node): Node =
  newTree(nkInfix, newIdent("="), lhs, expr)

suite "jit scenarios (tier-up correctness)":
  test "float accumulation stays exact across tier-up":
    # s = 0.0; i = 0; while i < 100000 { s = s + 0.5; i = i + 1 } s
    let body = blk(
      assign("s", binOp("+", newIdent("s"), newFloatLit(0.5))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("s", newFloatLit(0.0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      newIdent("s")])
    check isNumber(res)
    check asNumber(res) == 50000.0

  test "nested loops stay exact":
    # s = 0; i = 0; while i < 200 { j = 0; while j < 200 { s = s + 1; j = j + 1 } i = i + 1 } s
    let inner = blk(
      assign("s", binOp("+", newIdent("s"), newIntLit(1))),
      assign("j", binOp("+", newIdent("j"), newIntLit(1))))
    let outer = blk(
      declVar("j", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("j"), newIntLit(200)), inner),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(200)), outer),
      newIdent("s")])
    check asNumber(res) == 40000.0

  test "kind flip mid-run (int/float accumulation) stays exact":
    # s = 0; i = 0; while i < 100000 { if i % 2 == 0 { s = s + 1 } else { s = s + 0.5 } i = i + 1 } s
    let body = blk(
      newTree(nkIf, binOp("==", binOp("%", newIdent("i"), newIntLit(2)), newIntLit(0)),
        blk(assign("s", binOp("+", newIdent("s"), newIntLit(1)))),
        blk(assign("s", binOp("+", newIdent("s"), newFloatLit(0.5))))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      # Annotated float: branches assign int and float expressions
      # (widening), while runtime kinds still flip between tiers.
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"), newIntLit(0)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      newIdent("s")])
    check asNumber(res) == 75000.0

  test "recursive fib stays exact under tier-up":
    let fibBody = blk(
      newTree(nkIf, binOp("<", newIdent("n"), newIntLit(2)),
        blk(newTree(nkReturn, newIdent("n")))),
      newTree(nkReturn, binOp("+",
        newCall(newIdent("fib"), binOp("-", newIdent("n"), newIntLit(1))),
        newCall(newIdent("fib"), binOp("-", newIdent("n"), newIntLit(2))))))
    let res = runProg(@[
      newTree(nkProc,
        newIdent("fib"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty())),
        fibBody),
      newCall(newIdent("fib"), newIntLit(20))])
    check asNumber(res) == 6765.0

  test "tail-recursive countdown stays exact (deep)":
    # Self tail-calls lower to arg moves + jump (constant stack),
    # so depth is unbounded: 100k iterations of the loop form.
    let cdBody = blk(
      newTree(nkIf, binOp("==", newIdent("n"), newIntLit(0)),
        blk(newTree(nkReturn, newIntLit(0)))),
      newTree(nkReturn,
        newCall(newIdent("cd"), binOp("-", newIdent("n"), newIntLit(1)))))
    let res = runProg(@[
      newTree(nkProc,
        newIdent("cd"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty())),
        cdBody),
      newCall(newIdent("cd"), newIntLit(100_000))])
    check asNumber(res) == 0.0

  test "deep cold call chain overflows catchably, not by crashing":
    # f0 -> f1 -> ... -> fN, each called once (never tiers up, so
    # nesting stays on the interpreted path the depth guard covers).
    proc chainProg(n: int): Ast =
      var nodes: seq[Node] = @[]
      for i in 0 ..< n:
        let body = if i == n - 1:
          blk(newTree(nkReturn, newIntLit(0)))
        else:
          blk(newTree(nkReturn,
            newCall(newIdent("f" & $(i + 1)))))
        nodes.add(newTree(nkProc, newIdent("f" & $i), newEmpty(),
          newTree(nkFormalParams, newEmpty()),
          body))
      nodes.add(newCall(newIdent("f0")))
      Ast(sourcePath: "test", nodes: nodes)
    block:
      let script = newScript()
      let module = newModule("test", some("test"))
      module.initSystemTypes()
      let gen = initCompiler(script, module)
      gen.genScript(chainProg(maxInterpreterDepth div 2))
      check asNumber(interpret(script)) == 0.0
    block:
      var msg = ""
      try:
        let script = newScript()
        let module = newModule("test", some("test"))
        module.initSystemTypes()
        let gen = initCompiler(script, module)
        gen.genScript(chainProg(maxInterpreterDepth + 1000))
        discard interpret(script)
      except CatchableError as e:
        msg = e.msg
      check "call stack overflow" in msg

  test "string builder loop stays exact":
    # s = ""; i = 0; while i < 5000 { s = s & "ab"; i = i + 1 }
    # then host-record the built string and compare byte-exact.
    var seen: seq[string] = @[]
    let script = newScript()
    let module = newModule("test", some("test"))
    module.initSystemTypes()
    discard script.addProc(module, "record",
      @[paramDef("s", ttyString)], ttyVoid,
      proc (rt: Runtime, args: StackView, argc: int): Value =
        seen.add(args[0].stringVal)
        emptyValue())
    let body = blk(
      assign("s", binOp("&", newIdent("s"), newStringLit("ab"))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let gen = initCompiler(script, module)
    gen.genScript(Ast(sourcePath: "test", nodes: @[
      declVar("s", newStringLit("")),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(5000)), body),
      newCall(newIdent("record"), newIdent("s"))]))
    discard interpret(script)
    var expect = ""
    for i in 0 ..< 5000:
      expect.add("ab")
    check seen == @[expect]

  test "polymorphic indirect calls stay exact":
    # var f = inc; var g = dbl; s = 0; i = 0;
    # while i < 10000 { s = s + f(1) + g(2); i = i + 1 } s  == 50000
    let incBody = blk(newTree(nkReturn,
      binOp("+", newIdent("x"), newIntLit(1))))
    let dblBody = blk(newTree(nkReturn,
      binOp("*", newIdent("x"), newIntLit(2))))
    let body = blk(
      assign("s", binOp("+", newIdent("s"),
        binOp("+",
          newCall(newIdent("f"), newIntLit(1)),
          newCall(newIdent("g"), newIntLit(2))))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      newTree(nkProc, newIdent("inc"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), incBody),
      newTree(nkProc, newIdent("dbl"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), dblBody),
      declVar("f", newIdent("inc")),
      declVar("g", newIdent("dbl")),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(10_000)), body),
      newIdent("s")])
    check asNumber(res) == 60000.0

  test "callee flip mid-loop stays exact (version exit)":
    # proc apply(fn, n) { s=0; i=0; while i<n { s+=fn(2); i++ } return s }
    # apply(inc, 5000) + apply(dbl, 5000) == 35000. The first
    # activation tiers up with the fn(2) site still unlearned, learns
    # inc through the dynamic helper mid-activation (bumping
    # feedbackVersion), and the loop-header version check must exit
    # the stale dynamic-only code to Baseline at the exact header pc.
    # The second activation flips the site callee to dbl (guard miss
    # + variant bump) and must stay exact across the same path.
    let incBody2 = blk(newTree(nkReturn,
      binOp("+", newIdent("x"), newIntLit(1))))
    let dblBody2 = blk(newTree(nkReturn,
      binOp("*", newIdent("x"), newIntLit(2))))
    let applyBody = blk(
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIdent("n")), blk(
        assign("s", binOp("+", newIdent("s"),
          newCall(newIdent("fn"), newIntLit(2)))),
        assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
      newTree(nkReturn, newIdent("s")))
    let flipRes = runProg(@[
      newTree(nkProc, newIdent("inc"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), incBody2),
      newTree(nkProc, newIdent("dbl"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), dblBody2),
      newTree(nkProc, newIdent("apply"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("fn")], newEmpty()),
          newIdentDefs(@[newIdent("n")], newEmpty())),
        applyBody),
      binOp("+",
        newCall(newIdent("apply"), newIdent("inc"), newIntLit(5000)),
        newCall(newIdent("apply"), newIdent("dbl"), newIntLit(5000)))])
    check asNumber(flipRes) == 35000.0

  test "array mutation loop stays exact":
    # a = [0,0,0,0]; i = 0; while i < 4 { a[i] = i * 10; i = i + 1 }
    # a[0] + a[1] + a[2] + a[3] == 60
    let body = blk(
      assign2(newTree(nkBracket, newIdent("a"), newIdent("i")),
        binOp("*", newIdent("i"), newIntLit(10))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("a", newTree(nkArray,
        newIntLit(0), newIntLit(0), newIntLit(0), newIntLit(0))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(4)), body),
      binOp("+",
        binOp("+",
          newTree(nkBracket, newIdent("a"), newIntLit(0)),
          newTree(nkBracket, newIdent("a"), newIntLit(1))),
        binOp("+",
          newTree(nkBracket, newIdent("a"), newIntLit(2)),
          newTree(nkBracket, newIdent("a"), newIntLit(3))))])
    check asNumber(res) == 60.0

  test "try/catch inside a hot loop stays exact":
    # n = 0; i = 0; while i < 20000 { try { throw 1 } catch e { n = n + e } i = i + 1 } n
    let tryNode = newTree(nkTry,
      blk(newTree(nkThrow, newIntLit(1))),
      newIdent("e"),
      blk(assign("n", binOp("+", newIdent("n"), newIdent("e")))),
      newEmpty())
    let body = blk(
      tryNode,
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("n", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(20_000)), body),
      newIdent("n")])
    check asNumber(res) == 20000.0

  test "array get/set hot loop stays exact":
    # a = [0,0,0,0]; s = 0; i = 0
    # while i < 100000 { a[0] = a[0] + 1; a[1] = a[1] + 2
    #                     s = s + a[0] + a[1]; i = i + 1 } s
    # s = sum_{k=1..100000} 3k
    let body = blk(
      assign2(newTree(nkBracket, newIdent("a"), newIntLit(0)),
        binOp("+", newTree(nkBracket, newIdent("a"), newIntLit(0)),
          newIntLit(1))),
      assign2(newTree(nkBracket, newIdent("a"), newIntLit(1)),
        binOp("+", newTree(nkBracket, newIdent("a"), newIntLit(1)),
          newIntLit(2))),
      assign("s", binOp("+",
        binOp("+", newIdent("s"),
          newTree(nkBracket, newIdent("a"), newIntLit(0))),
        newTree(nkBracket, newIdent("a"), newIntLit(1)))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("a", newTree(nkArray,
        newIntLit(0), newIntLit(0), newIntLit(0), newIntLit(0))),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      newIdent("s")])
    check asNumber(res) == 15_000_150_000.0

  test "array double-index hot loop stays exact":
    # a = [0,0,0,0]; s = 0.0; f = 0.0 (any-typed, runtime double)
    # while f < 100000.0 { d = f % 4.0; a[d] = a[d] + 1; s = s + a[d]
    #                      f = f + 1.0 } s
    let body = blk(
      assign("d", binOp("%", newIdent("f"), newFloatLit(4.0))),
      assign2(newTree(nkBracket, newIdent("a"), newIdent("d")),
        binOp("+", newTree(nkBracket, newIdent("a"), newIdent("d")),
          newIntLit(1))),
      assign("s", binOp("+", newIdent("s"),
        newTree(nkBracket, newIdent("a"), newIdent("d")))),
      assign("f", binOp("+", newIdent("f"), newFloatLit(1.0))))
    let res = runProg(@[
      declVar("a", newTree(nkArray,
        newIntLit(0), newIntLit(0), newIntLit(0), newIntLit(0))),
      declVar("s", newFloatLit(0.0)),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("f")], newIdent("any"), newFloatLit(0.0)))),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("d")], newIdent("any"), newFloatLit(0.0)))),
      newTree(nkWhile, binOp("<", newIdent("f"), newFloatLit(100_000.0)),
        body),
      newIdent("s")])
    check asNumber(res) == 1_250_050_000.0

  test "osr into inner loop materializes outer phi conversions and aux values":
    # a = [0.0 x8]; v = 3.0; i = 0.0 (any)
    # while i < 8.0 { j = 0.0
    #   while j < 100000.0 { a[i] = v; j = j + 1.0 }
    #   i = i + 1.0 }
    # a[0] + ... + a[7] == 24.0
    # The inner ArraySet's index is a boxed conversion of the outer
    # loop phi and its value operand (`aux`) is the pre-loop constant
    # `v`; both are live-in at the inner loop header, exercising OSR
    # stub materialization for conversion bases and aux operands.
    let innerBody = blk(
      assign2(newTree(nkBracket, newIdent("a"), newIdent("i")),
        newIdent("v")),
      assign("j", binOp("+", newIdent("j"), newFloatLit(1.0))))
    let outerBody = blk(
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("j")], newIdent("any"), newFloatLit(0.0)))),
      newTree(nkWhile, binOp("<", newIdent("j"), newFloatLit(100_000.0)),
        innerBody),
      assign("i", binOp("+", newIdent("i"), newFloatLit(1.0))))
    var sum = newTree(nkBracket, newIdent("a"), newIntLit(0))
    for k in 1 .. 7:
      sum = binOp("+", sum,
        newTree(nkBracket, newIdent("a"), newIntLit(k)))
    let res = runProg(@[
      declVar("a", newTree(nkArray,
        newFloatLit(0.0), newFloatLit(0.0), newFloatLit(0.0),
        newFloatLit(0.0), newFloatLit(0.0), newFloatLit(0.0),
        newFloatLit(0.0), newFloatLit(0.0))),
      declVar("v", newFloatLit(3.0)),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("i")], newIdent("any"), newFloatLit(0.0)))),
      newTree(nkWhile, binOp("<", newIdent("i"), newFloatLit(8.0)),
        outerBody),
      sum])
    check asNumber(res) == 24.0

  test "int-index array loop stays exact":
    # a = [0,0,0,0]; s = 0; i = 0
    # while i < 100000 { a[i % 4] = a[i % 4] + 1; s = s + a[i % 4]
    #                     i = i + 1 } s
    # The index is an otInt32 value (ioModI), exercising the raw-int
    # index path in array get/set emission.
    let body = blk(
      assign2(newTree(nkBracket, newIdent("a"),
          binOp("%", newIdent("i"), newIntLit(4))),
        binOp("+", newTree(nkBracket, newIdent("a"),
          binOp("%", newIdent("i"), newIntLit(4))), newIntLit(1))),
      assign("s", binOp("+", newIdent("s"),
        newTree(nkBracket, newIdent("a"),
          binOp("%", newIdent("i"), newIntLit(4))))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("a", newTree(nkArray,
        newIntLit(0), newIntLit(0), newIntLit(0), newIntLit(0))),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      newIdent("s")])
    check asNumber(res) == 1_250_050_000.0

  test "length-conditioned loop stays exact under bounds elimination":
    # a = [0,1,2,3]; s = 0; k = 0
    # while k < 20000 { i = 0
    #   while i < a.length { s = s + a[i]; a[i] = a[i] + 1; i = i + 1 }
    #   k = k + 1 }
    # s == 800080000 (pass p adds 6 + 4p)
    let innerBody = blk(
      assign("s", binOp("+", newIdent("s"),
        newTree(nkBracket, newIdent("a"), newIdent("i")))),
      assign2(newTree(nkBracket, newIdent("a"), newIdent("i")),
        binOp("+", newTree(nkBracket, newIdent("a"), newIdent("i")),
          newIntLit(1))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let outerBody = blk(
      declVar("i", newIntLit(0)),
      newTree(nkWhile,
        binOp("<", newIdent("i"),
          newTree(nkDot, newIdent("a"), newIdent("length"))),
        innerBody),
      assign("k", binOp("+", newIdent("k"), newIntLit(1))))
    let res = runProg(@[
      declVar("a", newTree(nkArray,
        newIntLit(0), newIntLit(1), newIntLit(2), newIntLit(3))),
      declVar("s", newIntLit(0)),
      declVar("k", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("k"), newIntLit(20_000)),
        outerBody),
      newIdent("s")])
    check asNumber(res) == 800_080_000.0

  test "round/trunc intrinsics stay exact in a hot loop and at edges":
    # s = 0.0; i = 0
    # while i < 100000 { s = s + round(2.5) + trunc(-2.7); i = i + 1 }
    # s + round(-2.5) + round(-0.5) + round(0.49999999999999994)
    #   + trunc(2.7) + trunc(-2.7) == 100000 - 3 - 1 + 0 + 2 - 2
    let body = blk(
      assign("s", binOp("+",
        binOp("+", newIdent("s"),
          newCall(newIdent("round"), newFloatLit(2.5))),
        newCall(newIdent("trunc"), newFloatLit(-2.7)))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    var tail = binOp("+",
      binOp("+",
        binOp("+",
          binOp("+", newIdent("s"),
            newCall(newIdent("round"), newFloatLit(-2.5))),
          newCall(newIdent("round"), newFloatLit(-0.5))),
        newCall(newIdent("round"), newFloatLit(0.49999999999999994))),
      newCall(newIdent("trunc"), newFloatLit(2.7)))
    tail = binOp("+", tail,
      newCall(newIdent("trunc"), newFloatLit(-2.7)))
    let res = runProgWithRoundTrunc(@[
      declVar("s", newFloatLit(0.0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      tail])
    check asNumber(res) == 99_996.0
    # Signed zero and NaN edges through the same intrinsics.
    let negZero = runProgWithRoundTrunc(@[
      binOp("/", newIntLit(1),
        newCall(newIdent("round"), newFloatLit(-0.4)))])
    check asNumber(negZero) == NegInf
    let nanRes = runProgWithRoundTrunc(@[
      newCall(newIdent("round"),
        binOp("/", newFloatLit(0.0), newFloatLit(0.0)))])
    check asNumber(nanRes) != asNumber(nanRes)

  test "property get/set hot loop with shape flip stays exact":
    # o = {x: 1}; s = 0; i = 0
    # while i < 100000 { if i == 50000 { o = {x: o.x + 1000, y: 9} }
    #                     s = s + o.x; o.x = o.x + 1; i = i + 1 } s
    let body = blk(
      newTree(nkIf, binOp("==", newIdent("i"), newIntLit(50_000)),
        blk(assign("o", newTree(nkObjectStorage,
          newTree(nkColon, newIdent("x"),
            binOp("+", newTree(nkDot, newIdent("o"), newIdent("x")),
              newIntLit(1000))),
          newTree(nkColon, newIdent("y"), newIntLit(9)))))),
      assign("s", binOp("+", newIdent("s"),
        newTree(nkDot, newIdent("o"), newIdent("x")))),
      assign2(newTree(nkDot, newIdent("o"), newIdent("x")),
        binOp("+", newTree(nkDot, newIdent("o"), newIdent("x")),
          newIntLit(1))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("o", newTree(nkObjectStorage,
        newTree(nkColon, newIdent("x"), newIntLit(1)))),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      newIdent("s")])
    check asNumber(res) == 5_050_050_000.0

  test "hot loop inside try stays exact":
    # s = 0; i = 0; try { while i < 100000 { s = s + 1; i = i + 1 } }
    # catch e { s = -1 } s
    let loopBody = blk(
      assign("s", binOp("+", newIdent("s"), newIntLit(1))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let tryNode = newTree(nkTry,
      blk(newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)),
        loopBody)),
      newIdent("e"),
      blk(assign("s", newIntLit(-1))),
      newEmpty())
    let res = runProg(@[
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      tryNode,
      newIdent("s")])
    check asNumber(res) == 100000.0

  test "throw after hot loop inside try lands in catch":
    # s = 0; i = 0
    # try { while i < 50000 { s = s + 2; i = i + 1 } throw 7 }
    # catch e { s = s + e } s
    let loopBody = blk(
      assign("s", binOp("+", newIdent("s"), newIntLit(2))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let tryNode = newTree(nkTry,
      blk(newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(50_000)),
        loopBody),
        newTree(nkThrow, newIntLit(7))),
      newIdent("e"),
      blk(assign("s", binOp("+", newIdent("s"), newIdent("e")))),
      newEmpty())
    let res = runProg(@[
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      tryNode,
      newIdent("s")])
    check asNumber(res) == 100007.0

  test "return inside try pops the handler":
    # proc f(n) { s = 0
    #   try { while s < n { s = s + 1 } return s } catch e { return -1 } }
    # r = f(100000); try { throw 5 } catch e { r = r + e } r
    # (a leaked handler from f's frame would hijack the later throw)
    let fBody = blk(
      declVar("s", newIntLit(0)),
      newTree(nkTry,
        blk(newTree(nkWhile, binOp("<", newIdent("s"), newIdent("n")),
              blk(assign("s", binOp("+", newIdent("s"), newIntLit(1))))),
            newTree(nkReturn, newIdent("s"))),
        newIdent("e"),
        blk(newTree(nkReturn, newIntLit(-1))),
        newEmpty()))
    let res = runProg(@[
      newTree(nkProc,
        newIdent("f"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty())),
        fBody),
      declVar("r", newCall(newIdent("f"), newIntLit(100_000))),
      newTree(nkTry,
        blk(newTree(nkThrow, newIntLit(5))),
        newIdent("e"),
        blk(assign("r", binOp("+", newIdent("r"), newIdent("e")))),
        newEmpty()),
      newIdent("r")])
    check asNumber(res) == 100005.0

  test "call inside try stays exact":
    # proc inc(x) { return x + 1 }
    # s = 0; i = 0
    # try { while i < 100000 { s = inc(s); i = i + 1 } } catch e { s = -1 } s
    let loopBody = blk(
      assign("s", newCall(newIdent("inc"), newIdent("s"))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let tryNode = newTree(nkTry,
      blk(newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)),
        loopBody)),
      newIdent("e"),
      blk(assign("s", newIntLit(-1))),
      newEmpty())
    let res = runProg(@[
      newTree(nkProc,
        newIdent("inc"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())),
        blk(newTree(nkReturn,
          binOp("+", newIdent("x"), newIntLit(1))))),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      tryNode,
      newIdent("s")])
    check asNumber(res) == 100000.0

  test "finally rethrow through outer catch stays exact":
    # s = 0
    # try { try { throw 3 } finally { s = s + 10 } }
    # catch e { s = s + e } s
    let inner = newTree(nkTry,
      blk(newTree(nkThrow, newIntLit(3))),
      newEmpty(),
      newEmpty(),
      blk(assign("s", binOp("+", newIdent("s"), newIntLit(10)))))
    let outer = newTree(nkTry,
      blk(inner),
      newIdent("e"),
      blk(assign("s", binOp("+", newIdent("s"), newIdent("e")))),
      newEmpty())
    let res = runProg(@[
      declVar("s", newIntLit(0)),
      outer,
      newIdent("s")])
    check asNumber(res) == 13.0

  test "throwing callee inside try in a hot loop stays exact":
    # proc risky(x) { if x > 0 { throw x + 1 } return 7 }
    # s = 0; i = 0
    # while i < 2000 { try { s = s + risky(1) } catch e { s = s + e * 2 }
    #                  i = i + 1 } s
    let riskyBody = blk(
      newTree(nkIf, binOp(">", newIdent("x"), newIntLit(0)),
        blk(newTree(nkThrow, binOp("+", newIdent("x"), newIntLit(1))))),
      newTree(nkReturn, newIntLit(7)))
    let loopBody = blk(
      newTree(nkTry,
        blk(assign("s", binOp("+", newIdent("s"),
          newCall(newIdent("risky"), newIntLit(1))))),
        newIdent("e"),
        blk(assign("s", binOp("+", newIdent("s"),
          binOp("*", newIdent("e"), newIntLit(2))))),
        newEmpty()),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      newTree(nkProc,
        newIdent("risky"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())),
        riskyBody),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(2000)), loopBody),
      newIdent("s")])
    check asNumber(res) == 8000.0

  test "throwing callee through mid and try-return stays exact":
    # proc risky(x) { if x > 0 { throw x + 1 } return 7 }
    # proc mid(x) { return risky(x) }
    # proc top(x) { try { return mid(x) } catch e { return e * 2 } }
    # s = 0; i = 0; while i < 2000 { s = s + top(1); i = i + 1 } s
    let riskyBody = blk(
      newTree(nkIf, binOp(">", newIdent("x"), newIntLit(0)),
        blk(newTree(nkThrow, binOp("+", newIdent("x"), newIntLit(1))))),
      newTree(nkReturn, newIntLit(7)))
    let topBody = blk(
      newTree(nkTry,
        blk(newTree(nkReturn, newCall(newIdent("mid"), newIdent("x")))),
        newIdent("e"),
        blk(newTree(nkReturn, binOp("*", newIdent("e"), newIntLit(2)))),
        newEmpty()))
    let loopBody = blk(
      assign("s", binOp("+", newIdent("s"),
        newCall(newIdent("top"), newIntLit(1)))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      newTree(nkProc,
        newIdent("risky"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())),
        riskyBody),
      newTree(nkProc,
        newIdent("mid"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())),
        blk(newTree(nkReturn,
          newCall(newIdent("risky"), newIdent("x"))))),
      newTree(nkProc,
        newIdent("top"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())),
        topBody),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(2000)), loopBody),
      newIdent("s")])
    check asNumber(res) == 8000.0

  test "closure capture hot loop stays exact":
    # proc outer(x) { y = x + 10; f = proc() { return y * 2 }; return f() }
    # s = 0; i = 0; while i < 100000 { s = s + outer(i); i = i + 1 } s
    # s = sum_{i=0..99999} 2 * (i + 10)
    let inner = newTree(nkProc, newEmpty(), newEmpty(),
      newTree(nkFormalParams, newEmpty()),
      blk(newTree(nkReturn,
        binOp("*", newIdent("y"), newIntLit(2)))))
    let outerBody = blk(
      declVar("y", binOp("+", newIdent("x"), newIntLit(10))),
      declVar("f", inner),
      newTree(nkReturn, newCall(newIdent("f"))))
    let loopBody = blk(
      assign("s", binOp("+", newIdent("s"),
        newCall(newIdent("outer"), newIdent("i")))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      newTree(nkProc,
        newIdent("outer"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())),
        outerBody),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), loopBody),
      newIdent("s")])
    check asNumber(res) == 10_001_900_000.0

  test "invariant duplicated computation in a hot loop stays exact":
    # x = 3; y = 4; s = 0; i = 0
    # while i < 100000 { s = s + (x * y) + (x * y); i = i + 1 } s
    # (x*y is both CSE-duplicated and LICM-invariant)
    let prod = proc(): Node =
      binOp("*", newIdent("x"), newIdent("y"))
    let body = blk(
      assign("s", binOp("+", binOp("+", newIdent("s"), prod()), prod())),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("x", newIntLit(3)),
      declVar("y", newIntLit(4)),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      newIdent("s")])
    check asNumber(res) == 2400000.0

  test "indirect call through variable in a hot loop stays exact":
    # var f = inc; s = 0; i = 0;
    # while i < 100000 { s = s + f(i); i = i + 1 } s
    # Monomorphic dynamic-slot callee: the call site learns its IC
    # across tiers (direct guarded call once baked).
    let incBody = blk(newTree(nkReturn,
      binOp("+", newIdent("x"), newIntLit(1))))
    let body = blk(
      assign("s", binOp("+", newIdent("s"),
        newCall(newIdent("f"), newIdent("i")))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      newTree(nkProc, newIdent("inc"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), incBody),
      declVar("f", newIdent("inc")),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      newIdent("s")])
    check asNumber(res) == 5_000_050_000.0

  test "int accumulation loop stays exact under int32 specialization":
    # s = 0; i = 0; while i < 100000 { s = s + i; i = i + 1 } s
    let body = blk(
      assign("s", binOp("+", newIdent("s"), newIdent("i"))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      newIdent("s")])
    check asNumber(res) == 4_999_950_000.0

  test "int loop variable accumulated into float stays exact":
    # f = 0.0; i = 0; while i < 100000 { f = f + i; i = i + 1 } f
    # The int loop variable (ioAddI phi) is converted to double for
    # the float addend; the conversion result must honor block-local
    # register allocation when the add reads it.
    let body = blk(
      assign("f", binOp("+", newIdent("f"), newIdent("i"))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("f")], newIdent("float"), newFloatLit(0.0)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      newIdent("f")])
    check asNumber(res) == 4_999_950_000.0

  test "int accumulation overflowing int32 stays exact as double":
    # s = 0; i = 0; while i < 100000 { s = s + 100000; i = i + 1 } s
    # Crosses int32 range mid-loop: int guard deopts, result is the
    # exact double accumulation (all values < 2^53).
    let body = blk(
      assign("s", binOp("+", newIdent("s"), newIntLit(100_000))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(100_000)), body),
      newIdent("s")])
    check asNumber(res) == 10_000_000_000.0

  test "division loop stays floating point":
    # s = 0.0; i = 1; while i <= 10000 { s = s + 7 / 2; i = i + 1 } s
    let body = blk(
      assign("s", binOp("+", newIdent("s"),
        binOp("/", newIntLit(7), newIntLit(2)))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"), newFloatLit(0.0)))),
      declVar("i", newIntLit(1)),
      newTree(nkWhile, binOp("<=", newIdent("i"), newIntLit(10_000)), body),
      newIdent("s")])
    check asNumber(res) == 35000.0

  test "zero times negative keeps negative zero sign":
    # x = 0.0; n = -3; i = 0;
    # while i < 10000 { x = 0 * n; i = i + 1 } 1 / x
    let body = blk(
      assign("x", binOp("*", newIntLit(0), newIdent("n"))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("x")], newIdent("float"), newFloatLit(0.0)))),
      declVar("n", newIntLit(-3)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(10_000)), body),
      binOp("/", newIntLit(1), newIdent("x"))])
    check asNumber(res) == NegInf
