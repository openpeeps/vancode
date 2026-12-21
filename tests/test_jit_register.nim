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
import std/[options, math, json, strutils, tables]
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
    machine.prewarmScriptOps(p.script)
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
    machine.prewarmScriptOps(p.script)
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

    test "induction pointer loop compiles and sums exactly":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let arr = newTree(nkArray, newIntLit(3), newIntLit(1), newIntLit(2))
      let body = newTree(nkBlock,
        mkVar("a", "", arr),
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(0)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(3)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"),
                newTree(nkBracket, newIdent("a"), newIdent("i")))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"),
                newIntLit(1))))),
        newTree(nkReturn, newIdent("s")))
      let prog: seq[Node] = @[
        mkProcNode("suma", "int", mkFormal("int", []), body),
        capCall("cap", newTree(nkCall, newIdent("suma"))),
        capCall("cap", newTree(nkCall, newIdent("suma")))]
      discard e.runJit(prog)
      check caps == @[6'i64, 6'i64]
      check findJitForeign(e.script, "suma")

    test "nested loops stay exact under ranked fragment arming":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let arr = newTree(nkArray,
        newIntLit(3), newIntLit(1), newIntLit(4), newIntLit(1))
      let inner = newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("j"), newIntLit(4)),
        newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("t"),
            newTree(nkInfix, newIdent("+"), newIdent("t"),
              newTree(nkBracket, newIdent("a"), newIdent("j")))),
          newTree(nkInfix, newIdent("="), newIdent("j"),
            newTree(nkInfix, newIdent("+"), newIdent("j"),
              newIntLit(1)))))
      let body = newTree(nkBlock,
        mkVar("a", "", arr),
        mkVar("t", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(0)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"),
            newIntLit(200)),
          newTree(nkBlock,
            mkVar("j", "int", newIntLit(0)),
            inner,
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"),
                newIntLit(1))))),
        newTree(nkReturn, newIdent("t")))
      let prog: seq[Node] = @[
        mkProcNode("nested", "int", mkFormal("int", []), body),
        capCall("cap", newTree(nkCall, newIdent("nested")))]
      discard e.runJitLoop(prog)
      check caps == @[1800'i64]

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

    test "string eq/concat procs compile (EqS/ConcatStr lanes)":
      let e = newEnv()
      var caps: seq[string] = @[]
      var capBs: seq[bool] = @[]
      e.script.addProc(e.module, "capS", @[paramDef("v", ttyString)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(strFlat(a[0])))
      e.script.addProc(e.module, "capB", @[paramDef("v", ttyBool)], ttyVoid,
        proc (a: StackView, c: int): Value = capBs.add(a[0].boolVal))
      let greetBody = newTree(nkBlock,
        newTree(nkReturn,
          newTree(nkInfix, newIdent("&"), newStringLit("hi "),
            newIdent("name"))))
      let isHiBody = newTree(nkBlock,
        newTree(nkReturn,
          newTree(nkInfix, newIdent("=="), newIdent("s"),
            newStringLit("hi bob"))))
      let prog: seq[Node] = @[
        mkProcNode("greet", "string",
          mkFormal("string", [("name", "string")]), greetBody),
        mkProcNode("isHi", "bool",
          mkFormal("bool", [("s", "string")]), isHiBody),
        capCall("capS", newTree(nkCall, newIdent("greet"),
          newStringLit("bob"))),
        capCall("capS", newTree(nkCall, newIdent("greet"),
          newStringLit("amy"))),
        capCall("capB", newTree(nkCall, newIdent("isHi"),
          newStringLit("hi bob"))),
        capCall("capB", newTree(nkCall, newIdent("isHi"),
          newStringLit("hi amy")))]
      discard e.runJit(prog)
      check caps == @["hi bob", "hi amy"]
      check capBs == @[true, false]
      check findJitForeign(e.script, "greet")
      check findJitForeign(e.script, "ishi")

    test "json get/set proc compiles (GetJ/SetJ lanes)":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "anyJson", @[], ttyJson,
        proc (a: StackView, c: int): Value =
          initValue(parseJson("""{"a": 1}""")))
      e.script.addProc(e.module, "capJ", @[paramDef("v", ttyJson)], ttyVoid,
        proc (a: StackView, c: int): Value =
          caps.add(a[0].jsonVal.getInt))
      # Hand-emitted proc: j = anyJson(); j["a"] = 99; return j["a"]
      var pc = newChunk("regjit")
      var anyJsonId = -1
      var capJId = -1
      for i, p in e.script.procs:
        if p.name.toLowerAscii == "anyjson": anyJsonId = i
        if p.name.toLowerAscii == "capj": capJId = i
      check anyJsonId >= 0 and capJId >= 0
      pc.emit(opcRCallD); pc.emit(0'u16); pc.emit(1'u16); pc.emit(0'u8)
      pc.emit(pc.getString("regjit")); pc.emit(anyJsonId.uint16)
      pc.emit(opcRLoadS); pc.emit(1'u16); pc.emit(pc.getString("a"))
      pc.emit(opcRLoadI); pc.emit(2'u16); pc.emit(99'i64)
      pc.emit(opcRSetJ); pc.emit(0'u16); pc.emit(1'u16); pc.emit(2'u16)
      pc.emit(opcRGetJ); pc.emit(3'u16); pc.emit(0'u16); pc.emit(1'u16)
      pc.emit(opcRReturnVal); pc.emit(3'u16)
      let jp = Proc(name: "jsonBump", kind: pkNative, chunk: pc,
        paramCount: 0, hasResult: true, jitReturnRef: true)
      jp.procId = e.script.procs.len
      e.script.procs.add(jp)
      # Hand-emitted main: capJ(jsonBump()); capJ(jsonBump()); halt
      var main = e.chunk
      for _ in 0 ..< 2:
        main.emit(opcRCallD); main.emit(0'u16); main.emit(1'u16)
        main.emit(0'u8)
        main.emit(main.getString("regjit")); main.emit(jp.procId.uint16)
        main.emit(opcRCallD); main.emit(1'u16); main.emit(0'u16)
        main.emit(1'u8)
        main.emit(main.getString("regjit")); main.emit(capJId.uint16)
      main.emit(opcRHalt); main.emit(1'u16)
      let prefs = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 2)
      let machine = newVirtualMachine(prefs)
      machine.installJit()
      machine.prewarmScriptOps(e.script)
      discard machine.interpret(e.script, main)
      check caps == @[99'i64, 99'i64]
      check jp.jitForeign != nil

    test "hot main-chunk loop promotes whole main to native":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let prog: seq[Node] = @[
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(1)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<="), newIdent("i"), newIntLit(100)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("cap", newIdent("s"))]
      let ast = Ast(sourcePath: "regjit", nodes: prog)
      e.gen.genScript(ast, none(string))
      let prefs = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 100000, hotLoopThreshold: 50)
      let machine = newVirtualMachine(prefs)
      machine.installJit()
      machine.jit.getOutput = proc (vmPtr: pointer): Value {.nimcall.} =
        initValue(0'i64)
      machine.prewarmScriptOps(e.script)
      discard machine.interpret(e.script, e.chunk)
      check caps == @[5050'i64]
      check e.script.mainProc != nil and
        e.script.mainProc.jitForeign != nil
      discard machine.interpret(e.script, e.chunk)
      check caps == @[5050'i64, 5050'i64]

    test "json-nil/proc/pointer load procs compile":
      let e = newEnv()
      var caps: seq[Value] = @[]
      e.script.addProc(e.module, "capAny", @[paramDef("v", ttyAny)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0]))
      var capAnyId = -1
      for i, p in e.script.procs:
        if p.name.toLowerAscii == "capany": capAnyId = i
      check capAnyId >= 0
      proc mkRetProc(name: string, body: proc (c: var Chunk)): Proc =
        var ch = newChunk("regjit")
        body(ch)
        ch.emit(opcRReturnVal); ch.emit(0'u16)
        result = Proc(name: name, kind: pkNative, chunk: ch,
          paramCount: 0, hasResult: true, jitReturnRef: true)
        result.procId = e.script.procs.len
        e.script.procs.add(result)
      let pJNil = mkRetProc("jnn",
        proc (c: var Chunk) =
          c.emit(opcRLoadJNil); c.emit(0'u16)
          c.emit(tyJsonStorage.uint16))
      let pProc = mkRetProc("prp",
        proc (c: var Chunk) =
          c.emit(opcRLoadProc); c.emit(0'u16)
          c.emit(c.getString("regjit")); c.emit(capAnyId.uint16))
      let pPtr = mkRetProc("ptrp",
        proc (c: var Chunk) =
          c.emit(opcRLoadPointer); c.emit(0'u16)
          c.emit(tyPointer.uint16))
      var main = e.chunk
      for _ in 0 ..< 2:
        for callee in [pJNil, pProc, pPtr]:
          main.emit(opcRCallD); main.emit(0'u16); main.emit(1'u16)
          main.emit(0'u8)
          main.emit(main.getString("regjit"))
          main.emit(callee.procId.uint16)
          main.emit(opcRCallD); main.emit(1'u16); main.emit(0'u16)
          main.emit(1'u8)
          main.emit(main.getString("regjit"))
          main.emit(capAnyId.uint16)
      main.emit(opcRHalt); main.emit(1'u16)
      let prefs = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 2)
      let machine = newVirtualMachine(prefs)
      machine.installJit()
      machine.prewarmScriptOps(e.script)
      discard machine.interpret(e.script, main)
      check caps.len == 6
      for round in 0 ..< 2:
        let b = round * 3
        check caps[b].typeId == tyJsonStorage and
          caps[b].jsonVal.kind == JNull
        check caps[b + 1].typeId == tyProc and
          caps[b + 1].procVal.procId == capAnyId
        check caps[b + 2].typeId == tyPointer
      check pJNil.jitForeign != nil and pProc.jitForeign != nil and
        pPtr.jitForeign != nil

    test "tail-recursive proc compiles to a loop (deep)":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let formal = mkFormal("int", [("n", "int"), ("acc", "int")])
      let body = newTree(nkBlock,
        newTree(nkIf,
          newTree(nkInfix, newIdent("=="), newIdent("n"), newIntLit(0)),
          newTree(nkBlock, newTree(nkReturn, newIdent("acc"))),
          newTree(nkBlock, newTree(nkReturn,
            newTree(nkCall, newIdent("count"),
              newTree(nkInfix, newIdent("-"), newIdent("n"), newIntLit(1)),
              newTree(nkInfix, newIdent("+"), newIdent("acc"),
                newIntLit(1)))))))
      let prog: seq[Node] = @[
        mkProcNode("count", "int", formal, body),
        capCall("cap", newTree(nkCall, newIdent("count"),
          newIntLit(100000), newIntLit(0))),
        capCall("cap", newTree(nkCall, newIdent("count"),
          newIntLit(5), newIntLit(0)))]
      discard e.runJit(prog)
      check caps == @[100000'i64, 5'i64]
      check findJitForeign(e.script, "count")

    test "dynop lanes compile (int, float, string-add)":
      let e = newEnv()
      var capIs: seq[int64] = @[]
      var capFs: seq[float64] = @[]
      var capSs: seq[string] = @[]
      e.script.addProc(e.module, "capI", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = capIs.add(a[0].intVal))
      e.script.addProc(e.module, "capF", @[paramDef("v", ttyFloat)], ttyVoid,
        proc (a: StackView, c: int): Value = capFs.add(a[0].floatVal))
      e.script.addProc(e.module, "capS", @[paramDef("v", ttyString)], ttyVoid,
        proc (a: StackView, c: int): Value = capSs.add(strFlat(a[0])))
      var capIId, capFId, capSId = -1
      for i, p in e.script.procs:
        if p.name.toLowerAscii == "capi": capIId = i
        if p.name.toLowerAscii == "capf": capFId = i
        if p.name.toLowerAscii == "caps": capSId = i
      check capIId >= 0 and capFId >= 0 and capSId >= 0
      proc mkDynProc(name: string, op: DynOpId,
          isFloat: bool, isString: bool): Proc =
        var ch = newChunk("regjit")
        if isString:
          ch.emit(opcRLoadS); ch.emit(0'u16); ch.emit(ch.getString("ab"))
          ch.emit(opcRLoadS); ch.emit(1'u16); ch.emit(ch.getString("cd"))
        elif isFloat:
          ch.emit(opcRLoadF); ch.emit(0'u16); ch.emit(2.0'f64)
          ch.emit(opcRLoadF); ch.emit(1'u16); ch.emit(3.0'f64)
        else:
          ch.emit(opcRLoadI); ch.emit(0'u16); ch.emit(6'i64)
          ch.emit(opcRLoadI); ch.emit(1'u16); ch.emit(3'i64)
        ch.emit(opcRDynOp); ch.emit(2'u16); ch.emit(0'u16); ch.emit(1'u16)
        ch.emit(op.uint8)
        ch.emit(opcRReturnVal); ch.emit(2'u16)
        result = Proc(name: name, kind: pkNative, chunk: ch,
          paramCount: 0, hasResult: true,
          jitReturnFloat: isFloat, jitReturnString: isString)
        result.procId = e.script.procs.len
        e.script.procs.add(result)
      let pAdd = mkDynProc("dynadd", dopAdd, false, false)
      let pMul = mkDynProc("dynmul", dopMul, true, false)
      let pCat = mkDynProc("dyncat", dopAdd, false, true)
      let pFAdd = mkDynProc("dynfadd", dopAdd, true, false)
      var main = e.chunk
      for _ in 0 ..< 2:
        for (callee, capId) in [(pAdd, capIId), (pMul, capFId),
                                (pCat, capSId), (pFAdd, capFId)]:
          main.emit(opcRCallD); main.emit(0'u16); main.emit(1'u16)
          main.emit(0'u8)
          main.emit(main.getString("regjit"))
          main.emit(callee.procId.uint16)
          main.emit(opcRCallD); main.emit(1'u16); main.emit(0'u16)
          main.emit(1'u8)
          main.emit(main.getString("regjit")); main.emit(capId.uint16)
      main.emit(opcRHalt); main.emit(1'u16)
      let prefs = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 2)
      let machine = newVirtualMachine(prefs)
      machine.installJit()
      machine.prewarmScriptOps(e.script)
      discard machine.interpret(e.script, main)
      check capIs == @[9'i64, 9'i64]
      check capFs == @[6.0, 5.0, 6.0, 5.0]
      check capSs == @["abcd", "abcd"]
      check pAdd.jitForeign != nil and pMul.jitForeign != nil and
        pCat.jitForeign != nil and pFAdd.jitForeign != nil

    test "chained dynop sub/add keeps kind, lane, and mask in agreement":
      # Regression: a refined sub result's enc mask admits raw
      # float forms (overflow fallback), so a second sub over it
      # must not claim an skInt post-kind from the proven-int
      # operand kind alone. Pre-fix the second sub took the float
      # lane (storing float bits) under an skInt post-kind and
      # the trailing add read those bits as a huge raw int.
      let e = newEnv()
      var capFs: seq[float64] = @[]
      e.script.addProc(e.module, "capF", @[paramDef("v", ttyFloat)], ttyVoid,
        proc (a: StackView, c: int): Value = capFs.add(a[0].floatVal))
      var capFId = -1
      for i, p in e.script.procs:
        if p.name.toLowerAscii == "capf": capFId = i
      check capFId >= 0
      var ch = newChunk("regjit")
      ch.emit(opcRLoadI); ch.emit(0'u16); ch.emit(10'i64)
      ch.emit(opcRLoadI); ch.emit(1'u16); ch.emit(3'i64)
      ch.emit(opcRLoadI); ch.emit(2'u16); ch.emit(1'i64)
      ch.emit(opcRDynOp); ch.emit(3'u16); ch.emit(0'u16)
      ch.emit(1'u16); ch.emit(dopSub.uint8)
      ch.emit(opcRDynOp); ch.emit(4'u16); ch.emit(3'u16)
      ch.emit(2'u16); ch.emit(dopSub.uint8)
      ch.emit(opcRDynOp); ch.emit(5'u16); ch.emit(4'u16)
      ch.emit(2'u16); ch.emit(dopAdd.uint8)
      ch.emit(opcRReturnVal); ch.emit(5'u16)
      let pChain = Proc(name: "chain", kind: pkNative, chunk: ch,
        paramCount: 0, hasResult: true, jitReturnFloat: true)
      pChain.procId = e.script.procs.len
      e.script.procs.add(pChain)
      var main = e.chunk
      for _ in 0 ..< 2:
        main.emit(opcRCallD); main.emit(0'u16); main.emit(1'u16)
        main.emit(0'u8); main.emit(main.getString("regjit"))
        main.emit(pChain.procId.uint16)
        main.emit(opcRCallD); main.emit(1'u16); main.emit(0'u16)
        main.emit(1'u8); main.emit(main.getString("regjit"))
        main.emit(capFId.uint16)
      main.emit(opcRHalt); main.emit(1'u16)
      let prefs = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 2)
      let machine = newVirtualMachine(prefs)
      machine.installJit()
      machine.prewarmScriptOps(e.script)
      discard machine.interpret(e.script, main)
      check capFs == @[7.0, 7.0]
      check pChain.jitForeign != nil

    test "straight-line hot loop records a validated fragment":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let prog: seq[Node] = @[
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(1)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<="), newIdent("i"), newIntLit(100)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("cap", newIdent("s"))]
      let (_, machine) = e.runJitLoop(prog)
      check caps == @[5050'i64]
      check cast[RegisterVm](machine).loopFragments.len >= 1
      var found = false
      var ranNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.topPc < frag.backPc and frag.exitPcs.len >= 1 and
           frag.kinds.len == frag.frameSize and frag.frameSize > 0:
          found = true
        if frag.fn != nil and not frag.failed:
          ranNative = true
      check found
      # The fragment compiled on the lap after recording and ran
      # the remaining laps natively (kinds stable ints here).
      check ranNative

    test "loop with call in body fragments via bridge call":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let prog: seq[Node] = @[
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(1)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<="), newIdent("i"), newIntLit(100)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
            capCall("cap", newIdent("s")),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))]
      let (_, machine) = e.runJitLoop(prog)
      check caps.len == 100 and caps[^1] == 5050
      check cast[RegisterVm](machine).loopFragments.len >= 1
      check cast[RegisterVm](machine).loopFragmentBad.len == 0
      var ranNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.fn != nil and not frag.failed:
          ranNative = true
      check ranNative

    test "diamond loop fragments and runs both arms":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      # s = sum of evens 2..100 = 2550; diamond inside the loop body.
      let evenCond = newTree(nkInfix, newIdent("=="),
        newTree(nkInfix, newIdent("%"), newIdent("i"), newIntLit(2)),
        newIntLit(0))
      let ifNode = newTree(nkIf, evenCond,
        newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("s"),
            newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i")))),
        newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("s"),
            newTree(nkInfix, newIdent("+"), newIdent("s"), newIntLit(0)))))
      let prog: seq[Node] = @[
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(1)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<="), newIdent("i"), newIntLit(100)),
          newTree(nkBlock, ifNode,
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("cap", newIdent("s"))]
      let (_, machine) = e.runJitLoop(prog)
      check caps == @[2550'i64]
      check cast[RegisterVm](machine).loopFragments.len >= 1
      var ranNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.fn != nil and not frag.failed:
          ranNative = true
      check ranNative

    test "loop with leaf call inlines into fragment":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      # isEven is a tiny native leaf: inside the hot main-chunk loop
      # it must inline into the fragment (see features.vancode.jitLog run),
      # not bridge. s = sum of evens 2..100 = 2550.
      let leafBody = newTree(nkBlock,
        newTree(nkReturn,
          newTree(nkInfix, newIdent("=="),
            newTree(nkInfix, newIdent("%"), newIdent("n"), newIntLit(2)),
            newIntLit(0))))
      let prog: seq[Node] = @[
        mkProcNode("isEven", "bool", mkFormal("bool", [("n", "int")]),
          leafBody),
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(1)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<="), newIdent("i"), newIntLit(100)),
          newTree(nkBlock,
            newTree(nkIf,
              newTree(nkCall, newIdent("isEven"), newIdent("i")),
              newTree(nkBlock,
                newTree(nkInfix, newIdent("="), newIdent("s"),
                  newTree(nkInfix, newIdent("+"), newIdent("s"),
                    newIdent("i"))))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("cap", newIdent("s"))]
      let (_, machine) = e.runJitLoop(prog)
      check caps == @[2550'i64]
      check cast[RegisterVm](machine).loopFragments.len >= 1
      var ranNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.fn != nil and not frag.failed:
          ranNative = true
      check ranNative

    test "fragment stays exact under alternating kind flips":
      let e = newEnv()
      var capsF: seq[float64] = @[]
      e.script.addProc(e.module, "capF", @[paramDef("v", ttyFloat)], ttyVoid,
        proc (a: StackView, c: int): Value = capsF.add(a[0].floatVal))
      e.script.addProc(e.module, "anyZero", @[], ttyAny,
        proc (a: StackView, c: int): Value = initValue(0'i64))
      e.script.addProc(e.module, "anyOne", @[], ttyAny,
        proc (a: StackView, c: int): Value = initValue(1'i64))
      e.script.addProc(e.module, "anyOneHalf", @[], ttyAny,
        proc (a: StackView, c: int): Value = initValue(1.5))
      e.script.addProc(e.module, "addAny",
        @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyAny,
        proc (a: StackView, c: int): Value =
          let num = proc (v: Value): float64 =
            if v.typeId == tyFloat: v.floatVal
            elif v.typeId == tyInt: float64(v.intVal)
            else: 0.0
          if a[0].typeId == tyInt and a[1].typeId == tyInt:
            result = initValue(a[0].intVal + a[1].intVal)
          else:
            result = initValue(num(a[0]) + num(a[1])))
      # x alternates int/float every lap: the entry guard fails on
      # alternating laps, resampling recompiles until the cap, then
      # the fragment disables and the interpreter finishes exact.
      let evenBlk = newTree(nkBlock,
        newTree(nkInfix, newIdent("="), newIdent("x"), newTree(nkCall, newIdent("anyOne"))))
      let oddBlk = newTree(nkBlock,
        newTree(nkInfix, newIdent("="), newIdent("x"), newTree(nkCall, newIdent("anyOneHalf"))))
      let toggleIf = newTree(nkIf,
        newTree(nkInfix, newIdent("=="),
          newTree(nkInfix, newIdent("%"), newIdent("i"), newIntLit(2)),
          newIntLit(0)),
        evenBlk, oddBlk)
      let prog: seq[Node] = @[
        mkVar("x", "", newTree(nkCall, newIdent("anyZero"))),
        mkVar("s", "", newTree(nkCall, newIdent("anyZero"))),
        mkVar("i", "int", newIntLit(0)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(2000)),
          newTree(nkBlock, toggleIf,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkCall, newIdent("addAny"), newIdent("s"),
                newIdent("x"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("capF", newIdent("s"))]
      let (_, machine) = e.runJitLoop(prog)
      # 1000 laps x = 1 (int) + 1000 laps x = 1.5 (float) = 2500.0,
      # regardless of which laps ran natively.
      check capsF == @[2500.0]
      # Any-typed slots analyze as unknown kinds, so lanes stay
      # guarded (bridges) instead of entry-guard resampling; the
      # contract asserted here is exactness under flips, with the
      # fragment live natively. Concrete-kind resampling is covered
      # by the JS snap_* synthetics at the carne level.
      var sawNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.fn != nil:
          sawNative = true
      check sawNative

    test "fragment stays exact after a mid-run kind flip":
      let e = newEnv()
      var capsF: seq[float64] = @[]
      e.script.addProc(e.module, "capF", @[paramDef("v", ttyFloat)], ttyVoid,
        proc (a: StackView, c: int): Value = capsF.add(a[0].floatVal))
      e.script.addProc(e.module, "anyZero", @[], ttyAny,
        proc (a: StackView, c: int): Value = initValue(0'i64))
      e.script.addProc(e.module, "anyOne", @[], ttyAny,
        proc (a: StackView, c: int): Value = initValue(1'i64))
      e.script.addProc(e.module, "anyOneHalf", @[], ttyAny,
        proc (a: StackView, c: int): Value = initValue(1.5))
      e.script.addProc(e.module, "addAny",
        @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyAny,
        proc (a: StackView, c: int): Value =
          let num = proc (v: Value): float64 =
            if v.typeId == tyFloat: v.floatVal
            elif v.typeId == tyInt: float64(v.intVal)
            else: 0.0
          if a[0].typeId == tyInt and a[1].typeId == tyInt:
            result = initValue(a[0].intVal + a[1].intVal)
          else:
            result = initValue(num(a[0]) + num(a[1])))
      let flipIf = newTree(nkIf,
        newTree(nkInfix, newIdent("=="), newIdent("i"), newIntLit(10000)),
        newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("x"), newTree(nkCall, newIdent("anyOneHalf")))))
      let prog: seq[Node] = @[
        mkVar("x", "", newTree(nkCall, newIdent("anyZero"))),
        mkVar("s", "", newTree(nkCall, newIdent("anyZero"))),
        mkVar("i", "int", newIntLit(0)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(20000)),
          newTree(nkBlock, flipIf,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkCall, newIdent("addAny"), newIdent("s"),
                newIdent("x"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("capF", newIdent("s"))]
      let (_, machine) = e.runJitLoop(prog)
      check capsF == @[15000.0]
      var sawNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.fn != nil:
          sawNative = true
      check sawNative

    test "fragment sinks fields of a pre-existing object":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let obj = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("x"), newIntLit(0)),
        newTree(nkColon, newIdent("y"), newIntLit(0)))
      let incX = newTree(nkInfix, newIdent("="),
        newTree(nkDot, newIdent("o"), newIdent("x")),
        newTree(nkInfix, newIdent("+"),
          newTree(nkDot, newIdent("o"), newIdent("x")), newIntLit(1)))
      let addY = newTree(nkInfix, newIdent("="),
        newTree(nkDot, newIdent("o"), newIdent("y")),
        newTree(nkInfix, newIdent("+"),
          newTree(nkDot, newIdent("o"), newIdent("y")),
          newTree(nkDot, newIdent("o"), newIdent("x"))))
      let prog: seq[Node] = @[
        mkVar("o", "", obj),
        mkVar("i", "int", newIntLit(0)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(1000)),
          newTree(nkBlock, incX, addY,
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("cap", newTree(nkDot, newIdent("o"), newIdent("x"))),
        capCall("cap", newTree(nkDot, newIdent("o"), newIdent("y")))]
      let (_, machine) = e.runJitLoop(prog)
      # Post-loop reads go through the real object: materialize-out
      # must have written the sunk fields back.
      check caps == @[1000'i64, 500500'i64]
      var sawNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.fn != nil and not frag.failed:
          sawNative = true
      check sawNative

    test "tiny leaf callee inlines into compiled caller":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let leafBody = newTree(nkBlock,
        newTree(nkReturn,
          newTree(nkInfix, newIdent("=="),
            newTree(nkInfix, newIdent("%"), newIdent("n"), newIntLit(2)),
            newIntLit(0))))
      let body = newTree(nkBlock,
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(1)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<="), newIdent("i"), newIntLit(100)),
          newTree(nkBlock,
            newTree(nkIf,
              newTree(nkCall, newIdent("isEven"), newIdent("i")),
              newTree(nkBlock,
                newTree(nkInfix, newIdent("="), newIdent("s"),
                  newTree(nkInfix, newIdent("+"), newIdent("s"),
                    newIdent("i"))))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        newTree(nkReturn, newIdent("s")))
      let prog: seq[Node] = @[
        mkProcNode("isEven", "bool", mkFormal("bool", [("n", "int")]),
          leafBody),
        mkProcNode("sumEvens", "int", mkFormal("int", []), body),
        capCall("cap", newTree(nkCall, newIdent("sumEvens"))),
        capCall("cap", newTree(nkCall, newIdent("sumEvens")))]
      discard e.runJit(prog)
      check caps == @[2550'i64, 2550'i64]
      check findJitForeign(e.script, "sumevens")

    test "nested loop fragments with inner back-edge":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      # s = (1+..+10) * (1+..+10) = 3025; inner while inside outer.
      let inner = newTree(nkWhile,
        newTree(nkInfix, newIdent("<="), newIdent("j"), newIntLit(10)),
        newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("s"),
            newTree(nkInfix, newIdent("+"), newIdent("s"),
              newTree(nkInfix, newIdent("*"), newIdent("i"),
                newIdent("j")))),
          newTree(nkInfix, newIdent("="), newIdent("j"),
            newTree(nkInfix, newIdent("+"), newIdent("j"), newIntLit(1)))))
      let prog: seq[Node] = @[
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(1)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<="), newIdent("i"), newIntLit(10)),
          newTree(nkBlock,
            mkVar("j", "int", newIntLit(1)),
            inner,
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("cap", newIdent("s"))]
      let (_, machine) = e.runJitLoop(prog)
      check caps == @[3025'i64]
      check cast[RegisterVm](machine).loopFragments.len >= 1
      var ranNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.fn != nil and not frag.failed:
          ranNative = true
      check ranNative

    test "break-exit loop fragments via jump stub":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      # s = 1+..+79 = 3160; exits via break (Jump), not the
      # condition (break past the 50-lap recording threshold).
      let brkIf = newTree(nkIf,
        newTree(nkInfix, newIdent("=="), newIdent("i"), newIntLit(80)),
        newTree(nkBlock, newNode(nkBreak)))
      let prog: seq[Node] = @[
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(1)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<="), newIdent("i"), newIntLit(100)),
          newTree(nkBlock, brkIf,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("cap", newIdent("s"))]
      let (_, machine) = e.runJitLoop(prog)
      check caps == @[3160'i64]
      var ranNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.fn != nil and not frag.failed:
          ranNative = true
      check ranNative

    test "indirect call through proc value compiles (CallI)":
      let e = newEnv()
      var capIs: seq[int64] = @[]
      e.script.addProc(e.module, "capI", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = capIs.add(a[0].intVal))
      var capIId = -1
      for i, p in e.script.procs:
        if p.name.toLowerAscii == "capi": capIId = i
      check capIId >= 0
      # inc1(x) = x + 1 as a hand-emitted native proc.
      var incCh = newChunk("regjit")
      incCh.emit(opcRLoadI); incCh.emit(1'u16); incCh.emit(1'i64)
      incCh.emit(opcRAddI); incCh.emit(0'u16); incCh.emit(0'u16)
      incCh.emit(1'u16)
      incCh.emit(opcRReturnVal); incCh.emit(0'u16)
      let inc1 = Proc(name: "inc1", kind: pkNative, chunk: incCh,
        paramCount: 1, hasResult: true)
      inc1.procId = e.script.procs.len
      e.script.procs.add(inc1)
      # apply2(f, x) = f(x) + f(x) via CallI on the proc-value param.
      # R0=f, R1=x; arg block at R2, results R4/R5, sum R6.
      var appCh = newChunk("regjit")
      appCh.emit(opcRMove); appCh.emit(2'u16); appCh.emit(1'u16)
      appCh.emit(opcRCallI); appCh.emit(4'u16); appCh.emit(0'u16)
      appCh.emit(2'u16); appCh.emit(1'u8)
      appCh.emit(opcRMove); appCh.emit(2'u16); appCh.emit(1'u16)
      appCh.emit(opcRCallI); appCh.emit(5'u16); appCh.emit(0'u16)
      appCh.emit(2'u16); appCh.emit(1'u8)
      appCh.emit(opcRAddI); appCh.emit(6'u16); appCh.emit(4'u16)
      appCh.emit(5'u16)
      appCh.emit(opcRReturnVal); appCh.emit(6'u16)
      let apply2 = Proc(name: "apply2", kind: pkNative, chunk: appCh,
        paramCount: 2, hasResult: true)
      apply2.procId = e.script.procs.len
      e.script.procs.add(apply2)
      var main = e.chunk
      for _ in 0 ..< 2:
        # R1 = inc1 proc value, R2 = 41; apply2(R1=f, R2=x) -> R0.
        main.emit(opcRLoadProc); main.emit(1'u16)
        main.emit(main.getString("regjit"))
        main.emit(inc1.procId.uint16)
        main.emit(opcRLoadI); main.emit(2'u16); main.emit(41'i64)
        main.emit(opcRCallD); main.emit(0'u16); main.emit(1'u16)
        main.emit(2'u8)
        main.emit(main.getString("regjit"))
        main.emit(apply2.procId.uint16)
        # capI(R0) with arg block at R1.
        main.emit(opcRMove); main.emit(1'u16); main.emit(0'u16)
        main.emit(opcRCallD); main.emit(2'u16); main.emit(1'u16)
        main.emit(1'u8)
        main.emit(main.getString("regjit"))
        main.emit(capIId.uint16)
      main.emit(opcRHalt); main.emit(1'u16)
      let prefs = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 2)
      let machine = newVirtualMachine(prefs)
      machine.installJit()
      machine.prewarmScriptOps(e.script)
      discard machine.interpret(e.script, main)
      check capIs == @[84'i64, 84'i64]
      check apply2.jitForeign != nil

    test "hot loop with indirect call fragments (CallI in body)":
      let e = newEnv()
      var capIs: seq[int64] = @[]
      e.script.addProc(e.module, "capI", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = capIs.add(a[0].intVal))
      var capIId = -1
      for i, p in e.script.procs:
        if p.name.toLowerAscii == "capi": capIId = i
      check capIId >= 0
      var incCh = newChunk("regjit")
      incCh.emit(opcRLoadI); incCh.emit(1'u16); incCh.emit(1'i64)
      incCh.emit(opcRAddI); incCh.emit(0'u16); incCh.emit(0'u16)
      incCh.emit(1'u16)
      incCh.emit(opcRReturnVal); incCh.emit(0'u16)
      let inc1 = Proc(name: "inc1", kind: pkNative, chunk: incCh,
        paramCount: 1, hasResult: true)
      inc1.procId = e.script.procs.len
      e.script.procs.add(inc1)
      # Main chunk hot loop: sum += f(i) for i in 0..<100 via CallI,
      # f = inc1 loaded into R0 before the loop. Slots: R0=f, R1=i,
      # R2=arg, R3=tmp, R4=cond, R5=sum, R6=100.
      var main = e.chunk
      main.emit(opcRLoadProc); main.emit(0'u16)
      main.emit(main.getString("regjit"))
      main.emit(inc1.procId.uint16)
      main.emit(opcRLoadI); main.emit(1'u16); main.emit(0'i64)
      main.emit(opcRLoadI); main.emit(5'u16); main.emit(0'i64)
      main.emit(opcRLoadI); main.emit(6'u16); main.emit(100'i64)
      let loopTop = main.code.len
      main.emit(opcRLessI); main.emit(4'u16); main.emit(1'u16)
      main.emit(6'u16)
      main.emit(opcRJumpIfFalse); main.emit(4'u16)
      let exitHole = main.emitHole(2)
      main.emit(opcRMove); main.emit(2'u16); main.emit(1'u16)
      main.emit(opcRCallI); main.emit(3'u16); main.emit(0'u16)
      main.emit(2'u16); main.emit(1'u8)
      main.emit(opcRAddI); main.emit(5'u16); main.emit(5'u16)
      main.emit(3'u16)
      main.emit(opcRInc); main.emit(1'u16)
      main.emit(opcRJumpBack)
      main.emit(uint16(main.code.len - loopTop - 1))
      main.fillHole(exitHole, uint16(main.code.len - exitHole + 1))
      main.emit(opcRMove); main.emit(1'u16); main.emit(5'u16)
      main.emit(opcRCallD); main.emit(2'u16); main.emit(1'u16)
      main.emit(1'u8)
      main.emit(main.getString("regjit"))
      main.emit(capIId.uint16)
      main.emit(opcRHalt); main.emit(1'u16)
      let prefs = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 100000, hotLoopThreshold: 50)
      let machine = newVirtualMachine(prefs)
      machine.installJit()
      machine.prewarmScriptOps(e.script)
      discard machine.interpret(e.script, main)
      check capIs == @[5050'i64]
      var ranNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.fn != nil and not frag.failed:
          ranNative = true
      check ranNative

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
