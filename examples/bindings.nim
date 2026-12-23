# Bindings example: expose Nim library functions to a VanCode script
# with `bindFn` (frontend/symbols). Param and return kinds are
# inferred from the Nim signatures; the generated foreign procs
# enforce exact arity and strict argument kinds, convert results
# (strings via the runtime), and turn Nim exceptions into catchable
# script throws.
#
#   clue build examples/bindings.nim && ./bindings
#
# Three tiers exist for host code: `bindFn` (recommended for
# libraries), the raw friendly `addProc`/`ForeignProc` shape used in
# miniscript.nim/calculator.nim (now runtime-carrying), and direct
# `HostProcImpl` registration for advanced/hot-path code.

import std/[options]

import ../src/vancode/frontend/[ast, symbols, script]
import ../src/vancode/abi/value
import ../src/vancode/ffi/[client, loader]

proc runProgram(nodes: seq[Node]) =
  let script = newScript()
  let module = newModule("bindings-demo", some("bindings-demo"))
  module.initSystemTypes()

  # Library surface: kinds inferred from the Nim signatures.
  script.bindFn(module, "greet", proc (name: string): string =
    "Hello, " & name)
  script.bindFn(module, "len", proc (s: string): int =
    s.len)
  script.bindFn(module, "print", proc (s: string) =
    echo s)
  script.bindFn(module, "print", proc (n: int) =
    echo n)

  let gen = initCompiler(script, module)
  gen.genScript(Ast(sourcePath: "bindings-demo", nodes: nodes))
  discard interpret(script)

when isMainModule:
  runProgram(@[
    ast.newTree(nkVar, ast.newTree(nkBlock,
      ast.newIdentDefs([ast.newIdent("g")], ast.newEmpty(),
        ast.newCall(ast.newIdent("greet"), ast.newStringLit("Ada"))))),
    ast.newCall(ast.newIdent("print"), ast.newIdent("g")),
    ast.newCall(ast.newIdent("print"),
      ast.newCall(ast.newIdent("len"), ast.newIdent("g"))),
  ])
  # Wrong-kind call: rejected (frontend typed check in typed mode;
  # the generated wrapper check for dynamic values), surfaced by
  # `interpret` as a CatchableError.
  try:
    runProgram(@[
      ast.newCall(ast.newIdent("greet"), ast.newIntLit(42)),
    ])
  except CatchableError as e:
    echo "Error: ", e.msg
