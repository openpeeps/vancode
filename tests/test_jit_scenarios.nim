# Fresh JIT-tier scenario coverage, mined from the legacy
# test_jit_comprehensive / test_jit_register / test_jit_items
# scenario lists and re-pinned by execution outcome on the new
# tiers (interpreter -> Baseline -> optimizing). Every program
# loops far past the tier-up thresholds so OSR/deopt paths run;
# results must stay exact across kind flips and shape changes.

import std/[math, options, strutils, unittest]

import vancode/abi/[instr, types, value]
import vancode/backend/[code as bcode, heap as bheap, vm]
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

proc runProgWithBoom(nodes: seq[Node]): Value =
  ## Friendly pipeline with a `boom()` host proc that always throws,
  ## used to exercise host-call throw routing across tiers.
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  script.addProc(module, "boom", @[], ttyVoid,
    proc (rt: client.Runtime, args: StackView, argc: int): Value =
      raise newException(CatchableError, "kaboom"))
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

proc classifyFloor(ctx: pointer, rt: client.Runtime, callee: Value,
    argc: int32): client.HostIntrinsic {.cdecl.} =
  ## Session intrinsic classifier for the floor-scale scenarios:
  ## maps the registered host proc "floor" to hiFloorDouble.
  if argc != 1 or not isInt32(callee):
    return client.hiNone
  let script = cast[Script](ctx)
  let id = asInt32(callee)
  if script == nil or id < 0 or id >= script.hostProcs.len:
    return client.hiNone
  if script.hostProcs[int(id)].name == "floor":
    client.hiFloorDouble
  else:
    client.hiNone

