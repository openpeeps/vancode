# Static typing suites for the frontend (typed mode is the default;
# `-d:features.vancode.dynamic` relaxes every check below to `any`).
#
# Covers: annotated declarations, assignment/return/call checks,
# overload resolution by argument types, int->float widening,
# object/alias/generic types, immutable and unset variables,
# index/condition/field checks — plus the permissive dynamic
# counterparts. The same file must pass under both mode defines.

import std/[options, strutils, unittest]

import vancode/abi/value
import vancode/frontend/[ast, script, symbols]
import vancode/ffi/[client, loader]

proc runProg(nodes: seq[Node]; setup: proc (s: Script, m: Module) {.closure.} =
    nil): Value =
  ## Friendly pipeline with a fresh script/module per run.
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  if setup != nil:
    setup(script, module)
  let gen = initCompiler(script, module)
  gen.genScript(Ast(sourcePath: "test", nodes: nodes))
  interpret(script)

proc expectCompileError(nodes: seq[Node]; substr: string;
    setup: proc (s: Script, m: Module) {.closure.} = nil) =
  var msg = ""
  try:
    discard runProg(nodes, setup)
  except ValueError as e:
    msg = e.msg
  check msg.len > 0
  check substr in msg

proc tyId(name: string): Node =
  newIdent(name)

proc decl(kind: NodeKind, name: string, ty: Node, init: Node): Node =
  newTree(kind, newTree(nkBlock,
    newIdentDefs([newIdent(name)], ty, init)))

proc letT(name: string, ty: Node, init: Node): Node =
  decl(nkLet, name, ty, init)

proc varT(name: string, ty: Node, init: Node): Node =
  decl(nkVar, name, ty, init)

proc letInf(name: string, init: Node): Node =
  letT(name, newEmpty(), init)

proc varInf(name: string, init: Node): Node =
  varT(name, newEmpty(), init)

proc assign(name: string, expr: Node): Node =
  newTree(nkInfix, newIdent("="), newIdent(name), expr)

proc binOp(op: string, a, b: Node): Node =
  newTree(nkInfix, newIdent(op), a, b)

proc blk(stmts: varargs[Node]): Node =
  newTree(nkBlock, stmts)

proc arrOf(elems: varargs[Node]): Node =
  newTree(nkArray, elems)

type
  StringBox = ref object
    values: seq[string]

proc collector(box: StringBox): proc (s: Script, m: Module) {.closure.} =
  ## Host setup registering `record(string)` into `box`.
  result = proc (s: Script, m: Module) {.closure.} =
    discard s.addProc(m, "record",
      @[paramDef("s", ttyString)], ttyVoid,
      proc (rt: Runtime, args: StackView, argc: int): Value {.closure.} =
        box.values.add(args[0].stringVal)
        emptyValue())

proc callRecord(expr: Node): Node =
  newCall(newIdent("record"), expr)

