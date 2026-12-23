# Typed DSL example: build a small statically-typed language on
# vancode (typed mode is the default build; no defines needed).
#
# The host declares a nominal `Point` object type, a `Score` alias,
# and a typed host proc; the script program uses annotations, a
# generic `array[Point]`, typed field access, and an annotated
# recursive-shape helper. Wrong shapes (e.g. `let p: Point = 3`,
# `pts[0].z`, or `dist2("x")`) are rejected at compile time with
# `type mismatch` errors — see tests/test_typed.nim.
#
#   clue build examples/typed_calc.nim && ./typed_calc

import std/[options]

import vancode/abi/value
import vancode/frontend/[ast, script, symbols]
import vancode/ffi/[client, loader]

proc tyId(name: string): Node =
  newIdent(name)

proc decl(kind: NodeKind, name: string, ty: Node, init: Node): Node =
  newTree(kind, newTree(nkBlock,
    newIdentDefs([newIdent(name)], ty, init)))

proc binOp(op: string, a, b: Node): Node =
  newTree(nkInfix, newIdent(op), a, b)

proc field(obj: Node, name: string): Node =
  newTree(nkDot, obj, newIdent(name))

proc index(obj: Node, idx: Node): Node =
  newTree(nkBracket, obj, idx)

proc main() =
  let script = newScript()
  let module = newModule("typed", some("typed"))
  module.initSystemTypes()

  # Host-side type declarations.
  discard newObjectType(module, "Point", @[
    ("x", module.sym("int")), ("y", module.sym("int"))])
  discard newAliasType(module, "Score", module.sym("int"))

  discard script.addProc(module, "echoInt",
    @[paramDef("n", ttyInt)], ttyVoid,
    proc (rt: Runtime, args: StackView, argc: int): Value =
      echo "score = ", int(asNumber(args[0]))
      emptyValue())

  let dist2Body = newTree(nkBlock,
    newTree(nkReturn, binOp("+",
      binOp("*", field(newIdent("p"), "x"), field(newIdent("p"), "x")),
      binOp("*", field(newIdent("p"), "y"), field(newIdent("p"), "y")))))
  let pointLit = proc (x, y: int64): Node =
    newTree(nkObjectStorage,
      newTree(nkColon, newIdent("x"), newIntLit(x)),
      newTree(nkColon, newIdent("y"), newIntLit(y)))

  let gen = initCompiler(script, module)
  gen.genScript(Ast(sourcePath: "typed", nodes: @[
    newTree(nkProc, newIdent("dist2"), newEmpty(),
      newTree(nkFormalParams, tyId("int"),
        newIdentDefs([newIdent("p")], tyId("Point"))),
      dist2Body),
    decl(nkVar, "pts",
      newTree(nkBracket, tyId("array"), tyId("Point")),
      newTree(nkArray, pointLit(3, 4), pointLit(1, 2))),
    decl(nkLet, "total", tyId("int"),
      binOp("+",
        newCall(newIdent("dist2"), index(newIdent("pts"), newIntLit(0))),
        newCall(newIdent("dist2"), index(newIdent("pts"), newIntLit(1))))),
    decl(nkLet, "score", tyId("Score"), newIdent("total")),
    newCall(newIdent("echoInt"), newIdent("score"))
  ]))
  discard interpret(script)

when isMainModule:
  main()
