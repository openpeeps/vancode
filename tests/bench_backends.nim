# Stack-vs-register micro-benchmark: hand-emitted sum loop
# (1..1000 accumulated 3000 times) in whichever backend this binary was
# compiled with. The first section isolates the interpreter loop
# itself (no JIT hooks installed). When built with `-d:features.vancode.jit`
# a second section times the same loop as a proc compiled by the JIT
# (hot-threshold trigger, then native dispatch per call).
#
#   clue build tests/bench_backends.nim -d:release
#   clue build tests/bench_backends.nim -d:release -d:features.vancode.jit
#   clue build tests/bench_backends.nim -d:release -d:features.vancode.registerVm
#   clue build tests/bench_backends.nim -d:release -d:features.vancode.jit -d:features.vancode.registerVm
#
# Reference (Apple M-series dev laptop, Dec 2026), interpreted:
# stack ~0.70s, register ~0.20s for the same binary-level workload.

import std/times
import std/options
import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym]
import ../src/vancode/interpreter/stdlib/syslib
import ../src/vancode/interpreter/stdlib/utils
when defined(features.vancode.jit):
  import ../src/vancode/interpreter/jit/jit

when not defined(features.vancode.registerVm):
  # Stack bytecode: locals i=slot0, sum=slot1.
  var main = newChunk("bench")
  let scr = newScript(main)
  main.emit(opcPushI); main.emit(1'i64); main.emit(opcPopL); main.emit(0'u8)
  main.emit(opcPushI); main.emit(0'i64); main.emit(opcPopL); main.emit(1'u8)
  let loopStart = main.code.len
  main.emit(opcPushL); main.emit(0'u8)
  main.emit(opcPushI); main.emit(1001'i64)
  main.emit(opcLessI)
  main.emit(opcJumpFwdF); let exitHole = main.emitHole(2)
  main.emit(opcDiscard); main.emit(1'u8)
  main.emit(opcPushL); main.emit(1'u8); main.emit(opcPushL); main.emit(0'u8)
  main.emit(opcAddI); main.emit(opcPopL); main.emit(1'u8)
  main.emit(opcPushL); main.emit(0'u8); main.emit(opcPushI); main.emit(1'i64)
  main.emit(opcAddI); main.emit(opcPopL); main.emit(0'u8)
  main.emit(opcJumpBack); main.emit(uint16(main.code.len - loopStart - 1))
  main.patchHole(exitHole)
  main.emit(opcDiscard); main.emit(1'u8)
  main.emit(opcPushL); main.emit(1'u8)
  main.emit(opcHalt)
  let machine = newVm()
  doAssert machine.interpret(scr, main).intVal == 500500
  let t0 = cpuTime()
  var acc = 0'i64
  for rep in 1..3000:
    acc += machine.interpret(scr, main).intVal
  echo "stack    sum=", acc, " time=", cpuTime() - t0
else:
  # Register bytecode: R0=i, R1=sum, R2=1001, R3=one, R4=cond.
  var main = newChunk("bench")
  let scr = newScript(main)
  main.emit(opcRLoadI); main.emit(0'u16); main.emit(1'i64)
  main.emit(opcRLoadI); main.emit(1'u16); main.emit(0'i64)
  main.emit(opcRLoadI); main.emit(2'u16); main.emit(1001'i64)
  main.emit(opcRLoadI); main.emit(3'u16); main.emit(1'i64)
  let loopStart = main.code.len
  main.emit(opcRLessI); main.emit(4'u16); main.emit(0'u16); main.emit(2'u16)
  main.emit(opcRJumpIfFalse); main.emit(4'u16); let exitHole = main.emitHole(2)
  main.emit(opcRAddI); main.emit(1'u16); main.emit(1'u16); main.emit(0'u16)
  main.emit(opcRAddI); main.emit(0'u16); main.emit(0'u16); main.emit(3'u16)
  main.emit(opcRJumpBack); main.emit(uint16(main.code.len - loopStart - 1))
  main.fillHole(exitHole, uint16(main.code.len - exitHole + 1))
  main.emit(opcRHalt); main.emit(1'u16)
  let machine = newVm()
  doAssert machine.interpret(scr, main).intVal == 500500
  let t0 = cpuTime()
  var acc = 0'i64
  for rep in 1..3000:
    acc += machine.interpret(scr, main).intVal
  echo "register sum=", acc, " time=", cpuTime() - t0

when defined(features.vancode.jit):
  # JIT section: sum1000(n) as a native proc called from main.
  # Threshold 2 compiles on the second call; the timed reps then run
  # through the JIT dispatch (one compile inside the timed window's
  # warmup assert, so steady-state native code is what is measured).
  when not defined(features.vancode.registerVm):
    var main2 = newChunk("benchjit")
    let scr2 = newScript(main2)
    var pc = newChunk("benchjit")
    # n=slot0 (param), i=slot1, sum=slot2.
    pc.emit(opcPushI); pc.emit(1'i64); pc.emit(opcPopL); pc.emit(1'u8)
    pc.emit(opcPushI); pc.emit(0'i64); pc.emit(opcPopL); pc.emit(2'u8)
    let loopStart2 = pc.code.len
    pc.emit(opcPushL); pc.emit(1'u8)
    pc.emit(opcPushL); pc.emit(0'u8)
    pc.emit(opcGreaterI)
    pc.emit(opcJumpFwdT); let exitHole2 = pc.emitHole(2)
    pc.emit(opcDiscard); pc.emit(1'u8)
    pc.emit(opcPushL); pc.emit(2'u8); pc.emit(opcPushL); pc.emit(1'u8)
    pc.emit(opcAddI); pc.emit(opcPopL); pc.emit(2'u8)
    pc.emit(opcPushL); pc.emit(1'u8); pc.emit(opcPushI); pc.emit(1'i64)
    pc.emit(opcAddI); pc.emit(opcPopL); pc.emit(1'u8)
    pc.emit(opcJumpBack); pc.emit(uint16(pc.code.len - loopStart2 - 1))
    pc.patchHole(exitHole2)
    pc.emit(opcDiscard); pc.emit(1'u8)
    pc.emit(opcPushL); pc.emit(2'u8)
    pc.emit(opcReturnVal)
    let pid2 = scr2.procs.len
    scr2.procs.add(Proc(name: "sum1000", kind: pkNative, chunk: pc,
      paramCount: 1, hasResult: true, procId: pid2))
    main2.emit(opcPushI); main2.emit(1000'i64)
    main2.emit(opcCallD)
    main2.emit(main2.getString("benchjit")); main2.emit(pid2.uint16)
    main2.emit(opcHalt)
  else:
    var main2 = newChunk("benchjit")
    let scr2 = newScript(main2)
    var pc = newChunk("benchjit")
    # n=R0 (param), i=R1, sum=R2, one=R3, cond=R4.
    pc.emit(opcRLoadI); pc.emit(1'u16); pc.emit(1'i64)
    pc.emit(opcRLoadI); pc.emit(2'u16); pc.emit(0'i64)
    pc.emit(opcRLoadI); pc.emit(3'u16); pc.emit(1'i64)
    let loopStart2 = pc.code.len
    pc.emit(opcRGreaterI); pc.emit(4'u16); pc.emit(1'u16); pc.emit(0'u16)
    pc.emit(opcRJumpIfTrue); pc.emit(4'u16)
    let exitHole2 = pc.emitHole(2)
    pc.emit(opcRAddI); pc.emit(2'u16); pc.emit(2'u16); pc.emit(1'u16)
    pc.emit(opcRAddI); pc.emit(1'u16); pc.emit(1'u16); pc.emit(3'u16)
    pc.emit(opcRJumpBack); pc.emit(uint16(pc.code.len - loopStart2 - 1))
    pc.fillHole(exitHole2, uint16(pc.code.len - exitHole2 + 1))
    pc.emit(opcRReturnVal); pc.emit(2'u16)
    let pid2 = scr2.procs.len
    scr2.procs.add(Proc(name: "sum1000", kind: pkNative, chunk: pc,
      paramCount: 1, hasResult: true, procId: pid2))
    main2.emit(opcRLoadI); main2.emit(0'u16); main2.emit(1000'i64)
    main2.emit(opcRCallD); main2.emit(1'u16); main2.emit(0'u16)
    main2.emit(1'u8)
    main2.emit(main2.getString("benchjit")); main2.emit(pid2.uint16)
    main2.emit(opcRHalt); main2.emit(1'u16)
  block:
    let prefs = VMPreferences(enableHotCodeDetection: true,
      hotProcThreshold: 2)
    let machine2 = newVirtualMachine(prefs)
    machine2.installJit()
    doAssert machine2.interpret(scr2, main2).intVal == 500500
    doAssert machine2.interpret(scr2, main2).intVal == 500500
    doAssert scr2.procs[pid2].jitForeign != nil
    let t1 = cpuTime()
    var acc2 = 0'i64
    for rep in 1..3000:
      acc2 += machine2.interpret(scr2, main2).intVal
    when defined(features.vancode.registerVm):
      echo "register-jit sum=", acc2, " time=", cpuTime() - t1
    else:
      echo "stack-jit   sum=", acc2, " time=", cpuTime() - t1
    # Direct jitForeign calls (no interpret/dispatch): isolates the
    # publisher closure + native loop from interpreter entry cost.
    var dargs = @[initValue(1000'i64)]
    let jf = scr2.procs[pid2].jitForeign
    doAssert jf(cast[StackView](addr dargs[0]), 1).intVal == 500500
    let t2 = cpuTime()
    var acc3 = 0'i64
    for rep in 1..3000:
      acc3 += jf(cast[StackView](addr dargs[0]), 1).intVal
    when defined(features.vancode.registerVm):
      echo "register-jit-direct sum=", acc3, " time=", cpuTime() - t2
    else:
      echo "stack-jit-direct    sum=", acc3, " time=", cpuTime() - t2

# ---------------------------------------------------------------------------
# Workload benches (AST-built procs, both dialects from codegen).
# Each: interpreted reps on a plain VM, then (with features.vancode.jit)
# JIT reps after threshold compilation. Sink foreigners capture the
# result outside the timed region's assertions (checked in warmup).
# ---------------------------------------------------------------------------

type BenchEnv = tuple[script: Script, module: Module, chunk: Chunk,
  gen: CodeGen]

proc benchEnv(file: string): BenchEnv =
  let c = newChunk(file)
  let s = newScript(c)
  let m = newModule(file, some(file))
  m.initSystemTypes()
  s.initSystemOps(m)
  let g = initCompiler(s, m, c, nil, nil)
  (s, m, c, g)

proc bVar(name: string, typ: string, val: Node): Node =
  let ty = if typ.len == 0: newEmpty() else: newIdent(typ)
  newTree(nkVar, newTree(nkBlock, newIdentDefs([newIdent(name)], ty, val)))

proc bFormal(ret: string,
    params: openArray[tuple[name, typ: string]]): Node =
  let r = if ret.len == 0: newEmpty() else: newIdent(ret)
  result = newTree(nkFormalParams, r)
  for (n, t) in params:
    result.add(newIdentDefs([newIdent(n)], newIdent(t), newEmpty()))

proc bProc(name, ret: string, formal: Node, body: Node): Node =
  newTree(nkProc, newIdent(name), newEmpty(), formal, body)

proc bCall(name: string, args: varargs[Node]): Node =
  result = newCall(newIdent(name))
  for a in args: result.add(a)

proc benchWorkload(label: string, e: BenchEnv, nodes: seq[Node],
    reps: int, verify: proc (): bool) =
  let ast = Ast(sourcePath: "benchw", nodes: nodes)
  e.gen.genScript(ast, none(string))
  let m1 = newVm()
  discard m1.interpret(e.script, e.chunk)
  doAssert verify(), label & " interpreted result mismatch"
  let t0 = cpuTime()
  for rep in 1 .. reps:
    discard m1.interpret(e.script, e.chunk)
  when defined(features.vancode.registerVm):
    echo "register    ", label, " time=", cpuTime() - t0
  else:
    echo "stack       ", label, " time=", cpuTime() - t0
  when defined(features.vancode.jit):
    let prefs = VMPreferences(enableHotCodeDetection: true,
      hotProcThreshold: 2)
    let m2 = newVirtualMachine(prefs)
    m2.installJit()
    m2.prewarmScriptOps(e.script)
    discard m2.interpret(e.script, e.chunk)
    discard m2.interpret(e.script, e.chunk)
    doAssert verify(), label & " jit result mismatch"
    let t1 = cpuTime()
    for rep in 1 .. reps:
      discard m2.interpret(e.script, e.chunk)
    when defined(features.vancode.registerVm):
      echo "register-jit ", label, " time=", cpuTime() - t1
    else:
      echo "stack-jit    ", label, " time=", cpuTime() - t1

block: # fib: call-heavy self recursion
  let e = benchEnv("benchfib")
  var last = -1'i64
  e.script.addProc(e.module, "sink", @[paramDef("v", ttyInt)], ttyVoid,
    proc (a: StackView, c: int): Value = last = a[0].intVal)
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
  benchWorkload("fib20", e, @[
    bProc("fib", "int", bFormal("int", [("n", "int")]), body),
    bCall("sink", newTree(nkCall, newIdent("fib"), newIntLit(20)))],
    30, proc (): bool = last == 6765)

block: # float loop
  let e = benchEnv("benchfloat")
  var last = -1.0'f64
  e.script.addProc(e.module, "sink", @[paramDef("v", ttyFloat)], ttyVoid,
    proc (a: StackView, c: int): Value = last = a[0].floatVal)
  let body = newTree(nkBlock,
    bVar("s", "float", newFloatLit(0.0)),
    bVar("i", "int", newIntLit(1)),
    newTree(nkWhile,
      newTree(nkInfix, newIdent("<="), newIdent("i"), newIdent("n")),
      newTree(nkBlock,
        newTree(nkInfix, newIdent("="), newIdent("s"),
          newTree(nkInfix, newIdent("+"), newIdent("s"),
            newTree(nkInfix, newIdent("*"), newIdent("i"),
              newFloatLit(1.5)))),
        newTree(nkInfix, newIdent("="), newIdent("i"),
          newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
    newTree(nkReturn, newIdent("s")))
  benchWorkload("fsum1000", e, @[
    bProc("fsum", "float", bFormal("float", [("n", "int")]), body),
    bCall("sink", newTree(nkCall, newIdent("fsum"), newIntLit(1000)))],
    300, proc (): bool = last == 750750.0)

block: # string concat build
  let e = benchEnv("benchstr")
  var lastLen = -1
  e.script.addProc(e.module, "sink", @[paramDef("v", ttyString)], ttyVoid,
    proc (a: StackView, c: int): Value = lastLen = strFlat(a[0]).len)
  let body = newTree(nkBlock,
    bVar("s", "string", newStringLit("")),
    bVar("i", "int", newIntLit(0)),
    newTree(nkWhile,
      newTree(nkInfix, newIdent("<"), newIdent("i"), newIdent("n")),
      newTree(nkBlock,
        newTree(nkInfix, newIdent("="), newIdent("s"),
          newTree(nkInfix, newIdent("&"), newIdent("s"),
            newStringLit("x"))),
        newTree(nkInfix, newIdent("="), newIdent("i"),
          newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
    newTree(nkReturn, newIdent("s")))
  benchWorkload("strbuild200", e, @[
    bProc("build", "string", bFormal("string", [("n", "int")]), body),
    bCall("sink", newTree(nkCall, newIdent("build"), newIntLit(200)))],
    100, proc (): bool = lastLen == 200)

block: # array index read/write
  let e = benchEnv("bencharr")
  var last = -1'i64
  e.script.addProc(e.module, "sink", @[paramDef("v", ttyInt)], ttyVoid,
    proc (a: StackView, c: int): Value = last = a[0].intVal)
  let idxExpr = proc (): Node =
    newTree(nkInfix, newIdent("%"), newIdent("i"), newIntLit(10))
  let body = newTree(nkBlock,
    bVar("a", "", newTree(nkArray, newIntLit(10), newIntLit(20),
      newIntLit(30), newIntLit(40), newIntLit(50), newIntLit(60),
      newIntLit(70), newIntLit(80), newIntLit(90), newIntLit(100))),
    bVar("s", "int", newIntLit(0)),
    bVar("i", "int", newIntLit(0)),
    newTree(nkWhile,
      newTree(nkInfix, newIdent("<"), newIdent("i"), newIdent("n")),
      newTree(nkBlock,
        newTree(nkInfix, newIdent("="),
          newTree(nkBracket, newIdent("a"), idxExpr()),
          newTree(nkInfix, newIdent("+"),
            newTree(nkBracket, newIdent("a"), idxExpr()), newIdent("i"))),
        newTree(nkInfix, newIdent("="), newIdent("s"),
          newTree(nkInfix, newIdent("+"), newIdent("s"),
            newTree(nkBracket, newIdent("a"), idxExpr()))),
        newTree(nkInfix, newIdent("="), newIdent("i"),
          newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
    newTree(nkReturn, newIdent("s")))
  # Expected: computed once by the same loop in the host for verify.
  var expected = 0'i64
  block:
    var a = [10'i64, 20, 30, 40, 50, 60, 70, 80, 90, 100]
    var s = 0'i64
    for i in 0 ..< 1000:
      a[i mod 10] += i.int64
      s += a[i mod 10]
    expected = s
  benchWorkload("arr1000", e, @[
    bProc("arrwork", "int", bFormal("int", [("n", "int")]), body),
    bCall("sink", newTree(nkCall, newIdent("arrwork"), newIntLit(1000)))],
    200, proc (): bool = last == expected)

block: # object field get/set
  let e = benchEnv("benchobj")
  var last = -1'i64
  e.script.addProc(e.module, "sink", @[paramDef("v", ttyInt)], ttyVoid,
    proc (a: StackView, c: int): Value = last = a[0].intVal)
  let body = newTree(nkBlock,
    bVar("o", "", newTree(nkObjectStorage,
      newTree(nkColon, newIdent("x"), newIntLit(0)),
      newTree(nkColon, newIdent("y"), newIntLit(0)))),
    bVar("i", "int", newIntLit(0)),
    newTree(nkWhile,
      newTree(nkInfix, newIdent("<"), newIdent("i"), newIdent("n")),
      newTree(nkBlock,
        newTree(nkInfix, newIdent("="),
          newTree(nkDot, newIdent("o"), newIdent("x")),
          newTree(nkInfix, newIdent("+"),
            newTree(nkDot, newIdent("o"), newIdent("x")), newIdent("i"))),
        newTree(nkInfix, newIdent("="),
          newTree(nkDot, newIdent("o"), newIdent("y")),
          newTree(nkInfix, newIdent("+"),
            newTree(nkDot, newIdent("o"), newIdent("y")),
            newTree(nkDot, newIdent("o"), newIdent("x")))),
        newTree(nkInfix, newIdent("="), newIdent("i"),
          newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
    newTree(nkReturn, newTree(nkDot, newIdent("o"), newIdent("y"))))
  var expected = 0'i64
  block:
    var x = 0'i64
    var y = 0'i64
    for i in 0 ..< 200:
      x += i.int64
      y += x
    expected = y
  benchWorkload("obj200", e, @[
    bProc("objwork", "int", bFormal("int", [("n", "int")]), body),
    bCall("sink", newTree(nkCall, newIdent("objwork"), newIntLit(200)))],
    200, proc (): bool = last == expected)

block: # DynOp loop (hand-emitted gradual add per iteration)
  # Hand-emitted per dialect: sum = dopAdd(sum, 1) x1000, sink(i64).
  var lastD = -1'i64
  when not defined(features.vancode.registerVm):
    var mainD = newChunk("benchdyn")
    let scrD = newScript(mainD)
    let mdlD = newModule("benchdyn", some("benchdyn"))
    mdlD.initSystemTypes()
    scrD.initSystemOps(mdlD)
    scrD.addProc(mdlD, "sink", @[paramDef("v", ttyInt)], ttyVoid,
      proc (a: StackView, c: int): Value = lastD = a[0].intVal)
    var sinkIdD = -1
    for i, p in scrD.procs:
      if p.name == "sink": sinkIdD = i
    var pcD = newChunk("benchdyn")
    # n=slot0, sum=slot1, i=slot2
    pcD.emit(opcPushI); pcD.emit(0'i64); pcD.emit(opcPopL); pcD.emit(1'u8)
    pcD.emit(opcPushI); pcD.emit(0'i64); pcD.emit(opcPopL); pcD.emit(2'u8)
    let lsD = pcD.code.len
    pcD.emit(opcPushL); pcD.emit(2'u8); pcD.emit(opcPushL); pcD.emit(0'u8)
    pcD.emit(opcLessI)
    pcD.emit(opcJumpFwdF); let exD = pcD.emitHole(2)
    pcD.emit(opcDiscard); pcD.emit(1'u8)
    pcD.emit(opcPushL); pcD.emit(1'u8); pcD.emit(opcPushI); pcD.emit(1'i64)
    pcD.emit(opcDynOp); pcD.emit(dopAdd.ord.uint8)
    pcD.emit(opcPopL); pcD.emit(1'u8)
    pcD.emit(opcPushL); pcD.emit(2'u8); pcD.emit(opcPushI); pcD.emit(1'i64)
    pcD.emit(opcAddI); pcD.emit(opcPopL); pcD.emit(2'u8)
    pcD.emit(opcJumpBack); pcD.emit(uint16(pcD.code.len - lsD - 1))
    pcD.patchHole(exD)
    pcD.emit(opcDiscard); pcD.emit(1'u8)
    pcD.emit(opcPushL); pcD.emit(1'u8)
    pcD.emit(opcReturnVal)
    let pidD = scrD.procs.len
    scrD.procs.add(Proc(name: "dynsum", kind: pkNative, chunk: pcD,
      paramCount: 1, hasResult: true, procId: pidD))
    mainD.emit(opcPushI); mainD.emit(1000'i64)
    mainD.emit(opcCallD)
    mainD.emit(mainD.getString("benchdyn")); mainD.emit(pidD.uint16)
    mainD.emit(opcCallD); mainD.emit(mainD.getString("benchdyn"))
    mainD.emit(sinkIdD.uint16)
    mainD.emit(opcHalt)
    let mD = newVm()
    discard mD.interpret(scrD, mainD)
    doAssert lastD == 1000
    let tD = cpuTime()
    for rep in 1..100:
      discard mD.interpret(scrD, mainD)
    echo "stack       dyn1000 time=", cpuTime() - tD
    when defined(features.vancode.jit):
      let prefsD = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 2)
      let mjD = newVirtualMachine(prefsD)
      mjD.installJit()
      mjD.prewarmScriptOps(scrD)
      discard mjD.interpret(scrD, mainD)
      discard mjD.interpret(scrD, mainD)
      doAssert lastD == 1000
      let tjD = cpuTime()
      for rep in 1..100:
        discard mjD.interpret(scrD, mainD)
      echo "stack-jit   dyn1000 time=", cpuTime() - tjD
  else:
    var mainD = newChunk("benchdyn")
    let scrD = newScript(mainD)
    let mdlD = newModule("benchdyn", some("benchdyn"))
    mdlD.initSystemTypes()
    scrD.initSystemOps(mdlD)
    scrD.addProc(mdlD, "sink", @[paramDef("v", ttyInt)], ttyVoid,
      proc (a: StackView, c: int): Value = lastD = a[0].intVal)
    var sinkIdD = -1
    for i, p in scrD.procs:
      if p.name == "sink": sinkIdD = i
    var pcD = newChunk("benchdyn")
    # n=R0, sum=R1, one=R2, i=R3, cond=R4
    pcD.emit(opcRLoadI); pcD.emit(1'u16); pcD.emit(0'i64)
    pcD.emit(opcRLoadI); pcD.emit(2'u16); pcD.emit(1'i64)
    pcD.emit(opcRLoadI); pcD.emit(3'u16); pcD.emit(0'i64)
    let lsD = pcD.code.len
    pcD.emit(opcRLessI); pcD.emit(4'u16); pcD.emit(3'u16); pcD.emit(0'u16)
    pcD.emit(opcRJumpIfFalse); pcD.emit(4'u16)
    let exD = pcD.emitHole(2)
    pcD.emit(opcRDynOp); pcD.emit(1'u16); pcD.emit(1'u16); pcD.emit(2'u16)
    pcD.emit(dopAdd.ord.uint8)
    pcD.emit(opcRAddI); pcD.emit(3'u16); pcD.emit(3'u16); pcD.emit(2'u16)
    pcD.emit(opcRJumpBack); pcD.emit(uint16(pcD.code.len - lsD - 1))
    pcD.fillHole(exD, uint16(pcD.code.len - exD + 1))
    pcD.emit(opcRReturnVal); pcD.emit(1'u16)
    let pidD = scrD.procs.len
    scrD.procs.add(Proc(name: "dynsum", kind: pkNative, chunk: pcD,
      paramCount: 1, hasResult: true, procId: pidD))
    mainD.emit(opcRLoadI); mainD.emit(0'u16); mainD.emit(1000'i64)
    mainD.emit(opcRCallD); mainD.emit(1'u16); mainD.emit(0'u16)
    mainD.emit(1'u8)
    mainD.emit(mainD.getString("benchdyn")); mainD.emit(pidD.uint16)
    mainD.emit(opcRCallD); mainD.emit(2'u16); mainD.emit(1'u16)
    mainD.emit(1'u8)
    mainD.emit(mainD.getString("benchdyn")); mainD.emit(sinkIdD.uint16)
    mainD.emit(opcRHalt); mainD.emit(2'u16)
    let mD = newVm()
    discard mD.interpret(scrD, mainD)
    doAssert lastD == 1000
    let tD = cpuTime()
    for rep in 1..100:
      discard mD.interpret(scrD, mainD)
    echo "register    dyn1000 time=", cpuTime() - tD
    when defined(features.vancode.jit):
      let prefsD = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 2)
      let mjD = newVirtualMachine(prefsD)
      mjD.installJit()
      mjD.prewarmScriptOps(scrD)
      discard mjD.interpret(scrD, mainD)
      discard mjD.interpret(scrD, mainD)
      doAssert lastD == 1000
      let tjD = cpuTime()
      for rep in 1..100:
        discard mjD.interpret(scrD, mainD)
      echo "register-jit dyn1000 time=", cpuTime() - tjD
