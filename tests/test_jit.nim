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

  test "diag opNot hot loop stays exact":
    # TEMP DIAGNOSTIC (carne ARM): c=0; i=0;
    # loop { x=-i; if (!x) c+=1000; i++ } while i<=19999; return c == 1000
    var ins: array[16, Instr]
    ins[0].op = opLoadInt32; ins[0].dst = 0; ins[0].imm = 0; ins[0].site = 0
    ins[1].op = opLoadInt32; ins[1].dst = 1; ins[1].imm = 19999; ins[1].site = 1
    ins[2].op = opLoadInt32; ins[2].dst = 2; ins[2].imm = 0; ins[2].site = 2
    ins[3].op = opLoadInt32; ins[3].dst = 3; ins[3].imm = 1; ins[3].site = 3
    ins[4].op = opLoadInt32; ins[4].dst = 6; ins[4].imm = 1000; ins[4].site = 4
    ins[5].op = opLoopHint; ins[5].imm = 1; ins[5].site = 5
    ins[6].op = opNegNumber; ins[6].dst = 4; ins[6].a = 0; ins[6].site = 6
    ins[7].op = opNot; ins[7].dst = 5; ins[7].a = 4; ins[7].site = 7
    ins[8].op = opJumpIfFalse; ins[8].a = 5; ins[8].imm = 11; ins[8].site = 8
    ins[9].op = opAddNumber; ins[9].dst = 2; ins[9].a = 2; ins[9].b = 6; ins[9].site = 9
    ins[10].op = opJump; ins[10].imm = 11; ins[10].site = 10
    ins[11].op = opAddNumber; ins[11].dst = 0; ins[11].a = 0; ins[11].b = 3; ins[11].site = 11
    ins[12].op = opLe; ins[12].dst = 7; ins[12].a = 0; ins[12].b = 1; ins[12].site = 12
    ins[13].op = opJumpIfFalse; ins[13].a = 7; ins[13].imm = 15; ins[13].site = 13
    ins[14].op = opJump; ins[14].imm = 5; ins[14].site = 14
    ins[15].op = opReturn; ins[15].a = 2; ins[15].site = 15
    let fn = CompiledFunction(id: 103, paramCount: 0, frameSize: 8,
      instrs: @ins, constants: @[])
    let module = CompiledModule(functions: @[fn], topId: 103,
      topFrameSize: 8, keys: @[])
    let session = runCompiledModule(module)
    check session != nil
    check session.status == runReturn
    check isNumber(session.result)
    check asNumber(session.result) == 1000.0
    closeLoadedModule(session)

  test "diag opNot on int directly in hot loop":
    # TEMP DIAGNOSTIC: c=0; i=0; loop { if (!i) c+=1000; i++ } while i<=19999
    var ins: array[15, Instr]
    ins[0].op = opLoadInt32; ins[0].dst = 0; ins[0].imm = 0; ins[0].site = 0
    ins[1].op = opLoadInt32; ins[1].dst = 1; ins[1].imm = 19999; ins[1].site = 1
    ins[2].op = opLoadInt32; ins[2].dst = 2; ins[2].imm = 0; ins[2].site = 2
    ins[3].op = opLoadInt32; ins[3].dst = 3; ins[3].imm = 1; ins[3].site = 3
    ins[4].op = opLoadInt32; ins[4].dst = 6; ins[4].imm = 1000; ins[4].site = 4
    ins[5].op = opLoopHint; ins[5].imm = 1; ins[5].site = 5
    ins[6].op = opNot; ins[6].dst = 5; ins[6].a = 0; ins[6].site = 6
    ins[7].op = opJumpIfFalse; ins[7].a = 5; ins[7].imm = 10; ins[7].site = 7
    ins[8].op = opAddNumber; ins[8].dst = 2; ins[8].a = 2; ins[8].b = 6; ins[8].site = 8
    ins[9].op = opJump; ins[9].imm = 10; ins[9].site = 9
    ins[10].op = opAddNumber; ins[10].dst = 0; ins[10].a = 0; ins[10].b = 3; ins[10].site = 10
    ins[11].op = opLe; ins[11].dst = 7; ins[11].a = 0; ins[11].b = 1; ins[11].site = 11
    ins[12].op = opJumpIfFalse; ins[12].a = 7; ins[12].imm = 14; ins[12].site = 12
    ins[13].op = opJump; ins[13].imm = 5; ins[13].site = 13
    ins[14].op = opReturn; ins[14].a = 2; ins[14].site = 14
    let fn = CompiledFunction(id: 104, paramCount: 0, frameSize: 8,
      instrs: @ins, constants: @[])
    let module = CompiledModule(functions: @[fn], topId: 104,
      topFrameSize: 8, keys: @[])
    let session = runCompiledModule(module)
    check session != nil
    check session.status == runReturn
    check asNumber(session.result) == 1000.0
    closeLoadedModule(session)

  test "diag neg compare-zero instead of opNot in hot loop":
    # TEMP DIAGNOSTIC: c=0; i=0; loop { x=-i; if (x==0) c+=1000; i++ }
    var ins: array[17, Instr]
    ins[0].op = opLoadInt32; ins[0].dst = 0; ins[0].imm = 0; ins[0].site = 0
    ins[1].op = opLoadInt32; ins[1].dst = 1; ins[1].imm = 19999; ins[1].site = 1
    ins[2].op = opLoadInt32; ins[2].dst = 2; ins[2].imm = 0; ins[2].site = 2
    ins[3].op = opLoadInt32; ins[3].dst = 3; ins[3].imm = 1; ins[3].site = 3
    ins[4].op = opLoadInt32; ins[4].dst = 4; ins[4].imm = 0; ins[4].site = 4
    ins[5].op = opLoadInt32; ins[5].dst = 6; ins[5].imm = 1000; ins[5].site = 5
    ins[6].op = opLoopHint; ins[6].imm = 1; ins[6].site = 6
    ins[7].op = opNegNumber; ins[7].dst = 5; ins[7].a = 0; ins[7].site = 7
    ins[8].op = opEq; ins[8].dst = 7; ins[8].a = 5; ins[8].b = 4; ins[8].site = 8
    ins[9].op = opJumpIfFalse; ins[9].a = 7; ins[9].imm = 12; ins[9].site = 9
    ins[10].op = opAddNumber; ins[10].dst = 2; ins[10].a = 2; ins[10].b = 6; ins[10].site = 10
    ins[11].op = opJump; ins[11].imm = 12; ins[11].site = 11
    ins[12].op = opAddNumber; ins[12].dst = 0; ins[12].a = 0; ins[12].b = 3; ins[12].site = 12
    ins[13].op = opLe; ins[13].dst = 7; ins[13].a = 0; ins[13].b = 1; ins[13].site = 13
    ins[14].op = opJumpIfFalse; ins[14].a = 7; ins[14].imm = 16; ins[14].site = 14
    ins[15].op = opJump; ins[15].imm = 6; ins[15].site = 15
    ins[16].op = opReturn; ins[16].a = 2; ins[16].site = 16
    let fn = CompiledFunction(id: 105, paramCount: 0, frameSize: 8,
      instrs: @ins, constants: @[])
    let module = CompiledModule(functions: @[fn], topId: 105,
      topFrameSize: 8, keys: @[])
    let session = runCompiledModule(module)
    check session != nil
    check session.status == runReturn
    check asNumber(session.result) == 1000.0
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