when not vancodeDynamic:
  suite "typed mode (strict)":
    test "annotated program runs (widening int->float on assign)":
      let res = runProg(@[
        varT("acc", tyId("float"), newIntLit(0)),
        varInf("i", newIntLit(0)),
        newTree(nkWhile, binOp("<", newIdent("i"), newIntLit(5)), blk(
          assign("acc", binOp("+", newIdent("acc"), newIdent("i"))),
          assign("i", binOp("+", newIdent("i"), newIntLit(1))))),
        newIdent("acc")])
      check asNumber(res) == 10.0

    test "declaration annotation mismatch is a compile error":
      expectCompileError(@[letT("x", tyId("int"), newStringLit("hi"))],
        "type mismatch")

    test "assignment mismatch is a compile error":
      expectCompileError(@[
        varT("x", tyId("int"), newIntLit(1)),
        assign("x", newStringLit("s"))], "type mismatch")

    test "let (immutable) reassignment is a compile error":
      expectCompileError(@[
        letT("x", tyId("int"), newIntLit(1)),
        assign("x", newIntLit(2))], "immutable")

    test "return type mismatch is a compile error":
      let body = blk(newTree(nkReturn, newStringLit("s")))
      expectCompileError(@[
        newTree(nkProc, newIdent("f"), newEmpty(),
          newTree(nkFormalParams, tyId("int")),
          body),
        newCall(newIdent("f"))], "type mismatch")

    test "annotated recursive proc runs":
      let body = blk(
        newTree(nkIf, binOp("<=", newIdent("n"), newIntLit(1)),
          blk(newTree(nkReturn, newIntLit(1)))),
        newTree(nkReturn, binOp("*", newIdent("n"),
          newCall(newIdent("fact"),
            binOp("-", newIdent("n"), newIntLit(1))))))
      let res = runProg(@[
        newTree(nkProc, newIdent("fact"), newEmpty(),
          newTree(nkFormalParams, tyId("int"),
            newIdentDefs([newIdent("n")], tyId("int"))),
          body),
        newCall(newIdent("fact"), newIntLit(5))])
      check asNumber(res) == 120.0

    test "host call with wrong argument type is a compile error":
      expectCompileError(@[
        newCall(newIdent("twice"), newStringLit("s"))],
        "no overload",
        setup = proc (s: Script, m: Module) {.closure.} =
          discard s.addProc(m, "twice",
            @[paramDef("x", ttyInt)], ttyInt,
            proc (rt: Runtime, args: StackView, argc: int): Value {.closure.} =
              int32Value(asInt32(args[0]) * 2)))

    test "overloads resolve by argument type":
      var seen: seq[string] = @[]
      let setup = proc (s: Script, m: Module) {.closure.} =
        discard s.addProc(m, "show", @[paramDef("x", ttyInt)], ttyVoid,
          proc (rt: Runtime, args: StackView, argc: int): Value {.closure.} =
            seen.add("int:" & $asInt32(args[0]))
            emptyValue())
        discard s.addProc(m, "show", @[paramDef("x", ttyString)], ttyVoid,
          proc (rt: Runtime, args: StackView, argc: int): Value {.closure.} =
            seen.add("str:" & args[0].stringVal)
            emptyValue())
      discard runProg(@[
        newCall(newIdent("show"), newIntLit(7)),
        newCall(newIdent("show"), newStringLit("a"))], setup)
      check seen == @["int:7", "str:a"]

    test "object type: fields typed, missing field rejected":
      let setup = proc (s: Script, m: Module) {.closure.} =
        discard newObjectType(m, "Point", @[
          ("x", m.sym("int")), ("y", m.sym("int"))])
      let lit = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("x"), newIntLit(3)),
        newTree(nkColon, newIdent("y"), newIntLit(4)))
      let res = runProg(@[
        varT("p", tyId("Point"), lit),
        binOp("+", newTree(nkDot, newIdent("p"), newIdent("x")),
          newTree(nkDot, newIdent("p"), newIdent("y")))], setup)
      check asNumber(res) == 7.0
      expectCompileError(@[
        varT("p", tyId("Point"), lit),
        newTree(nkDot, newIdent("p"), newIdent("z"))],
        "not a valid field", setup)
      expectCompileError(@[
        varT("p", tyId("Point"), lit),
        letT("s", tyId("string"),
          newTree(nkDot, newIdent("p"), newIdent("x")))],
        "type mismatch", setup)

    test "alias unwraps for compatibility":
      let setup = proc (s: Script, m: Module) {.closure.} =
        discard newAliasType(m, "Score", m.sym("int"))
      let res = runProg(@[
        letT("s", tyId("Score"), newIntLit(5)),
        newIdent("s")], setup)
      check asNumber(res) == 5.0
      expectCompileError(@[
        letT("s", tyId("Score"), newStringLit("x"))],
        "type mismatch", setup)

    test "generic array[T]: instantiation, elements, homogeneity":
      let res = runProg(@[
        letT("a", newTree(nkBracket, tyId("array"), tyId("int")),
          arrOf(newIntLit(1), newIntLit(2), newIntLit(3))),
        binOp("+", newTree(nkBracket, newIdent("a"), newIntLit(0)),
          newTree(nkBracket, newIdent("a"), newIntLit(2)))])
      check asNumber(res) == 4.0
      expectCompileError(@[
        letT("a", newTree(nkBracket, tyId("array"), tyId("int")),
          arrOf(newStringLit("s")))], "type mismatch")
      expectCompileError(@[
        letInf("a", arrOf(newIntLit(1), newStringLit("s")))],
        "type mismatch")

    test "non-int index and non-bool condition are compile errors":
      expectCompileError(@[
        letInf("a", arrOf(newIntLit(1))),
        newTree(nkBracket, newIdent("a"), newStringLit("x"))],
        "index")
      expectCompileError(@[
        newTree(nkIf, newIntLit(1), blk(newIntLit(1)))], "bool")

    test "read of never-assigned declared variable is a compile error":
      expectCompileError(@[
        varT("x", tyId("int"), newEmpty()),
        binOp("+", newIdent("x"), newIntLit(1))],
        "before being assigned")

    test "binary operand mismatches are compile errors":
      expectCompileError(@[
        letInf("x", binOp("+", newStringLit("a"), newIntLit(1)))],
        "type mismatch")
      expectCompileError(@[
        letInf("x", binOp("&", newStringLit("a"), newIntLit(1)))],
        "type mismatch")

    test "string concat typed":
      let box = StringBox(values: @[])
      discard runProg(@[
        letT("s", tyId("string"),
          binOp("&", newStringLit("a"), newStringLit("b"))),
        callRecord(newIdent("s"))], collector(box))
      check box.values == @["ab"]

    test "undeclared type annotation is a compile error":
      expectCompileError(@[
        letT("x", tyId("NoSuchType"), newIntLit(1))], "undeclared type")

