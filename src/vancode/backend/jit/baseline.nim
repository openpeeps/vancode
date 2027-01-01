## Non-speculative Baseline JIT compiler over vancode `UnlinkedCode`.
##
## One shared template compiler emits native code for x64 and ARM64 through
## dynasm. Common operations have inline fast paths; failures and uncommon
## operations branch to C-ABI runtime helpers. Unsupported core opcodes fall
## back to the interpreter on the canonical frame at the exact pc.

import dynasm
import ../../abi/value, ../../abi/types, ../heap, ../code, ../vm
import ./layout, ./helpers, ./entry
import ./opt/deopt
import ./opt/tier

const
  trueBitsU = uint64(trueBits)
  falseBitsU = uint64(falseBits)
  undefinedBitsU = uint64(undefinedBits)
  numberTagU = uint64(numberTag)
  notCellMaskU = uint64(notCellMask)
  doubleOffsetU = uint64(doubleEncodeOffset)
  pureNanEncodedU = uint64(pureNaNBits) + uint64(doubleEncodeOffset)
  int64MinU = 0x8000000000000000'u64

proc pcLabel(pc: int): LabelName {.inline.} =
  makeLabelName("pc", pc)

proc initJitAssembler(): Assembler =
  when defined(amd64):
    result = newAssembler(akX64)
  elif defined(arm64):
    result = newAssembler(akAarch64)
  else:
    result = default(Assembler)

