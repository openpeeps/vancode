# Generic vancode codegen backend test: a minimal frontend builds AST
# directly and runs it through compileVanCodeScript + the FFI loader.
import std/[options, unittest]
import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/[ast, codegen, script, symbols]
import vancode/ffi/client
import vancode/ffi/loader

proc runProgram(nodes: seq[Node]): tuple[value: Value, status: int32] =
  let module = compileVanCodeScript(Ast(nodes: nodes))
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

# --- Ported execution-semantics suites (legacy test_codegen /
# test_vm_comprehensive scenarios, re-pinned by outcome instead of
# old opcode shapes). Cases the new frontend does not support
# (for-inlining, monotonic loop elision, annotated arrays,
# prefix `!`/`-` in the bare frontend) are not ported.

proc declVar(name: string, init: Node): Node =
  newTree(nkVar, newTree(nkBlock,
    newIdentDefs([newIdent(name)], newEmpty(), init)))

proc assign(name: string, expr: Node): Node =
  newTree(nkInfix, newIdent("="), newIdent(name), expr)

proc runRecorded(nodes: seq[Node]): seq[string] =
  ## Friendly pipeline + `record(string)` host proc; returns the
  ## recorded strings (string results must be observed during the
  ## run — `interpret` closes the runtime it ran in).
  var seen: seq[string] = @[]
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  discard script.addProc(module, "record",
    @[paramDef("s", ttyString)], ttyVoid,
    proc (rt: Runtime, args: StackView, argc: int): Value =
      seen.add(args[0].stringVal)
      emptyValue())
  let gen = initCompiler(script, module)
  gen.genScript(Ast(sourcePath: "test", nodes: nodes))
  discard interpret(script)
  seen

