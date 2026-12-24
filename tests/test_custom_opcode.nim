# Custom-opcode extension test (ported from the legacy suite):
# one host-defined opcode `opcSum3` (dst := a + b + c) declared with
# `extendEnum NodeKind`/`OpcodeId` allocation and wired through the
# frontend expression guard plus the runtime extension hook.
# Proves the extension path in both the interpreter and the
# Baseline tier (extension slow path with a synthesized context).

import pkg/voodoo/extensibles

const VanCodeCodegenModule = "vancode/frontend/codegen.nim"

block extendVanCodeTest:
  extendEnum NodeKind:
    nkSum3
      # [a, b, c] expression nodes; the guard emits opcSum3.

  extendModule VanCodeCodegenModule:
    const
      opcSum3* = OpcodeId(3000)
        ## Host extension opcode (core ids < 1000, globals at 2100+;
        ## 3000 is free host territory).

  extendCaseStmt "vancodeExprGuard":
    case true
    of true:
      if node.kind == nkSum3:
        let a = gen.compileExpr(node[0])
        let b = gen.compileExpr(node[1])
        let c = gen.compileExpr(node[2])
        let dst = gen.allocSlot()
        gen.emit(opcSum3, int32(dst), int32(a), int32(b), int64(c))
        gen.freeSlot(a)
        gen.freeSlot(b)
        gen.freeSlot(c)
        handled = true
        result = dst

import std/[options, unittest]

import vancode/abi/instr
import vancode/abi/value
import vancode/frontend/[ast, codegen, script, symbols]
import vancode/ffi/[client, loader]

var sum3Calls = 0

proc sum3Ext(ctx: pointer, rt: Runtime, execCtx: pointer,
    instr: ptr Instr, outValue: ptr Value): cint {.cdecl.} =
  if instr == nil or instr[].op != opcSum3:
    return 0
  let slots = frameSlots(execCtx)
  if slots == nil:
    return 0
  let a = slots[int(instr[].a)]
  let b = slots[int(instr[].b)]
  let c = slots[int(instr[].imm)]
  if not (isInt32(a) and isInt32(b) and isInt32(c)):
    return 0
  if asInt32(c) == 13:
    # Magic operand: exercise the extension throw channel
    # (hostCallThrow with the thrown value in outValue).
    outValue[] = int32Value(777)
    return hostCallThrow
  outValue[] = int32Value(asInt32(a) + asInt32(b) + asInt32(c))
  inc sum3Calls
  1

proc sum3Node(a, b, c: Node): Node =
  newTree(nkSum3, a, b, c)

proc runWithExt(nodes: seq[Node]): tuple[value: Value, status: int32] =
  let script = newScript()
  let module = newModule("test", some("test"))
  module.initSystemTypes()
  let gen = initCompiler(script, module)
  gen.genScript(Ast(sourcePath: "test", nodes: nodes))
  let loaded = runScript(script, ext = sum3Ext)
  if loaded == nil:
    return (emptyValue(), runError)
  let res = (loaded.result, loaded.status)
  closeLoadedModule(loaded)
  res

