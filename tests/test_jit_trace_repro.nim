import unittest
import std/[options, tables, strutils]
import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym]
import ../src/vancode/interpreter/stdlib/syslib
import ../src/vancode/interpreter/stdlib/utils
when defined(features.vancode.jit):
  import ../src/vancode/interpreter/jit/jit as jitmod
  import ../src/vancode/interpreter/jit/trace_cache

# helpers (mirroring test_jit_comprehensive) -----------------------------
proc newEnv(file="jit"): tuple[script: Script, module: Module, chunk: Chunk, gen: CodeGen] =
  let c = newChunk(file)
  let s = newScript(c)
  let m = newModule(file, some(file))
  m.initSystemTypes()
  s.initSystemOps(m)
  let g = initCompiler(s, m, c, nil, nil)
  (s, m, c, g)

proc mkVar(name, typ: string, val: Node): Node =
  let ty = if typ.len == 0: newEmpty() else: newIdent(typ)
  newTree(nkVar, newTree(nkBlock, newIdentDefs([newIdent(name)], ty, val)))

proc mkLet(name: string, val: Node): Node =
  newTree(nkLet, newTree(nkBlock,
    newTree(nkIdentDefs, newIdent(name), newEmpty(), val)))

proc mkFormal(ret: string, params: openArray[tuple[name, typ: string]]): Node =
  let r = if ret.len == 0: newEmpty() else: newIdent(ret)
  result = newTree(nkFormalParams, r)
  for (n, t) in params: result.add(newIdentDefs([newIdent(n)], newIdent(t), newEmpty()))

proc mkProcNode(name, ret: string, formal: Node, body: Node): Node =
  newTree(nkProc, newIdent(name), newEmpty(), formal, body)

when defined(features.vancode.jit):
  proc plus1host(args: StackView, argc: int): Value {.nimcall.} =
    ## Test-only dynamic `+` (mirrors the jsAdd host carne desugars to):
    ## int+int stays int, anything else goes float.
    if argc < 2:
      return initValue(0.0)
    let a = args[0]
    let b = args[1]
    if a != nil and b != nil and a.typeId == tyInt and b.typeId == tyInt:
      return initValue(a.intVal + b.intVal)
    var fa = 0.0
    var fb = 0.0
    if a != nil:
      case a.typeId
      of tyInt: fa = float(a.intVal)
      of tyFloat: fa = a.floatVal
      else: discard
    if b != nil:
      case b.typeId
      of tyInt: fb = float(b.intVal)
      of tyFloat: fb = b.floatVal
      else: discard
    initValue(fa + fb)