suite "codegen semantics (ported)":
  test "nested assignment shields the direct left operand":
    # var s = 1; var r = 0; r = s + (s = 5); -> r == 6 (left read first), s == 5
    let prog: seq[Node] = @[
      declVar("s", newIntLit(1)),
      declVar("r", newIntLit(0)),
      assign("r", newTree(nkInfix, newIdent("+"), newIdent("s"),
        assign("s", newIntLit(5)))),
      newTree(nkInfix, newIdent("+"),
        newTree(nkInfix, newIdent("*"), newIdent("r"), newIntLit(10)),
        newIdent("s"))]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 65.0

  test "if/elif/else chain":
    let prog: seq[Node] = @[
      declVar("x", newIntLit(2)),
      declVar("r", newIntLit(0)),
      newTree(nkIf,
        newTree(nkInfix, newIdent("=="), newIdent("x"), newIntLit(1)),
        newTree(nkBlock, assign("r", newIntLit(10))),
        newTree(nkIf,
          newTree(nkInfix, newIdent("=="), newIdent("x"), newIntLit(2)),
          newTree(nkBlock, assign("r", newIntLit(20))),
          newTree(nkBlock, assign("r", newIntLit(30))))),
      newIdent("r")]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 20.0

  test "if as expression yields branch value":
    let prog: seq[Node] = @[
      declVar("x", newTree(nkIf, newBoolLit(true),
        newIntLit(41), newIntLit(42))),
      newIdent("x")]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 41.0

  test "and/or short-circuit skips the rhs":
    let prog: seq[Node] = @[
      declVar("n", newIntLit(0)),
      newTree(nkInfix, newIdent("and"), newBoolLit(false),
        assign("n", newIntLit(1))),
      newTree(nkInfix, newIdent("or"), newBoolLit(true),
        assign("n", newIntLit(2))),
      newIdent("n")]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 0.0

  test "while with break and continue":
    # n=0; i=0; while i<10 { i=i+1; if i==3 continue; if i==6 break; n=n+i } n
    let body = newTree(nkBlock,
      assign("i", newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))),
      newTree(nkIf,
        newTree(nkInfix, newIdent("=="), newIdent("i"), newIntLit(3)),
        newTree(nkBlock, newTree(nkContinue))),
      newTree(nkIf,
        newTree(nkInfix, newIdent("=="), newIdent("i"), newIntLit(6)),
        newTree(nkBlock, newTree(nkBreak))),
      assign("n", newTree(nkInfix, newIdent("+"), newIdent("n"), newIdent("i"))))
    let prog: seq[Node] = @[
      declVar("n", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(10)), body),
      newIdent("n")]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 12.0  # 1+2+4+5 (3 skipped, break at 6)

  test "tuple evaluates left to right and yields last":
    let prog: seq[Node] = @[
      declVar("n", newIntLit(0)),
      newTree(nkTuple,
        assign("n", newTree(nkInfix, newIdent("+"), newIdent("n"), newIntLit(1))),
        assign("n", newTree(nkInfix, newIdent("+"), newIdent("n"), newIntLit(10)))),
      newIdent("n")]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 11.0

  test "proc declaration, call, and recursion (factorial)":
    let factBody = newTree(nkBlock,
      newTree(nkIf,
        newTree(nkInfix, newIdent("<="), newIdent("n"), newIntLit(1)),
        newTree(nkBlock, newTree(nkReturn, newIntLit(1)))),
      newTree(nkReturn,
        newTree(nkInfix, newIdent("*"), newIdent("n"),
          newCall(newIdent("fact"),
            newTree(nkInfix, newIdent("-"), newIdent("n"), newIntLit(1))))))
    let prog: seq[Node] = @[
      newTree(nkProc,
        newIdent("fact"),
        newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("n")], newEmpty())),
        factBody),
      newCall(newIdent("fact"), newIntLit(10))]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 3628800.0

  test "proc-local typed while loop (fused cond + imm arith)":
    # proc f(): var s = 0; var i = 0; while i < 10 { s = s + i; i = i + 1 } return s
    let body = newTree(nkBlock,
      assign("s", newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
      assign("i", newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))
    let fBody = newTree(nkBlock,
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(10)), body),
      newTree(nkReturn, newIdent("s")))
    let prog: seq[Node] = @[
      newTree(nkProc, newIdent("f"), newEmpty(),
        newTree(nkFormalParams, newEmpty()), fBody),
      newCall(newIdent("f"))]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 45.0

  test "proc-local typed while loop with local bound (slot-slot fused)":
    let body = newTree(nkBlock,
      assign("s", newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
      assign("i", newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))
    let fBody = newTree(nkBlock,
      declVar("n", newIntLit(7)),
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIdent("n")), body),
      newTree(nkReturn, newIdent("s")))
    let prog: seq[Node] = @[
      newTree(nkProc, newIdent("g"), newEmpty(),
        newTree(nkFormalParams, newEmpty()), fBody),
      newCall(newIdent("g"))]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 21.0

  test "NaN loop variable exits a fused while immediately":
    # proc h(): var x = NaN; var c = 0; while x < 5.0 { c = c + 1 } return c
    let body = newTree(nkBlock,
      assign("c", newTree(nkInfix, newIdent("+"), newIdent("c"), newIntLit(1))))
    let fBody = newTree(nkBlock,
      declVar("x", newFloatLit(0.0 / 0.0)),
      declVar("c", newIntLit(0)),
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("x"), newFloatLit(5.0)), body),
      newTree(nkReturn, newIdent("c")))
    let prog: seq[Node] = @[
      newTree(nkProc, newIdent("h"), newEmpty(),
        newTree(nkFormalParams, newEmpty()), fBody),
      newCall(newIdent("h"))]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 0.0

  test "inverted fused loop with continue and break":
    # proc f(): var s=0; var i=0;
    #   while i < 10 { i = i + 1; if i == 3 continue; if i == 6 break; s = s + i }
    #   return s -> 1+2+4+5 = 12 (continue hits the bottom test)
    let body = newTree(nkBlock,
      assign("i", newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))),
      newTree(nkIf,
        newTree(nkInfix, newIdent("=="), newIdent("i"), newIntLit(3)),
        newTree(nkBlock, newTree(nkContinue))),
      newTree(nkIf,
        newTree(nkInfix, newIdent("=="), newIdent("i"), newIntLit(6)),
        newTree(nkBlock, newTree(nkBreak))),
      assign("s", newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))))
    let fBody = newTree(nkBlock,
      declVar("s", newIntLit(0)),
      declVar("i", newIntLit(0)),
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(10)), body),
      newTree(nkReturn, newIdent("s")))
    let prog: seq[Node] = @[
      newTree(nkProc, newIdent("f"), newEmpty(),
        newTree(nkFormalParams, newEmpty()), fBody),
      newCall(newIdent("f"))]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 12.0

  test "proc-local nested assignment shields the direct left operand":
    # proc f(): var s = 1; var r = 0; r = s + (s = 5); return r * 10 + s  -> 65
    let fBody = newTree(nkBlock,
      declVar("s", newIntLit(1)),
      declVar("r", newIntLit(0)),
      assign("r", newTree(nkInfix, newIdent("+"), newIdent("s"),
        assign("s", newIntLit(5)))),
      newTree(nkReturn,
        newTree(nkInfix, newIdent("+"),
          newTree(nkInfix, newIdent("*"), newIdent("r"), newIntLit(10)),
          newIdent("s"))))
    let prog: seq[Node] = @[
      newTree(nkProc,
        newIdent("f"),
        newEmpty(),
        newTree(nkFormalParams, newEmpty()),
        fBody),
      newCall(newIdent("f"))]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 65.0

  test "mixed int/float arithmetic promotes":
    let prog: seq[Node] = @[
      newTree(nkInfix, newIdent("+"), newIntLit(1), newFloatLit(2.5))]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 3.5

  test "relational and equality operators":
    for (op, a, b, want) in [
        ("<", 1, 2, true), (">", 1, 2, false),
        ("==", 2, 2, true), ("!=", 2, 2, false)]:
      let prog: seq[Node] = @[
        newTree(nkInfix, newIdent(op), newIntLit(a), newIntLit(b))]
      let (value, status) = runProgram(prog)
      check status == runReturn
      check isBool(value) and asBool(value) == want

  test "string concat and equality (bare frontend)":
    let seen = runRecorded(@[
      declVar("s", newTree(nkInfix, newIdent("&"),
        newStringLit("ab"), newStringLit("cd"))),
      newCall(newIdent("record"), newIdent("s")),
      newTree(nkIf,
        newTree(nkInfix, newIdent("=="), newIdent("s"),
          newStringLit("abcd")),
        newTree(nkBlock, newCall(newIdent("record"), newStringLit("eq"))),
        newTree(nkBlock, newCall(newIdent("record"), newStringLit("ne"))))])
    check seen == @["abcd", "eq"]

  test "array literal construction and indexed read":
    let prog: seq[Node] = @[
      declVar("a", newTree(nkArray,
        newIntLit(10), newIntLit(20), newIntLit(30))),
      newTree(nkBracket, newIdent("a"), newIntLit(1))]
    let (value, status) = runProgram(prog)
    check status == runReturn
    check asNumber(value) == 20.0

  test "break outside a loop is a compile error":
    expect ValueError:
      discard compileVanCodeScript(Ast(nodes: @[newTree(nkBreak)]))

  when not vancodeDynamic:
    test "undeclared identifier is a compile error (typed mode)":
      expect ValueError:
        discard runRecorded(@[newIdent("nope")])
