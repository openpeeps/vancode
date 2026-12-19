# Register-backend JIT suite: whole-proc compilation through the IR
# frontend (`jit/compiler_register.nim`), exercised end-to-end via
# `installJit` + hot thresholds. Every test asserts the interpreted
# and JIT-compiled executions agree and that compilation engaged
# (or, for unsupported shapes, that the proc stayed interpreted with
# identical results).
#
# Run: clue test test_jit_register -d:features.vancode.registerVm
# In stack builds the whole file skips (stack JIT has its own suites).

import unittest
import std/[options, math]
import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym]
import ../src/vancode/interpreter/stdlib/syslib
import ../src/vancode/interpreter/stdlib/utils
import ../src/vancode/interpreter/jit/jit
import ../src/vancode/interpreter/jit/compiler

when not defined(features.vancode.registerVm):
  suite "jit register backend":
    test "skipped in stack builds":
      skip()
else:
  proc newEnv(file = "regjit"): tuple[script: Script, module: Module,
      chunk: Chunk, gen: CodeGen] =
    let c = newChunk(file)
    let s = newScript(c)
    let m = newModule(file, some(file))
    m.initSystemTypes()
    s.initSystemOps(m)
    let g = initCompiler(s, m, c, nil, nil)
    (s, m, c, g)

  proc runJit(p: auto, nodes: seq[Node]): tuple[res: Value, vm: Vm] =
    let ast = Ast(sourcePath: "regjit", nodes: nodes)
    p.gen.genScript(ast, none(string))
    let prefs = VMPreferences(enableHotCodeDetection: true,
      hotProcThreshold: 2)
    let machine = newVirtualMachine(prefs)
    machine.installJit()
    (machine.interpret(p.script, p.chunk), machine)

  proc runJitLoop(p: auto, nodes: seq[Node]): tuple[res: Value, vm: Vm] =
    ## Like `runJit` but with a small hot-loop threshold so a single
    ## call's back-edges trigger promotion.
    let ast = Ast(sourcePath: "regjit", nodes: nodes)
    p.gen.genScript(ast, none(string))
    let prefs = VMPreferences(enableHotCodeDetection: true,
      hotProcThreshold: 100000, hotLoopThreshold: 50)
    let machine = newVirtualMachine(prefs)
    machine.installJit()
    (machine.interpret(p.script, p.chunk), machine)

  proc mkVar(name: string, typ: string, val: Node): Node =
    let ty = if typ.len == 0: newEmpty() else: newIdent(typ)
    newTree(nkVar, newTree(nkBlock, newIdentDefs([newIdent(name)], ty, val)))

  proc mkFormal(ret: string,
      params: openArray[tuple[name, typ: string]]): Node =
    let r = if ret.len == 0: newEmpty() else: newIdent(ret)
    result = newTree(nkFormalParams, r)
    for (n, t) in params:
      result.add(newIdentDefs([newIdent(n)], newIdent(t), newEmpty()))

  proc mkProcNode(name, ret: string, formal: Node, body: Node): Node =
    newTree(nkProc, newIdent(name), newEmpty(), formal, body)

  proc findJitForeign(script: Script, name: string): bool =
    for p in script.procs:
      if p.name == name and p.jitForeign != nil:
        return true
    false

  proc capCall(name: string, arg: Node): Node =
    newTree(nkCall, newIdent(name), arg)

  suite "jit register whole-proc":
    test "int arithmetic proc compiles at threshold and stays exact":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let formal = mkFormal("int", [("a", "int"), ("b", "int")])
      let body = newTree(nkBlock,
        newTree(nkReturn,
          newTree(nkInfix, newIdent("+"), newIdent("a"),
            newTree(nkInfix, newIdent("*"), newIdent("b"), newIntLit(2)))))
      let prog: seq[Node] = @[
        mkProcNode("add2", "int", formal, body),
        capCall("cap", newTree(nkCall, newIdent("add2"),
          newIntLit(10), newIntLit(3))),
        capCall("cap", newTree(nkCall, newIdent("add2"),
          newIntLit(20), newIntLit(5)))]
      discard e.runJit(prog)
      check caps == @[16'i64, 30'i64]
      check findJitForeign(e.script, "add2")

    test "loop proc (while) compiles and sums correctly":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let formal = mkFormal("int", [("n", "int")])
      let body = newTree(nkBlock,
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(1)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<="), newIdent("i"), newIdent("n")),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        newTree(nkReturn, newIdent("s")))
      let prog: seq[Node] = @[
        mkProcNode("sumTo", "int", formal, body),
        capCall("cap", newTree(nkCall, newIdent("sumTo"), newIntLit(100))),
        capCall("cap", newTree(nkCall, newIdent("sumTo"), newIntLit(10)))]
      discard e.runJit(prog)
      check caps == @[5050'i64, 55'i64]
      check findJitForeign(e.script, "sumto")

    test "hot loop promotes enclosing proc on a single call":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let formal = mkFormal("int", [("n", "int")])
      let body = newTree(nkBlock,
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(1)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<="), newIdent("i"), newIdent("n")),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        newTree(nkReturn, newIdent("s")))
      let prog: seq[Node] = @[
        mkProcNode("sumTo", "int", formal, body),
        capCall("cap", newTree(nkCall, newIdent("sumTo"), newIntLit(100)))]
      discard e.runJitLoop(prog)
      check caps == @[5050'i64]
      # Compiled mid-run by back-edge promotion (hotProcThreshold is
      # huge in runJitLoop, so call-count triggering cannot explain it).
      check findJitForeign(e.script, "sumto")

    test "float proc compiles and returns exact bits":
      let e = newEnv()
      var caps: seq[float64] = @[]
      e.script.addProc(e.module, "capF", @[paramDef("v", ttyFloat)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].floatVal))
      let formal = mkFormal("float", [("x", "float")])
      let body = newTree(nkBlock,
        newTree(nkReturn,
          newTree(nkInfix, newIdent("*"), newIdent("x"),
            newFloatLit(2.5))))
      let prog: seq[Node] = @[
        mkProcNode("dbl", "float", formal, body),
        capCall("capF", newTree(nkCall, newIdent("dbl"), newFloatLit(4.0))),
        capCall("capF", newTree(nkCall, newIdent("dbl"), newFloatLit(1.5)))]
      discard e.runJit(prog)
      check caps.len == 2
      check caps[0] == 10.0 and caps[1] == 3.75
      check findJitForeign(e.script, "dbl")

    test "array index mutation proc compiles (GetI/SetI lanes)":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let arr = newTree(nkArray, newIntLit(10), newIntLit(20), newIntLit(30))
      let body = newTree(nkBlock,
        mkVar("a", "", arr),
        newTree(nkInfix, newIdent("="),
          newTree(nkBracket, newIdent("a"), newIntLit(1)), newIntLit(99)),
        newTree(nkReturn,
          newTree(nkBracket, newIdent("a"), newIntLit(1))))
      let prog: seq[Node] = @[
        mkProcNode("bump", "int", mkFormal("int", []), body),
        capCall("cap", newTree(nkCall, newIdent("bump"))),
        capCall("cap", newTree(nkCall, newIdent("bump")))]
      discard e.runJit(prog)
      check caps == @[99'i64, 99'i64]
      check findJitForeign(e.script, "bump")

    test "object field mutation proc compiles (GetF/SetF lanes)":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let obj = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("x"), newIntLit(1)))
      let body = newTree(nkBlock,
        mkVar("o", "", obj),
        newTree(nkInfix, newIdent("="),
          newTree(nkDot, newIdent("o"), newIdent("x")), newIntLit(42)),
        newTree(nkReturn, newTree(nkDot, newIdent("o"), newIdent("x"))))
      let prog: seq[Node] = @[
        mkProcNode("getx", "int", mkFormal("int", []), body),
        capCall("cap", newTree(nkCall, newIdent("getx"))),
        capCall("cap", newTree(nkCall, newIdent("getx")))]
      discard e.runJit(prog)
      check caps == @[42'i64, 42'i64]
      check findJitForeign(e.script, "getx")

    test "recursive fib compiles (self-call via bridge)":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let formal = mkFormal("int", [("n", "int")])
      let body = newTree(nkBlock,
        newTree(nkIf,
          newTree(nkInfix, newIdent("<"), newIdent("n"), newIntLit(2)),
          newTree(nkBlock, newTree(nkReturn, newIdent("n"))),
          newTree(nkBlock, newTree(nkReturn,
            newTree(nkInfix, newIdent("+"),
              newTree(nkCall, newIdent("fib"),
                newTree(nkInfix, newIdent("-"), newIdent("n"), newIntLit(1))),
              newTree(nkCall, newIdent("fib"),
                newTree(nkInfix, newIdent("-"), newIdent("n"), newIntLit(2))))))))
      let prog: seq[Node] = @[
        mkProcNode("fib", "int", formal, body),
        capCall("cap", newTree(nkCall, newIdent("fib"), newIntLit(15))),
        capCall("cap", newTree(nkCall, newIdent("fib"), newIntLit(10)))]
      discard e.runJit(prog)
      check caps == @[610'i64, 55'i64]
      check findJitForeign(e.script, "fib")

    test "unsupported shape (try/catch) stays interpreted, exact":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let tryNode = newTree(nkTry,
        newTree(nkBlock, newTree(nkThrow, newIntLit(7))),
        newIdent("err"),
        newTree(nkBlock, newTree(nkReturn, newIdent("err"))),
        newEmpty())
      let body = newTree(nkBlock, tryNode)
      let prog: seq[Node] = @[
        mkProcNode("boom", "int", mkFormal("int", []), body),
        capCall("cap", newTree(nkCall, newIdent("boom"))),
        capCall("cap", newTree(nkCall, newIdent("boom")))]
      discard e.runJit(prog)
      check caps == @[7'i64, 7'i64]
      check not findJitForeign(e.script, "boom")

    test "compileProc API compiles directly":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let formal = mkFormal("int", [("a", "int")])
      let body = newTree(nkBlock,
        newTree(nkReturn,
          newTree(nkInfix, newIdent("*"), newIdent("a"), newIdent("a"))))
      let prog: seq[Node] = @[
        mkProcNode("sq", "int", formal, body),
        capCall("cap", newTree(nkCall, newIdent("sq"), newIntLit(9)))]
      let ast = Ast(sourcePath: "regjit", nodes: prog)
      e.gen.genScript(ast, none(string))
      let machine = newVm()
      machine.installJit()
      var sqProc: Proc = nil
      for p in e.script.procs:
        if p.name == "sq": sqProc = p
      check sqProc != nil
      let fn = compileProc(machine, sqProc)
      check fn != nil
      sqProc.jitForeign = fn
      discard machine.interpret(e.script, e.chunk)
      check caps == @[81'i64]