when defined(features.vancode.jit):
  proc plus1ihost(args: StackView, argc: int): Value {.nimcall.} =
    ## Test-only int `+` (strict int pair).
    if argc < 2 or args[0] == nil or args[1] == nil:
      return initValue(0'i64)
    initValue(args[0].intVal + args[1].intVal)

when defined(features.vancode.jit):
  proc zeroAnyHost(args: StackView, argc: int): Value {.nimcall.} =
    result = initValue(0)

  proc mkObjHost(args: StackView, argc: int): Value {.nimcall.} =
    ## Test-only object factory returning {x: 1} for hand-built chunks.
    let o = initObject(tyObjectStorage, 0)
    discard dynSetProp(o, initValue("x"), initValue(1))
    result = o

when defined(features.vancode.jit):
  proc nilHost(args: StackView, argc: int): Value {.nimcall.} =
    ## Test-only nil source (mirrors hosts like `optIdx` on a miss):
    ## always returns nil so packing round-trips can be checked.
    nil

when defined(features.vancode.jit):
  proc isNilHost(args: StackView, argc: int): Value {.nimcall.} =
    ## Test-only nil detector: true iff the arg is nil (Nim nil or
    ## `tyNil`), false for every other value including int 0.
    if argc < 1:
      return initValue(false)
    let v = args[0]
    initValue(v == nil or (v != nil and v.typeId == tyNil))

proc runMain(nodes: seq[Node], withPlus1 = false,
    withNilHost = false): Value =
  ## Compile main-chunk nodes (REPL-style completion on) and interpret
  ## with the JIT enabled, exactly like an embedder hot loop.
  let e = newEnv("repro")
  when defined(features.vancode.jit):
    if withPlus1:
      e.script.addProc(e.module, "plus1",
        @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyFloat,
        plus1host)
      e.script.addProc(e.module, "plus1i",
        @[paramDef("a", ttyInt), paramDef("b", ttyInt)], ttyInt,
        plus1ihost)
  e.gen.allowExprResult = true
  when defined(features.vancode.jit):
    if withNilHost:
      e.script.addProc(e.module, "nilHost", @[], ttyAny, nilHost)
      e.script.addProc(e.module, "isNil",
        @[paramDef("v", ttyAny)], ttyBool, isNilHost)
  let ast = Ast(sourcePath: "repro", nodes: nodes)
  e.gen.genScript(ast, none(string))
  let prefs = VMPreferences(enableHotCodeDetection: true)
  let vm = newVirtualMachine(prefs)
  when defined(features.vancode.jit):
    vm.installJit()
  vm.prewarmScriptOps(e.script)
  vm.interpret(e.script, e.chunk)

when defined(features.vancode.registerVm):
  # Hand-emitted stack-bytecode suite: skipped in register mode
  # (register equivalents live in tests/test_register.nim).
  suite "register mode":
    test "stack hand-emit suite skipped":
      skip()
else:
  suite "jit trace miscompiles (carne repros)":
    test "native call with used return in hot loop keeps value":
      when defined(features.vancode.jit):
        let bumpBody = newTree(nkBlock,
          newTree(nkReturn,
            newTree(nkInfix, newIdent("+"), newIdent("x"), newIntLit(1))))
        let bump = mkProcNode("bump", "int",
          mkFormal("int", [("x", "int")]), bumpBody)
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(60)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("t"),
              newTree(nkCall, newIdent("bump"), newIdent("t"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let res = runMain(@[bump,
          mkVar("t", "int", newIntLit(0)),
          mkVar("i", "int", newIntLit(0)),
          loop, newIdent("t")])
        check res.intVal == 60
      else:
        skip()

    test "nested int host call inside hot-called proc keeps value":
      # int-only variant (strict-clean): CallD-to-native containing
      # CallD-to-foreign, used return, hot loop.
      when defined(features.vancode.jit):
        let bumpBody = newTree(nkBlock,
          newTree(nkReturn,
            newTree(nkCall, newIdent("plus1i"),
              newIdent("x"), newIntLit(1))))
        let bump = mkProcNode("bump", "int",
          mkFormal("int", [("x", "int")]), bumpBody)
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(60)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("t"),
              newTree(nkCall, newIdent("bump"), newIdent("t"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let res = runMain(@[bump,
          mkVar("t", "int", newIntLit(0)),
          mkVar("i", "int", newIntLit(0)),
          loop, newIdent("t")], withPlus1 = true)
        check res.intVal == 60
      else:
        skip()

    test "nested float host call inside hot-called proc keeps value":
      # float-only variant (strict-clean): every value stays float, so a
      # failure here implicates the call bridge, not int/float flipping.
      when defined(features.vancode.jit):
        let bumpBody = newTree(nkBlock,
          newTree(nkReturn,
            newTree(nkCall, newIdent("plus1"),
              newIdent("x"), newFloatLit(1.0))))
        let bump = mkProcNode("bump", "float",
          mkFormal("float", [("x", "float")]), bumpBody)
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(60)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("t"),
              newTree(nkCall, newIdent("bump"), newIdent("t"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let res = runMain(@[bump,
          mkVar("t", "float", newFloatLit(0.0)),
          mkVar("i", "int", newIntLit(0)),
          loop, newIdent("t")], withPlus1 = true)
        check $res == "60.0"
      else:
        skip()

    test "sequential float host-nested calls stay exact (no loop)":
      # same call shape with no hot loop: isolates method-compiler
      # codegen from trace compilation.
      when defined(features.vancode.jit):
        let bumpBody = newTree(nkBlock,
          newTree(nkReturn,
            newTree(nkCall, newIdent("plus1"),
              newIdent("x"), newFloatLit(1.0))))
        let bump = mkProcNode("bump", "float",
          mkFormal("float", [("x", "float")]), bumpBody)
        var nodes = @[bump, mkVar("t", "float", newFloatLit(0.0))]
        for k in 0 ..< 20:
          nodes.add(newTree(nkInfix, newIdent("="), newIdent("t"),
            newTree(nkCall, newIdent("bump"), newIdent("t"))))
        nodes.add(newIdent("t"))
        let res = runMain(nodes, withPlus1 = true)
        check $res == "20.0"
      else:
        skip()

    test "float object field update in hot loop stays exact":
      when defined(features.vancode.jit):
        let objLit = newTree(nkObjectStorage,
          newTree(nkColon, newIdent("x"), newFloatLit(0.5)))
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(100)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="),
              newTree(nkDot, newIdent("p"), newIdent("x")),
              newTree(nkCall, newIdent("plus1"),
                newTree(nkDot, newIdent("p"), newIdent("x")),
                newIntLit(1))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let res = runMain(@[
          mkVar("p", "", objLit),
          mkVar("i", "int", newIntLit(0)),
          loop,
          newTree(nkDot, newIdent("p"), newIdent("x"))], withPlus1 = true)
        check $res == "100.5"
      else:
        skip()

    test "per-iteration let in hot loop does not crash":
      when defined(features.vancode.jit):
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("q"), newIntLit(100)),
          newTree(nkBlock,
            mkLet("t", newIdent("q")),
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("t"))),
            newTree(nkInfix, newIdent("="), newIdent("q"),
              newTree(nkInfix, newIdent("+"), newIdent("q"), newIntLit(1)))))
        let res = runMain(@[
          mkVar("s", "int", newIntLit(0)),
          mkVar("q", "int", newIntLit(0)),
          loop, newIdent("s")])
        check res.intVal == 4950
      else:
        skip()

    test "object field update in hot loop stays exact":
      when defined(features.vancode.jit):
        let objLit = newTree(nkObjectStorage,
          newTree(nkColon, newIdent("x"), newIntLit(0)))
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(1000)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="),
              newTree(nkDot, newIdent("p"), newIdent("x")),
              newTree(nkInfix, newIdent("+"),
                newTree(nkDot, newIdent("p"), newIdent("x")),
                newIntLit(1))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let res = runMain(@[
          mkVar("p", "", objLit),
          mkVar("i", "int", newIntLit(0)),
          loop,
          newTree(nkDot, newIdent("p"), newIdent("x"))])
        check res.intVal == 1000
      else:
        skip()

    test "any-return proc boxes raw float and int results (no loop)":
      # Method-compiled procs with a declared `any` return travel tagged:
      # callers unroot results with a trusted resolve, so a raw literal
      # would be read as a ring index.
      when defined(features.vancode.jit):
        let fBody = newTree(nkBlock, newTree(nkReturn, newFloatLit(1.5)))
        let f = mkProcNode("f", "any", mkFormal("any", []), fBody)
        var nodes = @[f]
        for k in 0 ..< 12:
          nodes.add(newTree(nkCall, newIdent("f")))
        nodes.add(newTree(nkCall, newIdent("f")))
        let res = runMain(nodes)
        check res.typeId == tyFloat
        check res.floatVal == 1.5
      else:
        skip()

    test "any-return proc boxes raw int result (no loop)":
      when defined(features.vancode.jit):
        let gBody = newTree(nkBlock, newTree(nkReturn, newIntLit(7)))
        let g = mkProcNode("g", "any", mkFormal("any", []), gBody)
        var nodes = @[g]
        for k in 0 ..< 12:
          nodes.add(newTree(nkCall, newIdent("g")))
        nodes.add(newTree(nkCall, newIdent("g")))
        let res = runMain(nodes)
        check res.typeId == tyInt
        check res.intVal == 7
      else:
        skip()

    test "hot-loop raw float arg into any-param compiled callee":
      # Trace slots for `t` are raw-float (skFloat); bump declares an
      # `any` parameter, so the proc bridge must re-tag the argument
      # before entering compiled bump (resolve-first then sees a float).
      when defined(features.vancode.jit):
        let bumpBody = newTree(nkBlock,
          newTree(nkReturn,
            newTree(nkCall, newIdent("plus1"),
              newIdent("x"), newFloatLit(1.0))))
        let bump = mkProcNode("bump", "float",
          mkFormal("float", [("x", "any")]), bumpBody)
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(60)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("t"),
              newTree(nkCall, newIdent("bump"), newIdent("t"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let res = runMain(@[bump,
          mkVar("t", "float", newFloatLit(0.0)),
          mkVar("i", "int", newIntLit(0)),
          loop, newIdent("t")], withPlus1 = true)
        check $res == "60.0"
      else:
        skip()

    test "nil host result in hot loop compares as nil (not int 0)":
      # Bridge packing round-trip: a nil CallD result must travel tagged
      # so `unknown`-kind consumers resolve nil, not int 0. Raw 0 here
      # made `isNil(nil)` read as `isNil(0)` (false) under the JIT.
      # Straight-line loop body (no branches), mirroring the float-field
      # test: one-sided conditionals never record a compilable window.
      when defined(features.vancode.jit):
        let objLit = newTree(nkObjectStorage,
          newTree(nkColon, newIdent("tmp"), newBoolLit(false)))
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(60)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="),
              newTree(nkDot, newIdent("p"), newIdent("tmp")),
              newTree(nkCall, newIdent("isNil"),
                newTree(nkCall, newIdent("nilHost")))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let res = runMain(@[
          mkVar("p", "", objLit),
          mkVar("i", "int", newIntLit(0)),
          loop,
          newTree(nkDot, newIdent("p"), newIdent("tmp"))],
          withNilHost = true)
        check res.typeId == tyBool
        check res.boolVal == true
      else:
        skip()

    test "nil literal in hot loop compares as nil (not int 0)":
      # Same contract for `pushNil`: the native slot must arrive tagged,
      # so the bridge re-boxes nil instead of int 0. `false` would mean
      # the zero slot leaked through as an integer.
      when defined(features.vancode.jit):
        let objLit = newTree(nkObjectStorage,
          newTree(nkColon, newIdent("tmp"), newBoolLit(false)))
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(60)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="),
              newTree(nkDot, newIdent("p"), newIdent("tmp")),
              newTree(nkCall, newIdent("isNil"), newNil())),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let res = runMain(@[
          mkVar("p", "", objLit),
          mkVar("i", "int", newIntLit(0)),
          loop,
          newTree(nkDot, newIdent("p"), newIdent("tmp"))],
          withNilHost = true)
        check res.typeId == tyBool
        check res.boolVal == true
      else:
        skip()

    test "trace recording accepts PushS and GetDyn on both paths":
      # Regression: the recorder's taken-path allowlist lacked
      # opcPushS and its not-taken-path list lacked PushS/GetDyn/
      # SetDyn/DynOp/PatOp, so any loop with dynamic field reads
      # aborted recording every lap and never compiled (the two
      # lists are one shared const now). The loop body's
      # PushS+GetDyn (bracket read on an `any` object) sits in the
      # exit jump's not-taken region, exercising both recorder sites.
      when defined(features.vancode.jit):
        let e = newEnv("dynrec")
        e.script.addProc(e.module, "mkObj", @[], ttyAny, mkObjHost)
        e.script.addProc(e.module, "zeroAny", @[], ttyAny, zeroAnyHost)
        var capF = 0.0
        var capI = -1'i64
        e.script.addProc(e.module, "capacc", @[paramDef("v", ttyFloat)], ttyVoid,
          impl = proc (args: StackView, argc: int): Value =
            if argc >= 1 and args[0] != nil and args[0].typeId == tyFloat:
              capF = args[0].floatVal
            elif argc >= 1 and args[0] != nil and args[0].typeId == tyInt:
              capF = float(args[0].intVal))
        e.script.addProc(e.module, "capi", @[paramDef("v", ttyInt)], ttyVoid,
          impl = proc (args: StackView, argc: int): Value =
            if argc >= 1 and args[0] != nil and args[0].typeId == tyInt:
              capI = args[0].intVal)
        let body = newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("acc"),
            newTree(nkBracket, newIdent("p"), newStringLit("x"))),
          newTree(nkInfix, newIdent("="), newIdent("i"),
            newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(200)),
          body)
        e.gen.allowExprResult = true
        let ast = Ast(sourcePath: "dynrec", nodes: @[
          mkVar("p", "any", newTree(nkCall, newIdent("mkObj"))),
          mkVar("i", "int", newIntLit(0)),
          mkVar("acc", "any", newTree(nkCall, newIdent("zeroAny"))),
          loop,
          newTree(nkCall, newIdent("capi"), newIdent("i")),
          newTree(nkCall, newIdent("capacc"), newIdent("acc"))])
        e.gen.genScript(ast, none(string))
        discard newVm().interpret(e.script, e.chunk)
        check capF == 1.0
        check capI == 200
        capF = 0.0
        capI = -1
        let prefs = VMPreferences(enableHotCodeDetection: true)
        let vm = newVirtualMachine(prefs)
        vm.installJit()
        vm.prewarmScriptOps(e.script)
        discard vm.interpret(e.script, e.chunk)
        check capF == 1.0
        check capI == 200
        let co = vm.getCachedOps(e.chunk)
        var anchor = -1
        for i, oc in co.opcodes:
          if oc == opcJumpBack:
            anchor = co.jumpTargets[i]
            break
        check anchor >= 0
        check vm.traceCache != nil and
          vm.traceCache.probe(anchor, cast[pointer](e.chunk)) == 1
      else:
        skip()

    test "trace side-exit budget marks divergent anchors failed":
      when defined(features.vancode.jit):
        let c = newTraceCache()
        let chunk = cast[pointer](0x1234)
        for i in 1 ..< maxConsecutiveTraceExits:
          check not c.noteTraceExit(7, chunk)
        check c.noteTraceExit(7, chunk)
        c.addFailed(7, chunk)
        check c.probe(7, chunk) == 2
        # A full lap resets the consecutive count.
        let c2 = newTraceCache()
        discard c2.noteTraceExit(7, chunk)
        c2.noteTraceSuccess(7, chunk)
        for i in 1 ..< maxConsecutiveTraceExits:
          check not c2.noteTraceExit(7, chunk)
      else:
        skip()

    test "nil condition in hot loop does not crash (JumpFwdF nil guard)":
      # Regression: opcJumpFwdF/T dereferenced stack.peek().typeId
      # without a nil check; dynGetProp misses push Nim-nil, so
      # `if (a[i])` on an empty/out-of-range read segfaulted the VM.
      # The trace entry/recording samplers had the same hole.
      when defined(features.vancode.gradualTypes):
        let e = newEnv("nilcond")
        when compiles(e.gen.withStrictTypes(false)):
          discard e.gen.withStrictTypes(false)
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(200)),
          newTree(nkBlock,
            newTree(nkVar, newTree(nkBlock, newIdentDefs(
              [newIdent("t")], newIdent("any"),
              newTree(nkBracket, newIdent("a"), newIdent("i"))))),
            newTree(nkIf, newIdent("t"),
              newTree(nkBlock, newTree(nkInfix, newIdent("="), newIdent("s"),
                newTree(nkInfix, newIdent("+"), newIdent("s"), newIntLit(1))))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        e.gen.allowExprResult = true
        let ast = Ast(sourcePath: "nilcond", nodes: @[
          mkVar("a", "any", newTree(nkArray)),
          mkVar("s", "int", newIntLit(0)),
          mkVar("i", "int", newIntLit(0)),
          loop,
          newIdent("s")])
        e.gen.genScript(ast, none(string))
        let plain = newVm().interpret(e.script, e.chunk)
        check plain != nil and plain.typeId == tyInt and plain.intVal == 0
        let prefs = VMPreferences(enableHotCodeDetection: true)
        let vm = newVirtualMachine(prefs)
        when defined(features.vancode.jit):
          vm.installJit()
        vm.prewarmScriptOps(e.script)
        let res = vm.interpret(e.script, e.chunk)
        check res != nil and res.typeId == tyInt and res.intVal == 0
      else:
        skip()

    test "inlined leaf callee global accesses hoist exact (xrand shape)":
      # Regression: a leaf callee whose body (26 raw ops, 23 emitted
      # after the dead param-init skip) reads/writes a global was
      # never inlined (the size cap counted raw ops) and its globals
      # never hoisted (the hoist scan only saw trace pcs), so the
      # trace paid a bridged call plus per-access PushG/PopG bridges
      # per lap. The cap now bounds emitted ops and the hoist scan
      # includes inlined-callee global accesses (kind-checked at the
      # inline PopG sites, retrying unhoisted on mismatch).
      when defined(features.vancode.gradualTypes) and
          defined(features.vancode.dynOps):
        proc dynBin(op: string, a, b: Node): Node =
          newTree(nkDynOp, newIdent(op), a, b)
        proc buildNodes(): seq[Node] =
          proc xsStmt(shiftOp: string, k: int): Node =
            newTree(nkInfix, newIdent("="), newIdent("xs"),
              dynBin("^", newIdent("xs"),
                dynBin(shiftOp, newIdent("xs"), newIntLit(k))))
          let xrand = mkProcNode("xrand", "any", mkFormal("any", []),
            newTree(nkBlock,
              xsStmt("<<", 13), xsStmt(">>>", 17), xsStmt("<<", 5),
              newTree(nkReturn,
                dynBin("/", dynBin(">>>", newIdent("xs"), newIntLit(0)),
                  newFloatLit(4294967296.0)))))
          proc callAssign(name: string): Node =
            newTree(nkVar, newTree(nkBlock, newIdentDefs(
              [newIdent(name)], newIdent("any"),
              newTree(nkCall, newIdent("xrand")))))
          let loop = newTree(nkWhile,
            newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(500)),
            newTree(nkBlock,
              callAssign("x"), callAssign("y"),
              newTree(nkIf, newTree(nkInfix, newIdent("<"),
                newTree(nkInfix, newIdent("+"),
                  dynBin("*", newIdent("x"), newIdent("x")),
                  dynBin("*", newIdent("y"), newIdent("y"))),
                newIntLit(1)),
                newTree(nkBlock, newTree(nkInfix, newIdent("="),
                  newIdent("inside"),
                  newTree(nkInfix, newIdent("+"), newIdent("inside"),
                    newIntLit(1))))),
              newTree(nkInfix, newIdent("="), newIdent("i"),
                newTree(nkInfix, newIdent("+"), newIdent("i"),
                  newIntLit(1)))))
          @[mkVar("xs", "any", newIntLit(123456789)), xrand,
            mkVar("inside", "int", newIntLit(0)),
            mkVar("i", "int", newIntLit(0)), loop, newIdent("inside")]
        proc runXrand(jit: bool): tuple[inside, xs: Value] =
          let e = newEnv("xrandhoist")
          when compiles(e.gen.withStrictTypes(false)):
            discard e.gen.withStrictTypes(false)
          e.gen.allowExprResult = true
          let ast = Ast(sourcePath: "xrandhoist", nodes: buildNodes())
          e.gen.genScript(ast, none(string))
          var vm: Vm
          if jit:
            vm = newVirtualMachine(VMPreferences(
              enableHotCodeDetection: true))
            when defined(features.vancode.jit):
              vm.installJit()
            vm.prewarmScriptOps(e.script)
          else:
            vm = newVm()
          let res = vm.interpret(e.script, e.chunk)
          (res, vm.globals.getOrDefault("xs", nil))
        proc sameVal(a, b: Value): bool =
          if a == nil or b == nil: return a == b
          if a.typeId != b.typeId: return false
          case a.typeId
          of tyInt: a.intVal == b.intVal
          of tyFloat: a.floatVal == b.floatVal
          of tyBool: a.boolVal == b.boolVal
          else: true
        let (plainIn, plainXs) = runXrand(false)
        let (jitIn, jitXs) = runXrand(true)
        check sameVal(jitIn, plainIn)
        check sameVal(jitXs, plainXs)
      else:
        skip()

    test "lap ring compaction keeps live strings exact (append loop)":
      # Regression: rooted string intermediates accumulated in the
      # 16384-entry ring until wrap, so a hot append loop retained
      # O(window x current length) bytes (100k appends peaked at
      # gigabytes). Traces now compact the lap segment at the
      # back-edge (collect live slot values, release temporaries,
      # re-root live); the built string must stay byte-exact.
      when defined(features.vancode.gradualTypes) and
          defined(features.vancode.dynOps):
        proc buildAppend(): seq[Node] =
          let loop = newTree(nkWhile,
            newTree(nkInfix, newIdent("<"), newIdent("i"),
              newIntLit(300)),
            newTree(nkBlock,
              newTree(nkInfix, newIdent("="), newIdent("s"),
                newTree(nkDynOp, newIdent("+"), newIdent("s"),
                  newIdent("chunk"))),
              newTree(nkInfix, newIdent("="), newIdent("i"),
                newTree(nkInfix, newIdent("+"), newIdent("i"),
                  newIntLit(1)))))
          @[mkVar("chunk", "any", newStringLit("0123456")),
            mkVar("s", "any", newStringLit("")),
            mkVar("i", "int", newIntLit(0)), loop, newIdent("s")]
        proc runAppend(jit: bool): Value =
          let e = newEnv("lapappend")
          when compiles(e.gen.withStrictTypes(false)):
            discard e.gen.withStrictTypes(false)
          e.gen.allowExprResult = true
          let ast = Ast(sourcePath: "lapappend", nodes: buildAppend())
          e.gen.genScript(ast, none(string))
          var vm: Vm
          if jit:
            vm = newVirtualMachine(VMPreferences(
              enableHotCodeDetection: true))
            when defined(features.vancode.jit):
              vm.installJit()
            vm.prewarmScriptOps(e.script)
          else:
            vm = newVm()
          vm.interpret(e.script, e.chunk)
        let plain = runAppend(false)
        let traced = runAppend(true)
        check plain != nil and plain.typeId == tyString and
          plain.stringVal != nil and strFlat(plain).len == 2100
        check traced != nil and traced.typeId == tyString and
          traced.stringVal != nil and
          strFlat(traced) == strFlat(plain)
      else:
        skip()
