# Generic vancode codegen backend test: a minimal frontend builds AST
# directly and runs it through compileVancodeScript + the FFI loader.
import std/unittest
import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/[ast, codegen]
import vancode/ffi/loader

proc runProgram(nodes: seq[Node]): tuple[value: Value, status: int32] =
  let module = compileVancodeScript(Ast(nodes: nodes))
  let session = runCompiledModule(module)
  check session != nil
  let value = session.result
  let status = session.status
  closeLoadedModule(session)
  (value, status)

suite "vancode generic codegen backend":
  test "arithmetic and locals":
    let program: seq[Node] = @[
      newTree(nkLet, newTree(nkBlock,
        newTree(nkIdentDefs, newIdent("x"), newEmpty(), newIntLit(7)))),
      newTree(nkInfix, newIdent("+"), newIdent("x"), newIntLit(1)),
    ]
    let (value, status) = runProgram(program)
    check status == runReturn
    check asNumber(value) == 8.0

  test "loop with assignment":
    # var s = 0; var i = 0; while (i < 3) { s = s + i; i = i + 1; } s;
    let body = newTree(nkBlock,
      newTree(nkInfix, newIdent("="), newIdent("s"),
        newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
      newTree(nkInfix, newIdent("="), newIdent("i"),
        newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))
    let program: seq[Node] = @[
      newTree(nkLet, newTree(nkBlock,
        newTree(nkIdentDefs, newIdent("s"), newEmpty(), newIntLit(0)))),
      newTree(nkLet, newTree(nkBlock,
        newTree(nkIdentDefs, newIdent("i"), newEmpty(), newIntLit(0)))),
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(3)),
        body),
      newIdent("s"),
    ]
    let (value, status) = runProgram(program)
    check status == runReturn
    check asNumber(value) == 3.0
