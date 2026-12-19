# Stack-bytecode suite: skipped in register builds (the register
# backend has no stack opcodes; see tests/test_register.nim).
when not defined(features.vancode.registerVm):
  import unittest
  import std/[options, tables, json]
  import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym, policy]
  import ../src/vancode/interpreter/stdlib/syslib
  import ../src/vancode/interpreter/stdlib/utils
  when defined(features.vancode.jit):
    import ../src/vancode/interpreter/jit/jit as jitmod

  # Dynamic property stores (`opcSetDyn`): the `dynSetProp` matrix is
  # pinned here at value level plus VM stack-discipline level (explicit
  # opcode emission, like the `opcSetJ` suite below `test_dynget`). The
  # gradual-codegen routing behind `-d:features.vancode.dynSetField`
  # (plus `-d:features.vancode.strictUndeclared`) is pinned by
  # `test_dynflags` (both-sides assertions) and by the Carne frontend
  # suites, which build with gradual types and the flags on.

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

  proc intArr(vals: varargs[int64]): Value =
    result = initArray(vals.len)
    for i, v in vals:
      result.objectVal.fields[i] = initValue(v).toStorage()

  suite "dynamic set value matrix (dynSetProp)":
    test "object replace and add round-trip":
      var o = initObject(tyObjectStorage, 0)
      o.objectVal = Object(isForeign: false, keys: @["a"], fields: @[initValue(1).toStorage()])
      check dynSetProp(o, initValue("a"), initValue(2)) != nil
      check o.objectVal.fields[0].toValue().intVal == 2
      check o.objectVal.keys.len == 1
      discard dynSetProp(o, initValue("b"), initValue(3))
      check o.objectVal.keys == @["a", "b"]
      check o.objectVal.fields[1].toValue().intVal == 3

    test "object int key stringifies":
      var o = initObject(tyObjectStorage, 0)
      o.objectVal = Object(isForeign: false, keys: @[], fields: @[])
      discard dynSetProp(o, initValue(0'i64), initValue(42))
      check o.objectVal.keys == @["0"]
      check o.objectVal.fields[0].toValue().intVal == 42

    test "array positional store, growth has nil holes":
      var a = intArr(10, 20)
      discard dynSetProp(a, initValue(0'i64), initValue(99))
      check a.objectVal.fields[0].toValue().intVal == 99
      discard dynSetProp(a, initValue(4'i64), initValue(50))
      check a.objectVal.fields.len == 5
      check a.objectVal.fields[2].toValue() == nil
      check a.objectVal.fields[3].toValue() == nil
      check a.objectVal.fields[4].toValue().intVal == 50

    test "array negative and non-position keys are no-ops":
      var a = intArr(10, 20)
      discard dynSetProp(a, initValue(-1'i64), initValue(99))
      check a.objectVal.fields.len == 2
      check a.objectVal.fields[0].toValue().intVal == 10
      discard dynSetProp(a, initValue("foo"), initValue(99))
      check a.objectVal.fields.len == 2

    test "array cap raises, like the old host path":
      var a = intArr(1)
      expect CatchableError:
        discard dynSetProp(a, initValue(4_000_001'i64), initValue(1))

    test "array length truncates and extends":
      var a = intArr(1, 2, 3, 4)
      discard dynSetProp(a, initValue("length"), initValue(2'i64))
      check a.objectVal.fields.len == 2
      check a.objectVal.fields[1].toValue().intVal == 2
      discard dynSetProp(a, initValue("length"), initValue(4'i64))
      check a.objectVal.fields.len == 4
      check a.objectVal.fields[2].toValue() == nil
      check a.objectVal.fields[3].toValue() == nil

    test "array length rejects non-integers and negatives":
      var a = intArr(1, 2)
      expect FieldDefect:
        discard dynSetProp(a, initValue("length"), initValue(-1'i64))
      expect FieldDefect:
        discard dynSetProp(a, initValue("length"), initValue(2.5))
      check a.objectVal.fields.len == 2

    test "nil base throws":
      expect FieldDefect:
        discard dynSetProp(nil, initValue("a"), initValue(1))

    test "strings and JSON are immutable no-ops":
      let s = initValue("hi")
      check dynSetProp(s, initValue(0'i64), initValue("X")) != nil
      check strFlat(s) == "hi"
      let j = initValue(parseJson("""{"a": 1}"""))
      discard dynSetProp(j, initValue("a"), initValue(99))
      check j.jsonVal["a"].getInt == 1

    test "store completes with the assigned value":
      var o = initObject(tyObjectStorage, 0)
      o.objectVal = Object(isForeign: false, keys: @[], fields: @[])
      let v = dynSetProp(o, initValue("a"), initValue(7))
      check v != nil and v.typeId == tyInt and v.intVal == 7

  suite "dynamic set through the VM (opcSetDyn)":
    test "explicit opcode stores and pushes the value":
      let e = newEnv("setdynvm")
      let arr = intArr(10, 20)
      e.script.addProc(e.module, "anyArr", @[], ttyAny,
        impl = proc (args: StackView, argc: int): Value = arr)
      discard e.gen.genExpr(newTree(nkCall, newIdent("anyArr")))
      discard e.gen.genExpr(newIntLit(1))
      discard e.gen.genExpr(newIntLit(99))
      block:
        var ch = e.chunk
        ch.emit(opcSetDyn)
        ch.emit(opcHalt)
      let v = newVm().interpret(e.script, e.chunk)
      check v != nil and v.typeId == tyInt and v.intVal == 99
      check arr.objectVal.fields[1].toValue().intVal == 99

    test "explicit opcode nil base raises":
      let e = newEnv("setdynnil")
      discard e.gen.genExpr(newNil())
      discard e.gen.genExpr(newStringLit("a"))
      discard e.gen.genExpr(newIntLit(1))
      block:
        var ch = e.chunk
        ch.emit(opcSetDyn)
        ch.emit(opcHalt)
      expect FieldDefect:
        discard newVm().interpret(e.script, e.chunk)
else:
  when isMainModule:
    echo "skipped in register mode"
