# Custom-opcode extension test (Voodoo): one host-defined opcode
# `opcSum3` (dst := a + b + c in register mode; pop3/push-sum in
# stack mode) declared with `extendEnum Opcode` and wired through
# the same `vmParseChunkCase` / `vmInterpretCase` anchors in both
# backends. The injected bodies are backend-specific (register
# packing vs operand stack), exactly like a real host extension.
#
# Also proves the JIT anchors in register mode: a
# `jitAllow` branch admits the opcode and a
# `jitEmit` branch emits it, so a proc using it JITs.

import unittest
import std/[options, tables, strutils]
import pkg/voodoo/extensibles

block extendVancode:
  extendEnum Opcode:
    opcSum3 = "sum3"

  extendCaseStmt "vmParseChunkCase":
    case oc
    of opcSum3:
      when defined(features.vancode.registerVm):
        let d = readArg[uint16](pc).int
        let a = readArg[uint16](pc).int
        let b = readArg[uint16](pc).int
        let c = readArg[uint16](pc).int
        touch(d)
        touch(a)
        touch(b)
        touch(c)
        addOp(oc, pack3(d, a, b), c.int64)
      else:
        addOp(oc)

  extendCaseStmt "vmInterpretCase":
    case oc
    of opcSum3:
      when defined(features.vancode.registerVm):
        regs[frameBase + co.regDst(pcIdx)] = initValue(
          regs[frameBase + co.regA(pcIdx)].intVal +
          regs[frameBase + co.regB(pcIdx)].intVal +
          regs[frameBase + co.arg2[pcIdx].int].intVal)
      else:
        let c3 = stack.pop()
        let b3 = stack.pop()
        let a3 = stack.pop()
        stack.push(initValue(a3.intVal + b3.intVal + c3.intVal))

when defined(features.vancode.registerVm) and defined(features.vancode.jit):
  extendCaseStmt "jitAllow":
    case oc
    of opcSum3:
      result = true

  extendCaseStmt "jitEmit":
    case oc
    of opcSum3:
      flushCache()
      nregBinInt(jit.a, 0'i32, cached.regDst(pc) + emitOffset,
        cached.regA(pc) + emitOffset, cached.regB(pc) + emitOffset)
      nregBinInt(jit.a, 0'i32, cached.regDst(pc) + emitOffset,
        cached.regDst(pc) + emitOffset, cached.arg2[pc].int + emitOffset)

  extendCaseStmt "jitTrace":
    case oc
    of opcSum3:
      flushCache()
      nregBinInt(jit.a, 0'i32, cached.regDst(pc) + emitOffset,
        cached.regA(pc) + emitOffset, cached.regB(pc) + emitOffset)
      nregBinInt(jit.a, 0'i32, cached.regDst(pc) + emitOffset,
        cached.regDst(pc) + emitOffset, cached.arg2[pc].int + emitOffset)

import ../src/vancode/interpreter/[chunk, value, vm, sym]
import ../src/vancode/interpreter/stdlib/[syslib, utils]
when defined(features.vancode.registerVm):
  import ../src/vancode/interpreter/jit/jit