suite "custom opcode via voodoo anchors":
  test "single sum3 evaluates through the extension hook":
    sum3Calls = 0
    let decl = newTree(nkLet, newTree(nkBlock,
      newIdentDefs([newIdent("r")], newEmpty(),
        sum3Node(newIntLit(10), newIntLit(20), newIntLit(12)))))
    let (value, status) = runWithExt(@[decl, newIdent("r")])
    check status == runReturn
    check isInt32(value) and asInt32(value) == 42
    check sum3Calls == 1

  test "sum3 in a hot loop (Baseline extension slow path)":
    sum3Calls = 0
    let body = newTree(nkBlock,
      newTree(nkInfix, newIdent("="), newIdent("s"),
        newTree(nkInfix, newIdent("+"), newIdent("s"),
          sum3Node(newIntLit(1), newIntLit(2), newIntLit(3)))),
      newTree(nkInfix, newIdent("="), newIdent("i"),
        newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))
    let sDecl = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent("s")], newEmpty(), newIntLit(0))))
    let iDecl = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent("i")], newEmpty(), newIntLit(0))))
    let (value, status) = runWithExt(@[
      sDecl, iDecl,
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(100)),
        body),
      newIdent("s")])
    check status == runReturn
    check asNumber(value) == 600.0
    check sum3Calls == 100

  test "sum3 in a long hot loop (optimizing tier extension barrier)":
    # The optimizing tier deopts before the extension opcode and
    # Baseline executes it; the hook must run exactly once per
    # iteration.
    sum3Calls = 0
    let body = newTree(nkBlock,
      newTree(nkInfix, newIdent("="), newIdent("s"),
        newTree(nkInfix, newIdent("+"), newIdent("s"),
          sum3Node(newIntLit(1), newIntLit(2), newIntLit(3)))),
      newTree(nkInfix, newIdent("="), newIdent("i"),
        newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))
    let sDecl = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent("s")], newEmpty(), newIntLit(0))))
    let iDecl = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent("i")], newEmpty(), newIntLit(0))))
    let (value, status) = runWithExt(@[
      sDecl, iDecl,
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(100_000)),
        body),
      newIdent("s")])
    check status == runReturn
    check asNumber(value) == 600000.0
    check sum3Calls == 100000

  test "sum3 in nested loops (optimizing tier extension barrier)":
    sum3Calls = 0
    let innerBody = newTree(nkBlock,
      newTree(nkInfix, newIdent("="), newIdent("s"),
        newTree(nkInfix, newIdent("+"), newIdent("s"),
          sum3Node(newIntLit(1), newIntLit(2), newIntLit(3)))),
      newTree(nkInfix, newIdent("="), newIdent("k"),
        newTree(nkInfix, newIdent("+"), newIdent("k"), newIntLit(1))))
    let outerBody = newTree(nkBlock,
      newTree(nkInfix, newIdent("="), newIdent("k"), newIntLit(0)),
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("k"), newIntLit(20)),
        innerBody),
      newTree(nkInfix, newIdent("="), newIdent("i"),
        newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))
    let sDecl = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent("s")], newEmpty(), newIntLit(0))))
    let iDecl = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent("i")], newEmpty(), newIntLit(0))))
    let kDecl = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent("k")], newEmpty(), newIntLit(0))))
    let (value, status) = runWithExt(@[
      sDecl, iDecl, kDecl,
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(20)),
        outerBody),
      newIdent("s")])
    check status == runReturn
    check asNumber(value) == 2400.0
    check sum3Calls == 400

  test "extension hook throw is caught (interpreter)":
    let sDecl = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent("s")], newEmpty(), newIntLit(0))))
    let tryNode = newTree(nkTry,
      newTree(nkBlock,
        newTree(nkInfix, newIdent("="), newIdent("s"),
          sum3Node(newIntLit(1), newIntLit(2), newIntLit(13)))),
      newIdent("e"),
      newTree(nkBlock,
        newTree(nkInfix, newIdent("="), newIdent("s"), newIdent("e"))),
      newEmpty())
    let (value, status) = runWithExt(@[sDecl, tryNode, newIdent("s")])
    check status == runReturn
    check asNumber(value) == 777.0

  test "extension hook throw is caught in a hot loop (Baseline/opt)":
    # Every iteration throws from the hook and catches it: covers
    # the Baseline extension slow helper propagation and the
    # optimizing tier's barrier deopt at the extension opcode.
    let body = newTree(nkBlock,
      newTree(nkTry,
        newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("s"),
            newTree(nkInfix, newIdent("+"), newIdent("s"),
              sum3Node(newIntLit(1), newIntLit(2), newIntLit(13))))),
        newIdent("e"),
        newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("s"),
            newTree(nkInfix, newIdent("+"), newIdent("s"),
              newIdent("e")))),
        newEmpty()),
      newTree(nkInfix, newIdent("="), newIdent("i"),
        newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))
    let sDecl = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent("s")], newEmpty(), newIntLit(0))))
    let iDecl = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent("i")], newEmpty(), newIntLit(0))))
    let (value, status) = runWithExt(@[
      sDecl, iDecl,
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(10000)),
        body),
      newIdent("s")])
    check status == runReturn
    check asNumber(value) == 7770000.0