when vancodeDynamic:
  suite "dynamic mode (permissive counterparts)":
    test "annotation/assignment mismatches run unchecked":
      let res = runProg(@[
        varT("x", tyId("int"), newStringLit("hi")),
        assign("x", newIntLit(1)),
        newIdent("x")])
      check asNumber(res) == 1.0

    test "wrong-typed host call still dispatches at runtime":
      let box = StringBox(values: @[])
      discard runProg(@[
        newCall(newIdent("record"), newIntLit(3))], collector(box))
      check box.values.len == 1

when not vancodeCaseSensitive:
  suite "case-insensitive names (default)":
    test "myVar and myVAR are the same symbol":
      let res = runProg(@[
        letT("myVar", tyId("int"), newIntLit(3)),
        binOp("+", newIdent("myVAR"), newIntLit(0))])
      check asNumber(res) == 3.0

suite "type relations (mode independent)":
  test "sameType / isAssignableTo primitives and widening":
    let m = newModule("t", some("t"))
    m.initSystemTypes()
    let intT = m.sym("int")
    let floatT = m.sym("float")
    let strT = m.sym("string")
    let anyT = m.sym("any")
    check sameType(intT, m.sym("int"))
    check not sameType(intT, strT)
    check sameType(anyT, strT)
    check isAssignableTo(floatT, intT)        # widening
    check not isAssignableTo(intT, floatT)    # narrowing rejected
    check isAssignableTo(anyT, strT)
    check isAssignableTo(strT, anyT)

  test "declared objects are nominal; builtin object is the top type":
    let m = newModule("t", some("t"))
    m.initSystemTypes()
    let a = newObjectType(m, "Veg", @[("kg", m.sym("int"))])
    let m2 = newModule("t2", some("t2"))
    m2.initSystemTypes()
    let b = newObjectType(m2, "Veg", @[("kg", m2.sym("int"))])
    check not sameType(a, b)
    check sameType(a, a)
    check sameType(a, m.sym("object"))
    check isAssignableTo(m.sym("object"), a)

  test "generic instantiation caches and distinguishes arguments":
    let m = newModule("t", some("t"))
    m.initSystemTypes()
    let base = m.sym("array")
    let intT = m.sym("int")
    let strT = m.sym("string")
    let ai = instantiateType(base, @[intT])
    check ai == instantiateType(base, @[intT])
    check ai != instantiateType(base, @[strT])
    check arrayElemOf(ai) == intT
    check sameType(ai, instantiateType(base, @[intT]))
    check not sameType(ai, instantiateType(base, @[strT]))

  test "coroutine[T] registers with result type":
    let m = newModule("t", some("t"))
    m.initSystemTypes()
    let coro = instantiateType(m.sym("coroutine"), @[m.sym("int")])
    check coro != nil
    check coro.coroResultTy == m.sym("int")

when not vancodeDynamic:
  test "mixed numeric if-branches join to float":
    let res = runProg(@[
      letT("x", tyId("float"),
        newTree(nkIf, newBoolLit(true), newIntLit(1), newFloatLit(2.5))),
      newIdent("x")])
    check asNumber(res) == 1.0
