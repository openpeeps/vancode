# Ported from the legacy interpreter suite (test_addvar.nim):
# host variables added with `addVar` are visible to compiled code
# with their host values, and export filtering is honored.

import std/[options, tables, unittest]

import vancode/abi/value
import vancode/frontend/[ast, script, symbols]
import vancode/ffi/loader

proc runIdent(name: string; setup: proc (s: Script, m: Module) {.closure.}): Value =
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  setup(script, module)
  let gen = initCompiler(script, module)
  gen.genScript(Ast(sourcePath: "test", nodes: @[newIdent(name)]))
  interpret(script)

suite "addVar":
  test "exported bool const is visible and has the host value":
    var exported = false
    let res = runIdent("windows", proc (s: Script, m: Module) {.closure.} =
      discard s.addVar(m, "windows", ttyBool, initValue(true))
      exported = m.exportVariables.hasKey("windows"))
    check exported
    check isBool(res) and asBool(res)

  test "false value round-trips":
    let res = runIdent("linux", proc (s: Script, m: Module) {.closure.} =
      discard s.addVar(m, "linux", ttyBool, initValue(false)))
    check isBool(res) and not asBool(res)

  test "unexported var stays out of exportVariables":
    var exported = true
    discard runIdent("priv", proc (s: Script, m: Module) {.closure.} =
      discard s.addVar(m, "priv", ttyBool, initValue(true), exportSym = false)
      exported = m.exportVariables.hasKey("priv"))
    check not exported
