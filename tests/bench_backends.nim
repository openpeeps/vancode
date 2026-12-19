# Stack-vs-register micro-benchmark: hand-emitted sum loop
# (1..1000 accumulated 3000 times) in whichever backend this binary was
# compiled with. The first section isolates the interpreter loop
# itself (no JIT hooks installed). When built with `-d:vancodeJitNim`
# a second section times the same loop as a proc compiled by the JIT
# (hot-threshold trigger, then native dispatch per call).
#
#   clue build tests/bench_backends.nim -d:release
#   clue build tests/bench_backends.nim -d:release -d:vancodeJitNim
#   clue build tests/bench_backends.nim -d:release -d:features.vancode.registerVm
#   clue build tests/bench_backends.nim -d:release -d:vancodeJitNim -d:features.vancode.registerVm
#
# Reference (Apple M-series dev laptop, Dec 2026), interpreted:
# stack ~0.70s, register ~0.20s for the same binary-level workload.

import std/times
import ../src/vancode/interpreter/[chunk, value, vm]
when defined(vancodeJitNim):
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

when defined(vancodeJitNim):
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