proc runProgWithFloor(nodes: seq[Node]): Value =
  ## Like runProgWithRoundTrunc, for programs calling floor(x).
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  script.addProc(module, "floor", @[p("x", ttyFloat)], ttyFloat,
    proc (rt: client.Runtime, args: StackView, argc: int): Value =
      initValue(math.floor(args[0].floatVal)))
  let session = newRuntimeSession(script,
    intrinsic = cast[pointer](classifyFloor),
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

proc runProgWithGc(nodes: seq[Node], kind: GcKind,
    arenaThresholdBytes: int): tuple[val: Value,
    session: RuntimeSession] =
  ## Like runProg, but runs in a live session with the given lifetime
  ## policy so tests can inspect heap stats and mode after execution.
  ## The caller owns (and must close) the returned session.
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  let session = newRuntimeSession(script, gcKind = kind,
    arenaThresholdBytes = arenaThresholdBytes)
  check session != nil
  let loaded = session.compileAndLoadModule(module,
    Ast(sourcePath: "test", nodes: nodes))
  let res = session.executeModule(loaded)
  check res.status == runReturn or res.status == runDone
  (res.result, session)

proc runProgWithGcRecord(nodes: seq[Node], kind: GcKind,
    arenaThresholdBytes: int): tuple[seen: seq[string],
    session: RuntimeSession] =
  ## Like runProgWithGc, plus a `record(s)` host proc capturing the
  ## string argument byte-exact. The caller closes the session.
  var seen: seq[string] = @[]
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  discard script.addProc(module, "record",
    @[paramDef("s", ttyString)], ttyVoid,
    proc (rt: client.Runtime, args: StackView, argc: int): Value =
      seen.add(args[0].stringVal)
      emptyValue())
  let session = newRuntimeSession(script, gcKind = kind,
    arenaThresholdBytes = arenaThresholdBytes)
  check session != nil
  let loaded = session.compileAndLoadModule(module,
    Ast(sourcePath: "test", nodes: nodes))
  let res = session.executeModule(loaded)
  check res.status == runReturn or res.status == runDone
  (seen, session)

proc sessionStats(session: RuntimeSession): bheap.HeapStats =
  ## Heap counters for a session runtime. The session runtime lives
  ## in the dynloaded backend; the in-process backend types share
  ## the layout (same sources), so reading stats through a cast is
  ## exact after a `build_lib` rebuild.
  bheap.heapStats(cast[bheap.Runtime](session.rt))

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

  test "two-argument tail recursion stays exact":
    # cd2(n, acc) = n == 0 ? acc : cd2(n - 1, acc + n); cd2(20000, 0)
    # Both computed args are segment-local to the tail-call block;
    # the second arg's arithmetic must not reuse the first arg's
    # register while it is still live for the call.
    let cd2Body = blk(
      newTree(nkIf, binOp("==", newIdent("n"), newIntLit(0)),
        blk(newTree(nkReturn, newIdent("acc")))),
      newTree(nkReturn,
        newCall(newIdent("cd2"),
          binOp("-", newIdent("n"), newIntLit(1)),
          binOp("+", newIdent("acc"), newIdent("n")))))
    let cd2Res = runProg(@[
      newTree(nkProc, newIdent("cd2"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty()),
          newIdentDefs(@[newIdent("acc")], newEmpty())),
        cd2Body),
      newCall(newIdent("cd2"), newIntLit(20_000), newIntLit(0))])
    check asNumber(cd2Res) == 200010000.0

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
      proc (rt: client.Runtime, args: StackView, argc: int): Value =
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

  test "global callee flip after tier-up stays exact":
    # Regression (ARM64): add1 inlines into loop() on the first
    # activation; after the module-global callee flips to sub1 the
    # inline guard misses and the dynamic-call fallback runs. The
    # ARM emitter loaded the helper args (x0/x1) before
    # emitPushRoots, whose slow path clobbers them, so the helper
    # read through garbage pointers and segfaulted.
    #   loop(2000) with add1 == 2001000; add1 = sub1; loop(2000) == 1997000
    let gfAdd1 = blk(newTree(nkReturn,
      binOp("+", newIdent("x"), newIntLit(1))))
    let gfSub1 = blk(newTree(nkReturn,
      binOp("-", newIdent("x"), newIntLit(1))))
    let gfLoopBody = blk(
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIdent("n")), blk(
        assign("s", binOp("+", newIdent("s"),
          newCall(newIdent("add1"), newIdent("i")))),
        assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
      newTree(nkReturn, newIdent("s")))
    let gfRes = runProg(@[
      newTree(nkProc, newIdent("add1"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), gfAdd1),
      newTree(nkProc, newIdent("sub1"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), gfSub1),
      newTree(nkProc, newIdent("loop"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty())), gfLoopBody),
      declVar("a", newCall(newIdent("loop"), newIntLit(2000))),
      assign("add1", newIdent("sub1")),
      declVar("b", newCall(newIdent("loop"), newIntLit(2000))),
      binOp("+", newIdent("a"), newIdent("b"))])
    check asNumber(gfRes) == 3998000.0

  test "negative zero sign survives opt loop":
    # z = 0.0 * -1.0 (negative via var m)
    # must stay -0.0 across tier-up; count 1/z < 0 hits over 20000
    # iterations (expect all 20000).
    let body = blk(
      declVar("z", binOp("*", newFloatLit(0.0), newIdent("m"))),
      newTree(nkIf,
        binOp("<", binOp("/", newFloatLit(1.0), newIdent("z")),
          newFloatLit(0.0)),
        blk(assign("c", binOp("+", newIdent("c"), newIntLit(1))))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("m", newFloatLit(-1.0)),
      declVar("c", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(20_000)), body),
      newIdent("c")])
    check asNumber(res) == 20000.0

  test "negative zero accumulated sign":
    # s += (0.0 * -1.0) x20000 keeps -0.0;
    # final 1/s < 0 must hold (result 1.0), and s == 0.0.
    let body = blk(
      assign("s", binOp("+", newIdent("s"),
        binOp("*", newFloatLit(0.0), newIdent("m")))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("m", newFloatLit(-1.0)),
      declVar("s", binOp("*", newIdent("m"), newFloatLit(0.0))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(20_000)), body),
      binOp("<", binOp("/", newFloatLit(1.0), newIdent("s")),
        newFloatLit(0.0))])
    check asBool(res)

  test "int32 overflow to double stays exact across tiers":
    # big:int = 2000000000; s:float = 0; i:int = 0;
    # while i < 10000 { s = s + (big + big); i = i + 1 } s == 4e13
    # big + big overflows int32 every iteration: the interpreter's
    # intArith stores a double, and the Baseline int fast path must
    # take its overflow-to-double path with the same exact result.
    let ovfBody = blk(
      assign("s", binOp("+", newIdent("s"),
        binOp("+", newIdent("big"), newIdent("big")))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let ovfRes = runProg(@[
      declVar("big", newIntLit(2_000_000_000)),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"), newFloatLit(0.0)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(10_000)), ovfBody),
      newIdent("s")])
    check asNumber(ovfRes) == 4.0e13

  test "number div/mod by zero across tiers":
    # i:int = 0; n:int = 0; d:int = 0; q:float = 0; r:float = 0;
    # while i < 10000 { d = i - 5000; q = 100 / d; r = 100 % d;
    #   if q != q { n = n + 1 } if r != r { n = n + 1 } i = i + 1 } n == 1
    # The frontend lowers / and % to NUMBER ops: / by zero is
    # +Inf (not NaN, so only the mod check fires), % by zero is NaN
    # via numberArith.
    let dzBody = blk(
      assign("d", binOp("-", newIdent("i"), newIntLit(5000))),
      assign("q", binOp("/", newIntLit(100), newIdent("d"))),
      assign("r", binOp("%", newIntLit(100), newIdent("d"))),
      newTree(nkIf, binOp("!=", newIdent("q"), newIdent("q")),
        blk(assign("n", binOp("+", newIdent("n"), newIntLit(1)))),
        blk()),
      newTree(nkIf, binOp("!=", newIdent("r"), newIdent("r")),
        blk(assign("n", binOp("+", newIdent("n"), newIntLit(1)))),
        blk()),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let dzRes = runProg(@[
      declVar("i", newIntLit(0)),
      declVar("n", newIntLit(0)),
      declVar("d", newIntLit(0)),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("q")], newIdent("float"), newFloatLit(0.0)))),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("r")], newIdent("float"), newFloatLit(0.0)))),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(10_000)), dzBody),
      newIdent("n")])
    check asNumber(dzRes) == 1.0

  test "int32 INT_MIN / -1 overflows to double across tiers":
    # a:int = 0 - 2147483647 - 1; b:int = 0 - 1; n:int = 0;
    # s:float = 0; i:int = 0;
    # while i < 10000 { s = s + (a / b); n = n + (a % b); i = i + 1 }
    # s + n == 21474836480000.0 (a / b = 2147483648.0, a % b = 0)
    let minBody = blk(
      assign("s", binOp("+", newIdent("s"),
        binOp("/", newIdent("a"), newIdent("b")))),
      assign("n", binOp("+", newIdent("n"),
        binOp("%", newIdent("a"), newIdent("b")))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let minRes = runProg(@[
      declVar("a", binOp("-",
        binOp("-", newIntLit(0), newIntLit(2147483647)), newIntLit(1))),
      declVar("b", binOp("-", newIntLit(0), newIntLit(1))),
      declVar("n", newIntLit(0)),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"), newFloatLit(0.0)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(10_000)), minBody),
      binOp("+", newIdent("s"), newIdent("n"))])
    check asNumber(minRes) == 21474836480000.0

  test "allocation in call-free blocks stays exact":
    # proc helper(x) { return x + 1 }
    # s:float = 0; i:int = 0;
    # while i < 2000 { s = s + helper(i);
    #   acc:float = 0; j:int = 0;
    #   while j < 500 { acc = acc + j * 0.5; j = j + 1 }
    #   s = s + acc; i = i + 1 } s == 126751000.0
    # The outer body calls helper (ioCall/inline guard) while the
    # inner loop is call-free: block-local register allocation is
    # enabled per block, so the inner blocks allocate while the
    # calling blocks stay spill-only. Exactness across tiers pins
    # both halves (no clobbered doubles across the call).
    let helperBody = blk(newTree(nkReturn,
      binOp("+", newIdent("x"), newIntLit(1))))
    let innerBody = blk(
      assign("acc", binOp("+", newIdent("acc"),
        binOp("*", newIdent("j"), newFloatLit(0.5)))),
      assign("j", binOp("+", newIdent("j"), newIntLit(1))))
    let outerBody = blk(
      assign("s", binOp("+", newIdent("s"),
        newCall(newIdent("helper"), newIdent("i")))),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("acc")], newIdent("float"),
          newFloatLit(0.0)))),
      declVar("j", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("j"), newIntLit(500)), innerBody),
      assign("s", binOp("+", newIdent("s"), newIdent("acc"))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let allocRes = runProg(@[
      newTree(nkProc, newIdent("helper"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), helperBody),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"), newFloatLit(0.0)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(2000)), outerBody),
      newIdent("s")])
    check asNumber(allocRes) == 126751000.0

  test "segment allocation around calls stays exact":
    # proc h(x) { return x * 0.5 }
    # s:float = 0; i = 0;
    # while i < 5000 {
    #   s = s + h(i * 3.0) * 2.0 + h((i + 1) * 0.25)
    #   i = i + 1 } s == 39055312.5
    # The loop body block contains ioCalls between segments of
    # double arithmetic: values defined and consumed inside one
    # segment may take registers, phis crossing calls stay
    # spill-resident, and pre-clobber sync keeps snapshots exact.
    let hBody = blk(newTree(nkReturn,
      binOp("*", newIdent("x"), newFloatLit(0.5))))
    let segBody = blk(
      assign("s", binOp("+", newIdent("s"),
        binOp("+",
          binOp("*",
            newCall(newIdent("h"),
              binOp("*", newIdent("i"), newFloatLit(3.0))),
            newFloatLit(2.0)),
          newCall(newIdent("h"),
            binOp("*", binOp("+", newIdent("i"), newIntLit(1)),
              newFloatLit(0.25)))))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let segRes = runProg(@[
      newTree(nkProc, newIdent("h"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), hBody),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"),
          newFloatLit(0.0)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(5000)), segBody),
      newIdent("s")])
    check asNumber(segRes) == 39055312.5

  test "segment-local NaN through a call stays NaN":
    # proc idf(x) { return x }
    # nan:float = 0; i = 0;
    # while i < 5000 {
    #   nan = idf(zero(i) / zero(i)); i = i + 1 } nan is NaN
    # The 0.0/0.0 argument is computed segment-locally and boxed
    # for the call; raw NaN payloads must purify at the boundary.
    proc mkZ(): Node =
      binOp("-", binOp("*", newIdent("i"), newFloatLit(1.0)),
        binOp("*", newIdent("i"), newFloatLit(1.0)))
    let idfBody = blk(newTree(nkReturn, newIdent("x")))
    let nanBody = blk(
      assign("nan", newCall(newIdent("idf"), binOp("/", mkZ(), mkZ()))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let nanRes = runProg(@[
      newTree(nkProc, newIdent("idf"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), idfBody),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("nan")], newIdent("float"),
          newFloatLit(0.0)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(5000)), nanBody),
      newIdent("nan")])
    check isNumber(nanRes)
    check asNumber(nanRes) != asNumber(nanRes)

  test "callee flip with segment-local call arg stays exact":
    # proc apply(fn, n) { s:float=0; i=0;
    #   while i<n { s += fn(i * 1.0) * 2.0; i++ } return s }
    # apply(inc, 4000) + apply(dbl, 4000) == 47996000. The arg is
    # computed in the same block as the clobbering call; the flip
    # deopts at the header and rebinds the site callee mid-run, so
    # snapshot reads of the synced segment values must stay exact.
    let incBody3 = blk(newTree(nkReturn,
      binOp("+", newIdent("x"), newIntLit(1))))
    let dblBody3 = blk(newTree(nkReturn,
      binOp("*", newIdent("x"), newIntLit(2))))
    let applyBody3 = blk(
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"),
          newFloatLit(0.0)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIdent("n")), blk(
        assign("s", binOp("+", newIdent("s"),
          binOp("*",
            newCall(newIdent("fn"),
              binOp("*", newIdent("i"), newFloatLit(1.0))),
            newFloatLit(2.0)))),
        assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
      newTree(nkReturn, newIdent("s")))
    let flipSegRes = runProg(@[
      newTree(nkProc, newIdent("inc"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), incBody3),
      newTree(nkProc, newIdent("dbl"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), dblBody3),
      newTree(nkProc, newIdent("apply"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("fn")], newEmpty()),
          newIdentDefs(@[newIdent("n")], newEmpty())),
        applyBody3),
      binOp("+",
        newCall(newIdent("apply"), newIdent("inc"), newIntLit(4000)),
        newCall(newIdent("apply"), newIdent("dbl"), newIntLit(4000)))])
    check asNumber(flipSegRes) == 47996000.0

  test "crossing double reloads after call and throw snapshot exact":
    # proc risky(x) { if x == 1234 { throw 9 }
    #   d:float = x*1.5 + 0.25; d = d*2.0 + d*3.0 + d; return x + d*0.0 }
    # proc f(n) { s:float = 0; base:float = 0; i = 0
    #   while i < n {
    #     try { base = i*1.5 + 0.25
    #           s = s + risky(i) + base + base*2.0 }
    #     catch e { s = s + base*3.0 + e }
    #     i = i + 1 }
    #   return s }
    # f(5000)
    # base is defined before the call, used twice after it on the
    # normal path (phase-6 crossing allocation: pre-spill before
    # the call, reload after it), and read in catch on the throw
    # iteration, where the snapshot must materialize the
    # pre-spilled value instead of the callee-clobbered register.
    let riskyBody4 = blk(
      newTree(nkIf, binOp("==", newIdent("x"), newIntLit(1234)),
        blk(newTree(nkThrow, newIntLit(9)))),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("d")], newIdent("float"),
          binOp("+", binOp("*", newIdent("x"), newFloatLit(1.5)),
            newFloatLit(0.25))))),
      assign("d", binOp("+",
        binOp("+", binOp("*", newIdent("d"), newFloatLit(2.0)),
          binOp("*", newIdent("d"), newFloatLit(3.0))),
        newIdent("d"))),
      newTree(nkReturn, binOp("+", newIdent("x"),
        binOp("*", newIdent("d"), newFloatLit(0.0)))))
    let tryBody4 = blk(
      assign("base", binOp("+", binOp("*", newIdent("i"),
        newFloatLit(1.5)), newFloatLit(0.25))),
      assign("s", binOp("+",
        binOp("+", binOp("+", newIdent("s"),
          newCall(newIdent("risky"), newIdent("i"))),
          newIdent("base")),
        binOp("*", newIdent("base"), newFloatLit(2.0)))))
    let catchBody4 = blk(
      assign("s", binOp("+",
        binOp("+", newIdent("s"),
          binOp("*", newIdent("base"), newFloatLit(3.0))),
        newIdent("e"))))
    let fBody4 = blk(
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"),
          newFloatLit(0.0)))),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("base")], newIdent("float"),
          newFloatLit(0.0)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIdent("n")), blk(
        newTree(nkTry, tryBody4, newIdent("e"), catchBody4, newEmpty()),
        assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
      newTree(nkReturn, newIdent("s")))
    let crossRes = runProg(@[
      newTree(nkProc, newIdent("risky"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), riskyBody4),
      newTree(nkProc, newIdent("f"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty())), fBody4),
      newCall(newIdent("f"), newIntLit(5000))])
    var expected4 = 0.0
    for i in 0 ..< 5000:
      let b4 = float64(i) * 1.5 + 0.25
      if i == 1234:
        expected4 = expected4 + b4 * 3.0 + 9.0
      else:
        expected4 = (expected4 + float64(i) + b4) + b4 * 2.0
    check asNumber(crossRes) == expected4

  test "floor of scaled int loop var stays exact (negatives)":
    # proc f(n) { s:float = 0; x = -10000; i = 0
    #   while i < n { if x - floor(x / 2) * 2 == 0 { s += x }
    #                 else { s += 1 }
    #                 x = x + 1; i = i + 1 }
    #   return s }
    # f(20000)
    # The int32-origin x phi lets specializeFloorScales rewrite
    # floor(x / 2) to x >> 1 and the *2 to << 1 across tier-up,
    # including negative odd x (arithmetic shift == floor).
    let parity = binOp("==",
      binOp("-", newIdent("x"),
        binOp("*",
          newCall(newIdent("floor"),
            binOp("/", newIdent("x"), newIntLit(2))),
          newIntLit(2))),
      newIntLit(0))
    let fBody5 = blk(
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"),
          newFloatLit(0.0)))),
      declVar("x", binOp("-", newIntLit(0), newIntLit(10_000))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIdent("n")), blk(
        newTree(nkIf, parity,
          blk(assign("s", binOp("+", newIdent("s"), newIdent("x")))),
          blk(assign("s", binOp("+", newIdent("s"), newIntLit(1))))),
        assign("x", binOp("+", newIdent("x"), newIntLit(1))),
        assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
      newTree(nkReturn, newIdent("s")))
    let negRes = runProgWithFloor(@[
      newTree(nkProc, newIdent("f"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty())), fBody5),
      newCall(newIdent("f"), newIntLit(20_000))])
    var expected5 = 0.0
    var xm5 = -10000.0
    for i in 0 ..< 20_000:
      if xm5 - math.floor(xm5 / 2.0) * 2.0 == 0.0:
        expected5 += xm5
      else:
        expected5 += 1.0
      xm5 += 1.0
    check asNumber(negRes) == expected5

  test "floor scale rewrite deopts exact on float flip":
    # proc f(n) { s:float = 0; x = -10000; i = 0
    #   while i < n { if x - floor(x / 2) * 2 == 0 { s += x }
    #                 else { s += 1 }
    #                 x = x + 1
    #                 if i % 5000 == 4999 { x = x + 0.5 }
    #                 i = i + 1 }
    #   return s }
    # f(20000)
    # x turns non-integral periodically: the shift rewrite's
    # int32 guard must deopt to the exact double computation.
    let parity2 = binOp("==",
      binOp("-", newIdent("x"),
        binOp("*",
          newCall(newIdent("floor"),
            binOp("/", newIdent("x"), newIntLit(2))),
          newIntLit(2))),
      newIntLit(0))
    let flip2 = newTree(nkIf,
      binOp("==", binOp("%", newIdent("i"), newIntLit(5000)),
        newIntLit(4999)),
      blk(assign("x", binOp("+", newIdent("x"), newFloatLit(0.5)))))
    let fBody6 = blk(
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"),
          newFloatLit(0.0)))),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("x")], newIdent("float"),
          binOp("-", newFloatLit(0.0), newFloatLit(10_000.0))))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIdent("n")), blk(
        newTree(nkIf, parity2,
          blk(assign("s", binOp("+", newIdent("s"), newIdent("x")))),
          blk(assign("s", binOp("+", newIdent("s"), newIntLit(1))))),
        assign("x", binOp("+", newIdent("x"), newIntLit(1))),
        flip2,
        assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
      newTree(nkReturn, newIdent("s")))
    let flipRes = runProgWithFloor(@[
      newTree(nkProc, newIdent("f"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty())), fBody6),
      newCall(newIdent("f"), newIntLit(20_000))])
    var expected6 = 0.0
    var xm6 = -10000.0
    for i in 0 ..< 20_000:
      if xm6 - math.floor(xm6 / 2.0) * 2.0 == 0.0:
        expected6 += xm6
      else:
        expected6 += 1.0
      xm6 += 1.0
      if i mod 5000 == 4999:
        xm6 += 0.5
    check asNumber(flipRes) == expected6

  test "skipped pow2 multiply recomputes exact on guard fail":
    # proc len2(n) { x:any = n; len = 0
    #   while x > 1 { if force == 1 { x = x / 2 }
    #                 else { if x - floor(x / 2) * 2 == 0 { x = x / 2 }
    #                        else { x = x * 3 + 1 } }
    #                 len = len + 1 }
    #   return len }
    # force:any = 0; total = 0; i = 0
    # while i < 2000 { if i == 999 { force = 1 }
    #                  total = total + len2(837799); i = i + 1 }
    # total == 543496
    # The loop tiers up on integral collatz steps (x phi demanded
    # otInt32, even path is mul-by-0.5 feeding a fused guard whose
    # multiply emission is skipped). From call 1000 the force
    # branch feeds odd x through x / 2: the fused guard fails and
    # its cold recompute must materialize the exact fractional
    # double for the deopt snapshot (a floored snapshot would
    # shorten every remaining trajectory by one step).
    let parity8 = binOp("==",
      binOp("-", newIdent("x"),
        binOp("*",
          newCall(newIdent("floor"),
            binOp("/", newIdent("x"), newIntLit(2))),
          newIntLit(2))),
      newIntLit(0))
    let len2Body8 = blk(
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("x")], newIdent("any"), newIdent("n")))),
      declVar("len", newIntLit(0)),
      newTree(nkWhile, binOp(">", newIdent("x"), newIntLit(1)), blk(
        newTree(nkIf, binOp("==", newIdent("force"), newIntLit(1)),
          blk(assign("x", binOp("/", newIdent("x"), newIntLit(2)))),
          blk(newTree(nkIf, parity8,
            blk(assign("x", binOp("/", newIdent("x"), newIntLit(2)))),
            blk(assign("x", binOp("+",
              binOp("*", newIdent("x"), newIntLit(3)),
              newIntLit(1))))))),
        assign("len", binOp("+", newIdent("len"), newIntLit(1))))),
      newTree(nkReturn, newIdent("len")))
    let skipRes = runProgWithFloor(@[
      newTree(nkProc, newIdent("len2"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty())), len2Body8),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("force")], newIdent("any"),
          newIntLit(0)))),
      declVar("total", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(2000)), blk(
        newTree(nkIf, binOp("==", newIdent("i"), newIntLit(999)),
          blk(assign("force", newIntLit(1)))),
        assign("total", binOp("+", newIdent("total"),
          newCall(newIdent("len2"), newIntLit(837_799)))),
        assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
      newIdent("total")])
    var expected9 = 0
    for call in 0 ..< 2000:
      var xm9 = 837799.0
      let force9 = call >= 999
      while xm9 > 1.0:
        if force9:
          xm9 = xm9 / 2.0
        elif xm9 - math.floor(xm9 / 2.0) * 2.0 == 0.0:
          xm9 = xm9 / 2.0
        else:
          xm9 = xm9 * 3.0 + 1.0
        inc expected9
    check asNumber(skipRes) == float64(expected9)

  test "restart-if loop phi edges stay exact":
    # proc f(n) { s:float = 0; x:any = 837799; i = 0
    #   while i < n { if x <= 1 { x = 837799 }
    #                 if x - floor(x / 2) * 2 == 0 { x = x / 2 }
    #                 else { x = x * 3 + 1 }
    #                 s = s + x; i = i + 1 }
    #   return s }
    # f(6000)
    # The reset block is jump-only after const hoisting and the
    # branch block edges directly to the merge block: bypassing
    # the reset block would merge both branch edges into the
    # merge (succCount 1 at a branch, ambiguous phi incomings)
    # and fail emission. The bypass must decline here.
    let parity9 = binOp("==",
      binOp("-", newIdent("x"),
        binOp("*",
          newCall(newIdent("floor"),
            binOp("/", newIdent("x"), newIntLit(2))),
          newIntLit(2))),
      newIntLit(0))
    let fBody9 = blk(
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"),
          newFloatLit(0.0)))),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("x")], newIdent("any"),
          newIntLit(837_799)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIdent("n")), blk(
        newTree(nkIf, binOp("<=", newIdent("x"), newIntLit(1)),
          blk(assign("x", newIntLit(837_799)))),
        newTree(nkIf, parity9,
          blk(assign("x", binOp("/", newIdent("x"), newIntLit(2)))),
          blk(assign("x", binOp("+",
            binOp("*", newIdent("x"), newIntLit(3)),
            newIntLit(1))))),
        assign("s", binOp("+", newIdent("s"), newIdent("x"))),
        assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
      newTree(nkReturn, newIdent("s")))
    let restartRes = runProgWithFloor(@[
      newTree(nkProc, newIdent("f"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty())), fBody9),
      newCall(newIdent("f"), newIntLit(6000))])
    var expected10 = 0.0
    var xm10 = 837799.0
    for i in 0 ..< 6000:
      if xm10 <= 1.0:
        xm10 = 837799.0
      if xm10 - math.floor(xm10 / 2.0) * 2.0 == 0.0:
        xm10 = xm10 / 2.0
      else:
        xm10 = xm10 * 3.0 + 1.0
      expected10 += xm10
    check asNumber(restartRes) == expected10

  test "hoisted guard cell reloads on dynamic fallback rebind":
    # proc a(x) { return x }
    # proc b(x) { if x == 10000 { f = a } return x + 100 }
    # f = a; s = 0; i = 0
    # while i < 20000 { s = s + f(i); i = i + 1 }
    # f = b; i = 0
    # while i < 20000 { s = s + f(i); i = i + 1 }
    # s
    # Phase 1 tiers up with the guard embedding `a` and the cell
    # load hoisted to the loop preheader. Phase 2 mismatches to
    # `b`; `b` rebinds f = a mid-loop, after which the dynamic
    # fallback must call the current cell (`a`), not the hoisted
    # `b` cell.
    let aBody7 = blk(newTree(nkReturn, newIdent("x")))
    let bBody7 = blk(
      newTree(nkIf, binOp("==", newIdent("x"), newIntLit(10_000)),
        blk(assign("f", newIdent("a")))),
      newTree(nkReturn, binOp("+", newIdent("x"), newIntLit(100))))
    proc mkLoop7(): Node =
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(20_000)), blk(
        assign("s", binOp("+", newIdent("s"),
          newCall(newIdent("f"), newIdent("i")))),
        assign("i", binOp("+", newIdent("i"), newIntLit(1)))))
    let rebindRes = runProg(@[
      newTree(nkProc, newIdent("a"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), aBody7),
      newTree(nkProc, newIdent("b"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), bBody7),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("f")], newIdent("any"), newIdent("a")))),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      mkLoop7(),
      assign("f", newIdent("b")),
      assign("i", newIntLit(0)),
      mkLoop7(),
      newIdent("s")])
    var expected7 = 0.0
    for i in 0 ..< 20_000:
      expected7 += float64(i)
    for i in 0 ..< 20_000:
      if i <= 10_000:
        expected7 += float64(i + 100)
      else:
        expected7 += float64(i)
    check asNumber(rebindRes) == expected7

  test "unsigned xorshift sequence stays exact":
    # var xs = 123456789;
    # proc xrand() { xs = xs ^ (xs << 13); xs = xs ^ (xs >>> 17);
    #   xs = xs ^ (xs << 5); return (xs >>> 0) / 4294967296 }
    # s:float = 0; i = 0; while i < 50000 { s = s + xrand(); i++ } s
    # Exercises the otUInt32/ioUShrI path and its guard/box
    # conversions across tier-up and inlining.
    let xrBody = blk(
      assign("xs", binOp("^", newIdent("xs"),
        binOp("<<", newIdent("xs"), newIntLit(13)))),
      assign("xs", binOp("^", newIdent("xs"),
        binOp(">>>", newIdent("xs"), newIntLit(17)))),
      assign("xs", binOp("^", newIdent("xs"),
        binOp("<<", newIdent("xs"), newIntLit(5)))),
      newTree(nkReturn, binOp("/",
        binOp(">>>", newIdent("xs"), newIntLit(0)),
        newFloatLit(4294967296.0))))
    let xrRes = runProg(@[
      declVar("xs", newIntLit(123456789)),
      newTree(nkProc, newIdent("xrand"), newEmpty(),
        newTree(nkFormalParams, newEmpty()), xrBody),
      newTree(nkVar, newTree(nkBlock,
        newIdentDefs([newIdent("s")], newIdent("float"),
          newFloatLit(0.0)))),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(50_000)), blk(
        assign("s", binOp("+", newIdent("s"), newCall(newIdent("xrand")))),
        assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
      newIdent("s")])
    var expected = 0.0
    var xsState = int32(123456789)
    for i in 0 ..< 50_000:
      xsState = xsState xor (xsState shl 13)
      xsState = xsState xor cast[int32](cast[uint32](xsState) shr 17)
      xsState = xsState xor (xsState shl 5)
      expected += float64(cast[uint32](xsState)) / 4294967296.0
    check asNumber(xrRes) == expected

  test "depth-2 inlining stays exact":
    # proc leaf(x) { return x + 1 }
    # proc mid(x) { return leaf(x) * 2 }
    # s = 0; i = 0; while i < 10000 { s = s + mid(i); i = i + 1 }
    # s == sum (i+1)*2 == 100010000. mid inlines into the loop body
    # and leaf inlines inside mid (nesting depth 2); both guards hit.
    let leafBody = blk(newTree(nkReturn,
      binOp("+", newIdent("x"), newIntLit(1))))
    let midBody = blk(newTree(nkReturn,
      binOp("*", newCall(newIdent("leaf"), newIdent("x")),
        newIntLit(2))))
    let d2Body = blk(
      assign("s", binOp("+", newIdent("s"),
        newCall(newIdent("mid"), newIdent("i")))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let d2Res = runProg(@[
      newTree(nkProc, newIdent("leaf"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), leafBody),
      newTree(nkProc, newIdent("mid"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), midBody),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(10000)), d2Body),
      newIdent("s")])
    check asNumber(d2Res) == 100010000.0

  test "depth-2 inlining with callee flip stays exact":
    # proc leaf(x) { return x + 1 }
    # proc dbl(x) { return x * 2 }
    # proc mid(fn, x) { return fn(x) * 2 }
    # proc apply(fn, n) { s = 0; i = 0;
    #   while i < n { s = s + mid(fn, i); i = i + 1 } return s }
    # apply(leaf, 5000) + apply(dbl, 5000) == 74995000.
    # First activation inlines mid and leaf (depth 2, inner guard
    # hits); the second flips the inner callee to dbl, so the inner
    # guard mismatches and the dynamic-call fallback must produce
    # the exact result while the outer inline stays in place.
    let leafBody2 = blk(newTree(nkReturn,
      binOp("+", newIdent("x"), newIntLit(1))))
    let dblBody2 = blk(newTree(nkReturn,
      binOp("*", newIdent("x"), newIntLit(2))))
    let midBody2 = blk(newTree(nkReturn,
      binOp("*", newCall(newIdent("fn"), newIdent("x")),
        newIntLit(2))))
    let applyBody2 = blk(
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIdent("n")), blk(
        assign("s", binOp("+", newIdent("s"),
          newCall(newIdent("mid"), newIdent("fn"), newIdent("i")))),
        assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
      newTree(nkReturn, newIdent("s")))
    let flip2Res = runProg(@[
      newTree(nkProc, newIdent("leaf"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), leafBody2),
      newTree(nkProc, newIdent("dbl"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())), dblBody2),
      newTree(nkProc, newIdent("mid"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("fn")], newEmpty()),
          newIdentDefs(@[newIdent("x")], newEmpty())), midBody2),
      newTree(nkProc, newIdent("apply"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("fn")], newEmpty()),
          newIdentDefs(@[newIdent("n")], newEmpty())), applyBody2),
      binOp("+",
        newCall(newIdent("apply"), newIdent("leaf"), newIntLit(5000)),
        newCall(newIdent("apply"), newIdent("dbl"), newIntLit(5000)))])
    check asNumber(flip2Res) == 74995000.0

  # Raw-bytecode helpers for the typed int32 opcodes: no frontend
  # emits them today (the bare frontend lowers + - * / % to NUMBER
  # ops and the optimizing tier re-specializes), so they are
  # exercised the way a C host drives them, through the ffi/client
  # C ABI, like examples/imgfilter.
  proc emitRaw(ins: var seq[Instr], op: OpcodeId, dst, a, b: int32,
      imm: int64): int32 =
    result = int32(ins.len)
    ins.add Instr(op: op, dst: dst, a: a, b: b, imm: imm, key: KeyId(0),
      site: result, flags: 0'u32)

  proc runRawIns(rt: client.Runtime, state: pointer, id: uint64,
      ins: seq[Instr], frameSize: int, runs: int): tuple[result: Value,
      status: int32] =
    var insCopy = ins
    let unlinked = client.createUnlinked(
      cast[pointer](addr insCopy[0]), int64(insCopy.len), 0,
      int64(frameSize), 0, false)
    let cb = client.createCodeBlock(rt, id, unlinked, nil, 0)
    check cb != nil
    let fn = bcode.newFunctionForCode(cast[bheap.Runtime](rt),
      cast[bcode.CodeBlock](cb))
    result = (emptyValue(), runError)
    for _ in 0 ..< runs:
      result = client.executeFunction(state, fn, [])
    client.destroyCodeBlock(rt, cb)
    client.destroyUnlinked(unlinked)

  test "raw int32 loop tiers up through Baseline (no fallback)":
    # acc = (acc + (1000 / (i % 7 + 1)) * 3 + i) % 1000 per iteration
    # over 200,000 iterations, all in typed int32 opcodes. Before
    # the Baseline int fast paths this fell back to the interpreter
    # on iteration one and the optimizing tier never installed.
    # (All operands stay non-negative so the opt ioModI negative-zero
    # guard never deopts here and backs the tier off.)
    let rt = client.newRuntime()
    let state = client.createRunState(rt)
    # slots: 0 i, 1 acc, 2 t, 3 q, 4 tmp, 5 cond, 6 k7, 7 k1000,
    #        8 k1, 9 k3, 10 limit
    var ins: seq[Instr] = @[]
    discard emitRaw(ins, opLoadInt32, 0, -1, -1, 0)
    discard emitRaw(ins, opLoadInt32, 1, -1, -1, 0)
    discard emitRaw(ins, opLoadInt32, 6, -1, -1, 7)
    discard emitRaw(ins, opLoadInt32, 7, -1, -1, 1000)
    discard emitRaw(ins, opLoadInt32, 8, -1, -1, 1)
    discard emitRaw(ins, opLoadInt32, 9, -1, -1, 3)
    discard emitRaw(ins, opLoadInt32, 10, -1, -1, 200000)
    let header = int32(ins.len)
    discard emitRaw(ins, opLoopHint, -1, -1, -1, 1)
    discard emitRaw(ins, opLt, 5, 0, 10, 0)
    let jfExit = emitRaw(ins, opJumpIfFalse, -1, 5, -1, -1)
    discard emitRaw(ins, opModInt32, 2, 0, 6, 0)
    discard emitRaw(ins, opAddInt32, 2, 2, 8, 0)
    discard emitRaw(ins, opDivInt32, 3, 7, 2, 0)
    discard emitRaw(ins, opMulInt32, 4, 3, 9, 0)
    discard emitRaw(ins, opAddInt32, 1, 1, 4, 0)
    discard emitRaw(ins, opAddInt32, 1, 1, 0, 0)
    discard emitRaw(ins, opModInt32, 1, 1, 7, 0)
    discard emitRaw(ins, opAddInt32, 0, 0, 8, 0)
    discard emitRaw(ins, opJump, -1, -1, -1, int64(header))
    ins[int(jfExit)].imm = int64(ins.len)
    discard emitRaw(ins, opReturn, -1, 1, -1, 0)

    var racc: int64 = 0
    for i in 0 ..< 200000:
      let t = (int64(i) mod 7) + 1
      racc = (racc + (1000 div t) * 3 + int64(i)) mod 1000

    let unlinked = client.createUnlinked(cast[pointer](addr ins[0]),
      int64(ins.len), 0, 11, 0, false)
    let cb = client.createCodeBlock(rt, 9701, unlinked, nil, 0)
    check cb != nil
    let fn = bcode.newFunctionForCode(cast[bheap.Runtime](rt),
      cast[bcode.CodeBlock](cb))
    var status: int32 = runError
    var result = emptyValue()
    for _ in 0 ..< 3:
      (result, status) = client.executeFunction(state, fn, [])
      check status == runReturn
      check isInt32(result) and asInt32(result) == int32(racc)
    check cast[bcode.CodeBlock](cb).optCode != nil
    client.destroyRunState(state)
    client.destroyCodeBlock(rt, cb)
    client.destroyUnlinked(unlinked)
    client.destroyRuntime(rt)

  test "raw int32 overflow and div-by-zero paths":
    let rt = client.newRuntime()
    let state = client.createRunState(rt)
    # 2000000000 + 2000000000 overflows int32 -> double 4e9.
    var ovf: seq[Instr] = @[]
    discard emitRaw(ovf, opLoadInt32, 0, -1, -1, 2000000000)
    discard emitRaw(ovf, opLoadInt32, 1, -1, -1, 2000000000)
    discard emitRaw(ovf, opAddInt32, 2, 0, 1, 0)
    discard emitRaw(ovf, opReturn, -1, 2, -1, 0)
    for _ in 0 ..< 3:
      let (r, st) = runRawIns(rt, state, 9702, ovf, 3, 1)
      check st == runReturn
      check isDouble(r) and asDouble(r) == 4.0e9
    # 100 / 0 and 100 % 0 -> NaN doubles.
    var dz: seq[Instr] = @[]
    discard emitRaw(dz, opLoadInt32, 0, -1, -1, 100)
    discard emitRaw(dz, opLoadInt32, 1, -1, -1, 0)
    discard emitRaw(dz, opDivInt32, 2, 0, 1, 0)
    discard emitRaw(dz, opReturn, -1, 2, -1, 0)
    for _ in 0 ..< 3:
      let (r, st) = runRawIns(rt, state, 9703, dz, 3, 1)
      check st == runReturn
      check isDouble(r) and asDouble(r) != asDouble(r)
    var mz: seq[Instr] = @[]
    discard emitRaw(mz, opLoadInt32, 0, -1, -1, 100)
    discard emitRaw(mz, opLoadInt32, 1, -1, -1, 0)
    discard emitRaw(mz, opModInt32, 2, 0, 1, 0)
    discard emitRaw(mz, opReturn, -1, 2, -1, 0)
    for _ in 0 ..< 3:
      let (r, st) = runRawIns(rt, state, 9704, mz, 3, 1)
      check st == runReturn
      check isDouble(r) and asDouble(r) != asDouble(r)
    # INT_MIN / -1 -> double 2147483648.0; INT_MIN % -1 -> int32 0.
    var mn: seq[Instr] = @[]
    discard emitRaw(mn, opLoadInt32, 0, -1, -1, 0)
    discard emitRaw(mn, opLoadInt32, 1, -1, -1, 2147483647)
    discard emitRaw(mn, opSubInt32, 0, 0, 1, 0)
    discard emitRaw(mn, opLoadInt32, 1, -1, -1, 1)
    discard emitRaw(mn, opSubInt32, 0, 0, 1, 0)
    # slot0 = INT_MIN; slot1 = -1 loaded directly
    discard emitRaw(mn, opLoadInt32, 1, -1, -1, -1)
    discard emitRaw(mn, opDivInt32, 2, 0, 1, 0)
    discard emitRaw(mn, opReturn, -1, 2, -1, 0)
    for _ in 0 ..< 3:
      let (r, st) = runRawIns(rt, state, 9705, mn, 3, 1)
      check st == runReturn
      check isDouble(r) and asDouble(r) == 2147483648.0
    var mr: seq[Instr] = @[]
    discard emitRaw(mr, opLoadInt32, 0, -1, -1, 0)
    discard emitRaw(mr, opLoadInt32, 1, -1, -1, 2147483647)
    discard emitRaw(mr, opSubInt32, 0, 0, 1, 0)
    discard emitRaw(mr, opLoadInt32, 1, -1, -1, 1)
    discard emitRaw(mr, opSubInt32, 0, 0, 1, 0)
    discard emitRaw(mr, opLoadInt32, 1, -1, -1, -1)
    discard emitRaw(mr, opModInt32, 2, 0, 1, 0)
    discard emitRaw(mr, opReturn, -1, 2, -1, 0)
    for _ in 0 ..< 3:
      let (r, st) = runRawIns(rt, state, 9706, mr, 3, 1)
      check st == runReturn
      check isInt32(r) and asInt32(r) == 0
    client.destroyRunState(state)
    client.destroyRuntime(rt)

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

  test "try/finally before tiered loops stays exact":
    # Regression (ARM64): the finally-only handler encodes its save
    # slot in the catch-slot sign bit; Baseline emission used a
    # single-slice `mov w3, catchSlot` immediate that Dynasm
    # rejects, surfacing as a hard runError at tier-up.
    # sum = 0
    # try { while true { break } } finally { sum = sum + 1 }
    # k = 0; while k < 5 { i = 0; while i < 260 { sum = sum + i; i = i + 1 } k = k + 1 }
    # sum == 168351
    let tryFin = newTree(nkTry,
      blk(newTree(nkWhile, newBoolLit(true), blk(newTree(nkBreak)))),
      newEmpty(), newEmpty(),
      blk(assign("sum", binOp("+", newIdent("sum"), newIntLit(1)))))
    let innerBody = blk(
      assign("sum", binOp("+", newIdent("sum"), newIdent("i"))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let outerBody = blk(
      assign("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(260)), innerBody),
      assign("k", binOp("+", newIdent("k"), newIntLit(1))))
    let res = runProg(@[
      declVar("sum", newIntLit(0)),
      tryFin,
      declVar("k", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("k"), newIntLit(5)), outerBody),
      newIdent("sum")])
    check asNumber(res) == 168351.0

  test "host throw inside try in a function loop stays exact":
    # proc f() { n = 0; i = 0
    #   while i < 20000 { try { boom() } catch e { n = n + 1 } i = i + 1 }
    #   return n }
    # f() == 20000
    let loopBody = blk(
      newTree(nkTry,
        blk(newCall(newIdent("boom"))),
        newIdent("e"),
        blk(assign("n", binOp("+", newIdent("n"), newIntLit(1)))),
        newEmpty()),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let fnBody = blk(
      declVar("n", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(20_000)),
        loopBody),
      newTree(nkReturn, newIdent("n")))
    let res = runProgWithBoom(@[
      newTree(nkProc,
        newIdent("f"), newEmpty(),
        newTree(nkFormalParams, newEmpty()), fnBody),
      newCall(newIdent("f"))])
    check asNumber(res) == 20_000.0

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

  test "accessor get/set hot loop stays exact across tiers":
    # var store = 0
    # proc accGet() { return store }
    # proc accSet(v) { store = v }
    # o = { get x: accGet, set x: accSet }
    # s = 0; i = 0; while i < 20000 { o.x = i; s = s + o.x; i = i + 1 } s
    # Accessor reads/writes invoke the getter/setter in every tier
    # (interpreter, Baseline slow helper, optimizing generic helper);
    # shape-keyed fast paths must never return/store the descriptor.
    let getBody = blk(newTree(nkReturn, newIdent("store")))
    let setBody = blk(assign("store", newIdent("v")))
    let loopBody = blk(
      assign2(newTree(nkDot, newIdent("o"), newIdent("x")),
        newIdent("i")),
      assign("s", binOp("+", newIdent("s"),
        newTree(nkDot, newIdent("o"), newIdent("x")))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res = runProg(@[
      declVar("store", newIntLit(0)),
      newTree(nkProc, newIdent("accGet"), newEmpty(),
        newTree(nkFormalParams, newEmpty()), getBody),
      newTree(nkProc, newIdent("accSet"), newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("v")], newEmpty())), setBody),
      declVar("o", newTree(nkObjectStorage,
        newTree(nkObjAccessor, newIdent("x"), newIdent("accGet"),
          newEmpty()),
        newTree(nkObjAccessor, newIdent("x"), newEmpty(),
          newIdent("accSet")))),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(20_000)),
        loopBody),
      newIdent("s")])
    check asNumber(res) == 199990000.0

  test "throwing getter stays catchable across tiers":
    # proc boomGet() { throw 7 }
    # o = { get x: boomGet }
    # s = 0; i = 0
    # while i < 20000 { try { s = s + o.x } catch e { s = s + 1 } i = i + 1 }
    # s == 20000 (every read throws and is caught)
    let boomBody = blk(newTree(nkThrow, newIntLit(7)))
    let readTry = newTree(nkTry,
      blk(assign("s", binOp("+", newIdent("s"),
        newTree(nkDot, newIdent("o"), newIdent("x"))))),
      newIdent("e"),
      blk(assign("s", binOp("+", newIdent("s"), newIntLit(1)))),
      newEmpty())
    let loopBody2 = blk(
      readTry,
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let res2 = runProg(@[
      newTree(nkProc, newIdent("boomGet"), newEmpty(),
        newTree(nkFormalParams, newEmpty()), boomBody),
      declVar("o", newTree(nkObjectStorage,
        newTree(nkObjAccessor, newIdent("x"), newIdent("boomGet"),
          newEmpty()))),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(20_000)),
        loopBody2),
      newIdent("s")])
    check asNumber(res2) == 20000.0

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

