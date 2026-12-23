# bindFn bindings tier: kinds inferred from Nim signatures, strict
# arity/kind checks at the generated wrapper, result conversion
# (including string returns through the runtime).
import std/[options, unittest]

import vancode/abi/value
import vancode/frontend/[ast, script, symbols]
import vancode/ffi/[client, loader]

proc runBind(nodes: seq[Node],
    setup: proc (script: Script, module: Module) {.closure.}): Value =
  let script = newScript()
  let module = newModule("bind-test", some("bind-test"))
  module.initSystemTypes()
  setup(script, module)
  let gen = initCompiler(script, module)
  gen.genScript(Ast(sourcePath: "bind-test", nodes: nodes))
  interpret(script)

suite "bindFn bindings tier":
  test "string and int conversions round-trip":
    let v = runBind(
      @[newCall(newIdent("len"), newStringLit("hello"))],
      proc (script: Script, module: Module) {.closure.} =
        script.bindFn(module, "len", proc (s: string): int = s.len))
    check v.intVal == 5

  test "string results are built through the runtime":
    let v = runBind(
      @[newCall(newIdent("greet"), newStringLit("Ada"))],
      proc (script: Script, module: Module) {.closure.} =
        script.bindFn(module, "greet", proc (name: string): string =
          "Hello, " & name))
    check v.stringVal == "Hello, Ada"

  test "numeric widening and bool params":
    let half = runBind(
      @[newCall(newIdent("half"), newIntLit(5))],
      proc (script: Script, module: Module) {.closure.} =
        script.bindFn(module, "half", proc (x: float64): float64 = x / 2))
    check half.floatVal == 2.5
    let neg = runBind(
      @[newCall(newIdent("negate"), newBoolLit(true))],
      proc (script: Script, module: Module) {.closure.} =
        script.bindFn(module, "negate", proc (b: bool): bool = not b))
    check neg.boolVal == false

  test "value passthrough":
    let v = runBind(
      @[newCall(newIdent("id"), newIntLit(42))],
      proc (script: Script, module: Module) {.closure.} =
        script.bindFn(module, "id", proc (x: Value): Value = x))
    check v.intVal == 42

  test "overloads dispatch by runtime kind":
    var seen: seq[string] = @[]
    discard runBind(
      @[
        newCall(newIdent("print"), newStringLit("hi")),
        newCall(newIdent("print"), newIntLit(7)),
      ],
      proc (script: Script, module: Module) {.closure.} =
        script.bindFn(module, "print", proc (s: string) =
          seen.add("s:" & s))
        script.bindFn(module, "print", proc (n: int) =
          seen.add("i:" & $n)))
    check seen == @["s:hi", "i:7"]

  test "wrong kind raises a typed mismatch (via any value)":
    expect CatchableError:
      discard runBind(
        @[newCall(newIdent("greet"),
          newCall(newIdent("id"), newIntLit(42)))],
        proc (script: Script, module: Module) {.closure.} =
          script.bindFn(module, "id", proc (x: Value): Value = x)
          script.bindFn(module, "greet", proc (name: string): string =
            "Hello, " & name))

  test "wrong kind message names the parameter":
    try:
      discard runBind(
        @[newCall(newIdent("greet"),
          newCall(newIdent("id"), newIntLit(42)))],
        proc (script: Script, module: Module) {.closure.} =
          script.bindFn(module, "id", proc (x: Value): Value = x)
          script.bindFn(module, "greet", proc (name: string): string =
            "Hello, " & name))
      fail()
    except CatchableError as e:
      check e.msg ==
        "greet: type mismatch parameter: `name`. Got `number`, expected `string`"

  test "wrong argc raises arity error":
    expect CatchableError:
      discard runBind(
        @[newCall(newIdent("id"), newIntLit(1), newIntLit(2))],
        proc (script: Script, module: Module) {.closure.} =
          script.bindFn(module, "id", proc (x: Value): Value = x))

  test "host exception becomes a script throw":
    try:
      discard runBind(
        @[newCall(newIdent("boom"))],
        proc (script: Script, module: Module) {.closure.} =
          script.bindFn(module, "boom", proc (): string =
            raise newException(ValueError, "kaboom")))
      fail()
    except CatchableError as e:
      check e.msg == "kaboom"
