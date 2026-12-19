# Stack-vs-register interpreter micro-benchmark: hand-emitted sum loop
# (1..1000 accumulated 3000 times) in whichever backend this binary was
# compiled with. JIT off in both modes (release build, no jit hooks), so
# the numbers isolate the interpreter loop itself.
#
#   nim c -r -d:release tests/bench_backends.nim
#   nim c -r -d:release -d:features.vancode.registerVm tests/bench_backends.nim
#
# Reference (Apple M-series dev laptop, Dec 2026): stack ~0.70s,
# register ~0.20s for the same binary-level workload.

import std/times
import ../src/vancode/interpreter/[chunk, value, vm]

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