suite "custom opcode via voodoo anchors":
  test "interpreted custom opcode executes in this backend":
    when defined(features.vancode.registerVm):
      var main = newChunk("cust")
      let scr = newScript(main)
      main.emit(opcRLoadI); main.emit(0'u16); main.emit(1'i64)
      main.emit(opcRLoadI); main.emit(1'u16); main.emit(2'i64)
      main.emit(opcRLoadI); main.emit(2'u16); main.emit(3'i64)
      main.emit(opcSum3)
      main.emit(3'u16); main.emit(0'u16); main.emit(1'u16); main.emit(2'u16)
      main.emit(opcRHalt); main.emit(3'u16)
      scr.procs.add(Proc(name: "f", kind: pkNative, chunk: main,
        paramCount: 0, hasResult: true, procId: 0))
      check newVm().interpret(scr, main).intVal == 6
    else:
      var main = newChunk("cust")
      let scr = newScript(main)
      main.emit(opcPushI); main.emit(1'i64)
      main.emit(opcPushI); main.emit(2'i64)
      main.emit(opcPushI); main.emit(3'i64)
      main.emit(opcSum3)
      main.emit(opcHalt)
      scr.procs.add(Proc(name: "f", kind: pkNative, chunk: main,
        paramCount: 0, hasResult: true, procId: 0))
      check newVm().interpret(scr, main).intVal == 6

  test "custom opcode proc JIT-compiles in register mode":
    when defined(features.vancode.registerVm) and defined(features.vancode.jit):
      var main = newChunk("custjit")
      let scr = newScript(main)
      var pc = newChunk("custjit")
      pc.emit(opcSum3)
      pc.emit(3'u16); pc.emit(0'u16); pc.emit(1'u16); pc.emit(2'u16)
      pc.emit(opcRReturnVal); pc.emit(3'u16)
      let p = Proc(name: "sum3p", kind: pkNative, chunk: pc,
        paramCount: 3, hasResult: true, procId: 0)
      scr.procs.add(p)
      main.emit(opcRLoadI); main.emit(0'u16); main.emit(10'i64)
      main.emit(opcRLoadI); main.emit(1'u16); main.emit(20'i64)
      main.emit(opcRLoadI); main.emit(2'u16); main.emit(12'i64)
      main.emit(opcRCallD); main.emit(3'u16); main.emit(0'u16)
      main.emit(3'u8)
      main.emit(main.getString("custjit")); main.emit(0'u16)
      main.emit(opcRHalt); main.emit(3'u16)
      let prefs = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 2)
      let machine = newVirtualMachine(prefs)
      machine.installJit()
      check machine.interpret(scr, main).intVal == 42
      check machine.interpret(scr, main).intVal == 42
      check p.jitForeign != nil
    else:
      skip()

  test "custom opcode in hot loop fragments via trace anchor":
    when defined(features.vancode.registerVm) and defined(features.vancode.jit):
      # Main-chunk loop: sum += Sum3(1, 2, 3) x100 = 600. The loop
      # fragment compiles through jitTrace (the derived
      # trace emitter), proving host branches fire in fragments.
      var cap = -1'i64
      var main = newChunk("custfrag")
      let scr = newScript(main)
      let mdl = newModule("custfrag", some("custfrag"))
      mdl.initSystemTypes()
      scr.initSystemOps(mdl)
      scr.addProc(mdl, "capI",
        @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = cap = a[0].intVal)
      var capIId = -1
      for i, p in scr.procs:
        if p.name.toLowerAscii == "capi": capIId = i
      check capIId >= 0
      # R0=sum, R1=i, R2=100, R3=tmp, R4=cond, R10..R12 = 1/2/3.
      main.emit(opcRLoadI); main.emit(10'u16); main.emit(1'i64)
      main.emit(opcRLoadI); main.emit(11'u16); main.emit(2'i64)
      main.emit(opcRLoadI); main.emit(12'u16); main.emit(3'i64)
      main.emit(opcRLoadI); main.emit(0'u16); main.emit(0'i64)
      main.emit(opcRLoadI); main.emit(1'u16); main.emit(0'i64)
      main.emit(opcRLoadI); main.emit(2'u16); main.emit(100'i64)
      let loopTop = main.code.len
      main.emit(opcRLessI); main.emit(4'u16); main.emit(1'u16)
      main.emit(2'u16)
      main.emit(opcRJumpIfFalse); main.emit(4'u16)
      let exitHole = main.emitHole(2)
      main.emit(opcSum3); main.emit(3'u16); main.emit(10'u16)
      main.emit(11'u16); main.emit(12'u16)
      main.emit(opcRAddI); main.emit(0'u16); main.emit(0'u16)
      main.emit(3'u16)
      main.emit(opcRInc); main.emit(1'u16)
      main.emit(opcRJumpBack)
      main.emit(uint16(main.code.len - loopTop - 1))
      main.fillHole(exitHole, uint16(main.code.len - exitHole + 1))
      main.emit(opcRMove); main.emit(1'u16); main.emit(0'u16)
      main.emit(opcRCallD); main.emit(2'u16); main.emit(1'u16)
      main.emit(1'u8)
      main.emit(main.getString("custfrag"))
      main.emit(capIId.uint16)
      main.emit(opcRHalt); main.emit(1'u16)
      let prefs = VMPreferences(enableHotCodeDetection: true,
        hotProcThreshold: 100000, hotLoopThreshold: 50)
      let machine = newVirtualMachine(prefs)
      machine.installJit()
      discard machine.interpret(scr, main)
      check cap == 600
      var ranNative = false
      for frag in cast[RegisterVm](machine).loopFragments.values:
        if frag.fn != nil and not frag.failed:
          ranNative = true
      check ranNative
    else:
      skip()
