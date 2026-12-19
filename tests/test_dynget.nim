# Stack-bytecode suite: skipped in register builds (the register
# backend has no stack opcodes; see tests/test_register.nim).
when not defined(features.vancode.registerVm):
  import unittest
  import std/[options, tables, strutils, json]
  import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym, policy]
  import ../src/vancode/interpreter/stdlib/syslib
  import ../src/vancode/interpreter/stdlib/utils
  when defined(features.vancode.jit):
    import ../src/vancode/interpreter/jit/jit as jitmod

  # Dynamic nil-safe property reads (`opcGetDyn`): unconditionally
  # routed shapes (any receivers, strings, dynamic object keys) are
  # pinned here in the typed harness. Gradual-only shapes (typed
  # arrays out of range, known object keys after later stores, dot
  # `length`, JSON) are covered by frontend suites running with
  # gradual types on (Carne: test_jsnative/test_classlib).

  proc newEnv(file = "test"): tuple[script: Script, module: Module, chunk: Chunk, gen: CodeGen] =
    let c = newChunk(file)
    let s = newScript(c)
    let m = newModule(file, some(file))
    m.initSystemTypes()
    s.initSystemOps(m)
    let g = initCompiler(s, m, c, nil, nil)
    g.allowExprResult = true
    (s,m,c,g)

  proc run(p: auto, nodes: seq[Node]): Value =
    let ast = Ast(sourcePath:"test", nodes: nodes)
    p.gen.genScript(ast, none(string))
    newVm().interpret(p.script, p.chunk)

  proc mkVar(name: string, typ: string, val: Node): Node =
    let ty = if typ.len==0: newEmpty() else: newIdent(typ)
    let defs = newIdentDefs([newIdent(name)], ty, val)
    newTree(nkVar, newTree(nkBlock, defs))

  when defined(features.vancode.jit):
    proc runHot(nodes: seq[Node]): Value =
      ## JIT-enabled runner mirroring test_jit_trace_repro's harness:
      ## hot loops trace-compile exactly like an embedder hot loop.
      let e = newEnv("dyngethot")
      e.gen.allowExprResult = true
      let ast = Ast(sourcePath: "dyngethot", nodes: nodes)
      e.gen.genScript(ast, none(string))
      let prefs = VMPreferences(enableHotCodeDetection: true)
      let vm = newVirtualMachine(prefs)
      vm.installJit()
      vm.prewarmScriptOps(e.script)
      vm.interpret(e.script, e.chunk)

  proc anyArrProc(a: Value): ForeignProc =
    result = proc (args: StackView, argc: int): Value = a

  suite "dynamic get (opcGetDyn)":
    test "string index is rune-based, OOB is nil":
      let e = newEnv()
      let v = e.run(@[
        mkVar("s", "string", newStringLit("h\xc3\xa9llo")),
        newTree(nkBracket, newIdent("s"), newIntLit(1))])
      check v != nil and v.typeId == tyString and strFlat(v) == "\xc3\xa9"
      let e2 = newEnv("stroob")
      let v2 = e2.run(@[
        mkVar("s", "string", newStringLit("hi")),
        newTree(nkBracket, newIdent("s"), newIntLit(9))])
      check v2 == nil or v2.typeId == tyNil

    test "string length via bracket":
      let e = newEnv()
      let v = e.run(@[
        mkVar("s", "string", newStringLit("hi")),
        newTree(nkBracket, newIdent("s"), newStringLit("length"))])
      check v != nil and v.typeId == tyInt and v.intVal == 2

    test "any receiver misses to nil":
      let e = newEnv()
      e.script.addProc(e.module, "anyVal", @[], ttyAny,
        impl = proc (args: StackView, argc: int): Value = initValue(7))
      let v = e.run(@[
        newTree(nkBracket, newTree(nkCall, newIdent("anyVal")), newIntLit(0))])
      check v == nil or v.typeId == tyNil

    test "any receiver holding an array reads, lengths, OOBs to nil":
      let arr = initArray(2)
      arr.objectVal.fields[0] = initValue(10).toStorage()
      arr.objectVal.fields[1] = initValue(20).toStorage()
      let e = newEnv()
      e.script.addProc(e.module, "anyArr", @[], ttyAny,
        impl = anyArrProc(arr))
      let v = e.run(@[
        newTree(nkBracket, newTree(nkCall, newIdent("anyArr")), newIntLit(1))])
      check v != nil and v.typeId == tyInt and v.intVal == 20
      let e2 = newEnv("anylen")
      e2.script.addProc(e2.module, "anyArr", @[], ttyAny,
        impl = anyArrProc(arr))
      let v2 = e2.run(@[
        newTree(nkBracket, newTree(nkCall, newIdent("anyArr")),
          newStringLit("length"))])
      check v2 != nil and v2.typeId == tyInt and v2.intVal == 2
      let e3 = newEnv("anyoor")
      e3.script.addProc(e3.module, "anyArr", @[], ttyAny,
        impl = anyArrProc(arr))
      let v3 = e3.run(@[
        newTree(nkBracket, newTree(nkCall, newIdent("anyArr")), newIntLit(5))])
      check v3 == nil or v3.typeId == tyNil

    test "object dynamic key hits and misses":
      let e = newEnv()
      let obj = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("a"), newIntLit(1)))
      let v = e.run(@[
        mkVar("o", "", obj),
        mkVar("k", "string", newStringLit("a")),
        newTree(nkBracket, newIdent("o"), newIdent("k"))])
      check v != nil and v.typeId == tyInt and v.intVal == 1
      let e2 = newEnv("objmiss")
      let v2 = e2.run(@[
        mkVar("o", "", newTree(nkObjectStorage,
          newTree(nkColon, newIdent("a"), newIntLit(1)))),
        mkVar("m", "string", newStringLit("missing")),
        newTree(nkBracket, newIdent("o"), newIdent("m"))])
      check v2 == nil or v2.typeId == tyNil

    test "object int key stringifies":
      let e = newEnv()
      let obj = newTree(nkObjectStorage,
        newTree(nkColon, newStringLit("0"), newIntLit(42)))
      let v = e.run(@[
        mkVar("o", "", obj),
        newTree(nkBracket, newIdent("o"), newIntLit(0))])
      check v != nil and v.typeId == tyInt and v.intVal == 42

  when defined(features.vancode.jit):
    suite "dynamic get under JIT":
      test "hot any-typed int-array reads stay exact":
        var lit = newTree(nkArray)
        for i in 0 ..< 500:
          lit.add(newIntLit(i))
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(500)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("t"),
              newTree(nkBracket, newIdent("a"), newIdent("i"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let res = runHot(@[
          mkVar("a", "any", lit),
          mkVar("t", "int", newIntLit(0)),
          mkVar("i", "int", newIntLit(0)),
          loop, newIdent("t")])
        check res != nil and res.typeId == tyInt and res.intVal == 499

      test "hot mixed-array reads fall back to the slow bridge exactly":
        let arr = initArray(101)
        for i in 0 ..< 100:
          arr.objectVal.fields[i] = initValue(i.int64).toStorage()
        arr.objectVal.fields[100] = initValue("end").toStorage()
        # No kind notes: stays generic, so every read takes the bridge.
        var e = newEnv("dynmixhot")
        e.script.addProc(e.module, "anyArr", @[], ttyAny,
          impl = anyArrProc(arr))
        e.gen.allowExprResult = true
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(101)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("t"),
              newTree(nkBracket, newIdent("a"), newIdent("i"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let ast = Ast(sourcePath: "dynmixhot", nodes: @[
          mkVar("a", "any", newTree(nkCall, newIdent("anyArr"))),
          mkVar("t", "any", newTree(nkCall, newIdent("anyArr"))),
          mkVar("i", "int", newIntLit(0)),
          loop, newIdent("t")])
        e.gen.genScript(ast, none(string))
        let prefs = VMPreferences(enableHotCodeDetection: true)
        let vm = newVirtualMachine(prefs)
        vm.installJit()
        vm.prewarmScriptOps(e.script)
        let res = vm.interpret(e.script, e.chunk)
        check res != nil and res.typeId == tyString and strFlat(res) == "end"

  suite "json set (opcSetJ)":
    test "object field set and add round-trip through getJ":
      let e = newEnv()
      let node = parseJson("""{"a": 1}""")
      e.script.addProc(e.module, "anyJson", @[], ttyJson,
        impl = proc (args: StackView, argc: int): Value = initValue(node))
      let recv = newTree(nkCall, newIdent("anyJson"))
      discard e.gen.genExpr(recv)
      discard e.gen.genExpr(newStringLit("a"))
      discard e.gen.genExpr(newIntLit(99))
      block:
        var ch = e.chunk
        ch.emit(opcSetJ)
      discard e.gen.genExpr(newTree(nkBracket,
        newTree(nkCall, newIdent("anyJson")), newStringLit("a")))
      block:
        var ch = e.chunk
        ch.emit(opcHalt)
      let v = newVm().interpret(e.script, e.chunk)
      check v != nil and v.typeId == tyJsonStorage and v.jsonVal.kind == JInt and
        v.jsonVal.getInt == 99
      # added keys land too
      let e2 = newEnv("jsonadd")
      e2.script.addProc(e2.module, "anyJson", @[], ttyJson,
        impl = proc (args: StackView, argc: int): Value = initValue(node))
      let recv2 = newTree(nkCall, newIdent("anyJson"))
      discard e2.gen.genExpr(recv2)
      discard e2.gen.genExpr(newStringLit("b"))
      discard e2.gen.genExpr(newIntLit(7))
      block:
        var ch = e2.chunk
        ch.emit(opcSetJ)
      discard e2.gen.genExpr(newTree(nkBracket,
        newTree(nkCall, newIdent("anyJson")), newStringLit("b")))
      block:
        var ch = e2.chunk
        ch.emit(opcHalt)
      let v2 = newVm().interpret(e2.script, e2.chunk)
      check v2 != nil and v2.typeId == tyJsonStorage and
        v2.jsonVal.kind == JInt and v2.jsonVal.getInt == 7

    test "array in-bounds set round-trips, OOB raises":
      let e = newEnv()
      let node = parseJson("""[1, 2]""")
      e.script.addProc(e.module, "anyJson", @[], ttyJson,
        impl = proc (args: StackView, argc: int): Value = initValue(node))
      let recv = newTree(nkCall, newIdent("anyJson"))
      discard e.gen.genExpr(recv)
      discard e.gen.genExpr(newIntLit(0))
      discard e.gen.genExpr(newIntLit(42))
      block:
        var ch = e.chunk
        ch.emit(opcSetJ)
      discard e.gen.genExpr(newTree(nkBracket,
        newTree(nkCall, newIdent("anyJson")), newIntLit(0)))
      block:
        var ch = e.chunk
        ch.emit(opcHalt)
      let v = newVm().interpret(e.script, e.chunk)
      check v != nil and v.typeId == tyJsonStorage and v.jsonVal.kind == JInt and
        v.jsonVal.getInt == 42
      let e2 = newEnv("jsonoob")
      e2.script.addProc(e2.module, "anyJson", @[], ttyJson,
        impl = proc (args: StackView, argc: int): Value = initValue(node))
      let recv2 = newTree(nkCall, newIdent("anyJson"))
      discard e2.gen.genExpr(recv2)
      discard e2.gen.genExpr(newIntLit(9))
      discard e2.gen.genExpr(newIntLit(1))
      block:
        var ch = e2.chunk
        ch.emit(opcSetJ)
      block:
        var ch = e2.chunk
        ch.emit(opcHalt)
      expect IndexDefect:
        discard newVm().interpret(e2.script, e2.chunk)
else:
  when isMainModule:
    echo "skipped in register mode"
