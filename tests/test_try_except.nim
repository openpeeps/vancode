# Ported from the legacy interpreter suite (test_try_except.nim):
# try/catch/finally semantics on the new engine, built through the
# frontend AST (nkTry/nkThrow) instead of hand-emitted opcodes.
# Scenarios the new engine does not have equivalents for (defect
# hooks, routed-error hooks, opt-in stack-trace capture) are not
# ported; host CatchableErrors surface as catchable script throws
# carrying the message (see the friendly addProc trampoline).

import std/[options, strutils, unittest]

import vancode/abi/value
import vancode/frontend/[ast, script, symbols]
import vancode/ffi/[client, loader]

proc runRecorded(nodes: seq[Node]; withBoom = false): seq[string] =
  ## Run `nodes` with a `record(string)` host proc collecting the
  ## strings passed to it (in order). Returns the recorded values.
  var seen: seq[string] = @[]
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  discard script.addProc(module, "record",
    @[paramDef("s", ttyString)], ttyVoid,
    proc (rt: Runtime, args: StackView, argc: int): Value =
      seen.add(args[0].stringVal)
      emptyValue())
  if withBoom:
    discard script.addProc(module, "boom", @[], ttyVoid,
      proc (rt: Runtime, args: StackView, argc: int): Value =
        raise newException(CatchableError, "kaboom"))
  let gen = initCompiler(script, module)
  gen.genScript(Ast(sourcePath: "test", nodes: nodes))
  discard interpret(script)
  seen

proc declVar(name: string, init: Node): Node =
  newTree(nkVar, newTree(nkBlock,
    newIdentDefs([newIdent(name)], newEmpty(), init)))

proc assign(name: string, expr: Node): Node =
  newTree(nkInfix, newIdent("="), newIdent(name), expr)

proc recordCall(expr: Node): Node =
  newCall(newIdent("record"), expr)

proc blk(stmts: varargs[Node]): Node =
  newTree(nkBlock, stmts)

suite "exception engine (ported)":
  test "explicit throw is caught by the handler":
    let seen = runRecorded(@[
      declVar("box", newStringLit("")),
      newTree(nkTry,
        blk(newTree(nkThrow, newStringLit("boom"))),
        newIdent("e"),
        blk(assign("box", newIdent("e"))),
        newEmpty()),
      recordCall(newIdent("box"))])
    check seen == @["boom"]

  test "host throw is caught as its message":
    let seen = runRecorded(@[
      declVar("box", newStringLit("")),
      newTree(nkTry,
        blk(newCall(newIdent("boom"))),
        newIdent("e"),
        blk(assign("box", newIdent("e"))),
        newEmpty()),
      recordCall(newIdent("box"))], withBoom = true)
    check seen == @["kaboom"]

  test "finally runs on the throw path":
    let seen = runRecorded(@[
      declVar("box", newStringLit("")),
      newTree(nkTry,
        blk(newTree(nkThrow, newStringLit("x"))),
        newIdent("e"),
        blk(assign("box", newIdent("e"))),
        blk(assign("box", newTree(nkInfix, newIdent("&"),
          newIdent("box"), newStringLit("!"))))),
      recordCall(newIdent("box"))])
    check seen == @["x!"]

  test "finally runs on the normal path":
    let seen = runRecorded(@[
      declVar("box", newStringLit("")),
      newTree(nkTry,
        blk(assign("box", newStringLit("try"))),
        newEmpty(),
        newEmpty(),
        blk(assign("box", newTree(nkInfix, newIdent("&"),
          newIdent("box"), newStringLit("!"))))),
      recordCall(newIdent("box"))])
    check seen == @["try!"]

  test "nested: inner catch rethrows to the outer handler":
    let inner = newTree(nkTry,
      blk(newTree(nkThrow, newStringLit("inner"))),
      newIdent("e"),
      blk(assign("box", newIdent("e")),
        newTree(nkThrow, newStringLit("outer"))),
      newEmpty())
    let seen = runRecorded(@[
      declVar("box", newStringLit("")),
      newTree(nkTry,
        blk(inner),
        newIdent("e2"),
        blk(assign("box", newTree(nkInfix, newIdent("&"),
          newIdent("box"),
          newTree(nkInfix, newIdent("&"), newStringLit(":"),
            newIdent("e2"))))),
        newEmpty()),
      recordCall(newIdent("box"))])
    check seen == @["inner:outer"]

  test "uncaught throw raises with the thrown message, no trace suffix":
    var msg = ""
    try:
      discard runRecorded(@[
        newTree(nkThrow, newStringLit("deep"))])
    except CatchableError as e:
      msg = e.msg
    check msg == "deep"
    check "at " notin msg

  test "uncaught host throw raises with the host message":
    var msg = ""
    try:
      discard runRecorded(@[newCall(newIdent("boom"))], withBoom = true)
    except CatchableError as e:
      msg = e.msg
    check msg == "kaboom"