when defined(arm64):
  proc armLoadImm64X9(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x9, p0
      movk x9, p1, lsl, 16
      movk x9, p2, lsl, 32
      movk x9, p3, lsl, 48

  proc armLoadImm64X10(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x10, p0
      movk x10, p1, lsl, 16
      movk x10, p2, lsl, 32
      movk x10, p3, lsl, 48

  proc armLoadImm64X11(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x11, p0
      movk x11, p1, lsl, 16
      movk x11, p2, lsl, 32
      movk x11, p3, lsl, 48

  proc armLoadImm64X12(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x12, p0
      movk x12, p1, lsl, 16
      movk x12, p2, lsl, 32
      movk x12, p3, lsl, 48

  proc armLoadImm64X16(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48

proc emitPrologue(a: var Assembler) =
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        push rbp
        mov rbp, rsp
        push rbx
        push r12
        push r13
        push r14
        push r15
        sub rsp, 40
        mov r15, rcx
    else:
      dynasm a:
        arch x64
        push rbp
        mov rbp, rsp
        push rbx
        push r12
        push r13
        push r14
        push r15
        sub rsp, 8
        mov r15, rdi
    dynasm a:
      arch x64
      mov r13, [r15 + offEntryExec]
      mov r12, [r15 + offEntryCb]
      mov r14, [r15 + offEntryFrame]
      mov rbx, [r14 + offFrameSlots]
      mov eax, [r15 + offEntryPc]
      test eax, eax
      jnz fwd("stkOsr")
      mov r11, [r13 + offExecRt]
      mov r11, [r11 + offRtStackLimit]
      cmp rsp, r11
      jae fwd("stkOk")
    let guardAddr = cast[int64](cast[pointer](jitStackDeclineEntry))
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, r15
        movabs rax, guardAddr
        call rax
    else:
      dynasm a:
        arch x64
        mov rdi, r15
        movabs rax, guardAddr
        call rax
    dynasm a:
      arch x64
      jmp fwd("jitEpi")
    a.localLabel("stkOk")
    dynasm a:
      arch x64
      jmp fwd("pc0")
    a.localLabel("stkOsr")
    dynasm a:
      arch x64
      mov rcx, [r12 + offCodeJitCode]
      mov rcx, [rcx + offJitCodePcTable]
      mov rax, [rcx + rax*8]
      jmp rax
  elif defined(arm64):
    let guardAddr = cast[uint64](cast[pointer](jitStackDeclineEntry))
    let gp0 = int(guardAddr and 0xFFFF'u64)
    let gp1 = int((guardAddr shr 16) and 0xFFFF'u64)
    let gp2 = int((guardAddr shr 32) and 0xFFFF'u64)
    let gp3 = int((guardAddr shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      stp x29, x30, [sp, -64], pre
      mov x29, sp
      stp x19, x20, [sp, 16]
      stp x21, x22, [sp, 32]
      str x23, [sp, 48]
      mov x23, x0
      ldr x21, [x23, offEntryExec]
      ldr x20, [x23, offEntryCb]
      ldr x22, [x23, offEntryFrame]
      ldr x19, [x22, offFrameSlots]
      ldr w9, [x23, offEntryPc]
      cbnz w9, fwd("stkOsr")
      ldr x9, [x21, offExecRt]
      ldr x9, [x9, offRtStackLimit]
      mov x10, sp
      cmp x10, x9
      b.cs fwd("stkOk")
      mov x0, x23
      movz x16, gp0
      movk x16, gp1, lsl, 16
      movk x16, gp2, lsl, 32
      movk x16, gp3, lsl, 48
      blr x16
      b fwd("jitEpi")
    a.localLabel("stkOk")
    dynasm a:
      arch aarch64
      b fwd("pc0")
    a.localLabel("stkOsr")
    dynasm a:
      arch aarch64
      ldr x10, [x20, offCodeJitCode]
      ldr x10, [x10, offJitCodePcTable]
      ldr x10, [x10, x9, lsl, 3]
      br x10

proc emitEpilogue(a: var Assembler) =
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        add rsp, 40
        pop r15
        pop r14
        pop r13
        pop r12
        pop rbx
        pop rbp
        ret
    else:
      dynasm a:
        arch x64
        add rsp, 8
        pop r15
        pop r14
        pop r13
        pop r12
        pop rbx
        pop rbp
        ret
  elif defined(arm64):
    dynasm a:
      arch aarch64
      ldr x23, [sp, 48]
      ldp x21, x22, [sp, 32]
      ldp x19, x20, [sp, 16]
      ldp x29, x30, [sp], 64
      ret()

proc emitJmpToPc(a: var Assembler, target, curPc: int) =
  let lbl = pcLabel(target)
  when defined(amd64):
    if target > curPc:
      dynasm a:
        arch x64
        jmp fwd(lbl)
    else:
      dynasm a:
        arch x64
        jmp bwd(lbl)
  elif defined(arm64):
    if target > curPc:
      dynasm a:
        arch aarch64
        b fwd(lbl)
    else:
      dynasm a:
        arch aarch64
        b bwd(lbl)

type BranchKind = enum
  bkZero, bkNonZero

proc emitBranchToPc(a: var Assembler, kind: BranchKind, target, curPc: int) =
  let lbl = pcLabel(target)
  when defined(amd64):
    dynasm a:
      arch x64
      test eax, eax
    if kind == bkZero:
      if target > curPc:
        dynasm a:
          arch x64
          jz fwd(lbl)
      else:
        dynasm a:
          arch x64
          jz bwd(lbl)
    else:
      if target > curPc:
        dynasm a:
          arch x64
          jnz fwd(lbl)
      else:
        dynasm a:
          arch x64
          jnz bwd(lbl)
  elif defined(arm64):
    if kind == bkZero:
      if target > curPc:
        dynasm a:
          arch aarch64
          cbz w0, fwd(lbl)
      else:
        dynasm a:
          arch aarch64
          cbz w0, bwd(lbl)
    else:
      if target > curPc:
        dynasm a:
          arch aarch64
          cbnz w0, fwd(lbl)
      else:
        dynasm a:
          arch aarch64
          cbnz w0, bwd(lbl)

proc emitJmpEpilogue(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      jmp fwd("jitEpi")
  elif defined(arm64):
    dynasm a:
      arch aarch64
      b fwd("jitEpi")

proc emitCall4(a: var Assembler, fn: pointer, pc: int32) =
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, r13
        mov rdx, r12
        mov r8, r14
        mov r9d, pc
        movabs rax, fnAddr
        call rax
    else:
      dynasm a:
        arch x64
        mov rdi, r13
        mov rsi, r12
        mov rdx, r14
        mov ecx, pc
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    let pcU = uint32(pc)
    let pcLo = int(pcU and 0xFFFF'u32)
    let pcHi = int((pcU shr 16) and 0xFFFF'u32)
    let u = cast[uint64](fnAddr)
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      mov x0, x21
      mov x1, x20
      mov x2, x22
      movz x3, pcLo
      movk x3, pcHi, lsl, 16
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48
      blr x16

proc emitCall5(a: var Assembler, fn: pointer, pc: int32) =
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, r13
        mov rdx, r12
        mov r8, r14
        mov r9d, pc
        mov [rsp + 32], r15
        movabs rax, fnAddr
        call rax
    else:
      dynasm a:
        arch x64
        mov rdi, r13
        mov rsi, r12
        mov rdx, r14
        mov ecx, pc
        mov r8, r15
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    let pcU = uint32(pc)
    let pcLo = int(pcU and 0xFFFF'u32)
    let pcHi = int((pcU shr 16) and 0xFFFF'u32)
    let u = cast[uint64](fnAddr)
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      mov x0, x21
      mov x1, x20
      mov x2, x22
      movz x3, pcLo
      movk x3, pcHi, lsl, 16
      mov x4, x23
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48
      blr x16

proc emitTruthyResult(a: var Assembler, slot: int32, pc: int) =
  ## Put 1 or 0 for slot truthiness in eax/w0.
  let disp = int(slot) * 8
  let trueLbl = makeLabelName("trT", pc)
  let falseLbl = makeLabelName("trF", pc)
  let doneLbl = makeLabelName("trD", pc)
  let fnAddr = cast[int64](cast[pointer](jitTruthyHelper))
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + disp]
      cmp rax, trueBitsU
      je fwd(trueLbl)
      cmp rax, falseBitsU
      je fwd(falseLbl)
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, rax
        movabs rax, fnAddr
        call rax
    else:
      dynasm a:
        arch x64
        mov rdi, rax
        movabs rax, fnAddr
        call rax
    dynasm a:
      arch x64
      jmp fwd(doneLbl)
    a.localLabel(trueLbl)
    dynasm a:
      arch x64
      mov eax, 1
      jmp fwd(doneLbl)
    a.localLabel(falseLbl)
    dynasm a:
      arch x64
      `xor` eax, eax
    a.localLabel(doneLbl)
  elif defined(arm64):
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]
      cmp x9, 7
      b.eq fwd(trueLbl)
      cmp x9, 6
      b.eq fwd(falseLbl)
      mov x0, x9
    armLoadImm64X16(a, cast[uint64](fnAddr))
    dynasm a:
      arch aarch64
      blr x16
      b fwd(doneLbl)
    a.localLabel(trueLbl)
    dynasm a:
      arch aarch64
      mov w0, 1
      b fwd(doneLbl)
    a.localLabel(falseLbl)
    dynasm a:
      arch aarch64
      mov w0, 0
    a.localLabel(doneLbl)

proc emitFallback(a: var Assembler, pc: int32) =
  emitCall5(a, cast[pointer](jitFallbackHelper), pc)
  emitJmpEpilogue(a)

proc emitExtensionSlow(a: var Assembler, pc: int32) =
  ## Try the generic+language extension hook, then fall back to the
  ## interpreter at the same pc when the extension did not handle the op.
  let contLbl = makeLabelName("extC", int(pc))
  emitCall5(a, cast[pointer](jitExtensionSlowHelper), pc)
  when defined(amd64):
    dynasm a:
      arch x64
      cmp eax, runUncaughtThrow
      je fwd("jitEpi")
      test eax, eax
      jnz fwd(contLbl)
  elif defined(arm64):
    dynasm a:
      arch aarch64
      cmp w0, runUncaughtThrow
      b.eq fwd("jitEpi")
      cbnz w0, fwd(contLbl)
  emitFallback(a, pc)
  a.localLabel(contLbl)

proc emitSetIndexSlow(a: var Assembler, pc: int32) =
  ## Set-index slow path (see emitExtensionSlow for the status
  ## convention); the helper fast-paths own data-slot writes.
  let contLbl = makeLabelName("siC", int(pc))
  emitCall5(a, cast[pointer](jitSetIndexSlowHelper), pc)
  when defined(amd64):
    dynasm a:
      arch x64
      cmp eax, runUncaughtThrow
      je fwd("jitEpi")
      test eax, eax
      jnz fwd(contLbl)
  elif defined(arm64):
    dynasm a:
      arch aarch64
      cmp w0, runUncaughtThrow
      b.eq fwd("jitEpi")
      cbnz w0, fwd(contLbl)
  emitFallback(a, pc)
  a.localLabel(contLbl)

proc emitGetIndexSlow(a: var Assembler, pc: int32) =
  let contLbl = makeLabelName("giC", int(pc))
  emitCall4(a, cast[pointer](jitGetIndexSlowHelper), pc)
  when defined(amd64):
    dynasm a:
      arch x64
      test eax, eax
      jz fwd(contLbl)
  elif defined(arm64):
    dynasm a:
      arch aarch64
      cbz w0, fwd(contLbl)
  emitFallback(a, pc)
  a.localLabel(contLbl)

proc emitArithSlow(a: var Assembler, pc: int32) =
  emitCall4(a, cast[pointer](jitArithSlowHelper), pc)
  when defined(amd64):
    dynasm a:
      arch x64
      test eax, eax
      jnz fwd("jitEpi")
  elif defined(arm64):
    dynasm a:
      arch aarch64
      cbnz w0, fwd("jitEpi")

proc emitCmpSlow(a: var Assembler, pc: int32) =
  emitCall4(a, cast[pointer](jitCmpSlowHelper), pc)
  when defined(amd64):
    dynasm a:
      arch x64
      test eax, eax
      jnz fwd("jitEpi")
  elif defined(arm64):
    dynasm a:
      arch aarch64
      cbnz w0, fwd("jitEpi")

proc emitNamedOpCall(a: var Assembler, fn: pointer, pc: int32) =
  ## Direct helper call for named construction ops (status
  ## checked exactly like emitCallOp).
  emitCall5(a, fn, pc)
  when defined(amd64):
    dynasm a:
      arch x64
      test eax, eax
      jnz fwd("jitEpi")
  elif defined(arm64):
    dynasm a:
      arch aarch64
      cbnz w0, fwd("jitEpi")

proc emitCallOp(a: var Assembler, pc: int32) =
  emitCall5(a, cast[pointer](jitCallOpHelper), pc)
  when defined(amd64):
    dynasm a:
      arch x64
      test eax, eax
      jnz fwd("jitEpi")
  elif defined(arm64):
    dynasm a:
      arch aarch64
      cbnz w0, fwd("jitEpi")

proc emitCallHostOp(a: var Assembler, pc: int32) =
  emitCall5(a, cast[pointer](jitCallHostOpHelper), pc)
  when defined(amd64):
    dynasm a:
      arch x64
      test eax, eax
      jnz fwd("jitEpi")
  elif defined(arm64):
    dynasm a:
      arch aarch64
      cbnz w0, fwd("jitEpi")

proc emitCallHostFast(a: var Assembler, instr: Instr, pc: int) =
  ## Inline host-call IC: call the cached fast host entry directly when the
  ## callee matches. Misses and fallback go through the runtime helper.
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("hSlow", pc)
  let doneLbl = makeLabelName("hDone", pc)
  let dCallee = int(instr.a) * 8
  let dDst = int(instr.dst) * 8
  let argc = int32(instr.imm)
  let hasArgs = argc > 0
  let dArgs = int(instr.b) * 8
  let siteOff = int32(int(instr.site) * siteFeedbackSize)
  when defined(amd64):
    dynasm a:
      arch x64
      mov r8, [r12 + offCodeFeedback]
      mov r9d, siteOff
      add r8, r9
      mov rax, [rbx + dCallee]
      cmp rax, [r8 + offSiteFeedbackHostIcCallee]
      jne fwd(slowLbl)
      mov r10, [r8 + offSiteFeedbackHostIcFn]
      test r10, r10
      jz fwd(slowLbl)
      mov r11, [r8 + offSiteFeedbackHostIcCtx]
      mov rax, r10
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, r11
        mov rdx, [r13 + offExecRt]
    else:
      dynasm a:
        arch x64
        mov rdi, r11
        mov rsi, [r13 + offExecRt]
    if hasArgs:
      when defined(windows):
        dynasm a:
          arch x64
          lea r8, [rbx + dArgs]
      else:
        dynasm a:
          arch x64
          lea rdx, [rbx + dArgs]
    else:
      when defined(windows):
        dynasm a:
          arch x64
          `xor` r8d, r8d
      else:
        dynasm a:
          arch x64
          `xor` edx, edx
    when defined(windows):
      dynasm a:
        arch x64
        mov r9d, argc
        lea rax, [rbx + dDst]
        mov [rsp + 32], rax
        mov rax, r10
        call rax
    else:
      dynasm a:
        arch x64
        mov ecx, argc
        lea r8, [rbx + dDst]
        call rax
    dynasm a:
      arch x64
      test eax, eax
      jz fwd(slowLbl)
      cmp eax, 2 # hostCallThrow: route through the throw epilogue
      jne fwd(doneLbl)
      mov rax, [rbx + dDst]
      mov rcx, [r15 + offEntryOut]
      mov [rcx], rax
      mov eax, runUncaughtThrow
      jmp fwd("jitEpi")
    a.localLabel(slowLbl)
    emitCallHostOp(a, pc32)
    a.localLabel(doneLbl)
  elif defined(arm64):
    let daU = uint64(dArgs)
    let daLo = int(daU and 0xFFFF'u64)
    let daHi = int((daU shr 16) and 0xFFFF'u64)
    let ddU = uint64(dDst)
    let ddLo = int(ddU and 0xFFFF'u64)
    let ddHi = int((ddU shr 16) and 0xFFFF'u64)
    armLoadImm64X11(a, uint64(siteOff))
    dynasm a:
      arch aarch64
      ldr x10, [x20, offCodeFeedback]
      add x10, x10, x11
      ldr x11, [x19, dCallee]
      ldr x12, [x10, offSiteFeedbackHostIcCallee]
      cmp x11, x12
      b.ne fwd(slowLbl)
      ldr x16, [x10, offSiteFeedbackHostIcFn]
      cbz x16, fwd(slowLbl)
      ldr x0, [x10, offSiteFeedbackHostIcCtx]
      ldr x1, [x21, offExecRt]
    if hasArgs:
      dynasm a:
        arch aarch64
        movz x12, daLo
        movk x12, daHi, lsl, 16
        add x2, x19, x12
    else:
      dynasm a:
        arch aarch64
        mov x2, 0
    dynasm a:
      arch aarch64
      mov w3, argc
      movz x12, ddLo
      movk x12, ddHi, lsl, 16
      add x4, x19, x12
      blr x16
      cbz w0, fwd(slowLbl)
      cmp w0, 2 # hostCallThrow: route through the throw epilogue
      b.ne fwd(doneLbl)
      ldr x9, [x19, dDst]
      ldr x10, [x23, offEntryOut]
      str x9, [x10]
      mov w0, runUncaughtThrow
      b fwd("jitEpi")
    a.localLabel(slowLbl)
    emitCallHostOp(a, pc32)
    a.localLabel(doneLbl)

proc emitLoadNumberX64(a: var Assembler, slot: int32, xmm: int,
    slowLbl, intLbl, doneLbl: LabelName) =
  let disp = int(slot) * 8
  when defined(amd64):
    if xmm == 0:
      dynasm a:
        arch x64
        mov rax, [rbx + disp]
        mov rcx, rax
        `shr` rcx, 49
        test ecx, ecx
        jz fwd(slowLbl)
        cmp ecx, 0x7fff
        je fwd(intLbl)
        movabs rcx, doubleOffsetU
        sub rax, rcx
        movq xmm0, rax
        jmp fwd(doneLbl)
      a.localLabel(intLbl)
      dynasm a:
        arch x64
        cvtsi2sd xmm0, eax
      a.localLabel(doneLbl)
    else:
      dynasm a:
        arch x64
        mov rax, [rbx + disp]
        mov rcx, rax
        `shr` rcx, 49
        test ecx, ecx
        jz fwd(slowLbl)
        cmp ecx, 0x7fff
        je fwd(intLbl)
        movabs rcx, doubleOffsetU
        sub rax, rcx
        movq xmm1, rax
        jmp fwd(doneLbl)
      a.localLabel(intLbl)
      dynasm a:
        arch x64
        cvtsi2sd xmm1, eax
      a.localLabel(doneLbl)

proc emitLoadNumberArm(a: var Assembler, slot: int32, dreg: int,
    slowLbl, intLbl, doneLbl: LabelName) =
  let disp = int(slot) * 8
  when defined(arm64):
    if dreg == 0:
      dynasm a:
        arch aarch64
        ldr x9, [x19, disp]
        lsr x10, x9, 49
        cbz w10, fwd(slowLbl)
        movz w11, 0x7fff
        cmp w10, w11
        b.eq fwd(intLbl)
      armLoadImm64X10(a, doubleOffsetU)
      dynasm a:
        arch aarch64
        sub x9, x9, x10
        fmov d0, x9
        b fwd(doneLbl)
      a.localLabel(intLbl)
      dynasm a:
        arch aarch64
        lsl x9, x9, 32
        asr x9, x9, 32
        scvtf d0, x9
      a.localLabel(doneLbl)
    else:
      dynasm a:
        arch aarch64
        ldr x9, [x19, disp]
        lsr x10, x9, 49
        cbz w10, fwd(slowLbl)
        movz w11, 0x7fff
        cmp w10, w11
        b.eq fwd(intLbl)
      armLoadImm64X10(a, doubleOffsetU)
      dynasm a:
        arch aarch64
        sub x9, x9, x10
        fmov d1, x9
        b fwd(doneLbl)
      a.localLabel(intLbl)
      dynasm a:
        arch aarch64
        lsl x9, x9, 32
        asr x9, x9, 32
        scvtf d1, x9
      a.localLabel(doneLbl)

proc emitNumberArith(a: var Assembler, instr: Instr, pc: int,
    stringAdd: bool = false, useImm: bool = false) =
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("nSlow", pc)
  let slowExtLbl = makeLabelName("nExt", pc)
  let doneLbl = makeLabelName("nDone", pc)
  let nanLbl = makeLabelName("nNan", pc)
  let modNzLbl = makeLabelName("nModNz", pc)
  let intA = makeLabelName("nIntA", pc)
  let intB = makeLabelName("nIntB", pc)
  let doneA = makeLabelName("nDoneA", pc)
  let doneB = makeLabelName("nDoneB", pc)
  let dA = int(instr.a) * 8
  let dB = int(instr.b) * 8
  let dDst = int(instr.dst) * 8
  when defined(amd64):
    emitLoadNumberX64(a, instr.a, 0, slowLbl, intA, doneA)
    if useImm:
      let immBits = uint64(instr.imm)
      dynasm a:
        arch x64
        movabs rax, immBits
        movq xmm1, rax
    else:
      emitLoadNumberX64(a, instr.b, 1, slowLbl, intB, doneB)
    case instr.op
    of opAddNumber, opAddNumberImm:
      dynasm a:
        arch x64
        addsd xmm0, xmm1
    of opSubNumber, opSubNumberImm:
      dynasm a:
        arch x64
        subsd xmm0, xmm1
    of opMulNumber, opMulNumberImm:
      dynasm a:
        arch x64
        mulsd xmm0, xmm1
    of opDivNumber, opDivNumberImm:
      dynasm a:
        arch x64
        divsd xmm0, xmm1
    of opModNumber, opModNumberImm:
      # The trunc formula yields +0.0 for exact divisions; restore
      # the dividend's sign when the result is zero (JS -0.0, e.g.
      # -4 % 2). rax holds a's sign bit across the computation.
      let signBit = cast[int64](0x8000000000000000'u64)
      dynasm a:
        arch x64
        movq rax, xmm0
        movabs rcx, signBit
        `and` rax, rcx
        movapd xmm2, xmm0
        divsd xmm2, xmm1
        roundsd xmm2, xmm2, 3
        mulsd xmm2, xmm1
        subsd xmm0, xmm2
        movq rcx, xmm0
        test rcx, rcx
        jnz fwd(modNzLbl)
        `or` rcx, rax
        movq xmm0, rcx
      a.localLabel(modNzLbl)
    else:
      discard
    dynasm a:
      arch x64
      ucomisd xmm0, xmm0
      jp fwd(nanLbl)
      movq rax, xmm0
      movabs rcx, doubleOffsetU
      add rax, rcx
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(nanLbl)
    dynasm a:
      arch x64
      movabs rax, pureNanEncodedU
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    if stringAdd and instr.op == opAddNumber:
      dynasm a:
        arch x64
        movabs r11, notCellMaskU
        mov rax, [rbx + dA]
        test rax, r11
        jnz fwd(slowExtLbl)
        test rax, rax
        jz fwd(slowExtLbl)
        movzx ecx, byte [rax + offCellKind]
        cmp ecx, 1
        jne fwd(slowExtLbl)
        mov rdx, [rbx + dB]
        test rdx, r11
        jnz fwd(slowExtLbl)
        test rdx, rdx
        jz fwd(slowExtLbl)
        movzx ecx, byte [rdx + offCellKind]
        cmp ecx, 1
        jne fwd(slowExtLbl)
      emitCall4(a, cast[pointer](jitStringConcatHelper), pc32)
      dynasm a:
        arch x64
        test eax, eax
        jz fwd(doneLbl)
    a.localLabel(slowExtLbl)
    emitArithSlow(a, pc32)
    a.localLabel(doneLbl)
  elif defined(arm64):
    emitLoadNumberArm(a, instr.a, 0, slowLbl, intA, doneA)
    if useImm:
      armLoadImm64X10(a, uint64(instr.imm))
      dynasm a:
        arch aarch64
        fmov d1, x10
    else:
      emitLoadNumberArm(a, instr.b, 1, slowLbl, intB, doneB)
    case instr.op
    of opAddNumber, opAddNumberImm:
      dynasm a:
        arch aarch64
        fadd d0, d0, d1
    of opSubNumber, opSubNumberImm:
      dynasm a:
        arch aarch64
        fsub d0, d0, d1
    of opMulNumber, opMulNumberImm:
      dynasm a:
        arch aarch64
        fmul d0, d0, d1
    of opDivNumber, opDivNumberImm:
      dynasm a:
        arch aarch64
        fdiv d0, d0, d1
    of opModNumber, opModNumberImm:
      # Same -0.0 sign restore as the x64 path: x11 holds a's sign
      # bit across the computation; applied when the result is zero.
      dynasm a:
        arch aarch64
        fmov x11, d0
      armLoadImm64X10(a, 0x8000000000000000'u64)
      dynasm a:
        arch aarch64
        `and` x11, x11, x10
        fdiv d2, d0, d1
        frintz d2, d2
        fmul d2, d2, d1
        fsub d0, d0, d2
        fmov x9, d0
      armLoadImm64X10(a, 0x7fffffffffffffff'u64)
      dynasm a:
        arch aarch64
        `and` x10, x9, x10
        cbnz x10, fwd(modNzLbl)
        orr x9, x9, x11
        fmov d0, x9
      a.localLabel(modNzLbl)
    else:
      discard
    dynasm a:
      arch aarch64
      fcmp d0, d0
      b.vs fwd(nanLbl)
      fmov x9, d0
    armLoadImm64X10(a, doubleOffsetU)
    dynasm a:
      arch aarch64
      add x9, x9, x10
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(nanLbl)
    armLoadImm64X9(a, pureNanEncodedU)
    dynasm a:
      arch aarch64
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    if stringAdd and instr.op == opAddNumber:
      armLoadImm64X10(a, notCellMaskU)
      dynasm a:
        arch aarch64
        ldr x9, [x19, dA]
        tst x9, x10
        b.ne fwd(slowExtLbl)
        cbz x9, fwd(slowExtLbl)
        ldrb w11, [x9, offCellKind]
        cmp w11, 1
        b.ne fwd(slowExtLbl)
        ldr x9, [x19, dB]
        tst x9, x10
        b.ne fwd(slowExtLbl)
        cbz x9, fwd(slowExtLbl)
        ldrb w11, [x9, offCellKind]
        cmp w11, 1
        b.ne fwd(slowExtLbl)
      emitCall4(a, cast[pointer](jitStringConcatHelper), pc32)
      dynasm a:
        arch aarch64
        cbz w0, fwd(doneLbl)
    a.localLabel(slowExtLbl)
    emitArithSlow(a, pc32)
    a.localLabel(doneLbl)

proc emitIntArith(a: var Assembler, instr: Instr, pc: int) =
  ## Baseline fast paths for the typed int32 opcodes, matching the
  ## interpreter's intArith exactly: int64 compute, in-range results
  ## stored as tagged int32, overflow stored as double, div/mod by
  ## zero stored as NaN. Non-int32 operands take the arith slow path
  ## (extension-first, as in the interpreter). Without this the int
  ## opcodes hit the generic fallback, which finishes the activation
  ## in the interpreter with JIT hooks cleared, so typed int loops
  ## never accumulate loop-hint charge inside Baseline and never
  ## reach the optimizing tier.
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("iSlow", pc)
  let doneLbl = makeLabelName("iDone", pc)
  let nanLbl = makeLabelName("iNan", pc)
  let ovfLbl = makeLabelName("iOvf", pc)
  let dA = int(instr.a) * 8
  let dB = int(instr.b) * 8
  let dDst = int(instr.dst) * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dA]
      mov rdx, rax
      `shr` rdx, 49
      cmp edx, 0x7fff
      jne fwd(slowLbl)
      `shl` rax, 32
      `sar` rax, 32
      mov rcx, [rbx + dB]
      mov rdx, rcx
      `shr` rdx, 49
      cmp edx, 0x7fff
      jne fwd(slowLbl)
      `shl` rcx, 32
      `sar` rcx, 32
    case instr.op
    of opAddInt32:
      dynasm a:
        arch x64
        add rax, rcx
    of opSubInt32:
      dynasm a:
        arch x64
        sub rax, rcx
    of opMulInt32:
      dynasm a:
        arch x64
        imul rax, rcx
    of opDivInt32:
      dynasm a:
        arch x64
        test rcx, rcx
        jz fwd(nanLbl)
        cqo
        idiv rcx
    of opModInt32:
      dynasm a:
        arch x64
        test rcx, rcx
        jz fwd(nanLbl)
        cqo
        idiv rcx
        mov rax, rdx
    else:
      discard
    dynasm a:
      arch x64
      cmp rax, 2147483647
      jg fwd(ovfLbl)
      cmp rax, -2147483648
      jl fwd(ovfLbl)
      mov eax, eax
      movabs rcx, numberTagU
      `or` rax, rcx
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(ovfLbl)
    # cvtsi2sd xmm0, rax (REX.W), manual: the dynasm DSL form is
    # rejected at encode time (dekCheckFailed at commit).
    a.push(0xF2'u8)
    a.push(0x48'u8)
    a.push(0x0F'u8)
    a.push(0x2A'u8)
    a.push(0xC0'u8)
    dynasm a:
      arch x64
      movq rax, xmm0
      movabs rcx, doubleOffsetU
      add rax, rcx
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(nanLbl)
    dynasm a:
      arch x64
      movabs rax, pureNanEncodedU
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    emitArithSlow(a, pc32)
    a.localLabel(doneLbl)
  elif defined(arm64):
    dynasm a:
      arch aarch64
      ldr x9, [x19, dA]
      lsr x10, x9, 49
      movz w11, 0x7fff
      cmp w10, w11
      b.ne fwd(slowLbl)
      lsl x9, x9, 32
      asr x9, x9, 32
      ldr x10, [x19, dB]
      lsr x11, x10, 49
      movz w12, 0x7fff
      cmp w11, w12
      b.ne fwd(slowLbl)
      lsl x10, x10, 32
      asr x10, x10, 32
    case instr.op
    of opAddInt32:
      dynasm a:
        arch aarch64
        add x9, x9, x10
    of opSubInt32:
      dynasm a:
        arch aarch64
        sub x9, x9, x10
    of opMulInt32:
      dynasm a:
        arch aarch64
        mul x9, x9, x10
    of opDivInt32:
      # sdiv by zero yields 0 on ARM64, so the zero check is required.
      dynasm a:
        arch aarch64
        cbz x10, fwd(nanLbl)
        sdiv x9, x9, x10
    of opModInt32:
      # AArch64 has no srem: remainder via sdiv + msub (as in the
      # optimizing emitter).
      dynasm a:
        arch aarch64
        cbz x10, fwd(nanLbl)
        sdiv x11, x9, x10
        msub x11, x10, x11, x9
        mov x9, x11
    else:
      discard
    armLoadImm64X10(a, 2147483647'u64)
    dynasm a:
      arch aarch64
      cmp x9, x10
      b.gt fwd(ovfLbl)
    armLoadImm64X10(a, 0xFFFFFFFF80000000'u64)
    dynasm a:
      arch aarch64
      cmp x9, x10
      b.lt fwd(ovfLbl)
      mov w9, w9
    armLoadImm64X10(a, numberTagU)
    dynasm a:
      arch aarch64
      orr x9, x9, x10
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(ovfLbl)
    dynasm a:
      arch aarch64
      scvtf d0, x9
      fmov x9, d0
    armLoadImm64X10(a, doubleOffsetU)
    dynasm a:
      arch aarch64
      add x9, x9, x10
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(nanLbl)
    armLoadImm64X9(a, pureNanEncodedU)
    dynasm a:
      arch aarch64
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    emitArithSlow(a, pc32)
    a.localLabel(doneLbl)

proc emitNumberBitwise(a: var Assembler, instr: Instr, pc: int) =
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("bSlow", pc)
  let doneLbl = makeLabelName("bDone", pc)
  let intA = makeLabelName("bIntA", pc)
  let intB = makeLabelName("bIntB", pc)
  let doneA = makeLabelName("bDoneA", pc)
  let doneB = makeLabelName("bDoneB", pc)
  let dDst = int(instr.dst) * 8
  when defined(amd64):
    emitLoadNumberX64(a, instr.a, 0, slowLbl, intA, doneA)
    emitLoadNumberX64(a, instr.b, 1, slowLbl, intB, doneB)
    dynasm a:
      arch x64
      cvttsd2si r8, xmm0
      movabs r11, int64MinU
      cmp r8, r11
      je fwd(slowLbl)
      cvttsd2si r9, xmm1
      cmp r9, r11
      je fwd(slowLbl)
    case instr.op
    of opBitAnd:
      dynasm a:
        arch x64
        mov eax, r8d
        `and` eax, r9d
    of opBitOr:
      dynasm a:
        arch x64
        mov eax, r8d
        `or` eax, r9d
    of opBitXor:
      dynasm a:
        arch x64
        mov eax, r8d
        `xor` eax, r9d
    of opShl:
      dynasm a:
        arch x64
        mov ecx, r9d
        `and` ecx, 31
        mov eax, r8d
        `shl` eax, cl
    of opShr:
      dynasm a:
        arch x64
        mov ecx, r9d
        `and` ecx, 31
        mov eax, r8d
        `sar` eax, cl
    of opUShr:
      dynasm a:
        arch x64
        mov ecx, r9d
        `and` ecx, 31
        mov eax, r8d
        `shr` eax, cl
    else:
      discard
    if instr.op == opUShr:
      dynasm a:
        arch x64
        mov eax, eax
        cvtsi2sd xmm0, rax
        movq rax, xmm0
        movabs rcx, doubleOffsetU
        add rax, rcx
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    else:
      dynasm a:
        arch x64
        mov eax, eax
        movabs rcx, numberTagU
        add rax, rcx
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    emitArithSlow(a, pc32)
    a.localLabel(doneLbl)
  elif defined(arm64):
    emitLoadNumberArm(a, instr.a, 0, slowLbl, intA, doneA)
    emitLoadNumberArm(a, instr.b, 1, slowLbl, intB, doneB)
    armLoadImm64X9(a, 0x43E0000000000000'u64)
    dynasm a:
      arch aarch64
      fmov d2, x9
      fcmp d0, d2
      b.ge fwd(slowLbl)
    armLoadImm64X9(a, 0xC3E0000000000000'u64)
    dynasm a:
      arch aarch64
      fmov d2, x9
      fcmp d0, d2
      b.le fwd(slowLbl)
    armLoadImm64X9(a, 0x43E0000000000000'u64)
    dynasm a:
      arch aarch64
      fmov d2, x9
      fcmp d1, d2
      b.ge fwd(slowLbl)
    armLoadImm64X9(a, 0xC3E0000000000000'u64)
    dynasm a:
      arch aarch64
      fmov d2, x9
      fcmp d1, d2
      b.le fwd(slowLbl)
      fcvtzs x11, d0
      fcvtzs x12, d1
    case instr.op
    of opBitAnd:
      dynasm a:
        arch aarch64
        `and` w13, w11, w12
    of opBitOr:
      dynasm a:
        arch aarch64
        orr w13, w11, w12
    of opBitXor:
      dynasm a:
        arch aarch64
        eor w13, w11, w12
    of opShl:
      dynasm a:
        arch aarch64
        `and` w12, w12, 31
        lsl w13, w11, w12
    of opShr:
      dynasm a:
        arch aarch64
        `and` w12, w12, 31
        asr w13, w11, w12
    of opUShr:
      dynasm a:
        arch aarch64
        `and` w12, w12, 31
        lsr w13, w11, w12
    else:
      discard
    if instr.op == opUShr:
      dynasm a:
        arch aarch64
        scvtf d0, x13
        fmov x9, d0
      armLoadImm64X10(a, doubleOffsetU)
      dynasm a:
        arch aarch64
        add x9, x9, x10
        str x9, [x19, dDst]
        b fwd(doneLbl)
    else:
      armLoadImm64X9(a, numberTagU)
      dynasm a:
        arch aarch64
        add x9, x13, x9
        str x9, [x19, dDst]
        b fwd(doneLbl)
    a.localLabel(slowLbl)
    emitArithSlow(a, pc32)
    a.localLabel(doneLbl)

proc emitBitNot(a: var Assembler, instr: Instr, pc: int) =
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("bnSlow", pc)
  let doneLbl = makeLabelName("bnDone", pc)
  let intLbl = makeLabelName("bnInt", pc)
  let doneNumLbl = makeLabelName("bnDoneN", pc)
  let dDst = int(instr.dst) * 8
  when defined(amd64):
    emitLoadNumberX64(a, instr.a, 0, slowLbl, intLbl, doneNumLbl)
    dynasm a:
      arch x64
      cvttsd2si r8, xmm0
      movabs r11, int64MinU
      cmp r8, r11
      je fwd(slowLbl)
      mov eax, r8d
      `not` eax
      mov eax, eax
      movabs rcx, numberTagU
      add rax, rcx
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    emitArithSlow(a, pc32)
    a.localLabel(doneLbl)
  elif defined(arm64):
    emitLoadNumberArm(a, instr.a, 0, slowLbl, intLbl, doneNumLbl)
    armLoadImm64X9(a, 0x43E0000000000000'u64)
    dynasm a:
      arch aarch64
      fmov d2, x9
      fcmp d0, d2
      b.ge fwd(slowLbl)
    armLoadImm64X9(a, 0xC3E0000000000000'u64)
    dynasm a:
      arch aarch64
      fmov d2, x9
      fcmp d0, d2
      b.le fwd(slowLbl)
      fcvtzs x11, d0
      mvn w13, w11
    armLoadImm64X9(a, numberTagU)
    dynasm a:
      arch aarch64
      add x9, x13, x9
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    emitArithSlow(a, pc32)
    a.localLabel(doneLbl)

proc emitNegNumber(a: var Assembler, instr: Instr, pc: int) =
  ## Baseline `opNegNumber`: int32 negated in int64 range (tagged
  ## int32 result, double on overflow), doubles sign-flipped;
  ## non-numbers slow to the arith helper (VM delegates coercion
  ## to the extension hook there).
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("ngSlow", pc)
  let doneLbl = makeLabelName("ngDone", pc)
  let intLbl = makeLabelName("ngInt", pc)
  let ovfLbl = makeLabelName("ngOvf", pc)
  let dblLbl = makeLabelName("ngDbl", pc)
  let nzLbl = makeLabelName("ngNz", pc)
  let dA = int(instr.a) * 8
  let dDst = int(instr.dst) * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dA]
      mov rcx, rax
      `shr` rcx, 49
      test ecx, ecx
      jz fwd(slowLbl)
      cmp ecx, 0x7fff
      je fwd(intLbl)
      movabs rcx, doubleOffsetU
      sub rax, rcx
      movq xmm0, rax
      jmp fwd(dblLbl)
    a.localLabel(intLbl)
    dynasm a:
      arch x64
      `shl` rax, 32
      `sar` rax, 32
      neg rax
      cmp rax, 2147483647
      jg fwd(ovfLbl)
      cmp rax, -2147483648
      jl fwd(ovfLbl)
      test rax, rax
      jz fwd(nzLbl)
      mov eax, eax
      movabs rcx, numberTagU
      `or` rax, rcx
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(nzLbl)
    # Negated int32 zero is -0.0 (double), never int32 0.
    let nzBits = cast[int64](0x8000000000000000'u64 + doubleOffsetU)
    dynasm a:
      arch x64
      movabs rax, nzBits
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(ovfLbl)
    # cvtsi2sd xmm0, rax (REX.W), manual: the dynasm DSL form is
    # rejected at encode time (dekCheckFailed at commit).
    a.push(0xF2'u8)
    a.push(0x48'u8)
    a.push(0x0F'u8)
    a.push(0x2A'u8)
    a.push(0xC0'u8)
    dynasm a:
      arch x64
      movq rax, xmm0
      movabs rcx, doubleOffsetU
      add rax, rcx
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(dblLbl)
    dynasm a:
      arch x64
      movq rax, xmm0
      movabs rcx, 0x8000000000000000'i64
      `xor` rax, rcx
      movabs rcx, doubleOffsetU
      add rax, rcx
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    emitArithSlow(a, pc32)
    a.localLabel(doneLbl)
  elif defined(arm64):
    let doneNumLbl = makeLabelName("ngDoneN", pc)
    emitLoadNumberArm(a, instr.a, 0, slowLbl, intLbl, doneNumLbl)
    a.localLabel(intLbl)
    a.localLabel(doneNumLbl)
    dynasm a:
      arch aarch64
      fmov x9, d0
    armLoadImm64X10(a, 0x8000000000000000'u64)
    dynasm a:
      arch aarch64
      eor x9, x9, x10
    armLoadImm64X10(a, doubleOffsetU)
    dynasm a:
      arch aarch64
      add x9, x9, x10
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    emitArithSlow(a, pc32)
    a.localLabel(doneLbl)

proc emitTypeof(a: var Assembler, instr: Instr, pc: int) =
  ## Baseline `opTypeof`: helper call returning the typeof string
  ## cell directly in the result register (stored to dst at once).
  let dA = int(instr.a) * 8
  let dDst = int(instr.dst) * 8
  let fnAddr = cast[int64](cast[pointer](jitTypeofHelper))
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, [r13 + offExecRt]
        mov rdx, [rbx + dA]
        movabs rax, fnAddr
        call rax
    else:
      dynasm a:
        arch x64
        mov rdi, [r13 + offExecRt]
        mov rsi, [rbx + dA]
        movabs rax, fnAddr
        call rax
    dynasm a:
      arch x64
      mov [rbx + dDst], rax
  elif defined(arm64):
    dynasm a:
      arch aarch64
      ldr x0, [x21, offExecRt]
      ldr x1, [x19, dA]
    armLoadImm64X16(a, cast[uint64](fnAddr))
    dynasm a:
      arch aarch64
      blr x16
      str x0, [x19, dDst]

proc emitEntryThisLoad(a: var Assembler, instr: Instr, pc: int) =
  ## Receiver load for a registered `ckEntryThis` custom op:
  ## from the entry-args block pinned in r15 (x64) / x23 (ARM64)
  ## by the prologue for the whole activation (the handler-
  ## epilogue clobber of that register runs only on exit paths).
  let dDst = int(instr.dst) * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [r15 + offEntryThis]
      mov [rbx + dDst], rax
  elif defined(arm64):
    dynasm a:
      arch aarch64
      ldr x9, [x23, offEntryThis]
      str x9, [x19, dDst]

proc emitEntryCalleeLoad(a: var Assembler, instr: Instr, pc: int) =
  ## `new.target` load for a registered `ckEntryCallee` custom op:
  ## the entry callee when the activation was invoked via `new`
  ## (`isNew` on the entry args), else undefined.
  let dDst = int(instr.dst) * 8
  let notNewLbl = makeLabelName("ntN", pc)
  let doneLbl = makeLabelName("ntD", pc)
  when defined(amd64):
    dynasm a:
      arch x64
      movzx eax, byte [r15 + offEntryIsNew]
      test eax, eax
      je fwd(notNewLbl)
      mov rax, [r15 + offEntryCallee]
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(notNewLbl)
    dynasm a:
      arch x64
      mov eax, undefinedBitsU
      mov [rbx + dDst], rax
    a.localLabel(doneLbl)
  elif defined(arm64):
    dynasm a:
      arch aarch64
      ldrb w9, [x23, offEntryIsNew]
      cbz w9, fwd(notNewLbl)
      ldr x9, [x23, offEntryCallee]
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(notNewLbl)
    armLoadImm64X11(a, undefinedBitsU)
    dynasm a:
      arch aarch64
      str x11, [x19, dDst]
    a.localLabel(doneLbl)

proc emitLogicalNot(a: var Assembler, instr: Instr, pc: int) =
  ## Baseline `opNot`: truthiness (1/0 in eax/w0 from
  ## emitTruthyResult) inverted and boxed as a bool value.
  let trueLbl = makeLabelName("lnT", pc)
  let doneLbl = makeLabelName("lnD", pc)
  let dDst = int(instr.dst) * 8
  emitTruthyResult(a, instr.a, pc)
  when defined(amd64):
    dynasm a:
      arch x64
      `xor` eax, 1
      test eax, eax
      jnz fwd(trueLbl)
      mov eax, falseBitsU
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(trueLbl)
    dynasm a:
      arch x64
      mov eax, trueBitsU
      mov [rbx + dDst], rax
    a.localLabel(doneLbl)
  elif defined(arm64):
    dynasm a:
      arch aarch64
      eor w0, w0, 1
      cmp w0, 0
      b.ne fwd(trueLbl)
    armLoadImm64X11(a, falseBitsU)
    dynasm a:
      arch aarch64
      str x11, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(trueLbl)
    armLoadImm64X11(a, trueBitsU)
    dynasm a:
      arch aarch64
      str x11, [x19, dDst]
    a.localLabel(doneLbl)

proc emitIsNumber(a: var Assembler, instr: Instr, pc: int) =
  let trueLbl = makeLabelName("isnT", pc)
  let doneLbl = makeLabelName("isnD", pc)
  let dA = int(instr.a) * 8
  let dDst = int(instr.dst) * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dA]
      movabs rcx, numberTagU
      test rax, rcx
      jnz fwd(trueLbl)
      mov eax, falseBitsU
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(trueLbl)
    dynasm a:
      arch x64
      mov eax, trueBitsU
      mov [rbx + dDst], rax
    a.localLabel(doneLbl)
  elif defined(arm64):
    dynasm a:
      arch aarch64
      ldr x9, [x19, dA]
    armLoadImm64X10(a, numberTagU)
    dynasm a:
      arch aarch64
      tst x9, x10
      b.ne fwd(trueLbl)
    armLoadImm64X11(a, falseBitsU)
    dynasm a:
      arch aarch64
      str x11, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(trueLbl)
    armLoadImm64X11(a, trueBitsU)
    dynasm a:
      arch aarch64
      str x11, [x19, dDst]
    a.localLabel(doneLbl)

proc emitFusedCmpBranch(a: var Assembler, instr: Instr, pc: int) =
  ## Baseline fused compare-and-branch: load both operands as doubles
  ## (immediate form loads float64 bits from `imm`), compare, and
  ## branch straight to the target pc in `dst` when the relation
  ## holds. NaN compares follow IEEE relation semantics (all false
  ## except Ne). Non-number operands take the interpreter fallback
  ## (statically-numeric contract; the interpreter records and
  ## returns runUnhandledOp there).
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("fSlow", pc)
  let nanLbl = makeLabelName("fNan", pc)
  let hitLbl = makeLabelName("fHit", pc)
  let doneLbl = makeLabelName("fDone", pc)
  let intA = makeLabelName("fIntA", pc)
  let intB = makeLabelName("fIntB", pc)
  let doneA = makeLabelName("fDoneA", pc)
  let doneB = makeLabelName("fDoneB", pc)
  let useImm = isFusedJumpImmOp(instr.op)
  let rel = fusedJumpRelation(instr.op)
  when defined(amd64):
    emitLoadNumberX64(a, instr.a, 0, slowLbl, intA, doneA)
    if useImm:
      let immBits = uint64(instr.imm)
      dynasm a:
        arch x64
        movabs rax, immBits
        movq xmm1, rax
    else:
      emitLoadNumberX64(a, instr.b, 1, slowLbl, intB, doneB)
    dynasm a:
      arch x64
      ucomisd xmm0, xmm1
      jp fwd(nanLbl)
    case rel
    of 0:
      dynasm a:
        arch x64
        je fwd(hitLbl)
    of 1:
      dynasm a:
        arch x64
        jne fwd(hitLbl)
    of 2:
      dynasm a:
        arch x64
        jb fwd(hitLbl)
    of 3:
      dynasm a:
        arch x64
        jbe fwd(hitLbl)
    of 4:
      dynasm a:
        arch x64
        ja fwd(hitLbl)
    else:
      dynasm a:
        arch x64
        jae fwd(hitLbl)
    dynasm a:
      arch x64
      jmp fwd(doneLbl)
    a.localLabel(nanLbl)
    if rel == 1:
      emitJmpToPc(a, int(instr.dst), pc)
    a.localLabel(hitLbl)
    emitJmpToPc(a, int(instr.dst), pc)
  elif defined(arm64):
    emitLoadNumberArm(a, instr.a, 0, slowLbl, intA, doneA)
    if useImm:
      armLoadImm64X10(a, uint64(instr.imm))
      dynasm a:
        arch aarch64
        fmov d1, x10
    else:
      emitLoadNumberArm(a, instr.b, 1, slowLbl, intB, doneB)
    dynasm a:
      arch aarch64
      fcmp d0, d1
      b.vs fwd(nanLbl)
    case rel
    of 0:
      dynasm a:
        arch aarch64
        b.eq fwd(hitLbl)
    of 1:
      dynasm a:
        arch aarch64
        b.ne fwd(hitLbl)
    of 2:
      dynasm a:
        arch aarch64
        b.lt fwd(hitLbl)
    of 3:
      dynasm a:
        arch aarch64
        b.le fwd(hitLbl)
    of 4:
      dynasm a:
        arch aarch64
        b.gt fwd(hitLbl)
    else:
      dynasm a:
        arch aarch64
        b.ge fwd(hitLbl)
    dynasm a:
      arch aarch64
      b fwd(doneLbl)
    a.localLabel(nanLbl)
    if rel == 1:
      emitJmpToPc(a, int(instr.dst), pc)
    a.localLabel(hitLbl)
    emitJmpToPc(a, int(instr.dst), pc)
  a.localLabel(slowLbl)
  emitFallback(a, pc32)
  a.localLabel(doneLbl)

proc emitNumberCmp(a: var Assembler, instr: Instr, pc: int) =
  let pc32 = int32(pc)
  let joinLbl = makeLabelName("cJoin", pc)
  let slowLbl = makeLabelName("cSlow", pc)
  let doneLbl = makeLabelName("cDone", pc)
  let nanLbl = makeLabelName("cNan", pc)
  let storeLbl = makeLabelName("cStore", pc)
  let intA = makeLabelName("cIntA", pc)
  let intB = makeLabelName("cIntB", pc)
  let doneA = makeLabelName("cDoneA", pc)
  let doneB = makeLabelName("cDoneB", pc)
  let bitsLbl = makeLabelName("cBit", pc)
  let bitsNcLbl = makeLabelName("cBitN", pc)
  let bitsEqLbl = makeLabelName("cBitE", pc)
  let afterBitsLbl = makeLabelName("cBitX", pc)
  let dDst = int(instr.dst) * 8
  let dA = int(instr.a) * 8
  let dB = int(instr.b) * 8
  when defined(amd64):
    if instr.op in {opEq, opNe}:
      # String-cell fast path: both operands string cells -> content
      # equality via helper (the common JS `===`/`!==` on strings,
      # previously a full compare-slow round trip per site).
      let numLbl = makeLabelName("cNum", pc)
      let fnAddr = cast[int64](cast[pointer](jitStringEqHelper))
      dynasm a:
        arch x64
        mov rax, [rbx + dA]
        mov rcx, [rbx + dB]
        movabs r11, notCellMaskU
        mov rdx, rax
        test rdx, r11
        jnz fwd(numLbl)
        mov rdx, rcx
        test rdx, r11
        jnz fwd(numLbl)
        test rax, rax
        jz fwd(numLbl)
        test rcx, rcx
        jz fwd(numLbl)
        cmp byte [rax + offCellKind], 1
        jne fwd(numLbl)
        cmp byte [rcx + offCellKind], 1
        jne fwd(numLbl)
        mov rsi, rax
        mov rdx, rcx
        mov rdi, [r13 + offExecRt]
        mov rcx, r12
        mov r8d, instr.site
      when defined(windows):
        dynasm a:
          arch x64
          mov r9, rcx
          mov rcx, rdi
          mov [rsp + 32], r8
          mov r8, rdx
          mov rdx, rsi
      dynasm a:
        arch x64
        movabs rax, fnAddr
        call rax
      if instr.op == opNe:
        dynasm a:
          arch x64
          `xor` eax, 1
      dynasm a:
        arch x64
        mov ecx, eax
        mov edx, falseBitsU
        add rcx, rdx
        mov [rbx + dDst], rcx
        jmp fwd(joinLbl)
      a.localLabel(numLbl)
    let numFailLbl = if instr.op in {opEq, opNe}: bitsLbl else: slowLbl
    emitLoadNumberX64(a, instr.a, 0, numFailLbl, intA, doneA)
    emitLoadNumberX64(a, instr.b, 1, numFailLbl, intB, doneB)
    dynasm a:
      arch x64
      `xor` eax, eax
      ucomisd xmm0, xmm1
      jp fwd(nanLbl)
    case instr.op
    of opLt:
      dynasm a:
        arch x64
        setb cl
    of opLe:
      dynasm a:
        arch x64
        setbe cl
    of opGt:
      dynasm a:
        arch x64
        seta cl
    of opGe:
      dynasm a:
        arch x64
        setae cl
    of opEq:
      dynasm a:
        arch x64
        sete cl
    else: # opNe (sete + xor below inverts to not-equal)
      dynasm a:
        arch x64
        sete cl
    dynasm a:
      arch x64
      movzx eax, cl
    if instr.op == opNe:
      dynasm a:
        arch x64
        `xor` eax, 1
    dynasm a:
      arch x64
      jmp fwd(storeLbl)
    a.localLabel(nanLbl)
    dynasm a:
      arch x64
      mov eax, (if instr.op == opNe: 1 else: 0)
    a.localLabel(storeLbl)
    dynasm a:
      arch x64
      mov edx, falseBitsU
      add rax, rdx
      mov [rbx + dDst], rax
      jmp fwd(joinLbl)
    a.localLabel(slowLbl)
    emitCmpSlow(a, pc32)
    a.localLabel(joinLbl)
    if instr.op in {opEq, opNe}:
      # Bits-compare path (placed after the join; the skip jump
      # keeps normal fallthrough out of it): non-number/non-
      # string operands compare by encoding, matching strict-eq
      # semantics, with a cell/non-cell class guard.
      dynasm a:
        arch x64
        jmp fwd(afterBitsLbl)
      a.localLabel(bitsLbl)
      dynasm a:
        arch x64
        mov rax, [rbx + dA]
        mov rcx, [rbx + dB]
        movabs r11, notCellMaskU
        test rax, r11
        jnz fwd(bitsNcLbl)
        test rcx, r11
        jnz bwd(slowLbl)
        jmp fwd(bitsEqLbl)
      a.localLabel(bitsNcLbl)
      dynasm a:
        arch x64
        test rcx, r11
        jz bwd(slowLbl)
      a.localLabel(bitsEqLbl)
      dynasm a:
        arch x64
        cmp rax, rcx
        sete cl
        movzx eax, cl
      if instr.op == opNe:
        dynasm a:
          arch x64
          `xor` eax, 1
      dynasm a:
        arch x64
        mov edx, falseBitsU
        add rax, rdx
        mov [rbx + dDst], rax
      a.localLabel(afterBitsLbl)
  elif defined(arm64):
    let falseLbl = makeLabelName("cFalse", pc)
    if instr.op in {opEq, opNe}:
      # String-cell fast path (see the x64 branch).
      let numLbl = makeLabelName("cNumA", pc)
      let fnAddr = cast[int64](cast[pointer](jitStringEqHelper))
      armLoadImm64X10(a, notCellMaskU)
      dynasm a:
        arch aarch64
        ldr x9, [x19, dA]
        tst x9, x10
        b.ne fwd(numLbl)
        ldr x11, [x19, dB]
        tst x11, x10
        b.ne fwd(numLbl)
        cbz x9, fwd(numLbl)
        cbz x11, fwd(numLbl)
        ldrb w12, [x9, offCellKind]
        cmp w12, 1
        b.ne fwd(numLbl)
        ldrb w12, [x11, offCellKind]
        cmp w12, 1
        b.ne fwd(numLbl)
        ldr x0, [x21, offExecRt]
        mov x1, x9
        mov x2, x11
        mov x3, x20
        mov w4, instr.site
      armLoadImm64X16(a, cast[uint64](fnAddr))
      dynasm a:
        arch aarch64
        blr x16
      if instr.op == opNe:
        dynasm a:
          arch aarch64
          eor w0, w0, 1
      dynasm a:
        arch aarch64
        movz w9, 6
        add w9, w9, w0
        str x9, [x19, dDst]
        b fwd(joinLbl)
      a.localLabel(numLbl)
    let numFailLbl = if instr.op in {opEq, opNe}: bitsLbl else: slowLbl
    emitLoadNumberArm(a, instr.a, 0, numFailLbl, intA, doneA)
    emitLoadNumberArm(a, instr.b, 1, numFailLbl, intB, doneB)
    dynasm a:
      arch aarch64
      movz x10, 6
      fcmp d0, d1
      b.vs fwd(falseLbl)
    case instr.op
    of opLt:
      dynasm a:
        arch aarch64
        cset w9, lt
    of opLe:
      dynasm a:
        arch aarch64
        cset w9, le
    of opGt:
      dynasm a:
        arch aarch64
        cset w9, gt
    of opGe:
      dynasm a:
        arch aarch64
        cset w9, ge
    of opEq:
      dynasm a:
        arch aarch64
        cset w9, eq
    else: # opNe
      dynasm a:
        arch aarch64
        cset w9, ne
    dynasm a:
      arch aarch64
      add x9, x10, x9
      str x9, [x19, dDst]
      b fwd(joinLbl)
    a.localLabel(falseLbl)
    dynasm a:
      arch aarch64
      movz x9, (if instr.op == opNe: 7 else: 6)
      str x9, [x19, dDst]
      b fwd(joinLbl)
    a.localLabel(slowLbl)
    emitCmpSlow(a, pc32)
    a.localLabel(joinLbl)
    if instr.op in {opEq, opNe}:
      # Bits-compare path (see the x64 branch).
      dynasm a:
        arch aarch64
        b fwd(afterBitsLbl)
      a.localLabel(bitsLbl)
      armLoadImm64X10(a, notCellMaskU)
      dynasm a:
        arch aarch64
        ldr x9, [x19, dA]
        ldr x11, [x19, dB]
        tst x9, x10
        b.ne fwd(bitsNcLbl)
        tst x11, x10
        b.ne bwd(slowLbl)
        b fwd(bitsEqLbl)
      a.localLabel(bitsNcLbl)
      dynasm a:
        arch aarch64
        tst x11, x10
        b.eq bwd(slowLbl)
      a.localLabel(bitsEqLbl)
      dynasm a:
        arch aarch64
        cmp x9, x11
      if instr.op == opNe:
        dynasm a:
          arch aarch64
          cset w9, ne
      else:
        dynasm a:
          arch aarch64
          cset w9, eq
      dynasm a:
        arch aarch64
        movz x10, 6
        add x9, x10, x9
        str x9, [x19, dDst]
      a.localLabel(afterBitsLbl)

proc emitGetLength(a: var Assembler, instr: Instr, pc: int) =
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("lenS", pc)
  let doneLbl = makeLabelName("lenD", pc)
  let strLbl = makeLabelName("lenStr", pc)
  let arrLbl = makeLabelName("lenArr", pc)
  let dBase = int(instr.a) * 8
  let dDst = int(instr.dst) * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dBase]
      movabs r11, notCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, 1
      je fwd(strLbl)
      cmp ecx, 2
      je fwd(arrLbl)
      jmp fwd(slowLbl)
    a.localLabel(strLbl)
    dynasm a:
      arch x64
      mov ecx, [rax + offStringLength]
      movabs rdx, numberTagU
      add rcx, rdx
      mov [rbx + dDst], rcx
      jmp fwd(doneLbl)
    a.localLabel(arrLbl)
    dynasm a:
      arch x64
      mov ecx, [rax + offArrayLength]
      movabs rdx, numberTagU
      add rcx, rdx
      mov [rbx + dDst], rcx
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    emitExtensionSlow(a, pc32)
    a.localLabel(doneLbl)
  elif defined(arm64):
    armLoadImm64X10(a, notCellMaskU)
    dynasm a:
      arch aarch64
      ldr x9, [x19, dBase]
      tst x9, x10
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w10, [x9, offCellKind]
      cmp w10, 1
      b.eq fwd(strLbl)
      cmp w10, 2
      b.eq fwd(arrLbl)
      b fwd(slowLbl)
    a.localLabel(strLbl)
    dynasm a:
      arch aarch64
      ldr w10, [x9, offStringLength]
    armLoadImm64X11(a, numberTagU)
    dynasm a:
      arch aarch64
      add x10, x10, x11
      str x10, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(arrLbl)
    dynasm a:
      arch aarch64
      ldr w10, [x9, offArrayLength]
    armLoadImm64X11(a, numberTagU)
    dynasm a:
      arch aarch64
      add x10, x10, x11
      str x10, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    emitExtensionSlow(a, pc32)
    a.localLabel(doneLbl)

proc emitGetIndex(a: var Assembler, instr: Instr, pc: int) =
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("giS", pc)
  let doneLbl = makeLabelName("giD", pc)
  let intLbl = makeLabelName("giI", pc)
  let idxLbl = makeLabelName("giX", pc)
  let dBase = int(instr.a) * 8
  let dIdx = int(instr.b) * 8
  let dDst = int(instr.dst) * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dBase]
      movabs r11, notCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, 2
      jne fwd(slowLbl)
      mov rdx, [rbx + dIdx]
      mov rcx, rdx
      `shr` rcx, 49
      cmp ecx, 0x7fff
      je fwd(intLbl)
      test ecx, ecx
      jz fwd(slowLbl)
      movabs r11, doubleOffsetU
      sub rdx, r11
      movq xmm0, rdx
      cvttsd2si rcx, xmm0
      test rcx, rcx
      js fwd(slowLbl)
      mov r8d, [rax + offArrayLength]
      cmp rcx, r8
      jae fwd(slowLbl)
      cvtsi2sd xmm1, rcx
      ucomisd xmm0, xmm1
      jp fwd(slowLbl)
      jne fwd(slowLbl)
      jmp fwd(idxLbl)
    a.localLabel(intLbl)
    dynasm a:
      arch x64
      mov ecx, edx
      test ecx, ecx
      js fwd(slowLbl)
      cmp ecx, [rax + offArrayLength]
      jae fwd(slowLbl)
    a.localLabel(idxLbl)
    dynasm a:
      arch x64
      mov rdx, [rax + offArrayElems]
      mov rdx, [rdx + rcx*8]
      test rdx, rdx
      jz fwd(slowLbl)
      mov [rbx + dDst], rdx
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    emitGetIndexSlow(a, pc32)
    a.localLabel(doneLbl)
  elif defined(arm64):
    armLoadImm64X10(a, notCellMaskU)
    dynasm a:
      arch aarch64
      ldr x9, [x19, dBase]
      tst x9, x10
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w10, [x9, offCellKind]
      cmp w10, 2
      b.ne fwd(slowLbl)
      ldr x11, [x19, dIdx]
      lsr x12, x11, 49
      movz x13, 0x7fff
      cmp x12, x13
      b.eq fwd(intLbl)
      cbz w12, fwd(slowLbl)
    armLoadImm64X10(a, doubleOffsetU)
    dynasm a:
      arch aarch64
      sub x11, x11, x10
      fmov d0, x11
      fcvtzs x11, d0
      cmp x11, 0
      b.lt fwd(slowLbl)
      ldr w12, [x9, offArrayLength]
      cmp x11, x12
      b.ge fwd(slowLbl)
      scvtf d1, x11
      fcmp d0, d1
      b.vs fwd(slowLbl)
      b.ne fwd(slowLbl)
      b fwd(idxLbl)
    a.localLabel(intLbl)
    dynasm a:
      arch aarch64
      ldr w11, [x19, dIdx]
      cmp w11, 0
      b.lt fwd(slowLbl)
      ldr w12, [x9, offArrayLength]
      cmp w11, w12
      b.ge fwd(slowLbl)
    a.localLabel(idxLbl)
    dynasm a:
      arch aarch64
      ldr x12, [x9, offArrayElems]
      lsl x11, x11, 3
      add x12, x12, x11
      ldr x12, [x12]
      cbz x12, fwd(slowLbl)
      str x12, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    emitGetIndexSlow(a, pc32)
    a.localLabel(doneLbl)

## Fast store only over a non-empty existing element: writing a
## hole slows so the extension can intercept (accessor setters at
## hole indices); the interpreter core-stores when it declines.
proc emitSetIndex(a: var Assembler, instr: Instr, pc: int) =
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("siS", pc)
  let doneLbl = makeLabelName("siD", pc)
  let intLbl = makeLabelName("siI", pc)
  let idxLbl = makeLabelName("siX", pc)
  let dBase = int(instr.a) * 8
  let dIdx = int(instr.b) * 8
  let dVal = int(instr.dst) * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dBase]
      movabs r11, notCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, 2
      jne fwd(slowLbl)
      mov rdx, [rbx + dIdx]
      mov rcx, rdx
      `shr` rcx, 49
      cmp ecx, 0x7fff
      je fwd(intLbl)
      test ecx, ecx
      jz fwd(slowLbl)
      movabs r11, doubleOffsetU
      sub rdx, r11
      movq xmm0, rdx
      cvttsd2si rcx, xmm0
      test rcx, rcx
      js fwd(slowLbl)
      mov r8d, [rax + offArrayLength]
      cmp rcx, r8
      jae fwd(slowLbl)
      cvtsi2sd xmm1, rcx
      ucomisd xmm0, xmm1
      jp fwd(slowLbl)
      jne fwd(slowLbl)
      jmp fwd(idxLbl)
    a.localLabel(intLbl)
    dynasm a:
      arch x64
      mov ecx, edx
      test ecx, ecx
      js fwd(slowLbl)
      cmp ecx, [rax + offArrayLength]
      jae fwd(slowLbl)
    a.localLabel(idxLbl)
    dynasm a:
      arch x64
      mov rdx, [rax + offArrayElems]
      mov r8, [rdx + rcx*8]
      test r8, r8
      jz fwd(slowLbl)
      mov r8, [rbx + dVal]
      mov [rdx + rcx*8], r8
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    emitSetIndexSlow(a, pc32)
    a.localLabel(doneLbl)
  elif defined(arm64):
    armLoadImm64X10(a, notCellMaskU)
    dynasm a:
      arch aarch64
      ldr x9, [x19, dBase]
      tst x9, x10
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w10, [x9, offCellKind]
      cmp w10, 2
      b.ne fwd(slowLbl)
      ldr x11, [x19, dIdx]
      lsr x12, x11, 49
      movz x13, 0x7fff
      cmp x12, x13
      b.eq fwd(intLbl)
      cbz w12, fwd(slowLbl)
    armLoadImm64X10(a, doubleOffsetU)
    dynasm a:
      arch aarch64
      sub x11, x11, x10
      fmov d0, x11
      fcvtzs x11, d0
      cmp x11, 0
      b.lt fwd(slowLbl)
      ldr w12, [x9, offArrayLength]
      cmp x11, x12
      b.ge fwd(slowLbl)
      scvtf d1, x11
      fcmp d0, d1
      b.vs fwd(slowLbl)
      b.ne fwd(slowLbl)
      b fwd(idxLbl)
    a.localLabel(intLbl)
    dynasm a:
      arch aarch64
      ldr w11, [x19, dIdx]
      cmp w11, 0
      b.lt fwd(slowLbl)
      ldr w12, [x9, offArrayLength]
      cmp w11, w12
      b.ge fwd(slowLbl)
    a.localLabel(idxLbl)
    dynasm a:
      arch aarch64
      ldr x12, [x9, offArrayElems]
      lsl x11, x11, 3
      add x12, x12, x11
      ldr x13, [x12]
      cbz x13, fwd(slowLbl)
      ldr x13, [x19, dVal]
      str x13, [x12]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    emitSetIndexSlow(a, pc32)
    a.localLabel(doneLbl)

proc emitGetProperty(a: var Assembler, instr: Instr, pc: int) =
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("gpS", pc)
  let doneLbl = makeLabelName("gpD", pc)
  let accLbl = makeLabelName("gpA", pc)
  let dataLbl = makeLabelName("gpData", pc)
  let inhLbl = makeLabelName("gpI", pc)
  let dBase = int(instr.a) * 8
  let dDst = int(instr.dst) * 8
  let siteOff = int32(int(instr.site) * siteFeedbackSize)
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dBase]
      movabs r11, notCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, 3
      jne fwd(slowLbl)
      mov edx, [rax + offCellShapeId]
      mov r8, [r12 + offCodeFeedback]
      mov r9d, siteOff
      add r8, r9
      cmp edx, [r8 + offSiteFeedbackPropIcShape]
      jne fwd(accLbl)
      mov r10, [r8 + offSiteFeedbackPropIcGetter]
      test r10, r10
      jnz fwd(accLbl)
      mov ecx, [r8 + offSiteFeedbackPropIcOffset]
      test ecx, ecx
      js fwd(inhLbl)
      cmp ecx, [rax + offObjectSlotCount]
      jae fwd(inhLbl)
      mov rdx, [rax + offObjectSlots]
      mov rdx, [rdx + rcx*8]
      mov [rbx + dDst], rdx
      jmp fwd(doneLbl)
    a.localLabel(inhLbl)
    # Inherited-data guard: direct prototype shape + live slot
    # load (correct even when the slot value was reassigned).
    dynasm a:
      arch x64
      mov r9, [r13 + offExecRt]
      mov r9, [r9 + offRuntimeShapes]
      mov r9, [r9 + rdx*8]
      mov r9, [r9 + offShapePrototype]
      test r9, r11
      jnz fwd(slowLbl)
      test r9, r9
      jz fwd(slowLbl)
      cmp byte [r9 + offCellKind], 3
      jne fwd(slowLbl)
      mov edx, [r9 + offCellShapeId]
      cmp edx, [r8 + offSiteFeedbackPropIcProtoShape]
      jne fwd(slowLbl)
      mov ecx, [r8 + offSiteFeedbackPropIcProtoOffset]
      test ecx, ecx
      js fwd(slowLbl)
      cmp ecx, [r9 + offObjectSlotCount]
      jae fwd(slowLbl)
      mov rdx, [r9 + offObjectSlots]
      mov rdx, [rdx + rcx*8]
      mov [rbx + dDst], rdx
      jmp fwd(doneLbl)
    a.localLabel(accLbl)
    # Accessor guard: receiver shape (edx) -> shape prototype ->
    # descriptor at the learned offset -> getter identity vs
    # feedback. Verified getter is staged into the dst slot for
    # jitAccessorCallHelper. Any mismatch takes the slow path.
    dynasm a:
      arch x64
      mov r9, [r13 + offExecRt]
      mov r9, [r9 + offRuntimeShapes]
      mov r9, [r9 + rdx*8]
      mov r9, [r9 + offShapePrototype]
      test r9, r11
      jnz fwd(slowLbl)
      test r9, r9
      jz fwd(slowLbl)
      cmp byte [r9 + offCellKind], 3
      jne fwd(slowLbl)
      mov ecx, [r8 + offSiteFeedbackPropIcOffset]
      test ecx, ecx
      js fwd(slowLbl)
      cmp ecx, [r9 + offObjectSlotCount]
      jae fwd(slowLbl)
      mov rdx, [r9 + offObjectSlots]
      mov rdx, [rdx + rcx*8]
      test rdx, r11
      jnz fwd(slowLbl)
      cmp byte [rdx + offCellKind], 11
      jne fwd(slowLbl)
      mov rax, [rdx + offAccessorGet]
      cmp rax, [r8 + offSiteFeedbackPropIcGetter]
      jne fwd(slowLbl)
      mov [rbx + dDst], rax
    emitCall5(a, cast[pointer](jitAccessorCallHelper), pc32)
    dynasm a:
      arch x64
      test eax, eax
      jnz fwd("jitEpi")
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    emitCall5(a, cast[pointer](jitGetPropertySlowHelper), pc32)
    dynasm a:
      arch x64
      test eax, eax
      jnz fwd("jitEpi")
    a.localLabel(doneLbl)
  elif defined(arm64):
    armLoadImm64X10(a, notCellMaskU)
    armLoadImm64X12(a, uint64(siteOff))
    dynasm a:
      arch aarch64
      ldr x9, [x19, dBase]
      tst x9, x10
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w10, [x9, offCellKind]
      cmp w10, 3
      b.ne fwd(slowLbl)
      ldr w10, [x9, offCellShapeId]
      ldr x11, [x20, offCodeFeedback]
      add x11, x11, x12
      ldr w12, [x11, offSiteFeedbackPropIcShape]
      cmp w10, w12
      b.ne fwd(accLbl)
      ldr x13, [x11, offSiteFeedbackPropIcGetter]
      cbz x13, fwd(dataLbl)
      b fwd(accLbl)
    a.localLabel(dataLbl)
    dynasm a:
      arch aarch64
      ldr w12, [x11, offSiteFeedbackPropIcOffset]
      cmp w12, 0
      b.lt fwd(inhLbl)
      ldr w13, [x9, offObjectSlotCount]
      cmp w12, w13
      b.ge fwd(inhLbl)
      ldr x13, [x9, offObjectSlots]
      lsl x12, x12, 3
      add x13, x13, x12
      ldr x13, [x13]
      str x13, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(inhLbl)
    dynasm a:
      arch aarch64
      ldr x13, [x21, offExecRt]
      ldr x13, [x13, offRuntimeShapes]
      lsl x14, x10, 3
      add x13, x13, x14
      ldr x13, [x13]
      ldr x13, [x13, offShapePrototype]
    armLoadImm64X10(a, notCellMaskU)
    dynasm a:
      arch aarch64
      tst x13, x10
      b.ne fwd(slowLbl)
      cbz x13, fwd(slowLbl)
      ldrb w14, [x13, offCellKind]
      cmp w14, 3
      b.ne fwd(slowLbl)
      ldr w14, [x13, offCellShapeId]
      ldr w12, [x11, offSiteFeedbackPropIcProtoShape]
      cmp w14, w12
      b.ne fwd(slowLbl)
      ldr w12, [x11, offSiteFeedbackPropIcProtoOffset]
      cmp w12, 0
      b.lt fwd(slowLbl)
      ldr w14, [x13, offObjectSlotCount]
      cmp w12, w14
      b.ge fwd(slowLbl)
      ldr x13, [x13, offObjectSlots]
      lsl x12, x12, 3
      add x13, x13, x12
      ldr x13, [x13]
      str x13, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(accLbl)
    dynasm a:
      arch aarch64
      ldr x13, [x21, offExecRt]
      ldr x13, [x13, offRuntimeShapes]
      lsl x14, x10, 3
      add x13, x13, x14
      ldr x13, [x13]
      ldr x13, [x13, offShapePrototype]
    armLoadImm64X10(a, notCellMaskU)
    dynasm a:
      arch aarch64
      tst x13, x10
      b.ne fwd(slowLbl)
      cbz x13, fwd(slowLbl)
      ldrb w14, [x13, offCellKind]
      cmp w14, 3
      b.ne fwd(slowLbl)
      ldr w12, [x11, offSiteFeedbackPropIcOffset]
      cmp w12, 0
      b.lt fwd(slowLbl)
      ldr w14, [x13, offObjectSlotCount]
      cmp w12, w14
      b.ge fwd(slowLbl)
      ldr x13, [x13, offObjectSlots]
      lsl x12, x12, 3
      add x13, x13, x12
      ldr x13, [x13]
      tst x13, x10
      b.ne fwd(slowLbl)
      ldrb w14, [x13, offCellKind]
      cmp w14, 11
      b.ne fwd(slowLbl)
      ldr x13, [x13, offAccessorGet]
      ldr x14, [x11, offSiteFeedbackPropIcGetter]
      cmp x13, x14
      b.ne fwd(slowLbl)
      str x13, [x19, dDst]
    emitCall5(a, cast[pointer](jitAccessorCallHelper), pc32)
    dynasm a:
      arch aarch64
      cbnz w0, fwd("jitEpi")
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    emitCall5(a, cast[pointer](jitGetPropertySlowHelper), pc32)
    dynasm a:
      arch aarch64
      cbnz w0, fwd("jitEpi")
    a.localLabel(doneLbl)

proc emitLoadCapture(a: var Assembler, instr: Instr, pc: int) =
  ## Baseline `opLoadCapture`: shape-guarded own-slot load from
  ## the env object (feedback taught by jitLoadCaptureHelper);
  ## misses take the slow helper, which mirrors the generic
  ## hook's semantics (prototype-chain lookup).
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("lcS", pc)
  let doneLbl = makeLabelName("lcD", pc)
  let dBase = int(instr.a) * 8
  let dDst = int(instr.dst) * 8
  let siteOff = int32(int(instr.site) * siteFeedbackSize)
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dBase]
      movabs r11, notCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, 3
      jne fwd(slowLbl)
      mov edx, [rax + offCellShapeId]
      mov r8, [r12 + offCodeFeedback]
      mov r9d, siteOff
      add r8, r9
      cmp edx, [r8 + offSiteFeedbackPropIcShape]
      jne fwd(slowLbl)
      mov ecx, [r8 + offSiteFeedbackPropIcOffset]
      test ecx, ecx
      js fwd(slowLbl)
      cmp ecx, [rax + offObjectSlotCount]
      jae fwd(slowLbl)
      mov rdx, [rax + offObjectSlots]
      mov rdx, [rdx + rcx*8]
      mov [rbx + dDst], rdx
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    emitCall5(a, cast[pointer](jitLoadCaptureHelper), pc32)
    dynasm a:
      arch x64
      test eax, eax
      jnz fwd("jitEpi")
    a.localLabel(doneLbl)
  elif defined(arm64):
    armLoadImm64X10(a, notCellMaskU)
    armLoadImm64X12(a, uint64(siteOff))
    dynasm a:
      arch aarch64
      ldr x9, [x19, dBase]
      tst x9, x10
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w10, [x9, offCellKind]
      cmp w10, 3
      b.ne fwd(slowLbl)
      ldr w10, [x9, offCellShapeId]
      ldr x11, [x20, offCodeFeedback]
      add x11, x11, x12
      ldr w12, [x11, offSiteFeedbackPropIcShape]
      cmp w10, w12
      b.ne fwd(slowLbl)
      ldr w12, [x11, offSiteFeedbackPropIcOffset]
      cmp w12, 0
      b.lt fwd(slowLbl)
      ldr w13, [x9, offObjectSlotCount]
      cmp w12, w13
      b.ge fwd(slowLbl)
      ldr x13, [x9, offObjectSlots]
      lsl x12, x12, 3
      add x13, x13, x12
      ldr x13, [x13]
      str x13, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    emitCall5(a, cast[pointer](jitLoadCaptureHelper), pc32)
    dynasm a:
      arch aarch64
      cbnz w0, fwd("jitEpi")
    a.localLabel(doneLbl)

proc emitSetProperty(a: var Assembler, instr: Instr, pc: int) =
  let pc32 = int32(pc)
  let slowLbl = makeLabelName("spS", pc)
  let doneLbl = makeLabelName("spD", pc)
  let parentLbl = makeLabelName("spP", pc)
  let dBase = int(instr.a) * 8
  let dVal = int(instr.dst) * 8
  let siteOff = int32(int(instr.site) * siteFeedbackSize)
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dBase]
      movabs r11, notCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, 3
      jne fwd(slowLbl)
      mov edx, [rax + offCellShapeId]
      mov r8, [r12 + offCodeFeedback]
      mov r9d, siteOff
      add r8, r9
      cmp edx, [r8 + offSiteFeedbackPropIcShape]
      jne fwd(parentLbl)
      mov ecx, [r8 + offSiteFeedbackPropIcOffset]
      test ecx, ecx
      js fwd(parentLbl)
      cmp ecx, [rax + offObjectSlotCount]
      jae fwd(parentLbl)
      mov rdx, [rax + offObjectSlots]
      mov r10, [rbx + dVal]
      mov [rdx + rcx*8], r10
      jmp fwd(doneLbl)
    a.localLabel(parentLbl)
    dynasm a:
      arch x64
      mov edx, [rax + offCellShapeId]
      cmp edx, [r8 + offSiteFeedbackPropIcParentShape]
      jne fwd(slowLbl)
      mov ecx, [rax + offObjectSlotCount]
      cmp ecx, [rax + offObjectCapacity]
      jae fwd(slowLbl)
      mov edx, [r8 + offSiteFeedbackPropIcShape]
      mov r10, [rbx + dVal]
      mov r9, [rax + offObjectSlots]
      mov [r9 + rcx*8], r10
      inc rcx
      mov [rax + offObjectSlotCount], ecx
      mov [rax + offCellShapeId], edx
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    emitCall5(a, cast[pointer](jitSetPropertySlowHelper), pc32)
    dynasm a:
      arch x64
      test eax, eax
      jnz fwd("jitEpi")
    a.localLabel(doneLbl)
  elif defined(arm64):
    armLoadImm64X10(a, notCellMaskU)
    armLoadImm64X12(a, uint64(siteOff))
    dynasm a:
      arch aarch64
      ldr x9, [x19, dBase]
      tst x9, x10
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w10, [x9, offCellKind]
      cmp w10, 3
      b.ne fwd(slowLbl)
      ldr w10, [x9, offCellShapeId]
      ldr x11, [x20, offCodeFeedback]
      add x11, x11, x12
      ldr w12, [x11, offSiteFeedbackPropIcShape]
      cmp w10, w12
      b.ne fwd(parentLbl)
      ldr w12, [x11, offSiteFeedbackPropIcOffset]
      cmp w12, 0
      b.lt fwd(parentLbl)
      ldr w13, [x9, offObjectSlotCount]
      cmp w12, w13
      b.ge fwd(parentLbl)
      ldr x13, [x9, offObjectSlots]
      ldr x14, [x19, dVal]
      lsl x12, x12, 3
      add x13, x13, x12
      str x14, [x13]
      b fwd(doneLbl)
    a.localLabel(parentLbl)
    dynasm a:
      arch aarch64
      ldr w10, [x9, offCellShapeId]
      ldr w12, [x11, offSiteFeedbackPropIcParentShape]
      cmp w10, w12
      b.ne fwd(slowLbl)
      ldr w12, [x9, offObjectSlotCount]
      ldr w13, [x9, offObjectCapacity]
      cmp w12, w13
      b.ge fwd(slowLbl)
      ldr w10, [x11, offSiteFeedbackPropIcShape]
      ldr x13, [x9, offObjectSlots]
      ldr x14, [x19, dVal]
      lsl x12, x12, 3
      add x13, x13, x12
      str x14, [x13]
      ldr w12, [x9, offObjectSlotCount]
      add w12, w12, 1
      str w12, [x9, offObjectSlotCount]
      str w10, [x9, offCellShapeId]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    emitCall5(a, cast[pointer](jitSetPropertySlowHelper), pc32)
    dynasm a:
      arch aarch64
      cbnz w0, fwd("jitEpi")
    a.localLabel(doneLbl)

proc emitPushHandler(a: var Assembler, instr: Instr) =
  let catchSlot = int32(instr.a)
  let catchPc = int32(instr.imm)
  let fnAddr = cast[int64](cast[pointer](jitPushHandlerHelper))
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, r13
        mov rdx, r12
        mov r8, r14
        mov r9d, catchSlot
        mov [rsp + 32], catchPc
        movabs rax, fnAddr
        call rax
    else:
      dynasm a:
        arch x64
        mov rdi, r13
        mov rsi, r12
        mov rdx, r14
        mov ecx, catchSlot
        mov r8d, catchPc
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    # Dynasm AArch64 `mov` immediates must fit one 16-bit slice;
    # the finally catchSlot carries a sign-bit encoding, so load
    # both 32-bit args as movz/movk pairs instead.
    let csU = uint32(catchSlot)
    let csLo = int(csU and 0xFFFF'u32)
    let csHi = int((csU shr 16) and 0xFFFF'u32)
    let cpU = uint32(catchPc)
    let cpLo = int(cpU and 0xFFFF'u32)
    let cpHi = int((cpU shr 16) and 0xFFFF'u32)
    let u = cast[uint64](fnAddr)
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      mov x0, x21
      mov x1, x20
      mov x2, x22
      movz w9, csLo
      movk w9, csHi, lsl, 16
      mov w3, w9
      movz w4, cpLo
      movk w4, cpHi, lsl, 16
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48
      blr x16

proc emitHandlerEpilogue(a: var Assembler) =
  let throwFn = cast[int64](cast[pointer](jitThrowCatchHelper))
  let popFn = cast[int64](cast[pointer](jitPopFrameHandlersHelper))
  when defined(amd64):
    let skipCatch = makeLabelName("heSkip", 0)
    let noCatch = makeLabelName("heNo", 0)
    when defined(windows):
      dynasm a:
        arch x64
        cmp eax, runUncaughtThrow
        jne fwd(skipCatch)
        mov r9, [r15 + offEntryOut]
        mov r9, [r9]
        mov rcx, r13
        mov rdx, r12
        mov r8, r14
        movabs rax, throwFn
        call rax
        test eax, eax
        js fwd(noCatch)
        mov rcx, [r12 + offCodeJitCode]
        mov rcx, [rcx + offJitCodePcTable]
        mov rcx, [rcx + rax*8]
        jmp rcx
      a.localLabel(noCatch)
      dynasm a:
        arch x64
        mov eax, runUncaughtThrow
      a.localLabel(skipCatch)
      dynasm a:
        arch x64
        mov r15d, eax
        mov rcx, r13
        mov rdx, r12
        mov r8, r14
        `xor` r9d, r9d
        movabs rax, popFn
        call rax
        mov eax, r15d
    else:
      dynasm a:
        arch x64
        cmp eax, runUncaughtThrow
        jne fwd(skipCatch)
        mov rcx, [r15 + offEntryOut]
        mov rcx, [rcx]
        mov rdi, r13
        mov rsi, r12
        mov rdx, r14
        movabs rax, throwFn
        call rax
        test eax, eax
        js fwd(noCatch)
        mov rcx, [r12 + offCodeJitCode]
        mov rcx, [rcx + offJitCodePcTable]
        mov rcx, [rcx + rax*8]
        jmp rcx
      a.localLabel(noCatch)
      dynasm a:
        arch x64
        mov eax, runUncaughtThrow
      a.localLabel(skipCatch)
      dynasm a:
        arch x64
        mov r15d, eax
        mov rdi, r13
        mov rsi, r12
        mov rdx, r14
        `xor` ecx, ecx
        movabs rax, popFn
        call rax
        mov eax, r15d
  elif defined(arm64):
    let skipCatch = makeLabelName("heSkip", 0)
    let noCatch = makeLabelName("heNo", 0)
    dynasm a:
      arch aarch64
      cmp w0, runUncaughtThrow
      b.ne fwd(skipCatch)
      ldr x9, [x23, offEntryOut]
      ldr x3, [x9]
      mov x0, x21
      mov x1, x20
      mov x2, x22
    armLoadImm64X16(a, cast[uint64](throwFn))
    dynasm a:
      arch aarch64
      blr x16
      cmp w0, 0
      b.lt fwd(noCatch)
      ldr x9, [x20, offCodeJitCode]
      ldr x9, [x9, offJitCodePcTable]
      ldr x9, [x9, x0, lsl, 3]
      br x9
    a.localLabel(noCatch)
    dynasm a:
      arch aarch64
      mov w0, runUncaughtThrow
    a.localLabel(skipCatch)
    dynasm a:
      arch aarch64
      mov w23, w0
      mov x0, x21
      mov x1, x20
      mov x2, x22
      mov x3, 0
    armLoadImm64X16(a, cast[uint64](popFn))
    dynasm a:
      arch aarch64
      blr x16
      mov w0, w23

proc emitInstr(a: var Assembler, cb: CodeBlock, pc: int, instr: Instr,
    stringAdd: bool = false, exec: JitExec = nil) =
  let pc32 = int32(pc)
  case instr.op
  of opNop:
    discard
  of opLoadEmpty:
    if instr.dst < 0:
      emitFallback(a, pc32)
    else:
      let dDst = int(instr.dst) * 8
      when defined(amd64):
        dynasm a:
          arch x64
          mov qword [rbx + dDst], 0
      elif defined(arm64):
        dynasm a:
          arch aarch64
          movz x9, 0
          str x9, [x19, dDst]
  of opMove:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      let dDst = int(instr.dst) * 8
      let dA = int(instr.a) * 8
      when defined(amd64):
        dynasm a:
          arch x64
          mov rax, [rbx + dA]
          mov [rbx + dDst], rax
      elif defined(arm64):
        dynasm a:
          arch aarch64
          ldr x9, [x19, dA]
          str x9, [x19, dDst]
  of opLoadInt32:
    if instr.dst < 0:
      emitFallback(a, pc32)
    else:
      let bits = numberTagU or uint64(uint32(int32(instr.imm)))
      let dDst = int(instr.dst) * 8
      when defined(amd64):
        dynasm a:
          arch x64
          movabs rax, cast[int64](bits)
          mov [rbx + dDst], rax
      elif defined(arm64):
        armLoadImm64X9(a, bits)
        dynasm a:
          arch aarch64
          str x9, [x19, dDst]
  of opLoadConst:
    if instr.dst < 0 or instr.imm < 0 or
        instr.imm >= int64(cb.constantCount):
      emitFallback(a, pc32)
    else:
      let dDst = int(instr.dst) * 8
      let idx = int32(instr.imm)
      when defined(amd64):
        dynasm a:
          arch x64
          mov rax, [r12 + offCodeConstants]
          mov ecx, idx
          mov rax, [rax + rcx*8]
          mov [rbx + dDst], rax
      elif defined(arm64):
        dynasm a:
          arch aarch64
          ldr x9, [x20, offCodeConstants]
          mov x10, idx
          ldr x9, [x9, x10, lsl, 3]
          str x9, [x19, dDst]
  of opLoadGlobal:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      let dDst = int(instr.dst) * 8
      let slot = int32(instr.a)
      let slowLbl = makeLabelName("gLS", pc)
      let doneLbl = makeLabelName("gLD", pc)
      when defined(amd64):
        dynasm a:
          arch x64
          mov rax, [r12 + offCodeModule]
          test rax, rax
          jz fwd(slowLbl)
          mov ecx, [rax + offModuleGlobalCount]
          cmp ecx, slot
          jbe fwd(slowLbl)
          mov rdx, [rax + offModuleGlobals]
          mov ecx, slot
          mov rax, [rdx + rcx*8]
          mov [rbx + dDst], rax
          jmp fwd(doneLbl)
      elif defined(arm64):
        dynasm a:
          arch aarch64
          ldr x9, [x20, offCodeModule]
          cbz x9, fwd(slowLbl)
          ldr w10, [x9, offModuleGlobalCount]
          mov w11, slot
          cmp w10, w11
          b.ls fwd(slowLbl)
          ldr x9, [x9, offModuleGlobals]
          mov w10, slot
          ldr x9, [x9, x10, lsl, 3]
          str x9, [x19, dDst]
          b fwd(doneLbl)
      a.localLabel(slowLbl)
      emitFallback(a, pc32)
      a.localLabel(doneLbl)
  of opStoreGlobal:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      let dSrc = int(instr.dst) * 8
      let slot = int32(instr.a)
      let slowLbl = makeLabelName("gSS", pc)
      let doneLbl = makeLabelName("gSD", pc)
      when defined(amd64):
        dynasm a:
          arch x64
          mov rax, [r12 + offCodeModule]
          test rax, rax
          jz fwd(slowLbl)
          mov ecx, [rax + offModuleGlobalCount]
          cmp ecx, slot
          jbe fwd(slowLbl)
          mov rdx, [rax + offModuleGlobals]
          mov rax, [rbx + dSrc]
          mov ecx, slot
          mov [rdx + rcx*8], rax
          jmp fwd(doneLbl)
      elif defined(arm64):
        dynasm a:
          arch aarch64
          ldr x9, [x20, offCodeModule]
          cbz x9, fwd(slowLbl)
          ldr w10, [x9, offModuleGlobalCount]
          mov w11, slot
          cmp w10, w11
          b.ls fwd(slowLbl)
          ldr x9, [x9, offModuleGlobals]
          ldr x11, [x19, dSrc]
          mov w10, slot
          str x11, [x9, x10, lsl, 3]
          b fwd(doneLbl)
      a.localLabel(slowLbl)
      emitFallback(a, pc32)
      a.localLabel(doneLbl)
  of opLoadModuleGlobal:
    if instr.dst < 0 or instr.a < 0 or instr.imm < 0 or
        instr.imm > int64(high(uint32)):
      emitFallback(a, pc32)
    else:
      let dDst = int(instr.dst) * 8
      let slot = int32(instr.a)
      let modId = int32(instr.imm)
      let slowLbl = makeLabelName("mgLS", pc)
      let doneLbl = makeLabelName("mgLD", pc)
      when defined(amd64):
        dynasm a:
          arch x64
          mov r8, [r13 + offExecRt]
          test r8, r8
          jz fwd(slowLbl)
          mov eax, [r8 + offRuntimeModuleLen]
          mov r9d, modId
          cmp eax, r9d
          jbe fwd(slowLbl)
          mov r8, [r8 + offRuntimeModules]
          mov eax, modId
          mov r8, [r8 + rax*8]
          test r8, r8
          jz fwd(slowLbl)
          mov eax, [r8 + offModuleGlobalCount]
          cmp eax, slot
          jbe fwd(slowLbl)
          mov r8, [r8 + offModuleGlobals]
          mov eax, slot
          mov rax, [r8 + rax*8]
          mov [rbx + dDst], rax
          jmp fwd(doneLbl)
      elif defined(arm64):
        dynasm a:
          arch aarch64
          ldr x9, [x21, offExecRt]
          cbz x9, fwd(slowLbl)
          ldr w10, [x9, offRuntimeModuleLen]
          mov w11, modId
          cmp w10, w11
          b.ls fwd(slowLbl)
          ldr x9, [x9, offRuntimeModules]
          mov w10, modId
          ldr x9, [x9, x10, lsl, 3]
          cbz x9, fwd(slowLbl)
          ldr w10, [x9, offModuleGlobalCount]
          mov w11, slot
          cmp w10, w11
          b.ls fwd(slowLbl)
          ldr x9, [x9, offModuleGlobals]
          mov w10, slot
          ldr x9, [x9, x10, lsl, 3]
          str x9, [x19, dDst]
          b fwd(doneLbl)
      a.localLabel(slowLbl)
      emitFallback(a, pc32)
      a.localLabel(doneLbl)
  of opStoreModuleGlobal:
    if instr.dst < 0 or instr.a < 0 or instr.imm < 0 or
        instr.imm > int64(high(uint32)):
      emitFallback(a, pc32)
    else:
      let dSrc = int(instr.dst) * 8
      let slot = int32(instr.a)
      let modId = int32(instr.imm)
      let slowLbl = makeLabelName("mgSS", pc)
      let doneLbl = makeLabelName("mgSD", pc)
      when defined(amd64):
        dynasm a:
          arch x64
          mov r8, [r13 + offExecRt]
          test r8, r8
          jz fwd(slowLbl)
          mov eax, [r8 + offRuntimeModuleLen]
          mov r9d, modId
          cmp eax, r9d
          jbe fwd(slowLbl)
          mov r8, [r8 + offRuntimeModules]
          mov eax, modId
          mov r8, [r8 + rax*8]
          test r8, r8
          jz fwd(slowLbl)
          mov eax, [r8 + offModuleGlobalCount]
          cmp eax, slot
          jbe fwd(slowLbl)
          mov r8, [r8 + offModuleGlobals]
          mov rax, [rbx + dSrc]
          mov ecx, slot
          mov [r8 + rcx*8], rax
          jmp fwd(doneLbl)
      elif defined(arm64):
        dynasm a:
          arch aarch64
          ldr x9, [x21, offExecRt]
          cbz x9, fwd(slowLbl)
          ldr w10, [x9, offRuntimeModuleLen]
          mov w11, modId
          cmp w10, w11
          b.ls fwd(slowLbl)
          ldr x9, [x9, offRuntimeModules]
          mov w10, modId
          ldr x9, [x9, x10, lsl, 3]
          cbz x9, fwd(slowLbl)
          ldr w10, [x9, offModuleGlobalCount]
          mov w11, slot
          cmp w10, w11
          b.ls fwd(slowLbl)
          ldr x9, [x9, offModuleGlobals]
          ldr x11, [x19, dSrc]
          mov w10, slot
          str x11, [x9, x10, lsl, 3]
          b fwd(doneLbl)
      a.localLabel(slowLbl)
      emitFallback(a, pc32)
      a.localLabel(doneLbl)
  of opAddInt32, opSubInt32, opMulInt32, opDivInt32, opModInt32:
    if instr.dst < 0 or instr.a < 0 or instr.b < 0:
      emitFallback(a, pc32)
    else:
      emitIntArith(a, instr, pc)
  of opAddNumber, opSubNumber, opMulNumber, opDivNumber, opModNumber:
    if instr.dst < 0 or instr.a < 0 or instr.b < 0:
      emitFallback(a, pc32)
    else:
      emitNumberArith(a, instr, pc, stringAdd)
  of opAddNumberImm, opSubNumberImm, opMulNumberImm, opDivNumberImm,
      opModNumberImm:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitNumberArith(a, instr, pc, false, true)
  of opJumpIfLtImm, opJumpIfLeImm, opJumpIfGtImm, opJumpIfGeImm,
      opJumpIfEqImm, opJumpIfNeImm:
    if instr.a < 0 or instr.dst < 0:
      emitFallback(a, pc32)
    else:
      emitFusedCmpBranch(a, instr, pc)
  of opJumpIfLt, opJumpIfLe, opJumpIfGt, opJumpIfGe, opJumpIfEq,
      opJumpIfNe:
    if instr.a < 0 or instr.b < 0 or instr.dst < 0:
      emitFallback(a, pc32)
    else:
      emitFusedCmpBranch(a, instr, pc)
  of opBitAnd, opBitOr, opBitXor, opShl, opShr, opUShr:
    if instr.dst < 0 or instr.a < 0 or instr.b < 0:
      emitFallback(a, pc32)
    else:
      emitNumberBitwise(a, instr, pc)
  of opBitNot:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitBitNot(a, instr, pc)
  of opNegNumber:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitNegNumber(a, instr, pc)
  of opNot:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitLogicalNot(a, instr, pc)
  of opTypeof:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitTypeof(a, instr, pc)
  of opCustom:
    # Registered kinds bake at compile time; anything else takes
    # the extension slow path (hook fallthrough) as before.
    if instr.dst < 0:
      emitFallback(a, pc32)
    else:
      var customKind = ckEntryThis
      var customFound = false
      if exec != nil and exec.rt != nil:
        let co = findCustomOp(exec.rt, instr.key)
        customFound = co.found
        customKind = co.kind
      if customFound and customKind == ckEntryThis:
        emitEntryThisLoad(a, instr, pc)
      elif customFound and customKind == ckEntryCallee:
        emitEntryCalleeLoad(a, instr, pc)
      else:
        emitExtensionSlow(a, pc32)
  of opEq, opNe, opLt, opLe, opGt, opGe:
    if instr.dst < 0 or instr.a < 0 or instr.b < 0:
      emitFallback(a, pc32)
    else:
      emitNumberCmp(a, instr, pc)
  of opIsNumber:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitIsNumber(a, instr, pc)
  of opJump:
    emitJmpToPc(a, int(instr.imm), pc)
  of opJumpIfFalse, opJumpIfTrue:
    if instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitTruthyResult(a, instr.a, pc)
      if instr.op == opJumpIfTrue:
        emitBranchToPc(a, bkNonZero, int(instr.imm), pc)
      else:
        emitBranchToPc(a, bkZero, int(instr.imm), pc)
  of opReturn:
    let dA = if instr.a >= 0: int(instr.a) * 8 else: -1
    when defined(amd64):
      if dA >= 0:
        dynasm a:
          arch x64
          mov rax, [rbx + dA]
      else:
        dynasm a:
          arch x64
          `xor` eax, eax
      dynasm a:
        arch x64
        mov rcx, [r15 + offEntryOut]
        mov [rcx], rax
        mov eax, runReturn
        jmp fwd("jitEpi")
    elif defined(arm64):
      if dA >= 0:
        dynasm a:
          arch aarch64
          ldr x9, [x19, dA]
      else:
        dynasm a:
          arch aarch64
          movz x9, 0
      dynasm a:
        arch aarch64
        ldr x10, [x23, offEntryOut]
        str x9, [x10]
        mov w0, runReturn
        b fwd("jitEpi")
  of opHalt:
    when defined(amd64):
      dynasm a:
        arch x64
        mov rcx, [r15 + offEntryOut]
        mov qword [rcx], 0
        mov eax, runDone
        jmp fwd("jitEpi")
    elif defined(arm64):
      dynasm a:
        arch aarch64
        ldr x10, [x23, offEntryOut]
        movz x9, 0
        str x9, [x10]
        mov w0, runDone
        b fwd("jitEpi")
  of opPushHandler:
    if instr.imm < 0 or instr.a == -1:
      emitFallback(a, pc32)
    else:
      emitPushHandler(a, instr)
  of opPopHandler:
    emitCall4(a, cast[pointer](jitPopHandlerHelper), pc32)
  of opThrow:
    if instr.a < 0:
      emitFallback(a, pc32)
    else:
      let dA = int(instr.a) * 8
      when defined(amd64):
        dynasm a:
          arch x64
          mov rax, [rbx + dA]
          mov rcx, [r15 + offEntryOut]
          mov [rcx], rax
          mov eax, runUncaughtThrow
          jmp fwd("jitEpi")
      elif defined(arm64):
        dynasm a:
          arch aarch64
          ldr x9, [x19, dA]
          ldr x10, [x23, offEntryOut]
          str x9, [x10]
          mov w0, runUncaughtThrow
          b fwd("jitEpi")
  of opLoopHint:
    let amount = if instr.imm > 0: int32(instr.imm) else: 1'i32
    let skipLbl = makeLabelName("lhS", pc)
    when defined(amd64):
      dynasm a:
        arch x64
        mov eax, [r12 + offCodeTierCounter]
        add eax, amount
        mov [r12 + offCodeTierCounter], eax
        cmp eax, 0
        jl fwd(skipLbl)
      emitCall5(a, cast[pointer](jitOptTierCheckHelper), pc32)
      dynasm a:
        arch x64
        test eax, eax
        jnz fwd("jitEpi")
      a.localLabel(skipLbl)
    elif defined(arm64):
      dynasm a:
        arch aarch64
        ldr w9, [x20, offCodeTierCounter]
        add w9, w9, amount
        str w9, [x20, offCodeTierCounter]
        cmp w9, 0
        b.lt fwd(skipLbl)
      emitCall5(a, cast[pointer](jitOptTierCheckHelper), pc32)
      dynasm a:
        arch aarch64
        cbnz w0, fwd("jitEpi")
      a.localLabel(skipLbl)
  of opCall:
    emitCallOp(a, pc32)
  of opCallHost:
    if instr.dst < 0 or instr.a < 0 or instr.imm < 0 or
        (instr.imm > 0 and (instr.b < 0 or
          int(instr.b) + int(instr.imm) > int(cb.unlinked.frameSize))):
      emitFallback(a, pc32)
    else:
      emitCallHostFast(a, instr, pc)
  of opGetLength:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitGetLength(a, instr, pc)
  of opGetIndex:
    if instr.dst < 0 or instr.a < 0 or instr.b < 0:
      emitFallback(a, pc32)
    else:
      emitGetIndex(a, instr, pc)
  of opSetIndex:
    if instr.dst < 0 or instr.a < 0 or instr.b < 0:
      emitFallback(a, pc32)
    else:
      emitSetIndex(a, instr, pc)
  of opGetProperty:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitGetProperty(a, instr, pc)
  of opSetProperty:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitSetProperty(a, instr, pc)
  of opLoadCapture:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitLoadCapture(a, instr, pc)
  of opNewObject:
    if instr.dst < 0:
      emitFallback(a, pc32)
    else:
      emitNamedOpCall(a, cast[pointer](jitNewObjectHelper), pc32)
  of opNewArray:
    if instr.dst < 0:
      emitFallback(a, pc32)
    else:
      emitNamedOpCall(a, cast[pointer](jitNewArrayHelper), pc32)
  of opNewFunction:
    if instr.dst < 0:
      emitFallback(a, pc32)
    else:
      emitNamedOpCall(a, cast[pointer](jitNewFunctionHelper), pc32)
  of opNewEnvScope:
    if instr.dst < 0:
      emitFallback(a, pc32)
    else:
      emitNamedOpCall(a, cast[pointer](jitNewEnvScopeHelper), pc32)
  of opStoreCapture:
    if instr.dst < 0 or instr.a < 0:
      emitFallback(a, pc32)
    else:
      emitNamedOpCall(a, cast[pointer](jitStoreCaptureHelper), pc32)
  of opExtension:
    emitExtensionSlow(a, pc32)
  else:
    if uint16(instr.op) >= 1000'u16:
      emitExtensionSlow(a, pc32)
    else:
      emitFallback(a, pc32)

proc hasHandlerOps(cb: CodeBlock): bool =
  if cb == nil or cb.unlinked == nil:
    return true
  for i in 0 ..< cb.unlinked.instrCount:
    let op = cb.unlinked.instrs[i].op
    if op == opPushHandler or op == opPopHandler or op == opThrow:
      return true
  false

proc compileBaseline*(cb: CodeBlock, exec: JitExec = nil): JitCode =
  ## Compile one code block to Baseline native code. Returns nil when the
  ## block is empty or the current CPU is unsupported.
  if cb == nil or cb.unlinked == nil or cb.unlinked.instrCount <= 0:
    return nil
  let hasHandlers = hasHandlerOps(cb)
  let stringAdd = exec != nil and exec.hooks.stringAddConcat
  when not defined(amd64) and not defined(arm64):
    return nil
  var a = initJitAssembler()
  let instrCount = cb.unlinked.instrCount
  let offsetsMem = alloc0(instrCount * sizeof(int))
  if offsetsMem == nil:
    return nil
  let offsets = cast[ptr UncheckedArray[int]](offsetsMem)
  emitPrologue(a)
  for pc in 0 ..< instrCount:
    offsets[pc] = int(a.offset())
    when defined(features.vancode.jitLogVerbose):
      let ins = cb.unlinked.instrs[pc]
      stderr.writeLine("jit compile cb=" & $cb.id & " pc=" & $pc &
        " off=" & $offsets[pc] & " op=" & $uint16(ins.op) &
        " dst=" & $ins.dst & " a=" & $ins.a & " b=" & $ins.b &
        " imm=" & $ins.imm)
    a.localLabel(pcLabel(pc))
    emitInstr(a, cb, pc, cb.unlinked.instrs[pc], stringAdd, exec)
  a.localLabel("jitEpi")
  if hasHandlers:
    emitHandlerEpilogue(a)
  emitEpilogue(a)
  var buf = a.finalize()
  let tableMem = alloc0(instrCount * sizeof(pointer))
  if tableMem == nil:
    dealloc(offsetsMem)
    destroy(buf)
    return nil
  let table = cast[ptr UncheckedArray[pointer]](tableMem)
  let base = cast[int](buf.mem)
  for i in 0 ..< instrCount:
    table[i] = cast[pointer](base + offsets[i])
  dealloc(offsetsMem)
  let jcMem = alloc0(sizeof(JitCodeObj))
  if jcMem == nil:
    dealloc(tableMem)
    destroy(buf)
    return nil
  result = cast[JitCode](jcMem)
  result.entry = buf.mem
  result.pcTable = table
  result.pcCount = int32(instrCount)
  result.frameSize = int32(cb.unlinked.frameSize)
  result.instrCount = int32(instrCount)
  result.hasHandlers = hasHandlers
  result.codeBuf = buf
