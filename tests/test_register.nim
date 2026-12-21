# Register-backend suite: hand-emitted register bytecode (mirror of the
# stack suites' low-level tests) plus AST-driven semantics that the
# dual-mode test_codegen suite does not pin down (try/catch routing,
# coroutines, tail calls, indexed/field mutation).
#
# Run with: nim c -r -d:features.vancode.registerVm tests/test_register.nim
# (clue test cannot pass --features; direct nim c is the precedent set by
# test_dynflags.nim). In stack builds the whole file skips.

import unittest
import std/[options, strutils]
import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym]
import ../src/vancode/interpreter/stdlib/syslib
import ../src/vancode/interpreter/stdlib/utils
when defined(features.vancode.registerVm):
  import ../src/vancode/interpreter/jit/jit
  import ../src/vancode/interpreter/jit/compiler_register
  import ../src/vancode/interpreter/jit/jit_values

when not defined(features.vancode.registerVm):
  suite "register backend":
    test "skipped in stack builds":
      skip()
else:
  proc newEnv(file = "regtest"): tuple[script: Script, module: Module, chunk: Chunk, gen: CodeGen] =
    let c = newChunk(file)
    let s = newScript(c)
    let m = newModule(file, some(file))
    m.initSystemTypes()
    s.initSystemOps(m)
    let g = initCompiler(s, m, c, nil, nil)
    (s, m, c, g)

  proc run(p: auto, nodes: seq[Node]): Value =
    let ast = Ast(sourcePath: "regtest", nodes: nodes)
    p.gen.genScript(ast, none(string))
    newVm().interpret(p.script, p.chunk)

  proc mkVar(name: string, typ: string, val: Node): Node =
    let ty = if typ.len == 0: newEmpty() else: newIdent(typ)
    newTree(nkVar, newTree(nkBlock, newIdentDefs([newIdent(name)], ty, val)))

  proc mkFormal(ret: string, params: openArray[tuple[name, typ: string]]): Node =
    let r = if ret.len == 0: newEmpty() else: newIdent(ret)
    result = newTree(nkFormalParams, r)
    for (n, t) in params: result.add(newIdentDefs([newIdent(n)], newIdent(t), newEmpty()))

  proc mkProcNode(name, ret: string, formal: Node, body: Node): Node =
    newTree(nkProc, newIdent(name), newEmpty(), formal, body)

  proc raiseBoom(args: StackView, argc: int): Value =
    raise newException(CatchableError, "kaboom")

  proc foreignProc(script: Script, name: string, impl: ForeignProc): uint16 =
    script.procs.add(Proc(name: name, kind: pkForeign, foreign: impl,
      paramCount: 0, hasResult: true))
    (script.procs.len - 1).uint16

  suite "register hand-emit":
    test "arithmetic + halt":
      var pc = newChunk("t")
      let scr = newScript(pc)
      pc.emit(opcRLoadI); pc.emit(40'u16); pc.emit(2'i64)
      pc.emit(opcRLoadI); pc.emit(41'u16); pc.emit(3'i64)
      pc.emit(opcRAddI); pc.emit(42'u16); pc.emit(40'u16); pc.emit(41'u16)
      pc.emit(opcRHalt); pc.emit(42'u16)
      scr.procs.add(Proc(name: "f", kind: pkNative, chunk: pc, paramCount: 0,
        hasResult: true, procId: 0))
      let machine = newVm()
      check machine.getCachedOps(pc).frameSize == 43
      check machine.interpret(scr, pc).intVal == 5

    test "native call + foreign echo":
      var main = newChunk("app")
      let scr = newScript(main)
      let mdl = newModule("app", some("app"))
      mdl.initSystemTypes()
      scr.initSystemOps(mdl)
      var addChunk = newChunk("app")
      addChunk.emit(opcRAddI); addChunk.emit(2'u16); addChunk.emit(0'u16); addChunk.emit(1'u16)
      addChunk.emit(opcRReturnVal); addChunk.emit(2'u16)
      let addId = scr.procs.len
      scr.procs.add(Proc(name: "add", kind: pkNative, chunk: addChunk, paramCount: 2,
        hasResult: true, procId: addId))
      var echoed = -1'i64
      scr.addProc(mdl, "echo", @[paramDef("x", ttyInt)], ttyVoid,
        proc (args: StackView, argc: int): Value =
          echoed = args[0].intVal
          Value(typeId: tyNil))
      var echoId = -1
      for i, p in scr.procs:
        if p.name == "echo": echoId = i
      main.emit(opcRLoadI); main.emit(0'u16); main.emit(20'i64)
      main.emit(opcRLoadI); main.emit(1'u16); main.emit(22'i64)
      main.emit(opcRCallD); main.emit(2'u16); main.emit(0'u16); main.emit(2'u8)
      main.emit(main.getString("app")); main.emit(addId.uint16)
      main.emit(opcRCallD); main.emit(5'u16); main.emit(2'u16); main.emit(1'u8)
      main.emit(main.getString("app")); main.emit(echoId.uint16)
      main.emit(opcRHalt); main.emit(2'u16)
      let machine = newVm()
      let r = machine.interpret(scr, main)
      check r.intVal == 42
      check echoed == 42

    test "loop sum with JumpBack":
      var main = newChunk("loop")
      let scr = newScript(main)
      main.emit(opcRLoadI); main.emit(0'u16); main.emit(1'i64)
      main.emit(opcRLoadI); main.emit(1'u16); main.emit(0'i64)
      main.emit(opcRLoadI); main.emit(2'u16); main.emit(101'i64)
      main.emit(opcRLoadI); main.emit(3'u16); main.emit(1'i64)
      let loopStart = main.code.len
      main.emit(opcRLessI); main.emit(4'u16); main.emit(0'u16); main.emit(2'u16)
      main.emit(opcRJumpIfFalse); main.emit(4'u16)
      let exitHole = main.emitHole(2)
      main.emit(opcRAddI); main.emit(1'u16); main.emit(1'u16); main.emit(0'u16)
      main.emit(opcRAddI); main.emit(0'u16); main.emit(0'u16); main.emit(3'u16)
      main.emit(opcRJumpBack)
      main.emit(uint16(main.code.len - loopStart - 1))
      main.fillHole(exitHole, uint16(main.code.len - exitHole + 1))
      main.emit(opcRHalt); main.emit(1'u16)
      check newVm().interpret(scr, main).intVal == 5050

    test "explicit throw is caught by the top handler":
      var main = newChunk("t1")
      let scr = newScript(main)
      main.emit(opcRTryBegin)
      let toCatch = main.emitHole(2)
      main.emit(opcRLoadS); main.emit(0'u16); main.emit(main.getString("boom"))
      main.emit(opcRThrow); main.emit(0'u16)
      main.emit(opcRTryEnd)
      main.emit(opcRJump)
      let toEnd = main.emitHole(2)
      main.patchHole(toCatch)
      # catch body: completion is the routed value in R1.
      main.emit(opcRCatchValue); main.emit(1'u16)
      main.emit(opcRHalt); main.emit(1'u16)
      main.patchHole(toEnd)
      let res = newVm().interpret(scr, main)
      check res.typeId == tyString
      check strFlat(res) == "boom"

    test "converted host defect is caught as its message":
      var main = newChunk("t2")
      let scr = newScript(main)
      let boomId = foreignProc(scr, "boom", raiseBoom)
      main.emit(opcRTryBegin)
      let toCatch = main.emitHole(2)
      main.emit(opcRCallD); main.emit(0'u16); main.emit(1'u16); main.emit(0'u8)
      main.emit(main.getString("t2")); main.emit(boomId)
      main.emit(opcRTryEnd)
      main.emit(opcRJump)
      let toEnd = main.emitHole(2)
      main.patchHole(toCatch)
      main.emit(opcRCatchValue); main.emit(2'u16)
      main.emit(opcRHalt); main.emit(2'u16)
      main.patchHole(toEnd)
      let res = newVm().interpret(scr, main)
      check res.typeId == tyString
      check strFlat(res) == "kaboom"

    test "coroutine yield + resume delivers values in order":
      var main = newChunk("co")
      let scr = newScript(main)
      var pc = newChunk("co")
      pc.emit(opcRLoadI); pc.emit(0'u16); pc.emit(10'i64)
      pc.emit(opcRCoroYield); pc.emit(0'u16)
      pc.emit(opcRLoadI); pc.emit(0'u16); pc.emit(20'i64)
      pc.emit(opcRReturnVal); pc.emit(0'u16)
      scr.procs.add(Proc(name: "gen", kind: pkNative, chunk: pc, paramCount: 0,
        hasResult: true, procId: 0))
      main.emit(opcRCreateCoro); main.emit(0'u16); main.emit(0'u16)
      main.emit(opcRCoroResume); main.emit(1'u16); main.emit(0'u16); main.emit(1'u16); main.emit(0'u8)
      main.emit(opcRCoroResume); main.emit(2'u16); main.emit(0'u16); main.emit(1'u16); main.emit(0'u8)
      main.emit(opcRHalt); main.emit(2'u16)
      check newVm().interpret(scr, main).intVal == 20

    test "stepCoroutine API yields then completes":
      var ch = newChunk("test")
      let scr = newScript(ch)
      var pc = newChunk("test")
      pc.emit(opcRLoadI); pc.emit(0'u16); pc.emit(1'i64)
      pc.emit(opcRCoroYield); pc.emit(0'u16)
      pc.emit(opcRLoadI); pc.emit(0'u16); pc.emit(2'i64)
      pc.emit(opcRReturnVal); pc.emit(0'u16)
      scr.procs.add(Proc(name: "y", kind: pkNative, chunk: pc, paramCount: 0,
        hasResult: true, procId: 0))
      let machine = newVm()
      let coro = Coroutine(state: csCreated, callee: scr.procs[0], script: scr)
      let r1 = stepCoroutine(machine, coro)
      check r1.kind == crYielded and r1.yieldedValue.intVal == 1
      check coro.state == csSuspended
      let r2 = stepCoroutine(machine, coro)
      check r2.kind == crCompleted and r2.resultValue.intVal == 2

  suite "register encoded-kind shadow":
    test "entry masks separate raw and tagged forms":
      check encodedFromParamKind(tyAny.int32) ==
        {efRawInt, efTaggedFloat, efTaggedBool, efTaggedRef}
      check encodedFromSampleKind(tyInt.int32) == {efRawInt}
      check encodedFromSampleKind(tyFloat.int32) ==
        {efRawFloat, efTaggedFloat}
      check encodedFromHoistedKind(tyString.int32) == {efTaggedRef}
      check encodedFromHoistedKind(tyInt.int32, false) == {efRawInt}

    test "dynop arithmetic producer includes boxed and slow forms":
      var pc = newChunk("enc")
      pc.emit(opcRDynOp); pc.emit(3'u16); pc.emit(0'u16); pc.emit(1'u16)
      pc.emit(dopSub.uint8)
      pc.emit(opcRHalt); pc.emit(3'u16)
      let cc = newVm().getCachedOps(pc)
      var kindSt = newSeq[int](4)
      var encSt = newSeq[EncodedMask](4)
      for i in 0 ..< 4:
        kindSt[i] = skUnknown.ord
        encSt[i] = encAll
      transferEncodedKinds(opcRDynOp, cc, 0, kindSt, encSt)
      # encAll operand masks admit raw float bits, so sub routes
      # to the float lane (int lane gated to raw-float-free
      # operand masks): plain float bits only.
      check encSt[3] == {efRawFloat}
      transferEncodedKinds(opcRDynOp, cc, 0, kindSt, encSt,
        nil, skUnknown, true)
      check encSt[3] == {efRawFloat, efTaggedFloat}

    test "charCodeAt intrinsic result is not proven int":
      # Out-of-range reads return NaN float bits and nil
      # receivers a tagged nil, so the seeded kind must stay
      # unknown (an skInt seed made kind-trusting consumers
      # read NaN bits as huge ints).
      check regIntrinsicFor("charCodeAt").fn != nil
      check regIntrinsicFor("charCodeAt").resKind == skUnknown
      check regIntrinsicFor("charcodeat").resKind == skUnknown

    test "sub/mul refinement and lane eligibility agree":
      # Refinement (post-kind skInt) holds iff the int lane is
      # eligible: proven-int kinds over a mask admitting raw
      # float bits (charCodeAt-style operand) must NOT refine,
      # or the float-lane result lands in an skInt slot.
      check not dynArithRefined(dopSub, skInt, skInt,
        {efRawInt, efRawFloat, efTaggedRef}, {efRawInt}, false)
      check dynArithRefined(dopSub, skInt, skInt,
        {efRawInt}, {efRawInt}, false)
      check not dynArithRefined(dopSub, skInt, skInt,
        {efRawInt}, {efRawInt}, true)
      check dynArithRefined(dopMul, skUnknown, skInt,
        {efRawInt, efTaggedInt}, {efRawInt}, false)
      check not dynArithRefined(dopMul, skUnknown, skInt,
        {efRawInt, efTaggedFloat, efTaggedRef}, {efRawInt}, false)
      check not dynArithRefined(dopAdd, skUnknown, skInt,
        {efRawInt}, {efRawInt}, false)
      check not dynIntLaneEligible(dopSub.int32, skInt, skInt,
        {efRawInt, efRawFloat}, {efRawInt}, false)
      check dynIntLaneEligible(dopSub.int32, skInt, skInt,
        {efRawInt}, {efRawInt}, false)
      # Encoded mirror: skInt operands over a float-capable mask
      # route sub to the float mask, matching the kind walk.
      var pc = newChunk("encsub")
      pc.emit(opcRDynOp); pc.emit(3'u16); pc.emit(0'u16); pc.emit(1'u16)
      pc.emit(dopSub.uint8)
      pc.emit(opcRHalt); pc.emit(3'u16)
      let cc = newVm().getCachedOps(pc)
      var kindSt = newSeq[int](4)
      var encSt = newSeq[EncodedMask](4)
      kindSt[0] = skInt.ord
      kindSt[1] = skInt.ord
      kindSt[2] = skUnknown.ord
      kindSt[3] = skUnknown.ord
      encSt[0] = {efRawInt, efRawFloat, efTaggedRef}
      encSt[1] = {efRawInt}
      encSt[2] = encAll
      encSt[3] = encAll
      transferEncodedKinds(opcRDynOp, cc, 0, kindSt, encSt)
      check encSt[3] == {efRawFloat}

    test "js float string follows JS notation rules":
      check jsFloatString(1e16) == "10000000000000000"
      check jsFloatString(1.5865458461461454e16) == "15865458461461454"
      check jsFloatString(1e20) == "100000000000000000000"
      check jsFloatString(1e21) == "1e+21"
      check jsFloatString(1.23e21) == "1.23e+21"
      check jsFloatString(1e-6) == "0.000001"
      check jsFloatString(1e-7) == "1e-7"
      check jsFloatString(0.1 + 0.2) == "0.30000000000000004"
      check jsFloatString(-0.0) == "0"
      check jsFloatString(5e-324) == "5e-324"
      check jsFloatString(1.5) == "1.5"
      check jsFloatString(100.0) == "100"

    test "seeded inline result kind follows argument kinds":
      var leaf = newChunk("bump")
      leaf.emit(opcRDynOp); leaf.emit(2'u16); leaf.emit(0'u16)
      leaf.emit(1'u16); leaf.emit(dopAdd.uint8)
      leaf.emit(opcRReturnVal); leaf.emit(2'u16)
      let tp = Proc(name: "bump", kind: pkNative, chunk: leaf,
        paramCount: 2, hasResult: true, jitReturnRef: true)
      check inlineSeededResultKind(newVm(), tp, nil,
        @[skInt, skInt]) == skInt
      check inlineSeededResultKind(newVm(), tp, nil,
        @[skUnknown, skInt]) == skUnknown
      check inlineSeededResultKind(newVm(), tp, nil, @[]) == skUnknown
      var leafF = newChunk("scale")
      leafF.emit(opcRDynOp); leafF.emit(2'u16); leafF.emit(0'u16)
      leafF.emit(1'u16); leafF.emit(dopMul.uint8)
      leafF.emit(opcRReturnVal); leafF.emit(2'u16)
      let tpF = Proc(name: "scale", kind: pkNative, chunk: leafF,
        paramCount: 2, hasResult: true, jitReturnRef: true)
      check inlineSeededResultKind(newVm(), tpF, nil,
        @[skFloat, skFloat]) == skFloat
      check inlineSeededResultKind(newVm(), tpF, nil, @[]) == skFloat

    test "move preserves a tagged float encoding":
      var pc = newChunk("encmove")
      pc.emit(opcRMove); pc.emit(1'u16); pc.emit(0'u16)
      pc.emit(opcRHalt); pc.emit(1'u16)
      let cc = newVm().getCachedOps(pc)
      var kindSt = newSeq[int](2)
      var encSt = newSeq[EncodedMask](2)
      kindSt[0] = skInt.ord
      encSt[0] = {efTaggedFloat}
      transferEncodedKinds(opcRMove, cc, 0, kindSt, encSt)
      check encSt[1] == {efTaggedFloat}

  suite "register AST semantics":
    test "try/catch/finally via nkTry: catch binds, finally runs":
      let e = newEnv()
      var capStr = ""
      var capFlag = -1'i64
      e.script.addProc(e.module, "capStr", @[paramDef("v", ttyString)], ttyVoid,
        proc (a: StackView, c: int): Value = capStr = strFlat(a[0]))
      e.script.addProc(e.module, "capInt", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = capFlag = a[0].intVal)
      let tryNode = newTree(nkTry,
        newTree(nkBlock, newTree(nkThrow, newStringLit("boom"))),
        newIdent("e"),
        newTree(nkBlock, newTree(nkCall, newIdent("capStr"), newIdent("e"))),
        newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("flag"), newIntLit(1)),
          newTree(nkCall, newIdent("capInt"), newIdent("flag"))))
      discard e.run(@[mkVar("flag", "int", newIntLit(0)), tryNode])
      check capStr == "boom"
      check capFlag == 1

    test "finally without catch rethrows to the outer handler":
      let e = newEnv()
      var capStr = ""
      var finallyRan = false
      e.script.addProc(e.module, "capStr", @[paramDef("v", ttyString)], ttyVoid,
        proc (a: StackView, c: int): Value = capStr = strFlat(a[0]))
      e.script.addProc(e.module, "markFinally", @[], ttyVoid,
        proc (a: StackView, c: int): Value = finallyRan = true; Value(typeId: tyNil))
      let inner = newTree(nkTry,
        newTree(nkBlock, newTree(nkThrow, newStringLit("deep"))),
        newEmpty(),
        newEmpty(),
        newTree(nkBlock, newTree(nkCall, newIdent("markFinally"))))
      let outer = newTree(nkTry,
        newTree(nkBlock, inner),
        newIdent("e"),
        newTree(nkBlock, newTree(nkCall, newIdent("capStr"), newIdent("e"))),
        newEmpty())
      discard e.run(@[outer])
      check finallyRan
      check capStr == "deep"

    test "coroutine via AST intrinsics: createCoro/resume/yield":
      let e = newEnv()
      # Intrinsics intercept by name in `call`; hosts register stub procs
      # so the names resolve (they are never invoked as foreign calls).
      e.script.addProc(e.module, "createCoro", @[paramDef("f", ttyProc)], ttyAny)
      e.script.addProc(e.module, "resume", @[paramDef("c", ttyAny)], ttyAny)
      e.script.addProc(e.module, "status", @[paramDef("c", ttyAny)], ttyString)
      let formal = mkFormal("int", [("n", "int")])
      let body = newTree(nkBlock,
        newTree(nkYield, newIntLit(5)),
        newTree(nkReturn, newIdent("n")))
      let coroNode = newTree(nkCoroutine, newIdent("gen"), newEmpty(), formal, body)
      var cap = -1'i64
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = cap = a[0].intVal)
      let prog: seq[Node] = @[
        coroNode,
        mkVar("c", "", newTree(nkCall, newIdent("createCoro"), newIdent("gen"))),
        newTree(nkDiscard, newTree(nkCall, newIdent("resume"), newIdent("c"), newIntLit(42))),
        newTree(nkCall, newIdent("cap"),
          newTree(nkCall, newIdent("resume"), newIdent("c")))]
      discard e.run(prog)
      check cap == 42

    test "tail-recursive countdown stays correct at depth":
      let e = newEnv()
      let formal = mkFormal("int", [("n", "int"), ("acc", "int")])
      let body = newTree(nkBlock,
        newTree(nkIf,
          newTree(nkInfix, newIdent("=="), newIdent("n"), newIntLit(0)),
          newTree(nkBlock, newTree(nkReturn, newIdent("acc"))),
          newTree(nkBlock, newTree(nkReturn,
            newTree(nkCall, newIdent("count"),
              newTree(nkInfix, newIdent("-"), newIdent("n"), newIntLit(1)),
              newTree(nkInfix, newIdent("+"), newIdent("acc"), newIntLit(1)))))))
      let procNode = mkProcNode("count", "int", formal, body)
      var cap = -1'i64
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = cap = a[0].intVal)
      discard e.run(@[procNode,
        newTree(nkCall, newIdent("cap"),
          newTree(nkCall, newIdent("count"), newIntLit(5000), newIntLit(0)))])
      check cap == 5000

    test "nested call operands survive sibling calls (fib)":
      # Regression: call arg blocks allocated in a hole below the
      # left operand's temp let the callee frame overwrite it.
      let e = newEnv()
      let formal = mkFormal("int", [("n", "int")])
      let body = newTree(nkBlock,
        newTree(nkIf,
          newTree(nkInfix, newIdent("<"), newIdent("n"), newIntLit(2)),
          newTree(nkBlock, newTree(nkReturn, newIdent("n"))),
          newTree(nkBlock, newTree(nkReturn,
            newTree(nkInfix, newIdent("+"),
              newTree(nkCall, newIdent("fib"),
                newTree(nkInfix, newIdent("-"), newIdent("n"), newIntLit(1))),
              newTree(nkCall, newIdent("fib"),
                newTree(nkInfix, newIdent("-"), newIdent("n"), newIntLit(2))))))))
      var cap = -1'i64
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = cap = a[0].intVal)
      discard e.run(@[mkProcNode("fib", "int", formal, body),
        newTree(nkCall, newIdent("cap"),
          newTree(nkCall, newIdent("fib"), newIntLit(15)))])
      check cap == 610

    test "array index mutation and object field mutation":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      var arr = newTree(nkArray, newIntLit(10), newIntLit(20), newIntLit(30))
      let obj = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("x"), newIntLit(1)))
      let prog: seq[Node] = @[
        mkVar("a", "", arr),
        mkVar("o", "", obj),
        newTree(nkInfix, newIdent("="),
          newTree(nkBracket, newIdent("a"), newIntLit(1)), newIntLit(99)),
        newTree(nkInfix, newIdent("="),
          newTree(nkDot, newIdent("o"), newIdent("x")), newIntLit(42)),
        newTree(nkCall, newIdent("cap"),
          newTree(nkBracket, newIdent("a"), newIntLit(1))),
        newTree(nkCall, newIdent("cap"),
          newTree(nkDot, newIdent("o"), newIdent("x")))]
      discard e.run(prog)
      check caps == @[99'i64, 42'i64]

    test "if statement completion follows the taken branch":
      # Statement-form if must join branch completion candidates like
      # the stack backend's leftover-slot semantics: the halt value is
      # the taken branch's last statement value, not the last-compiled
      # branch's register.
      proc ifProg(xv: int64): seq[Node] =
        @[mkVar("x", "int", newIntLit(xv)),
          newTree(nkIf,
            newTree(nkInfix, newIdent("=="), newIdent("x"), newIntLit(0)),
            newTree(nkBlock, newIntLit(1)),
            newTree(nkBlock, newIntLit(2)))]
      let e1 = newEnv()
      e1.gen.allowExprResult = true
      check e1.run(ifProg(0)).intVal == 1
      let e2 = newEnv()
      e2.gen.allowExprResult = true
      check e2.run(ifProg(1)).intVal == 2

    test "return inside try delivers its value":
      let e = newEnv()
      var cap = -1'i64
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = cap = a[0].intVal)
      let formal = mkFormal("int", [])
      let body = newTree(nkBlock,
        newTree(nkTry,
          newTree(nkBlock, newTree(nkReturn, newIntLit(7))),
          newIdent("e"),
          newTree(nkBlock, newTree(nkReturn, newIntLit(9))),
          newEmpty()))
      discard e.run(@[mkProcNode("f", "int", formal, body),
        newTree(nkCall, newIdent("cap"), newTree(nkCall, newIdent("f")))])
      check cap == 7

    test "return inside try delivers its value (gradual, any return)":
      let e = newEnv()
      when compiles(e.gen.withStrictTypes(false)):
        discard e.gen.withStrictTypes(false)
      var cap = ""
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyString)], ttyVoid,
        proc (a: StackView, c: int): Value = cap = strFlat(a[0]))
      let formal = mkFormal("any", [])
      let body = newTree(nkBlock,
        newTree(nkTry,
          newTree(nkBlock, newTree(nkReturn, newStringLit("a"))),
          newIdent("e"),
          newTree(nkBlock, newTree(nkReturn, newStringLit("b"))),
          newEmpty()))
      discard e.run(@[mkProcNode("f", "any", formal, body),
        newTree(nkCall, newIdent("cap"), newTree(nkCall, newIdent("f")))])
      check cap == "a"

    test "dynop left operand survives zero-arg call on the right":
      # Regression: allocBlockTop(0) returned regBase, so the callee
      # frame window of a zero-arg call overwrote the live left
      # operand temp at regBase.
      when not defined(features.vancode.dynOps) or
          not defined(features.vancode.gradualTypes):
        skip()
      else:
        let e = newEnv()
        when compiles(e.gen.withStrictTypes(false)):
          discard e.gen.withStrictTypes(false)
        e.gen.allowExprResult = true
        proc anyFn(name: string, body: Node): Node =
          mkProcNode(name, "any", mkFormal("any", []), body)
        let fBody = newTree(nkBlock,
          newTree(nkTry,
            newTree(nkBlock, newTree(nkReturn, newStringLit("a"))),
            newIdent("e"),
            newTree(nkBlock, newTree(nkReturn, newStringLit("b"))),
            newEmpty()))
        let hBody = newTree(nkBlock,
          newTree(nkTry,
            newTree(nkBlock, newTree(nkThrow, newIntLit(1))),
            newIdent("e"),
            newTree(nkBlock, newTree(nkReturn, newStringLit("c"))),
            newEmpty()))
        let res = e.run(@[anyFn("f", fBody), anyFn("h", hBody),
          newTree(nkDynOp, newIdent("+"),
            newTree(nkCall, newIdent("f")),
            newTree(nkCall, newIdent("h")))])
        check strFlat(res) == "ac"

    test "indirect call through any-typed parameter":
      # Regression: callProc's skVars branch was a TODO stub that
      # emitted no call in gradual mode.
      when not defined(features.vancode.gradualTypes):
        skip()
      else:
        let e = newEnv()
        when compiles(e.gen.withStrictTypes(false)):
          discard e.gen.withStrictTypes(false)
        var cap = -1'i64
        e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
          proc (a: StackView, c: int): Value = cap = a[0].intVal)
        let applyFormal = mkFormal("any",
          [("f", "any"), ("x", "any"), ("y", "any")])
        let applyBody = newTree(nkBlock, newTree(nkReturn,
          newTree(nkCall, newIdent("f"), newIdent("x"), newIdent("y"))))
        let dblFormal = mkFormal("any", [("x", "any"), ("y", "any")])
        let dblBody = newTree(nkBlock,
          newTree(nkReturn, newIdent("y")))
        discard e.run(@[
          mkProcNode("dbl", "any", dblFormal, dblBody),
          mkProcNode("apply", "any", applyFormal, applyBody),
          newTree(nkCall, newIdent("cap"),
            newTree(nkCall, newIdent("apply"),
              newIdent("dbl"), newIntLit(3), newIntLit(4)))])
        check cap == 4

    test "float-risk bridge bail retries boxed instead of interpreting":
      # Regression: a gradual proc whose joined slot is fed by a
      # float dynop on one arm and consumed by a bridge call used
      # to bail the whole compile (unknown kind + raw float bits
      # at a baked-kind bridge site). The boxed retry travels
      # tagged floats and compiles; results stay exact.
      when not defined(features.vancode.dynOps) or
          not defined(features.vancode.gradualTypes) or
          not defined(features.vancode.jit):
        skip()
      else:
        let e = newEnv()
        when compiles(e.gen.withStrictTypes(false)):
          discard e.gen.withStrictTypes(false)
        var capF = -1.0
        var capTy: TypeId
        e.script.addProc(e.module, "cap", @[paramDef("v", ttyAny)],
          ttyVoid,
          proc (a: StackView, c: int): Value =
            capTy = a[0].typeId
            if a[0].typeId == tyFloat: capF = a[0].floatVal)
        let gFormal = mkFormal("any", [("x", "any"), ("b", "any")])
        let gBody = newTree(nkBlock,
          newTree(nkReturn,
            newTree(nkIf, newBoolLit(true),
              newTree(nkBlock, newTree(nkDynOp, newIdent("/"),
                newIdent("x"), newIntLit(2))),
              newTree(nkBlock, newIdent("x")))))
        let ast = Ast(sourcePath: "regtest", nodes: @[
          mkProcNode("g", "any", gFormal, gBody),
          newTree(nkCall, newIdent("cap"),
            newTree(nkCall, newIdent("g"), newIntLit(8),
              newBoolLit(true)))])
        e.gen.genScript(ast, none(string))
        let machine = newVirtualMachine(VMPreferences(
          enableHotCodeDetection: true, hotProcThreshold: 2))
        machine.installJit()
        discard machine.interpret(e.script, e.chunk)
        discard machine.interpret(e.script, e.chunk)
        var gProc: Proc = nil
        for p in e.script.procs:
          if p.name == "g": gProc = p
        check gProc != nil
        check gProc.jitForeign != nil
        check capTy == tyFloat
        check capF == 4.0