suite "arena gc scenarios":
  test "arena churn completes with zero collections":
    # t = ""; i = 0; while i < 30000 { t = <28> & <28>; i = i + 1 } i
    # Each iteration allocates fresh rope garbage and discards the
    # previous value; under mark-sweep this crosses the 1 MiB first
    # threshold, under arena nothing collects.
    let body = blk(
      assign("t", binOp("&",
        newStringLit("abcdefghijabcdefghijabcdefghij"),
        newStringLit("klmnopqrstklmnopqrstklmnopqrst"))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let (val, session) = runProgWithGc(@[
      declVar("t", newStringLit("")),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(30_000)), body),
      newIdent("i")], gcArena, 8 * 1024 * 1024)
    check asNumber(val) == 30_000.0
    let stats = sessionStats(session)
    check stats.gcKind == gcArena
    check stats.collections == 0
    # Teardown with the live global string still rooted: no crash.
    closeRuntimeSession(session)

  test "arena rope building stays exact with zero collections":
    # s = ""; i = 0; while i < 5000 { s = s & "ab"; i = i + 1 }
    # record(s): the kept rope tree must flatten byte-exact.
    let body = blk(
      assign("s", binOp("&", newIdent("s"), newStringLit("ab"))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let (seen, session) = runProgWithGcRecord(@[
      declVar("s", newStringLit("")),
      declVar("i", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(5000)), body),
      newCall(newIdent("record"), newIdent("s"))],
      gcArena, 8 * 1024 * 1024)
    var expect = ""
    for i in 0 ..< 5000:
      expect.add("ab")
    check seen == @[expect]
    let stats = sessionStats(session)
    check stats.gcKind == gcArena
    check stats.collections == 0
    closeRuntimeSession(session)

  test "arena threshold crossing flips one-way, live rope exact":
    # Build a kept rope, churn discarded ropes past the 256 KiB
    # threshold (flip + collect mid-run), then record the kept
    # string: it must survive the triggered collection byte-exact.
    let keepBody = blk(
      assign("s", binOp("&", newIdent("s"), newStringLit("ab"))),
      assign("i", binOp("+", newIdent("i"), newIntLit(1))))
    let churnBody = blk(
      assign("t", binOp("&",
        newStringLit("abcdefghijabcdefghijabcdefghij"),
        newStringLit("klmnopqrstklmnopqrstklmnopqrst"))),
      assign("j", binOp("+", newIdent("j"), newIntLit(1))))
    let (seen, session) = runProgWithGcRecord(@[
      declVar("s", newStringLit("")),
      declVar("i", newIntLit(0)),
      declVar("t", newStringLit("")),
      declVar("j", newIntLit(0)),
      newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(2000)), keepBody),
      newTree(nkWhile, binOp("<", newIdent("j"), newIntLit(60_000)), churnBody),
      newCall(newIdent("record"), newIdent("s"))],
      gcArena, 256 * 1024)
    var expect = ""
    for i in 0 ..< 2000:
      expect.add("ab")
    check seen == @[expect]
    let stats = sessionStats(session)
    check stats.gcKind == gcMarkSweep
    check stats.collections >= 1
    closeRuntimeSession(session)

suite "var hoisting scenarios":
  test "while condition reads body var (hoisted)":
    # while (x != 1) { var x = 1; } x  -- the condition must read
    # the body's var slot (undefined first), not an undeclared name.
    let res = runProg(@[
      newTree(nkWhile, binOp("!=", newIdent("x"), newIntLit(1)),
        newTree(nkBlock, declVar("x", newIntLit(1)))),
      newIdent("x")])
    check asNumber(res) == 1.0
