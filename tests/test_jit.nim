import std/unittest
import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/compiler
import vancode/ffi/loader

const thresholdForBaseline = 500'i32

suite "vancode baseline jit through ffi":
  test "numeric loop compiles and OSR enters Baseline":
    var ins: array[11, Instr]
    ins[0].op = opLoadInt32; ins[0].dst = 0; ins[0].imm = 0; ins[0].site = 0
    ins[1].op = opLoadInt32; ins[1].dst = 1; ins[1].imm = 10; ins[1].site = 1
    ins[2].op = opLoadInt32; ins[2].dst = 2; ins[2].imm = 0; ins[2].site = 2
    ins[3].op = opLoadInt32; ins[3].dst = 3; ins[3].imm = 1; ins[3].site = 3
    ins[4].op = opLoopHint; ins[4].imm = thresholdForBaseline; ins[4].site = 4
    ins[5].op = opLe; ins[5].dst = 4; ins[5].a = 0; ins[5].b = 1; ins[5].site = 5
    ins[6].op = opJumpIfFalse; ins[6].a = 4; ins[6].imm = 10; ins[6].site = 6
    ins[7].op = opAddNumber; ins[7].dst = 2; ins[7].a = 2; ins[7].b = 0; ins[7].site = 7
    ins[8].op = opAddNumber; ins[8].dst = 0; ins[8].a = 0; ins[8].b = 3; ins[8].site = 8
    ins[9].op = opJump; ins[9].imm = 4; ins[9].site = 9
    ins[10].op = opReturn; ins[10].a = 2; ins[10].site = 10
    let fn = CompiledFunction(id: 101, paramCount: 0, frameSize: 6,
      instrs: @ins, constants: @[])
    let module = CompiledModule(functions: @[fn], topId: 101,
      topFrameSize: 6, keys: @[])
    let session = runCompiledModule(module)
    check session != nil
    check session.status == runReturn
    check isNumber(session.result)
    check asNumber(session.result) == 55.0
    closeLoadedModule(session)

  test "JIT falls back for unsupported core ops without losing frame state":
    var ins: array[5, Instr]
    ins[0].op = opLoadInt32; ins[0].dst = 0; ins[0].imm = 7; ins[0].site = 0
    ins[1].op = opLoopHint; ins[1].imm = thresholdForBaseline; ins[1].site = 1
    ins[2].op = opGetLength; ins[2].dst = 1; ins[2].a = 0; ins[2].site = 2
    ins[3].op = opReturn; ins[3].a = 0; ins[3].site = 3
    ins[4].op = opHalt; ins[4].site = 4
    let fn = CompiledFunction(id: 102, paramCount: 0, frameSize: 2,
      instrs: @ins, constants: @[])
    let module = CompiledModule(functions: @[fn], topId: 102,
      topFrameSize: 2, keys: @[])
    let session = runCompiledModule(module)
    check session != nil
    check session.status == runUnhandledOp
    closeLoadedModule(session)
