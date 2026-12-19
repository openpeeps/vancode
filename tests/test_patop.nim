# Stack-bytecode suite: skipped in register builds (the register
# backend has no stack opcodes; see tests/test_register.nim).
when not defined(features.vancode.registerVm):
  import unittest
  import std/[options, tables, json, math]
  import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym, policy]
  import ../src/vancode/interpreter/stdlib/syslib
  import ../src/vancode/interpreter/stdlib/utils
  when defined(features.vancode.jit):
    import ../src/vancode/interpreter/jit/jit as jitmod

  # Pattern/spread shape operations (`opcPatOp`): the `dynPatOp`
  # semantics are pinned here at value level plus VM level (explicit
  # opcode emission). The gradual-codegen routing behind
  # `-d:features.vancode.patOps` is pinned by `test_dynflags`
  # (both-sides assertions) and by the Carne frontend suites.
  #
  # Semantics are the exact ones Carne's deleted host helpers
  # (`patRoot`, `patRootArr`, `arrSpread`, `arrTail`, `objRest`,
  # single-source `objAssign`) implemented.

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

  proc runPatOp(e: auto, op: PatOpId, a: Node): Value =
    discard e.gen.genExpr(a)
    block:
      var ch = e.chunk
      ch.emit(opcPatOp)
      ch.emit(op.uint8)
      ch.emit(opcHalt)
    newVm().interpret(e.script, e.chunk)

  proc intArr(vals: varargs[int64]): Value =
    result = initArray(vals.len)
    for i, v in vals:
      result.objectVal.fields[i] = initValue(v).toStorage()

  proc objOf(pairs: varargs[tuple[k: string, v: int64]]): Value =
    result = initObject(tyObjectStorage, 0)
    result.objectVal = Object(isForeign: false, keys: @[], fields: @[])
    for (k, v) in pairs:
      discard dynSetProp(result, initValue(k), initValue(v))

  suite "pattern roots (dynPatRootObj/Arr)":
    test "object root passes non-nil through, throws on nil":
      let o = objOf(("a", 1'i64))
      check dynPatRootObj(o) == o
      check dynPatRootObj(initValue(5)).intVal == 5
      expect CatchableError:
        discard dynPatRootObj(nil)
      expect CatchableError:
        discard dynPatRootObj(Value(typeId: tyNil))

    test "array root accepts arrays, strings, JSON arrays":
      check dynPatRootArr(intArr(1, 2)) != nil
      check strFlat(dynPatRootArr(initValue("ab"))) == "ab"
      check dynPatRootArr(initValue(parseJson("[1, 2]"))) != nil
      expect CatchableError:
        discard dynPatRootArr(nil)
      expect CatchableError:
        discard dynPatRootArr(objOf(("a", 1'i64)))
      expect CatchableError:
        discard dynPatRootArr(initValue(parseJson("""{"a": 1}""")))

    test "isArray is plain arrays only":
      check dynIsArray(intArr(1))
      check not dynIsArray(initValue(parseJson("[1]")))
      check not dynIsArray(nil)
      check not dynIsArray(objOf(("a", 1'i64)))

  suite "spread and tail (dynArrSpread/dynArrTail)":
    test "array spread passes arrays, copies JSON, splits strings":
      let a = intArr(1, 2)
      check dynArrSpread(a) == a
      let j = dynArrSpread(initValue(parseJson("[1, 2]")))
      check j.typeId == tyArrayObject and j.objectVal.fields.len == 2
      check j.objectVal.fields[1].toValue().jsonVal.getInt == 2
      let s = dynArrSpread(initValue("h\xc3\xa9"))
      check s.objectVal.fields.len == 2
      check strFlat(s.objectVal.fields[1].toValue()) == "\xc3\xa9"
      expect CatchableError:
        discard dynArrSpread(nil)
      expect CatchableError:
        discard dynArrSpread(initValue(5))
      expect CatchableError:
        discard dynArrSpread(objOf(("a", 1'i64)))

    test "array tail slices arrays, strings, JSON; lenient else":
      let t = dynArrTail(intArr(1, 2, 3, 4), initValue(2))
      check t.objectVal.fields.len == 2 and t.objectVal.fields[0].toValue().intVal == 3
      check dynArrTail(intArr(1), initValue(5)).objectVal.fields.len == 0
      let ts = dynArrTail(initValue("abcd"), initValue(1))
      check ts.objectVal.fields.len == 3
      check strFlat(ts.objectVal.fields[0].toValue()) == "b"
      let tj = dynArrTail(initValue(parseJson("[1, 2, 3]")), initValue(1))
      check tj.typeId == tyArrayObject and tj.objectVal.fields.len == 2
      check dynArrTail(nil, initValue(1)) == nil
      check dynArrTail(objOf(("a", 1'i64)), initValue(0)) == nil
      # fractional / negative n follows ToInteger + clamp
      check dynArrTail(intArr(1, 2, 3), initValue(1.9)).objectVal.fields.len == 2
      check dynArrTail(intArr(1, 2, 3), initValue(-2)).objectVal.fields.len == 3

  suite "object rest and spread (dynObjRest/dynObjSpread)":
    test "objRest drops listed keys, keeps order":
      let o = objOf(("a", 1'i64), ("b", 2'i64), ("c", 3'i64))
      let keys = intArr(0)
      keys.objectVal.fields[0] = initValue("b").toStorage()
      let r = dynObjRest(o, keys)
      check r.objectVal.keys == @["a", "c"]
      check r.objectVal.fields[1].toValue().intVal == 3
      check dynObjRest(nil, keys).objectVal.keys.len == 0
      let keys0 = intArr(0)
      keys0.objectVal.fields[0] = initValue("0").toStorage()
      let rj = dynObjRest(initValue(parseJson("[7, 8]")), keys0)
      check rj.objectVal.fields.len == 1 and rj.objectVal.fields[0].toValue().jsonVal.getInt == 8

    test "objSpread folds in order, nil skips, string indices":
      let t = objOf(("a", 1'i64))
      discard dynObjSpread(t, objOf(("a", 2'i64), ("b", 3'i64)))
      check t.objectVal.keys == @["a", "b"]
      check t.objectVal.fields[0].toValue().intVal == 2
      discard dynObjSpread(t, nil)
      check t.objectVal.keys.len == 2
      discard dynObjSpread(t, initValue("xy"))
      check strFlat(dynGetProp(t, initValue("0"))) == "x"
      check strFlat(dynGetProp(t, initValue("1"))) == "y"
      expect CatchableError:
        discard dynObjSpread(nil, objOf(("a", 1'i64)))
      expect CatchableError:
        discard dynObjSpread(intArr(1), objOf(("a", 1'i64)))

  suite "pattern op through the VM (opcPatOp)":
    test "explicit opcode root and spread":
      let e = newEnv("patopvm")
      let v = e.runPatOp(popRootArr, newStringLit("ab"))
      check v != nil and v.typeId == tyString and strFlat(v) == "ab"
      let e2 = newEnv("patopvm2")
      expect CatchableError:
        discard e2.runPatOp(popRootObj, newNil())

  when defined(features.vancode.jit):
    suite "pattern op under JIT":
      test "hot loop with arrTail stays exact (bridge)":
        var lit = newTree(nkArray)
        for i in 0 ..< 500:
          lit.add(newIntLit(i))
        let tailNode = newTree(nkPatOp, newIdent("arrTail"),
          newIdent("a"), newIntLit(499))
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(200)),
          newTree(nkBlock,
            newTree(nkLet, newTree(nkBlock, newIdentDefs(
              [newIdent("t")], newEmpty(), tailNode))),
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"),
                newTree(nkDynOp, newIdent("*"),
                  newTree(nkBracket, newIdent("t"), newIntLit(0)),
                  newIntLit(1)))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let e = newEnv("patophot")
        # Flag-off builds fall back to host calls by name; flag-on
        # builds emit opcodes and ignore these registrations.
        e.script.addProc(e.module, "arrTail",
          @[paramDef("a", ttyAny), paramDef("n", ttyAny)], ttyAny,
          impl = proc (args: StackView, argc: int): Value =
            if argc < 2: nil else: dynPatOp(popArrTail, args[0], args[1]))
        e.script.addProc(e.module, "jsAdd",
          @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyAny,
          impl = proc (args: StackView, argc: int): Value =
            if argc < 2: initValue("undefined")
            else: dynBinaryOp(dopAdd, args[0], args[1]))
        e.script.addProc(e.module, "jsMul",
          @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyFloat,
          impl = proc (args: StackView, argc: int): Value =
            if argc < 2: initValue(0.0/0.0)
            else: dynBinaryOp(dopMul, args[0], args[1]))
        e.gen.allowExprResult = true
        let ast2 = Ast(sourcePath: "patophot", nodes: @[
          mkVar("a", "any", lit),
          mkVar("s", "float", newFloatLit(0.0)),
          mkVar("i", "int", newIntLit(0)),
          loop, newIdent("s")])
        e.gen.genScript(ast2, none(string))
        let prefs = VMPreferences(enableHotCodeDetection: true)
        let vm = newVirtualMachine(prefs)
        vm.installJit()
        vm.prewarmScriptOps(e.script)
        let res = vm.interpret(e.script, e.chunk)
        # tail(a, 499) = [499]; 200 iterations of +499
        check res != nil and res.typeId == tyFloat and res.floatVal == 99800.0

  suite "deleteProp and arrConcat (dynPatOp)":
    test "deleteProp nil-holes objects and arrays, nil base is false":
      let o = objOf(("a", 1'i64), ("b", 2'i64))
      check dynDeleteProp(o, initValue("a")).boolVal
      check dynGetProp(o, initValue("a")) == nil
      check dynGetProp(o, initValue("b")).intVal == 2
      check dynDeleteProp(o, initValue("missing")).boolVal
      check dynDeleteProp(o, initValue(2)).boolVal
      let a = intArr(1, 2, 3)
      check dynDeleteProp(a, initValue(1)).boolVal
      check dynGetProp(a, initValue(1)) == nil
      check dynDeleteProp(a, initValue("2")).boolVal
      check dynGetProp(a, initValue(2)) == nil
      check dynDeleteProp(a, initValue(9)).boolVal
      check not dynDeleteProp(nil, initValue("a")).boolVal
      check not dynDeleteProp(Value(typeId: tyNil),
        initValue("a")).boolVal
      check dynDeleteProp(initValue(5), initValue("a")).boolVal

    test "arrConcat spreads arrays one level, wraps scalars":
      let c = dynArrConcat(intArr(1, 2), intArr(3))
      check c.typeId == tyArrayObject and c.objectVal.fields.len == 3
      check c.objectVal.fields[2].toValue().intVal == 3
      let m = dynArrConcat(intArr(1), initValue("x"))
      check m.objectVal.fields.len == 2 and
        strFlat(m.objectVal.fields[1].toValue()) == "x"
      let n = dynArrConcat(nil, intArr(7))
      check n.objectVal.fields.len == 2 and
        n.objectVal.fields[0].typeId == tyNil and
        n.objectVal.fields[1].toValue().intVal == 7

    test "deleteProp through the VM (nkPatOp node)":
      let e = newEnv("delvm")
      # Flag-off fallback: host proc by name; flag-on emits opcode.
      e.script.addProc(e.module, "deleteProp",
        @[paramDef("o", ttyAny), paramDef("k", ttyAny)], ttyBool,
        impl = proc (args: StackView, argc: int): Value =
          if argc < 2: initValue(true)
          else: dynPatOp(popDeleteProp, args[0], args[1]))
      let objLit = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("a"), newIntLit(1)),
        newTree(nkColon, newIdent("b"), newIntLit(2)))
      let delNode = newTree(nkPatOp, newIdent("deleteProp"),
        newIdent("o"), newStringLit("a"))
      let res = e.run(@[
        mkVar("o", "any", objLit),
        mkVar("r", "any", delNode),
        newIdent("r")])
      check res != nil and res.typeId == tyBool and res.boolVal
else:
  when isMainModule:
    echo "skipped in register mode"
