## Register-backend JIT emitter: slot-direct primitives for the
## register frontend's own JIT (one JIT per backend; the stack
## backend keeps `emit_nim.nim`). Every operation reads and writes
## frame slots under the frame base pointer (rbx on x64, x19 on
## ARM64) through scratch registers. There is no operand stack:
## bridge calls marshal slot values into argument registers per
## the host ABI and return through rax/x0.

when not defined(amd64) and not defined(arm64):
  {.error: "vancode register JIT emitter needs amd64 or arm64".}

import dynasm
import ../value
import ./jit_layout, ./jit_values

proc nregBridge2i2*(a: var Assembler, fn: pointer, sa, sb: int,
  imm1, imm2: int32)

proc nregLoad*(a: var Assembler, slot: int) =
  ## rax (x64) / x9 (ARM64) = frame slot value.
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + disp]
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]

proc nregStore*(a: var Assembler, slot: int) =
  ## Frame slot = rax (x64) / x9 (ARM64).
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov [rbx + disp], rax
  else:
    dynasm a:
      arch aarch64
      str x9, [x19, disp]

proc nregLoadPin*(a: var Assembler, slot: int, reg: int) =
  ## rax = pinned register `reg` (13/14/15, x64 only; ARM64 falls
  ## back to the slot load since pinning is x64-only for now).
  when defined(amd64):
    if reg == 13:
      dynasm a:
        arch x64
        mov rax, r13
    elif reg == 14:
      dynasm a:
        arch x64
        mov rax, r14
    elif reg == 15:
      dynasm a:
        arch x64
        mov rax, r15
    else:
      nregLoad(a, slot)
  else:
    nregLoad(a, slot)

proc nregPinFromRax*(a: var Assembler, reg: int) =
  ## Pinned register = rax (dual-write after nregStore).
  when defined(amd64):
    if reg == 13:
      dynasm a:
        arch x64
        mov r13, rax
    elif reg == 14:
      dynasm a:
        arch x64
        mov r14, rax
    elif reg == 15:
      dynasm a:
        arch x64
        mov r15, rax

proc nregPinLoadSlot*(a: var Assembler, slot: int, reg: int) =
  ## Pinned register = frame slot value (pin entry load).
  let disp = slot * 8
  when defined(amd64):
    if reg == 13:
      dynasm a:
        arch x64
        mov r13, [rbx + disp]
    elif reg == 14:
      dynasm a:
        arch x64
        mov r14, [rbx + disp]
    elif reg == 15:
      dynasm a:
        arch x64
        mov r15, [rbx + disp]

proc nregConst*(a: var Assembler, slot: int, imm: int64) =
  ## Frame slot = imm64 immediate, no register pressure beyond rax.
  let disp = slot * 8
  when defined(amd64):
    if imm >= -2147483648'i64 and imm <= 2147483647'i64:
      let small = imm.int32
      dynasm a:
        arch x64
        mov qword [rbx + disp], small
    else:
      dynasm a:
        arch x64
        movabs rax, imm
        mov [rbx + disp], rax
  else:
    let u = cast[uint64](imm)
    let lo = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x9, lo
      movk x9, p1, lsl, 16
      movk x9, p2, lsl, 32
      movk x9, p3, lsl, 48
      str x9, [x19, disp]

proc nregInc*(a: var Assembler, slot: int) =
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      inc qword [rbx + disp]
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]
      add x9, x9, 1
      str x9, [x19, disp]

proc nregDec*(a: var Assembler, slot: int) =
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      dec qword [rbx + disp]
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]
      sub x9, x9, 1
      str x9, [x19, disp]

proc nregBinInt*(a: var Assembler, op: int32, dst, sa, sb: int,
    pinA: int = 0, pinB: int = 0) =
  ## dst = sa `op` sb on raw slot bits. Op: 0 add, 1 sub, 2 mul,
  ## 3 div, 4 mod, 5 eq, 6 lt, 7 gt. Div/mod mirror the stack
  ## frontend's typed semantics exactly (idiv/sdiv on raw bits).
  ## pinA/pinB (13/14/15) read pinned operands from their home
  ## registers instead of memory; dst coherence is the caller's
  ## post-def reload.
  let dDst = dst * 8
  let dA = sa * 8
  let dB = sb * 8
  when defined(amd64):
    if pinA == 13:
      dynasm a:
        arch x64
        mov rax, r13
    elif pinA == 14:
      dynasm a:
        arch x64
        mov rax, r14
    elif pinA == 15:
      dynasm a:
        arch x64
        mov rax, r15
    else:
      dynasm a:
        arch x64
        mov rax, [rbx + dA]
    if pinB == 13:
      dynasm a:
        arch x64
        mov rcx, r13
    elif pinB == 14:
      dynasm a:
        arch x64
        mov rcx, r14
    elif pinB == 15:
      dynasm a:
        arch x64
        mov rcx, r15
    else:
      dynasm a:
        arch x64
        mov rcx, [rbx + dB]
    case op
    of 0:
      dynasm a:
        arch x64
        add rax, rcx
    of 1:
      dynasm a:
        arch x64
        sub rax, rcx
    of 2:
      dynasm a:
        arch x64
        imul rax, rcx
    of 3:
      dynasm a:
        arch x64
        cqo
        idiv rcx
    of 4:
      dynasm a:
        arch x64
        cqo
        idiv rcx
        mov rax, rdx
    of 5:
      dynasm a:
        arch x64
        cmp rax, rcx
        sete al
        movzx rax, al
    of 6:
      dynasm a:
        arch x64
        cmp rax, rcx
        setl al
        movzx rax, al
    else:
      dynasm a:
        arch x64
        cmp rax, rcx
        setg al
        movzx rax, al
    dynasm a:
      arch x64
      mov [rbx + dDst], rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, dA]
      ldr x10, [x19, dB]
    case op
    of 0:
      dynasm a:
        arch aarch64
        add x9, x9, x10
    of 1:
      dynasm a:
        arch aarch64
        sub x9, x9, x10
    of 2:
      dynasm a:
        arch aarch64
        mul x9, x9, x10
    of 3:
      dynasm a:
        arch aarch64
        sdiv x9, x9, x10
    of 4:
      dynasm a:
        arch aarch64
        sdiv x11, x9, x10
        msub x9, x11, x10, x9
    of 5:
      dynasm a:
        arch aarch64
        cmp x9, x10
        cset w9, eq
    of 6:
      dynasm a:
        arch aarch64
        cmp x9, x10
        cset w9, lt
    else:
      dynasm a:
        arch aarch64
        cmp x9, x10
        cset w9, gt
    dynasm a:
      arch aarch64
      str x9, [x19, dDst]

proc nregFloatBin*(a: var Assembler, op: int32, dst, sa, sb: int,
    aFloat, bFloat: bool, pc: int, tag: string,
    pinA: int = 0, pinB: int = 0, pinDst: int = 0) =
  ## dst = sa `op` sb on proven-raw numeric slots (floatDirect
  ## forms only; callers gate on encoded masks). Op numbering
  ## matches `emitDynFloatLane`: 0 sub, 1 mul, 2 div, 3 lt, 4 gt,
  ## 5 add, 6 eq, 8 mod (JS remainder). `aFloat`/`bFloat` select
  ## bits-move vs int-convert per operand. Unordered comparisons
  ## materialize false, exactly like the guarded lane.
  let dDst = dst * 8
  let dA = sa * 8
  let dB = sb * 8
  let zeroLbl = "rfZ" & $pc & tag
  let oneLbl = "rfO" & $pc & tag
  let doneLbl = "rfD" & $pc & tag
  when defined(amd64):
    if aFloat:
      if pinA == 13:
        dynasm a:
          arch x64
          movq xmm0, r13
      elif pinA == 14:
        dynasm a:
          arch x64
          movq xmm0, r14
      else:
        dynasm a:
          arch x64
          movsd xmm0, [rbx + dA]
    else:
      if pinA == 13:
        dynasm a:
          arch x64
          cvtsi2sd xmm0, r13
      elif pinA == 14:
        dynasm a:
          arch x64
          cvtsi2sd xmm0, r14
      else:
        dynasm a:
          arch x64
          cvtsi2sd xmm0, qword [rbx + dA]
    if bFloat:
      if pinB == 13:
        dynasm a:
          arch x64
          movq xmm1, r13
      elif pinB == 14:
        dynasm a:
          arch x64
          movq xmm1, r14
      else:
        dynasm a:
          arch x64
          movsd xmm1, [rbx + dB]
    else:
      if pinB == 13:
        dynasm a:
          arch x64
          cvtsi2sd xmm1, r13
      elif pinB == 14:
        dynasm a:
          arch x64
          cvtsi2sd xmm1, r14
      else:
        dynasm a:
          arch x64
          cvtsi2sd xmm1, qword [rbx + dB]
    case op
    of 0:
      dynasm a:
        arch x64
        subsd xmm0, xmm1
        movsd [rbx + dDst], xmm0
      if pinDst == 13:
        dynasm a:
          arch x64
          movq r13, xmm0
      elif pinDst == 14:
        dynasm a:
          arch x64
          movq r14, xmm0
    of 1:
      dynasm a:
        arch x64
        mulsd xmm0, xmm1
        movsd [rbx + dDst], xmm0
      if pinDst == 13:
        dynasm a:
          arch x64
          movq r13, xmm0
      elif pinDst == 14:
        dynasm a:
          arch x64
          movq r14, xmm0
    of 2:
      dynasm a:
        arch x64
        divsd xmm0, xmm1
        movsd [rbx + dDst], xmm0
      if pinDst == 13:
        dynasm a:
          arch x64
          movq r13, xmm0
      elif pinDst == 14:
        dynasm a:
          arch x64
          movq r14, xmm0
    of 5:
      dynasm a:
        arch x64
        addsd xmm0, xmm1
        movsd [rbx + dDst], xmm0
      if pinDst == 13:
        dynasm a:
          arch x64
          movq r13, xmm0
      elif pinDst == 14:
        dynasm a:
          arch x64
          movq r14, xmm0
    of 8:
      dynasm a:
        arch x64
        movsd xmm2, xmm0
        divsd xmm2, xmm1
        roundsd xmm2, xmm2, 3
        mulsd xmm2, xmm1
        subsd xmm0, xmm2
        movsd [rbx + dDst], xmm0
      if pinDst == 13:
        dynasm a:
          arch x64
          movq r13, xmm0
      elif pinDst == 14:
        dynasm a:
          arch x64
          movq r14, xmm0
    else:
      dynasm a:
        arch x64
        ucomisd xmm0, xmm1
      if op == 7:
        dynasm a:
          arch x64
          jp fwd(oneLbl)
      else:
        dynasm a:
          arch x64
          jp fwd(zeroLbl)
      if op == 3:
        dynasm a:
          arch x64
          setb al
      elif op == 6:
        dynasm a:
          arch x64
          sete al
      elif op == 7:
        dynasm a:
          arch x64
          setne al
      elif op == 9:
        dynasm a:
          arch x64
          setbe al
      elif op == 10:
        dynasm a:
          arch x64
          setae al
      else:
        dynasm a:
          arch x64
          seta al
      dynasm a:
        arch x64
        movzx eax, al
        mov [rbx + dDst], rax
      if pinDst == 13:
        dynasm a:
          arch x64
          mov r13, rax
      elif pinDst == 14:
        dynasm a:
          arch x64
          mov r14, rax
      dynasm a:
        arch x64
        jmp fwd(doneLbl)
      a.localLabel(zeroLbl)
      dynasm a:
        arch x64
        `xor` eax, eax
        mov [rbx + dDst], rax
      if pinDst == 13:
        dynasm a:
          arch x64
          mov r13, rax
      elif pinDst == 14:
        dynasm a:
          arch x64
          mov r14, rax
      if op == 7:
        a.localLabel(oneLbl)
        dynasm a:
          arch x64
          mov eax, 1
          mov [rbx + dDst], rax
      if pinDst == 13:
        dynasm a:
          arch x64
          mov r13, rax
      elif pinDst == 14:
        dynasm a:
          arch x64
          mov r14, rax
      a.localLabel(doneLbl)
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, dA]
    if aFloat:
      dynasm a:
        arch aarch64
        fmov d0, x9
    else:
      dynasm a:
        arch aarch64
        scvtf d0, x9
    dynasm a:
      arch aarch64
      ldr x10, [x19, dB]
    if bFloat:
      dynasm a:
        arch aarch64
        fmov d1, x10
    else:
      dynasm a:
        arch aarch64
        scvtf d1, x10
    case op
    of 0:
      dynasm a:
        arch aarch64
        fsub d0, d0, d1
        fmov x9, d0
        str x9, [x19, dDst]
    of 1:
      dynasm a:
        arch aarch64
        fmul d0, d0, d1
        fmov x9, d0
        str x9, [x19, dDst]
    of 2:
      dynasm a:
        arch aarch64
        fdiv d0, d0, d1
        fmov x9, d0
        str x9, [x19, dDst]
    of 5:
      dynasm a:
        arch aarch64
        fadd d0, d0, d1
        fmov x9, d0
        str x9, [x19, dDst]
    of 8:
      dynasm a:
        arch aarch64
        fdiv d2, d0, d1
        frintz d2, d2
        fmul d2, d2, d1
        fsub d0, d0, d2
        fmov x9, d0
        str x9, [x19, dDst]
    else:
      dynasm a:
        arch aarch64
        fcmp d0, d1
      if op == 7:
        dynasm a:
          arch aarch64
          b.vs fwd(oneLbl)
      else:
        dynasm a:
          arch aarch64
          b.vs fwd(zeroLbl)
      if op == 3:
        dynasm a:
          arch aarch64
          cset x9, lt
      elif op == 6:
        dynasm a:
          arch aarch64
          cset x9, eq
      elif op == 7:
        dynasm a:
          arch aarch64
          cset x9, ne
      elif op == 9:
        dynasm a:
          arch aarch64
          cset x9, le
      elif op == 10:
        dynasm a:
          arch aarch64
          cset x9, ge
      else:
        dynasm a:
          arch aarch64
          cset x9, gt
      dynasm a:
        arch aarch64
        str x9, [x19, dDst]
        b fwd(doneLbl)
      a.localLabel(zeroLbl)
      dynasm a:
        arch aarch64
        movz x9, 0
        str x9, [x19, dDst]
      if op == 7:
        a.localLabel(oneLbl)
        dynasm a:
          arch aarch64
          movz x9, 1
          str x9, [x19, dDst]
      a.localLabel(doneLbl)

proc nregCallPtrSlotImm*(a: var Assembler, fn: pointer,
    ptrVal: int64, slot: int, imm: int32) =
  ## fn(ptrVal, [slot], imm); result left in rax/x0.
  let disp = slot * 8
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        movabs rcx, ptrVal
        mov rdx, [rbx + disp]
        mov r8d, imm
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        movabs rdi, ptrVal
        mov rsi, [rbx + disp]
        mov edx, imm
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let p0 = int(cast[uint64](ptrVal) and 0xFFFF'u64)
    let p1 = int((cast[uint64](ptrVal) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](ptrVal) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](ptrVal) shr 48) and 0xFFFF'u64)
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x0, p0
      movk x0, p1, lsl, 16
      movk x0, p2, lsl, 32
      movk x0, p3, lsl, 48
      ldr x1, [x19, disp]
      mov x2, imm
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0

proc nregBridge3s*(a: var Assembler, fn: pointer, sa, sb, sc: int,
    kinds: int32) =
  ## rax/x0 = fn([sa], [sb], [sc], kinds).
  let dA = sa * 8
  let dB = sb * 8
  let dC = sc * 8
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, [rbx + dA]
        mov rdx, [rbx + dB]
        mov r8, [rbx + dC]
        mov r9d, kinds
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        mov rdi, [rbx + dA]
        mov rsi, [rbx + dB]
        mov rdx, [rbx + dC]
        mov ecx, kinds
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    # kinds packs three type bytes and can span two 16-bit slices;
    # dynasm's smart mov rejects multi-slice immediates, so load it
    # with a movz/movk chain like the address materializations.
    let k0 = int(cast[uint32](kinds) and 0xFFFF'u32)
    let k1 = int((cast[uint32](kinds) shr 16) and 0xFFFF'u32)
    dynasm a:
      arch aarch64
      ldr x0, [x19, dA]
      ldr x1, [x19, dB]
      ldr x2, [x19, dC]
      movz x3, k0
      movk x3, k1, lsl, 16
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0

proc nregBridge2i2*(a: var Assembler, fn: pointer, sa, sb: int,
    imm1, imm2: int32) =
  ## rax/x0 = fn([sa], [sb], imm1, imm2).
  let dA = sa * 8
  let dB = sb * 8
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, [rbx + dA]
        mov rdx, [rbx + dB]
        mov r8d, imm1
        mov r9d, imm2
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        mov rdi, [rbx + dA]
        mov rsi, [rbx + dB]
        mov edx, imm1
        mov ecx, imm2
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x0, [x19, dA]
      ldr x1, [x19, dB]
      mov x2, imm1
      mov x3, imm2
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0

proc nregNegF*(a: var Assembler, dst, src: int, isFloat: bool) =
  ## dst = -src on a proven-raw numeric slot: float bits flip the
  ## sign bit; int slots convert first, then flip.
  let dSrc = src * 8
  let dDst = dst * 8
  let signMask = cast[int64](0x8000_0000_0000_0000'u64)
  when defined(amd64):
    if isFloat:
      dynasm a:
        arch x64
        mov rax, [rbx + dSrc]
    else:
      dynasm a:
        arch x64
        cvtsi2sd xmm0, qword [rbx + dSrc]
        movq rax, xmm0
    dynasm a:
      arch x64
      movabs rcx, signMask
      `xor` rax, rcx
      mov [rbx + dDst], rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, dSrc]
    if not isFloat:
      dynasm a:
        arch aarch64
        scvtf d0, x9
        fmov x9, d0
    dynasm a:
      arch aarch64
      movz x10, 0
      movk x10, 32768, lsl, 48
      eor x9, x9, x10
      str x9, [x19, dDst]

proc nregJumpCondHelperFwd*(a: var Assembler, fn: pointer, slot: int,
    kind: int32, target: int, ifFalse: bool) =
  ## Forward conditional jump via a truthiness bridge
  ## (fn(slotValue, kind) -> int64): the slot itself is not
  ## modified, so join-live condition registers stay intact.
  let disp = slot * 8
  let lbl = "L" & $target
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, [rbx + disp]
        mov edx, kind
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        test rax, rax
      if ifFalse:
        dynasm a:
          arch x64
          je fwd(lbl)
      else:
        dynasm a:
          arch x64
          jne fwd(lbl)
    else:
      dynasm a:
        arch x64
        mov rdi, [rbx + disp]
        mov esi, kind
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        test rax, rax
      if ifFalse:
        dynasm a:
          arch x64
          je fwd(lbl)
      else:
        dynasm a:
          arch x64
          jne fwd(lbl)
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x0, [x19, disp]
      mov x1, kind
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0
      cmp x0, 0
    if ifFalse:
      dynasm a:
        arch aarch64
        b.eq fwd(lbl)
    else:
      dynasm a:
        arch aarch64
        b.ne fwd(lbl)

proc nregJumpCondFwd*(a: var Assembler, slot: int, target: int,
    ifFalse: bool) =
  ## Conditional forward jump on a raw slot value tested against 0.
  let disp = slot * 8
  let lbl = "L" & $target
  when defined(amd64):
    dynasm a:
      arch x64
      cmp qword [rbx + disp], 0
    if ifFalse:
      dynasm a:
        arch x64
        je fwd(lbl)
    else:
      dynasm a:
        arch x64
        jne fwd(lbl)
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]
      cmp x9, 0
    if ifFalse:
      dynasm a:
        arch aarch64
        b.eq fwd(lbl)
    else:
      dynasm a:
        arch aarch64
        b.ne fwd(lbl)

proc pinPad*(pins: int): bool {.inline.} =
  ## True when prologue needs a dummy push after the pin pushes to
  ## preserve 16-byte call alignment (base pushes: 3 SysV, 5
  ## Windows; pins=2 keeps the historical odd total, no pad).
  when defined(amd64):
    when defined(windows):
      ((5 + pins) mod 2) == 0
    else:
      ((3 + pins) mod 2) == 0
  else:
    false

proc nregPopPins*(a: var Assembler, pins: int) =
  ## Pop pin registers (and the alignment dummy) pushed by
  ## nregPrologue, without returning. Fragment exit/deopt stubs
  ## pop pins before their return-immediate.
  when defined(amd64):
    if pins > 0:
      if pinPad(pins):
        dynasm a:
          arch x64
          pop rcx
      if pins >= 3:
        dynasm a:
          arch x64
          pop r15
      if pins >= 2:
        dynasm a:
          arch x64
          pop r14
      dynasm a:
        arch x64
        pop r13
  else:
    discard

proc nregReturnVal*(a: var Assembler, pins: int = 0) =
  ## Return with the result already in rax/x0: frame teardown
  ## only (the slot-direct counterpart of `nreturnVal`, which
  ## pops its operand into rax first). `pins` mirrors
  ## nregPrologue: pin pushes (+ alignment dummy) are last, so
  ## they pop first; pops reverse the push order exactly.
  when defined(amd64):
    nregPopPins(a, pins)
    when defined(windows):
      dynasm a:
        arch x64
        pop rdi
        pop rsi
        pop r12
        pop rbx
        pop rbp
        ret()
    else:
      dynasm a:
        arch x64
        pop r12
        pop rbx
        pop rbp
        ret()
  else:
    dynasm a:
      arch aarch64
      ldp x19, x20, [sp, 16]
      ldp x29, x30, [sp], 48
      ret()

proc nregMoveRet*(a: var Assembler) =
  ## ARM64: move the scratch result (x9, where `nregLoad` lands)
  ## into the return register x0 expected by `nregReturnVal` and
  ## the publisher closure. x64 results already land in rax.
  when not defined(amd64):
    dynasm a:
      arch aarch64
      mov x0, x9

proc nregDynIntBin*(a: var Assembler, slowFn: pointer, op: DynOpId,
    kinds: int32, dst, sa, sb: int, pc: int, tag: string,
    dstFloat: bool = false) =
  ## Slot-direct DynOp int lane for proven raw-int operands:
  ## add/eq/ne on full int64, bitwise/shift/mod on JS int32
  ## semantics. Overflow, out-of-int32-range mod operands, and
  ## mod-by-zero fall back to the marshaled slow bridge with the
  ## frame slots untouched, so behavior never diverges.
  let dDst = dst * 8
  let dA = sa * 8
  let dB = sb * 8
  let slowLbl = "riS" & $pc & tag
  let doneLbl = "riD" & $pc & tag
  when defined(amd64):
    case op
    of dopAdd:
      dynasm a:
        arch x64
        mov rax, [rbx + dA]
        mov rcx, [rbx + dB]
        add rax, rcx
        jo fwd(slowLbl)
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopSub:
      dynasm a:
        arch x64
        mov rax, [rbx + dA]
        mov rcx, [rbx + dB]
        sub rax, rcx
        jo fwd(slowLbl)
      if dstFloat:
        dynasm a:
          arch x64
          cvtsi2sd xmm0, rax
          movq [rbx + dDst], xmm0
      else:
        dynasm a:
          arch x64
          mov [rbx + dDst], rax
      dynasm a:
        arch x64
        jmp fwd(doneLbl)
    of dopMul:
      dynasm a:
        arch x64
        mov rax, [rbx + dA]
        mov rcx, [rbx + dB]
        imul rax, rcx
        jo fwd(slowLbl)
      if dstFloat:
        dynasm a:
          arch x64
          cvtsi2sd xmm0, rax
          movq [rbx + dDst], xmm0
      else:
        dynasm a:
          arch x64
          mov [rbx + dDst], rax
      dynasm a:
        arch x64
        jmp fwd(doneLbl)
    of dopEq, dopNe:
      dynasm a:
        arch x64
        mov rax, [rbx + dA]
        cmp rax, [rbx + dB]
      if op == dopEq:
        dynasm a:
          arch x64
          sete al
      else:
        dynasm a:
          arch x64
          setne al
      dynasm a:
        arch x64
        movzx eax, al
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopBitAnd, dopBitOr, dopBitXor:
      dynasm a:
        arch x64
        mov eax, [rbx + dA]
        mov ecx, [rbx + dB]
      case op
      of dopBitAnd:
        dynasm a:
          arch x64
          `and` eax, ecx
      of dopBitOr:
        dynasm a:
          arch x64
          `or` eax, ecx
      else:
        dynasm a:
          arch x64
          `xor` eax, ecx
      dynasm a:
        arch x64
        `shl` rax, 32
        `sar` rax, 32
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopShl, dopShr, dopUshr:
      dynasm a:
        arch x64
        mov eax, [rbx + dA]
        mov ecx, [rbx + dB]
        `and` ecx, 31
      case op
      of dopShl:
        dynasm a:
          arch x64
          `shl` eax, cl
          `shl` rax, 32
          `sar` rax, 32
      of dopShr:
        dynasm a:
          arch x64
          `sar` eax, cl
          `shl` rax, 32
          `sar` rax, 32
      else:
        dynasm a:
          arch x64
          `shr` eax, cl
      dynasm a:
        arch x64
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopMod:
      dynasm a:
        arch x64
        mov rax, [rbx + dA]
        mov r12, rax
        `shl` rax, 32
        `sar` rax, 32
        cmp rax, r12
        jne fwd(slowLbl)
        mov rcx, [rbx + dB]
        mov r11, rcx
        `shl` rcx, 32
        `sar` rcx, 32
        cmp rcx, r11
        jne fwd(slowLbl)
        test rcx, rcx
        jz fwd(slowLbl)
        cqo
        idiv rcx
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    else:
      discard
  else:
    case op
    of dopAdd:
      dynasm a:
        arch aarch64
        ldr x9, [x19, dA]
        ldr x10, [x19, dB]
        adds x9, x9, x10
        b.vs fwd(slowLbl)
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of dopSub:
      dynasm a:
        arch aarch64
        ldr x9, [x19, dA]
        ldr x10, [x19, dB]
        subs x9, x9, x10
        b.vs fwd(slowLbl)
      if dstFloat:
        dynasm a:
          arch aarch64
          scvtf d0, x9
          fmov x10, d0
          str x10, [x19, dDst]
      else:
        dynasm a:
          arch aarch64
          str x9, [x19, dDst]
      dynasm a:
        arch aarch64
        b fwd(doneLbl)
    of dopMul:
      dynasm a:
        arch aarch64
        ldr x9, [x19, dA]
        ldr x10, [x19, dB]
        mul x11, x9, x10
        smulh x12, x9, x10
        asr x13, x11, 63
        cmp x12, x13
        b.ne fwd(slowLbl)
      if dstFloat:
        dynasm a:
          arch aarch64
          scvtf d0, x11
          fmov x10, d0
          str x10, [x19, dDst]
      else:
        dynasm a:
          arch aarch64
          str x11, [x19, dDst]
      dynasm a:
        arch aarch64
        b fwd(doneLbl)
    of dopEq, dopNe:
      dynasm a:
        arch aarch64
        ldr x9, [x19, dA]
        ldr x10, [x19, dB]
        cmp x9, x10
      if op == dopEq:
        dynasm a:
          arch aarch64
          cset x9, eq
      else:
        dynasm a:
          arch aarch64
          cset x9, ne
      dynasm a:
        arch aarch64
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of dopBitAnd, dopBitOr, dopBitXor:
      dynasm a:
        arch aarch64
        ldrsw x9, [x19, dA]
        ldrsw x10, [x19, dB]
      case op
      of dopBitAnd:
        dynasm a:
          arch aarch64
          `and` x9, x9, x10
      of dopBitOr:
        dynasm a:
          arch aarch64
          `orr` x9, x9, x10
      else:
        dynasm a:
          arch aarch64
          eor x9, x9, x10
      dynasm a:
        arch aarch64
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of dopShl, dopShr, dopUshr:
      dynasm a:
        arch aarch64
        ldrsw x9, [x19, dA]
        ldr x10, [x19, dB]
        `and` x10, x10, 31
      case op
      of dopShl:
        dynasm a:
          arch aarch64
          lsl x9, x9, x10
      of dopShr:
        dynasm a:
          arch aarch64
          asr x9, x9, x10
      else:
        dynasm a:
          arch aarch64
          ldr w9, [x19, dA]
          lsr x9, x9, x10
      dynasm a:
        arch aarch64
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of dopMod:
      dynasm a:
        arch aarch64
        ldr x9, [x19, dA]
        ldrsw x11, [x19, dA]
        cmp x9, x11
        b.ne fwd(slowLbl)
        ldr x10, [x19, dB]
        ldrsw x12, [x19, dB]
        cmp x10, x12
        b.ne fwd(slowLbl)
        cbz x10, fwd(slowLbl)
        sdiv x9, x9, x10
        str x9, [x19, dDst]
        b fwd(doneLbl)
    else:
      discard
  a.localLabel(slowLbl)
  nregBridge2i2(a, slowFn, sa, sb, kinds, op.int32)
  nregStore(a, dst)
  a.localLabel(doneLbl)

proc nregCallSlotImmVal*(a: var Assembler, fn: pointer, slot: int,
    imm: int32) =
  ## rax/x9 = fn([slot], imm); the slot itself is unmodified.
  let disp = slot * 8
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, [rbx + disp]
        mov edx, imm
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        mov rdi, [rbx + disp]
        mov esi, imm
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x0, [x19, disp]
      mov x1, imm
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0

proc nregNegFGuarded*(a: var Assembler, slowFn: pointer, kind: int32,
    dst, src: int, pc: int, tag: string, untagged: bool) =
  ## dst = -src with the guarded lane's resolve-first rules for
  ## one operand; anything unresolvable falls back to the
  ## marshaled slow bridge `slowFn(slotValue, kind)`.
  let dDst = dst * 8
  let dSrc = src * 8
  let slowLbl = "rnS" & $pc & tag
  let doneLbl = "rnD" & $pc & tag
  let rawL = "rnR" & $pc & tag
  let convL = "rnC" & $pc & tag
  let flL = "rnF" & $pc & tag
  let okL = "rnO" & $pc & tag
  let expL = "rnE" & $pc & tag
  let signMask = cast[int64](0x8000_0000_0000_0000'u64)
  when defined(amd64):
    let ringBase = jitRingBase()
    let epochBase = jitRingEpochBase()
    dynasm a:
      arch x64
      mov r12, [rbx + dSrc]
      mov rax, r12
      `shr` rax, 32
      test eax, eax
      jz fwd(rawL)
    if untagged:
      dynasm a:
        arch x64
        jmp fwd(expL)
    else:
      dynasm a:
        arch x64
        mov ecx, r12d
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(expL)
        test r9, r9
        jz fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyInt
        jne fwd(flL)
        mov r12, [r9 + offValObj]
        jmp fwd(convL)
      a.localLabel(flL)
      dynasm a:
        arch x64
        cmp rax, tyFloat
        jne fwd(slowLbl)
        movsd xmm0, [r9 + offValObj]
        jmp fwd(okL)
    a.localLabel(expL)
    dynasm a:
      arch x64
      mov ecx, eax
      `shr` ecx, 20
      `and` ecx, 0x7ff
      jz fwd(slowLbl)
      cmp eax, -1
      je fwd(slowLbl)
      movq xmm0, r12
      jmp fwd(okL)
    a.localLabel(rawL)
    a.localLabel(convL)
    dynasm a:
      arch x64
      cvtsi2sd xmm0, r12
    a.localLabel(okL)
    dynasm a:
      arch x64
      movq rax, xmm0
      movabs rcx, signMask
      `xor` rax, rcx
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    nregCallSlotImmVal(a, slowFn, src, kind)
    nregStore(a, dst)
    a.localLabel(doneLbl)
  else:
    let ringBase = jitRingBase()
    let epochBase = jitRingEpochBase()
    let rb0 = int(cast[uint64](ringBase) and 0xFFFF'u64)
    let rb1 = int((cast[uint64](ringBase) shr 16) and 0xFFFF'u64)
    let rb2 = int((cast[uint64](ringBase) shr 32) and 0xFFFF'u64)
    let rb3 = int((cast[uint64](ringBase) shr 48) and 0xFFFF'u64)
    let eb0 = int(cast[uint64](epochBase) and 0xFFFF'u64)
    let eb1 = int((cast[uint64](epochBase) shr 16) and 0xFFFF'u64)
    let eb2 = int((cast[uint64](epochBase) shr 32) and 0xFFFF'u64)
    let eb3 = int((cast[uint64](epochBase) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x9, [x19, dSrc]
      lsr x11, x9, 32
      cbz x11, fwd(rawL)
    if untagged:
      dynasm a:
        arch aarch64
        b fwd(expL)
    else:
      dynasm a:
        arch aarch64
        `and` x12, x9, jitRingMask
        lsl x12, x12, 3
        movz x13, rb0
        movk x13, rb1, lsl, 16
        movk x13, rb2, lsl, 32
        movk x13, rb3, lsl, 48
        add x13, x13, x12
        ldr x14, [x13]
        lsr x12, x12, 1
        movz x13, eb0
        movk x13, eb1, lsl, 16
        movk x13, eb2, lsl, 32
        movk x13, eb3, lsl, 48
        add x13, x13, x12
        ldr w15, [x13]
        cmp w15, w11
        b.ne fwd(expL)
        cbz x14, fwd(slowLbl)
        ldr x13, [x14]
        cmp x13, tyInt
        b.ne fwd(flL)
        ldr x9, [x14, offValObj]
        scvtf d0, x9
        b fwd(okL)
      a.localLabel(flL)
      dynasm a:
        arch aarch64
        cmp x13, tyFloat
        b.ne fwd(slowLbl)
        ldr d0, [x14, offValObj]
        b fwd(okL)
    a.localLabel(expL)
    dynasm a:
      arch aarch64
      mvn w12, w11
      cbz w12, fwd(slowLbl)
      lsr w12, w11, 20
      `and` w12, w12, 0x7ff
      cbz w12, fwd(slowLbl)
      fmov d0, x9
      b fwd(okL)
    a.localLabel(rawL)
    dynasm a:
      arch aarch64
      scvtf d0, x9
    a.localLabel(okL)
    dynasm a:
      arch aarch64
      fmov x9, d0
      movz x10, 0
      movk x10, 32768, lsl, 48
      eor x9, x9, x10
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    nregCallSlotImmVal(a, slowFn, src, kind)
    nregStore(a, dst)
    a.localLabel(doneLbl)

proc nregNegI*(a: var Assembler, dst, src: int) =
  let dSrc = src * 8
  let dDst = dst * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dSrc]
      neg rax
      mov [rbx + dDst], rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, dSrc]
      neg x9, x9
      str x9, [x19, dDst]

proc nregInvB*(a: var Assembler, dst, src: int) =
  let dSrc = src * 8
  let dDst = dst * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dSrc]
      test rax, rax
      sete al
      movzx rax, al
      mov [rbx + dDst], rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, dSrc]
      cmp x9, 0
      cset w9, eq
      str x9, [x19, dDst]

proc nregCall0*(a: var Assembler, fn: pointer) =
  ## rax/x0 = fn() with no arguments. Stack alignment follows the
  ## host ABI; rbx (frame base) is saved and restored around the
  ## call on x64.
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0

proc nregCallSlotImm*(a: var Assembler, fn: pointer, slot: int,
    imm: int32) =
  ## Frame slot = fn(frame slot, imm). The slot load happens
  ## before the frame base is saved for alignment.
  let disp = slot * 8
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, [rbx + disp]
        mov edx, imm
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        mov [rbx + disp], rax
    else:
      dynasm a:
        arch x64
        mov rdi, [rbx + disp]
        mov esi, imm
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        mov [rbx + disp], rax
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x0, [x19, disp]
      mov x1, imm
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0
      str x0, [x19, disp]

proc nregCallPtr*(a: var Assembler, fn: pointer, ptrVal: int64) =
  ## rax/x0 = fn(ptrVal), one pointer argument loaded before the
  ## alignment sequence.
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        movabs rcx, ptrVal
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        movabs rdi, ptrVal
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let p0 = int(cast[uint64](ptrVal) and 0xFFFF'u64)
    let p1 = int((cast[uint64](ptrVal) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](ptrVal) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](ptrVal) shr 48) and 0xFFFF'u64)
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x0, p0
      movk x0, p1, lsl, 16
      movk x0, p2, lsl, 32
      movk x0, p3, lsl, 48
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0

proc nregCallPtrImm*(a: var Assembler, fn: pointer, ptrVal: int64,
    imm: int32) =
  ## rax/x0 = fn(ptrVal, imm).
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        movabs rcx, ptrVal
        mov edx, imm
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        movabs rdi, ptrVal
        mov esi, imm
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let p0 = int(cast[uint64](ptrVal) and 0xFFFF'u64)
    let p1 = int((cast[uint64](ptrVal) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](ptrVal) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](ptrVal) shr 48) and 0xFFFF'u64)
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x0, p0
      movk x0, p1, lsl, 16
      movk x0, p2, lsl, 32
      movk x0, p3, lsl, 48
      mov x1, imm
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0

proc nregBridge2*(a: var Assembler, fn: pointer, sa, sb: int,
    kinds: int32) =
  ## rax/x0 = fn([sa], [sb], kinds). Loads happen before the
  ## alignment sequence; the caller stores the result.
  let dA = sa * 8
  let dB = sb * 8
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, [rbx + dA]
        mov rdx, [rbx + dB]
        mov r8d, kinds
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        mov rdi, [rbx + dA]
        mov rsi, [rbx + dB]
        mov edx, kinds
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    let k0 = int(cast[uint32](kinds) and 0xFFFF'u32)
    let k1 = int((cast[uint32](kinds) shr 16) and 0xFFFF'u32)
    dynasm a:
      arch aarch64
      ldr x0, [x19, dA]
      ldr x1, [x19, dB]
      movz x2, k0
      movk x2, k1, lsl, 16
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0

proc nregFloatLaneGuarded*(a: var Assembler, slowFn: pointer,
    op: int32, kinds: int32, dst, sa, sb: int, pc: int, tag: string,
    untagged: bool) =
  ## Slot-direct guarded float lane: both operands resolve from
  ## frame slots with the shared lane's exact resolve-first rules
  ## (raw small ints convert, genuine float bits move, tagged
  ## tyInt/tyFloat resolve through the ring, everything else
  ## falls back to the marshaled slow bridge `slowFn(a, b, kinds)`
  ## stored to the destination slot). Op numbering matches
  ## `emitDynFloatLane`. Result stores go straight to the
  ## destination slot; the native stack is never staged.
  let dDst = dst * 8
  let dA = sa * 8
  let dB = sb * 8
  let slowLbl = "rgS" & $pc & tag
  let doneLbl = "rgD" & $pc & tag
  let zeroLbl = "rgZ" & $pc & tag
  let oneLbl = "rgO" & $pc & tag
  let bRawL = "rgbR" & $pc & tag
  let bConvL = "rgbC" & $pc & tag
  let bFlL = "rgbF" & $pc & tag
  let bOkL = "rgbO" & $pc & tag
  let bExpL = "rgbE" & $pc & tag
  let aRawL = "rgaR" & $pc & tag
  let aConvL = "rgaC" & $pc & tag
  let aFlL = "rgaF" & $pc & tag
  let aOkL = "rgaO" & $pc & tag
  let aExpL = "rgaE" & $pc & tag
  when defined(amd64):
    let ringBase = jitRingBase()
    let epochBase = jitRingEpochBase()
    dynasm a:
      arch x64
      mov r12, [rbx + dB]
      mov rax, r12
      `shr` rax, 32
      test eax, eax
      jz fwd(bRawL)
    if untagged:
      dynasm a:
        arch x64
        jmp fwd(bExpL)
    else:
      dynasm a:
        arch x64
        mov ecx, r12d
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(bExpL)
        test r9, r9
        jz fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyInt
        jne fwd(bFlL)
        mov r12, [r9 + offValObj]
        jmp fwd(bConvL)
      a.localLabel(bFlL)
      dynasm a:
        arch x64
        cmp rax, tyFloat
        jne fwd(slowLbl)
        movsd xmm1, [r9 + offValObj]
        jmp fwd(bOkL)
    a.localLabel(bExpL)
    dynasm a:
      arch x64
      mov ecx, eax
      `shr` ecx, 20
      `and` ecx, 0x7ff
      jz fwd(slowLbl)
      cmp eax, -1
      je fwd(slowLbl)
      movq xmm1, r12
      jmp fwd(bOkL)
    a.localLabel(bRawL)
    a.localLabel(bConvL)
    dynasm a:
      arch x64
      cvtsi2sd xmm1, r12
    a.localLabel(bOkL)
    dynasm a:
      arch x64
      mov r11, [rbx + dA]
      mov rax, r11
      `shr` rax, 32
      test eax, eax
      jz fwd(aRawL)
    if untagged:
      dynasm a:
        arch x64
        jmp fwd(aExpL)
    else:
      dynasm a:
        arch x64
        mov ecx, r11d
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(aExpL)
        test r9, r9
        jz fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyInt
        jne fwd(aFlL)
        mov r11, [r9 + offValObj]
        jmp fwd(aConvL)
      a.localLabel(aFlL)
      dynasm a:
        arch x64
        cmp rax, tyFloat
        jne fwd(slowLbl)
        movsd xmm0, [r9 + offValObj]
        jmp fwd(aOkL)
    a.localLabel(aExpL)
    dynasm a:
      arch x64
      mov ecx, eax
      `shr` ecx, 20
      `and` ecx, 0x7ff
      jz fwd(slowLbl)
      cmp eax, -1
      je fwd(slowLbl)
      movq xmm0, r11
      jmp fwd(aOkL)
    a.localLabel(aRawL)
    a.localLabel(aConvL)
    dynasm a:
      arch x64
      cvtsi2sd xmm0, r11
    a.localLabel(aOkL)
    case op
    of 0:
      dynasm a:
        arch x64
        subsd xmm0, xmm1
        movsd [rbx + dDst], xmm0
        jmp fwd(doneLbl)
    of 1:
      dynasm a:
        arch x64
        mulsd xmm0, xmm1
        movsd [rbx + dDst], xmm0
        jmp fwd(doneLbl)
    of 2:
      dynasm a:
        arch x64
        divsd xmm0, xmm1
        movsd [rbx + dDst], xmm0
        jmp fwd(doneLbl)
    of 5:
      dynasm a:
        arch x64
        addsd xmm0, xmm1
        movsd [rbx + dDst], xmm0
        jmp fwd(doneLbl)
    of 8:
      dynasm a:
        arch x64
        movsd xmm2, xmm0
        divsd xmm2, xmm1
        roundsd xmm2, xmm2, 3
        mulsd xmm2, xmm1
        subsd xmm0, xmm2
        movsd [rbx + dDst], xmm0
        jmp fwd(doneLbl)
    of 6:
      dynasm a:
        arch x64
        ucomisd xmm0, xmm1
        jp fwd(zeroLbl)
        sete al
        movzx eax, al
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of 7:
      dynasm a:
        arch x64
        ucomisd xmm0, xmm1
        jp fwd(oneLbl)
        setne al
        movzx eax, al
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of 3:
      dynasm a:
        arch x64
        ucomisd xmm0, xmm1
        jp fwd(slowLbl)
        setb al
        movzx eax, al
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of 9:
      dynasm a:
        arch x64
        ucomisd xmm0, xmm1
        jp fwd(slowLbl)
        setbe al
        movzx eax, al
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of 10:
      dynasm a:
        arch x64
        ucomisd xmm0, xmm1
        jp fwd(slowLbl)
        setae al
        movzx eax, al
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    else:
      dynasm a:
        arch x64
        ucomisd xmm0, xmm1
        jp fwd(slowLbl)
        seta al
        movzx eax, al
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    a.localLabel(zeroLbl)
    dynasm a:
      arch x64
      `xor` eax, eax
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(oneLbl)
    dynasm a:
      arch x64
      mov eax, 1
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    nregBridge2(a, slowFn, sa, sb, kinds)
    nregStore(a, dst)
    a.localLabel(doneLbl)
  else:
    let ringBase = jitRingBase()
    let epochBase = jitRingEpochBase()
    let rb0 = int(cast[uint64](ringBase) and 0xFFFF'u64)
    let rb1 = int((cast[uint64](ringBase) shr 16) and 0xFFFF'u64)
    let rb2 = int((cast[uint64](ringBase) shr 32) and 0xFFFF'u64)
    let rb3 = int((cast[uint64](ringBase) shr 48) and 0xFFFF'u64)
    let eb0 = int(cast[uint64](epochBase) and 0xFFFF'u64)
    let eb1 = int((cast[uint64](epochBase) shr 16) and 0xFFFF'u64)
    let eb2 = int((cast[uint64](epochBase) shr 32) and 0xFFFF'u64)
    let eb3 = int((cast[uint64](epochBase) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x9, [x19, dB]
      lsr x11, x9, 32
      cbz x11, fwd(bRawL)
    if untagged:
      dynasm a:
        arch aarch64
        b fwd(bExpL)
    else:
      dynasm a:
        arch aarch64
        `and` x12, x9, jitRingMask
        lsl x12, x12, 3
        movz x13, rb0
        movk x13, rb1, lsl, 16
        movk x13, rb2, lsl, 32
        movk x13, rb3, lsl, 48
        add x13, x13, x12
        ldr x14, [x13]
        lsr x12, x12, 1
        movz x13, eb0
        movk x13, eb1, lsl, 16
        movk x13, eb2, lsl, 32
        movk x13, eb3, lsl, 48
        add x13, x13, x12
        ldr w15, [x13]
        cmp w15, w11
        b.ne fwd(bExpL)
        cbz x14, fwd(slowLbl)
        ldr x13, [x14]
        cmp x13, tyInt
        b.ne fwd(bFlL)
        ldr x9, [x14, offValObj]
        scvtf d1, x9
        b fwd(bOkL)
      a.localLabel(bFlL)
      dynasm a:
        arch aarch64
        cmp x13, tyFloat
        b.ne fwd(slowLbl)
        ldr d1, [x14, offValObj]
        b fwd(bOkL)
    a.localLabel(bExpL)
    dynasm a:
      arch aarch64
      mvn w12, w11
      cbz w12, fwd(slowLbl)
      lsr w12, w11, 20
      `and` w12, w12, 0x7ff
      cbz w12, fwd(slowLbl)
      fmov d1, x9
      b fwd(bOkL)
    a.localLabel(bRawL)
    dynasm a:
      arch aarch64
      scvtf d1, x9
    a.localLabel(bOkL)
    dynasm a:
      arch aarch64
      ldr x10, [x19, dA]
      lsr x11, x10, 32
      cbz x11, fwd(aRawL)
    if untagged:
      dynasm a:
        arch aarch64
        b fwd(aExpL)
    else:
      dynasm a:
        arch aarch64
        `and` x12, x10, jitRingMask
        lsl x12, x12, 3
        movz x13, rb0
        movk x13, rb1, lsl, 16
        movk x13, rb2, lsl, 32
        movk x13, rb3, lsl, 48
        add x13, x13, x12
        ldr x14, [x13]
        lsr x12, x12, 1
        movz x13, eb0
        movk x13, eb1, lsl, 16
        movk x13, eb2, lsl, 32
        movk x13, eb3, lsl, 48
        add x13, x13, x12
        ldr w15, [x13]
        cmp w15, w11
        b.ne fwd(aExpL)
        cbz x14, fwd(slowLbl)
        ldr x13, [x14]
        cmp x13, tyInt
        b.ne fwd(aFlL)
        ldr x10, [x14, offValObj]
        scvtf d0, x10
        b fwd(aOkL)
      a.localLabel(aFlL)
      dynasm a:
        arch aarch64
        cmp x13, tyFloat
        b.ne fwd(slowLbl)
        ldr d0, [x14, offValObj]
        b fwd(aOkL)
    a.localLabel(aExpL)
    dynasm a:
      arch aarch64
      mvn w12, w11
      cbz w12, fwd(slowLbl)
      lsr w12, w11, 20
      `and` w12, w12, 0x7ff
      cbz w12, fwd(slowLbl)
      fmov d0, x10
      b fwd(aOkL)
    a.localLabel(aRawL)
    dynasm a:
      arch aarch64
      scvtf d0, x10
    a.localLabel(aOkL)
    case op
    of 0:
      dynasm a:
        arch aarch64
        fsub d0, d0, d1
        fmov x9, d0
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of 1:
      dynasm a:
        arch aarch64
        fmul d0, d0, d1
        fmov x9, d0
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of 2:
      dynasm a:
        arch aarch64
        fdiv d0, d0, d1
        fmov x9, d0
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of 5:
      dynasm a:
        arch aarch64
        fadd d0, d0, d1
        fmov x9, d0
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of 8:
      dynasm a:
        arch aarch64
        fdiv d2, d0, d1
        frintz d2, d2
        fmul d2, d2, d1
        fsub d0, d0, d2
        fmov x9, d0
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of 6:
      dynasm a:
        arch aarch64
        fcmp d0, d1
        b.vs fwd(zeroLbl)
        cset x9, eq
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of 7:
      dynasm a:
        arch aarch64
        fcmp d0, d1
        b.vs fwd(oneLbl)
        cset x9, ne
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of 3:
      dynasm a:
        arch aarch64
        fcmp d0, d1
        b.vs fwd(slowLbl)
        cset x9, lt
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of 9:
      dynasm a:
        arch aarch64
        fcmp d0, d1
        b.vs fwd(slowLbl)
        cset x9, le
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of 10:
      dynasm a:
        arch aarch64
        fcmp d0, d1
        b.vs fwd(slowLbl)
        cset x9, ge
        str x9, [x19, dDst]
        b fwd(doneLbl)
    else:
      dynasm a:
        arch aarch64
        fcmp d0, d1
        b.vs fwd(slowLbl)
        cset x9, gt
        str x9, [x19, dDst]
        b fwd(doneLbl)
    a.localLabel(zeroLbl)
    dynasm a:
      arch aarch64
      movz x9, 0
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(oneLbl)
    dynasm a:
      arch aarch64
      movz x9, 1
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    nregBridge2(a, slowFn, sa, sb, kinds)
    nregStore(a, dst)
    a.localLabel(doneLbl)

proc nregGetI*(a: var Assembler, slowFn: pointer, kinds: int32,
    dst, sArr, sIdx: int, pc: int, tag: string = "") =
  ## dst = [sArr][sIdx]: slot-direct port of `ngetI` (tagged
  ## array + int index fast paths, marshaled slow bridge
  ## otherwise). Labels are pc-suffixed.
  let slowLbl = "rgS" & $pc & tag
  let doneLbl = "rgD" & $pc & tag
  let tagCheckLbl = "rgT" & $pc & tag
  let slowAddr = cast[int64](slowFn)
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let intOnlyK = arrIntOnly.int
  let dDst = dst * 8
  let dArr = sArr * 8
  let dIdx = sIdx * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov r12, [rbx + dIdx]
      mov rsi, [rbx + dArr]
      mov rax, rsi
      `shr` rax, 32
      test eax, eax
      jz fwd(slowLbl)
      mov ecx, esi
      `and` ecx, jitRingMask
      `shl` rcx, 3
      movabs r8, ringBase
      add r8, rcx
      mov r9, [r8]
      `shr` rcx, 1
      movabs r8, epochBase
      add r8, rcx
      cmp [r8], eax
      jne fwd(slowLbl)
      mov rax, [r9]
      cmp rax, tyArrayObject
      jne fwd(slowLbl)
      mov r8, [r9 + offValObj]
      test r8, r8
      jz fwd(slowLbl)
      cmp byte [r8], 0
      jne fwd(slowLbl)
      mov r10, [r8 + offObjFields]
      cmp r12, 0
      jl fwd(slowLbl)
      cmp r12, r10
      jge fwd(slowLbl)
      movzx eax, byte [r8 + offObjArrKind]
      cmp al, intOnlyK
      jne fwd(tagCheckLbl)
      mov r8, [r8 + offObjFieldsPtr]
      test r8, r8
      jz fwd(slowLbl)
      mov r10, r12
      `shl` r10, 4
      add r10, r8
      add r10, blockDataOff
      mov rax, [r10 + offVsInt]
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(tagCheckLbl)
    dynasm a:
      arch x64
      mov r8, [r8 + offObjFieldsPtr]
      test r8, r8
      jz fwd(slowLbl)
      mov r10, r12
      `shl` r10, 4
      add r10, r8
      add r10, blockDataOff
      mov rax, [r10]
      cmp rax, tyInt
      jne fwd(slowLbl)
      mov rax, [r10 + offVsInt]
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    nregBridge2(a, slowFn, sArr, sIdx, kinds)
    nregStore(a, dst)
    a.localLabel(doneLbl)
  else:
    let rb0 = int(cast[uint64](ringBase) and 0xFFFF'u64)
    let rb1 = int((cast[uint64](ringBase) shr 16) and 0xFFFF'u64)
    let rb2 = int((cast[uint64](ringBase) shr 32) and 0xFFFF'u64)
    let rb3 = int((cast[uint64](ringBase) shr 48) and 0xFFFF'u64)
    let eb0 = int(cast[uint64](epochBase) and 0xFFFF'u64)
    let eb1 = int((cast[uint64](epochBase) shr 16) and 0xFFFF'u64)
    let eb2 = int((cast[uint64](epochBase) shr 32) and 0xFFFF'u64)
    let eb3 = int((cast[uint64](epochBase) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x9, [x19, dIdx]
      ldr x10, [x19, dArr]
      lsr x11, x10, 32
      cbz x11, fwd(slowLbl)
      `and` x12, x10, jitRingMask
      lsl x12, x12, 3
      movz x13, rb0
      movk x13, rb1, lsl, 16
      movk x13, rb2, lsl, 32
      movk x13, rb3, lsl, 48
      add x13, x13, x12
      ldr x14, [x13]
      lsr x12, x12, 1
      movz x13, eb0
      movk x13, eb1, lsl, 16
      movk x13, eb2, lsl, 32
      movk x13, eb3, lsl, 48
      add x13, x13, x12
      ldr w15, [x13]
      cmp w15, w11
      b.ne fwd(slowLbl)
      ldr x13, [x14]
      cmp x13, tyArrayObject
      b.ne fwd(slowLbl)
      ldr x13, [x14, offValObj]
      cbz x13, fwd(slowLbl)
      ldr w14, [x13]
      `and` w14, w14, 0xFF
      cbnz w14, fwd(slowLbl)
      ldr x14, [x13, offObjFields]
      cmp x9, 0
      b.lt fwd(slowLbl)
      cmp x9, x14
      b.ge fwd(slowLbl)
      ldrb w11, [x13, offObjArrKind]
      cmp w11, intOnlyK
      b.ne fwd(tagCheckLbl)
      ldr x15, [x13, offObjFieldsPtr]
      cbz x15, fwd(slowLbl)
      lsl x14, x9, 4
      add x14, x14, x15
      add x14, x14, blockDataOff
      ldr x11, [x14, offVsInt]
      str x11, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(tagCheckLbl)
    dynasm a:
      arch aarch64
      ldr x15, [x13, offObjFieldsPtr]
      cbz x15, fwd(slowLbl)
      lsl x14, x9, 4
      add x14, x14, x15
      add x14, x14, blockDataOff
      ldr x11, [x14]
      cmp x11, tyInt
      b.ne fwd(slowLbl)
      ldr x11, [x14, offVsInt]
      str x11, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    nregBridge2(a, slowFn, sArr, sIdx, kinds)
    nregStore(a, dst)
    a.localLabel(doneLbl)

proc nregPtrInit*(a: var Assembler, sRecv, sIdx, sPtr, sBase, sEnd: int) =
  ## Initialize induction pointer scratches from the receiver
  ## and index slots: base = fieldsPtr + blockDataOff,
  ## end = base + len*16, ptr = base + idx*16. Mirrors the
  ## receiver validation prologue of `nregGetI`. Any failure
  ## (non-array receiver, stale ring epoch, idx outside
  ## [0, len)) zeroes all three scratches, which makes every
  ## `nregGetPtr` access take the slow bridge until the next
  ## init on a later loop entry.
  let invLbl = "rpX" & $sPtr
  let doneLbl = "rpV" & $sPtr
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let dRecv = sRecv * 8
  let dIdx = sIdx * 8
  let dPtr = sPtr * 8
  let dBase = sBase * 8
  let dEnd = sEnd * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rsi, [rbx + dRecv]
      mov rax, rsi
      `shr` rax, 32
      test eax, eax
      jz fwd(invLbl)
      mov ecx, esi
      `and` ecx, jitRingMask
      `shl` rcx, 3
      movabs r8, ringBase
      add r8, rcx
      mov r9, [r8]
      `shr` rcx, 1
      movabs r8, epochBase
      add r8, rcx
      cmp [r8], eax
      jne fwd(invLbl)
      mov rax, [r9]
      cmp rax, tyArrayObject
      jne fwd(invLbl)
      mov r8, [r9 + offValObj]
      test r8, r8
      jz fwd(invLbl)
      cmp byte [r8], 0
      jne fwd(invLbl)
      mov r10, [r8 + offObjFields]
      mov rcx, [r8 + offObjFieldsPtr]
      test rcx, rcx
      jz fwd(invLbl)
      mov r11, [rbx + dIdx]
      cmp r11, 0
      jl fwd(invLbl)
      cmp r11, r10
      jge fwd(invLbl)
      lea rax, [rcx + blockDataOff]
      mov [rbx + dBase], rax
      mov rdx, r10
      `shl` rdx, 4
      add rdx, rax
      mov [rbx + dEnd], rdx
      mov r10, r11
      `shl` r10, 4
      add r10, rax
      mov [rbx + dPtr], r10
      jmp fwd(doneLbl)
    a.localLabel(invLbl)
    dynasm a:
      arch x64
      `xor` eax, eax
      mov [rbx + dPtr], rax
      mov [rbx + dBase], rax
      mov [rbx + dEnd], rax
    a.localLabel(doneLbl)
  else:
    let rb0 = int(cast[uint64](ringBase) and 0xFFFF'u64)
    let rb1 = int((cast[uint64](ringBase) shr 16) and 0xFFFF'u64)
    let rb2 = int((cast[uint64](ringBase) shr 32) and 0xFFFF'u64)
    let rb3 = int((cast[uint64](ringBase) shr 48) and 0xFFFF'u64)
    let eb0 = int(cast[uint64](epochBase) and 0xFFFF'u64)
    let eb1 = int((cast[uint64](epochBase) shr 16) and 0xFFFF'u64)
    let eb2 = int((cast[uint64](epochBase) shr 32) and 0xFFFF'u64)
    let eb3 = int((cast[uint64](epochBase) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x10, [x19, dRecv]
      lsr x11, x10, 32
      cbz x11, fwd(invLbl)
      `and` x12, x10, jitRingMask
      lsl x12, x12, 3
      movz x13, rb0
      movk x13, rb1, lsl, 16
      movk x13, rb2, lsl, 32
      movk x13, rb3, lsl, 48
      add x13, x13, x12
      ldr x14, [x13]
      lsr x12, x12, 1
      movz x13, eb0
      movk x13, eb1, lsl, 16
      movk x13, eb2, lsl, 32
      movk x13, eb3, lsl, 48
      add x13, x13, x12
      ldr w15, [x13]
      cmp w15, w11
      b.ne fwd(invLbl)
      ldr x13, [x14]
      cmp x13, tyArrayObject
      b.ne fwd(invLbl)
      ldr x13, [x14, offValObj]
      cbz x13, fwd(invLbl)
      ldr w14, [x13]
      `and` w14, w14, 0xFF
      cbnz w14, fwd(invLbl)
      ldr x14, [x13, offObjFields]
      ldr x15, [x13, offObjFieldsPtr]
      cbz x15, fwd(invLbl)
      ldr x9, [x19, dIdx]
      cmp x9, 0
      b.lt fwd(invLbl)
      cmp x9, x14
      b.ge fwd(invLbl)
      add x10, x15, blockDataOff
      str x10, [x19, dBase]
      lsl x11, x14, 4
      add x11, x11, x10
      str x11, [x19, dEnd]
      lsl x9, x9, 4
      add x9, x9, x10
      str x9, [x19, dPtr]
      b fwd(doneLbl)
    a.localLabel(invLbl)
    dynasm a:
      arch aarch64
      str xzr, [x19, dPtr]
      str xzr, [x19, dBase]
      str xzr, [x19, dEnd]
    a.localLabel(doneLbl)

proc nregPtrBump*(a: var Assembler, sPtr: int, stepBytes: int64) =
  ## Pointer scratch += stepBytes in place (induction update).
  let disp = sPtr * 8
  let step = stepBytes.int
  when defined(amd64):
    if step > 0:
      dynasm a:
        arch x64
        add qword [rbx + disp], step
    elif step < 0:
      dynasm a:
        arch x64
        sub qword [rbx + disp], -step
  else:
    if step > 0:
      dynasm a:
        arch aarch64
        ldr x9, [x19, disp]
        add x9, x9, step
        str x9, [x19, disp]
    elif step < 0:
      dynasm a:
        arch aarch64
        ldr x9, [x19, disp]
        sub x9, x9, -step
        str x9, [x19, disp]

proc nregGetPtr*(a: var Assembler, slowFn: pointer, kinds: int32,
    dst, sRecv, sKey, sPtr, sBase, sEnd: int, off: int64, pc: int,
    tag: string = "") =
  ## dst = element at [sPtr] + off: the strength-reduced load
  ## lane. The pointer is range-checked against the base/end
  ## scratches (zeroed scratches always fail the check) and the
  ## element must be a raw int; anything else marshals to the
  ## ordinary slow bridge with receiver and key slots, exactly
  ## like `nregGetI`. Labels are pc-suffixed.
  let slowLbl = "rpS" & $pc & tag
  let doneLbl = "rpD" & $pc & tag
  let dDst = dst * 8
  let dPtr = sPtr * 8
  let dBase = sBase * 8
  let dEnd = sEnd * 8
  let offI = off.int
  when defined(amd64):
    dynasm a:
      arch x64
      mov r12, [rbx + dPtr]
    if offI != 0:
      dynasm a:
        arch x64
        lea r12, [r12 + offI]
    dynasm a:
      arch x64
      cmp r12, [rbx + dBase]
      jb fwd(slowLbl)
      cmp r12, [rbx + dEnd]
      jae fwd(slowLbl)
      mov rax, [r12]
      cmp rax, tyInt
      jne fwd(slowLbl)
      mov rax, [r12 + offVsInt]
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    nregBridge2(a, slowFn, sRecv, sKey, kinds)
    nregStore(a, dst)
    a.localLabel(doneLbl)
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, dPtr]
    if offI > 0:
      dynasm a:
        arch aarch64
        add x9, x9, offI
    elif offI < 0:
      dynasm a:
        arch aarch64
        sub x9, x9, -offI
    dynasm a:
      arch aarch64
      ldr x10, [x19, dBase]
      cmp x9, x10
      b.lo fwd(slowLbl)
      ldr x10, [x19, dEnd]
      cmp x9, x10
      b.hs fwd(slowLbl)
      ldr x11, [x9]
      cmp x11, tyInt
      b.ne fwd(slowLbl)
      ldr x11, [x9, offVsInt]
      str x11, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    nregBridge2(a, slowFn, sRecv, sKey, kinds)
    nregStore(a, dst)
    a.localLabel(doneLbl)

proc nregCharCodeAt*(a: var Assembler, slowFn: pointer, kinds: int32,
    dst, sRecv, sKey: int, pc: int, tag: string = "") =
  ## dst = charCodeAt([sRecv], [sKey]): inline ASCII cached-rope
  ## byte load (mirrors the nregGetDyn string lane without the
  ## box call), marshaled slow bridge for every other shape
  ## (non-string receiver, uncached/non-ASCII rope, out-of-range
  ## or non-int key). The bridge packs NaN bits out of range, so
  ## the fallback preserves exact semantics. ARM64 marshals
  ## straight to the bridge.
  let slowLbl = "ccS" & $pc & tag
  let doneLbl = "ccD" & $pc & tag
  let dDst = dst * 8
  let dRecv = sRecv * 8
  let dKey = sKey * 8
  when defined(amd64):
    let ringBase = jitRingBase()
    let epochBase = jitRingEpochBase()
    dynasm a:
      arch x64
      mov r12, [rbx + dKey]
      cmp r12, 0
      jl fwd(slowLbl)
      mov rsi, [rbx + dRecv]
      mov rax, rsi
      `shr` rax, 32
      test eax, eax
      jz fwd(slowLbl)
      mov ecx, esi
      `and` ecx, jitRingMask
      `shl` rcx, 3
      movabs r8, ringBase
      add r8, rcx
      mov r9, [r8]
      `shr` rcx, 1
      movabs r8, epochBase
      add r8, rcx
      cmp [r8], eax
      jne fwd(slowLbl)
      mov rax, [r9]
      cmp rax, tyString
      jne fwd(slowLbl)
      mov r8, [r9 + offValObj]
      test r8, r8
      jz fwd(slowLbl)
      cmp byte [r8 + offRopeAscii], 0
      je fwd(slowLbl)
      cmp byte [r8 + offRopeCacheReady], 0
      je fwd(slowLbl)
      mov r10, [r8 + offRopeCache]
      cmp r12, r10
      jge fwd(slowLbl)
      mov r10, [r8 + offRopeCachePtr]
      add r10, r12
      movzx eax, byte [r10 + blockDataOff]
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    nregBridge2(a, slowFn, sRecv, sKey, kinds)
    nregStore(a, dst)
    a.localLabel(doneLbl)
  else:
    nregBridge2(a, slowFn, sRecv, sKey, kinds)
    nregStore(a, dst)

proc nregModFloatInt*(a: var Assembler, slowFn: pointer, kinds: int32,
    dst, sA, sB: int, pc: int, tag: string = "") =
  ## dst = [sA] % [sB] for proven float-bits dividend and raw-int
  ## divisor encodings: integral/range-checked cvttsd2si +
  ## idiv remainder, stored back as float bits (the `%`
  ## intrinsic result kind). Anything unverifiable (NaN, inf,
  ## overflow sentinel, zero divisor) takes the slow bridge.
  ## ARM64 marshals straight to the bridge.
  let slowLbl = "mdS" & $pc & tag
  let doneLbl = "mdD" & $pc & tag
  let dDst = dst * 8
  let dA = sA * 8
  let dB = sB * 8
  when defined(amd64):
    let minI64 = int64.low
    dynasm a:
      arch x64
      movq xmm0, [rbx + dA]
      cvttsd2si rax, xmm0
      cvtsi2sd xmm1, rax
      ucomisd xmm0, xmm1
      jp fwd(slowLbl)
      jne fwd(slowLbl)
      movabs rcx, minI64
      cmp rax, rcx
      je fwd(slowLbl)
      mov rcx, [rbx + dB]
      test rcx, rcx
      jz fwd(slowLbl)
      cqo
      idiv rcx
      cvtsi2sd xmm0, rdx
      movq [rbx + dDst], xmm0
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    nregBridge2(a, slowFn, sA, sB, kinds)
    nregStore(a, dst)
    a.localLabel(doneLbl)
  else:
    nregBridge2(a, slowFn, sA, sB, kinds)
    nregStore(a, dst)

proc nregSetI*(a: var Assembler, slowFn: pointer, kinds: int32,
    sArr, sIdx, sVal: int, pc: int, tag: string = "") =
  ## [sArr][sIdx] = sVal: slot-direct port of `nsetI`. The
  ## int-store fast path applies only when the packed value kind
  ## is tyInt; all other stores marshal straight to the bridge.
  let slowLbl = "rsS" & $pc & tag
  let doneLbl = "rsD" & $pc & tag
  let slowAddr = cast[int64](slowFn)
  let valKind = ((kinds shr 16) and 0xFF).int32
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let dArr = sArr * 8
  let dIdx = sIdx * 8
  let dVal = sVal * 8
  when defined(amd64):
    if valKind == tyInt.int32:
      dynasm a:
        arch x64
        mov r11, [rbx + dVal]
        mov r12, [rbx + dIdx]
        mov rsi, [rbx + dArr]
        mov rax, rsi
        `shr` rax, 32
        test eax, eax
        jz fwd(slowLbl)
        mov ecx, esi
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyArrayObject
        jne fwd(slowLbl)
        mov r8, [r9 + offValObj]
        test r8, r8
        jz fwd(slowLbl)
        cmp byte [r8], 0
        jne fwd(slowLbl)
        mov r10, [r8 + offObjFields]
        cmp r12, 0
        jl fwd(slowLbl)
        cmp r12, r10
        jge fwd(slowLbl)
        mov r8, [r8 + offObjFieldsPtr]
        test r8, r8
        jz fwd(slowLbl)
        mov r10, r12
        `shl` r10, 4
        add r10, r8
        add r10, blockDataOff
        mov rax, valKind
        mov [r10], rax
        mov [r10 + offVsInt], r11
        jmp fwd(doneLbl)
      a.localLabel(slowLbl)
      nregBridge3s(a, slowFn, sArr, sIdx, sVal, kinds)
      a.localLabel(doneLbl)
    else:
      nregBridge3s(a, slowFn, sArr, sIdx, sVal, kinds)
  else:
    let rb0 = int(cast[uint64](ringBase) and 0xFFFF'u64)
    let rb1 = int((cast[uint64](ringBase) shr 16) and 0xFFFF'u64)
    let rb2 = int((cast[uint64](ringBase) shr 32) and 0xFFFF'u64)
    let rb3 = int((cast[uint64](ringBase) shr 48) and 0xFFFF'u64)
    let eb0 = int(cast[uint64](epochBase) and 0xFFFF'u64)
    let eb1 = int((cast[uint64](epochBase) shr 16) and 0xFFFF'u64)
    let eb2 = int((cast[uint64](epochBase) shr 32) and 0xFFFF'u64)
    let eb3 = int((cast[uint64](epochBase) shr 48) and 0xFFFF'u64)
    if valKind == tyInt.int32:
      dynasm a:
        arch aarch64
        ldr x9, [x19, dVal]
        ldr x10, [x19, dIdx]
        ldr x11, [x19, dArr]
        lsr x12, x11, 32
        cbz x12, fwd(slowLbl)
        `and` x13, x11, jitRingMask
        lsl x13, x13, 3
        movz x14, rb0
        movk x14, rb1, lsl, 16
        movk x14, rb2, lsl, 32
        movk x14, rb3, lsl, 48
        add x14, x14, x13
        ldr x15, [x14]
        lsr x13, x13, 1
        movz x14, eb0
        movk x14, eb1, lsl, 16
        movk x14, eb2, lsl, 32
        movk x14, eb3, lsl, 48
        add x14, x14, x13
        ldr w14, [x14]
        cmp w14, w12
        b.ne fwd(slowLbl)
        ldr x14, [x15]
        cmp x14, tyArrayObject
        b.ne fwd(slowLbl)
        ldr x14, [x15, offValObj]
        cbz x14, fwd(slowLbl)
        ldr w15, [x14]
        `and` w15, w15, 0xFF
        cbnz w15, fwd(slowLbl)
        ldr x15, [x14, offObjFields]
        cmp x10, 0
        b.lt fwd(slowLbl)
        cmp x10, x15
        b.ge fwd(slowLbl)
        ldr x14, [x14, offObjFieldsPtr]
        cbz x14, fwd(slowLbl)
        lsl x15, x10, 4
        add x15, x15, x14
        add x15, x15, blockDataOff
        mov x14, valKind
        str x14, [x15]
        str x9, [x15, offVsInt]
        b fwd(doneLbl)
      a.localLabel(slowLbl)
      nregBridge3s(a, slowFn, sArr, sIdx, sVal, kinds)
      a.localLabel(doneLbl)
    else:
      nregBridge3s(a, slowFn, sArr, sIdx, sVal, kinds)

proc nregCallSlot2Imm*(a: var Assembler, fn: pointer, slot: int,
    imm1, imm2: int32) =
  ## rax/x0 = fn([slot], imm1, imm2).
  let disp = slot * 8
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, [rbx + disp]
        mov edx, imm1
        mov r8d, imm2
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        mov rdi, [rbx + disp]
        mov esi, imm1
        mov edx, imm2
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x0, [x19, disp]
      mov x1, imm1
      mov x2, imm2
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0

proc nregConvertPreferInline*(a: var Assembler, fn: pointer, slot: int,
    imm1, imm2: int32, tag: string) =
  ## rax/x9 = fn([slot], imm1, imm2) with an inline raw-int fast
  ## path: untagged small values (high word zero) in proven-int
  ## slots already match the target packing, so the conversion
  ## call is skipped. Callers gate on have == skInt + tyAny want.
  let disp = slot * 8
  let fnAddr = cast[int64](fn)
  let doneLbl = "cpD" & tag
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, [rbx + disp]
        mov rax, rcx
        mov r10, rax
        `shr` r10, 32
        test r10d, r10d
        jz fwd(doneLbl)
        mov edx, imm1
        mov r8d, imm2
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
      a.localLabel(doneLbl)
    else:
      dynasm a:
        arch x64
        mov rax, [rbx + disp]
        mov rcx, rax
        `shr` rcx, 32
        test ecx, ecx
        jz fwd(doneLbl)
        mov rdi, rax
        mov esi, imm1
        mov edx, imm2
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
      a.localLabel(doneLbl)
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]
      mov x0, x9
      lsr x1, x0, 32
      cbz x1, fwd(doneLbl)
      mov x1, imm1
      mov x2, imm2
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0
    a.localLabel(doneLbl)

proc nregGetF*(a: var Assembler, slowFn: pointer, objKind: int32,
    fieldId: int, dst, sObj: int, pc: int, tag: string = "") =
  ## dst = [sObj].fieldId: slot-direct port of `ngetF`.
  let slowLbl = "rgS" & $pc & "f" & tag
  let doneLbl = "rgD" & $pc & "f" & tag
  let tagCheckLbl = "rgT" & $pc & "f" & tag
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let intOnlyK = arrIntOnly.int
  let dDst = dst * 8
  let dObj = sObj * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rsi, [rbx + dObj]
      mov rax, rsi
      `shr` rax, 32
      test eax, eax
      jz fwd(slowLbl)
      mov ecx, esi
      `and` ecx, jitRingMask
      `shl` rcx, 3
      movabs r8, ringBase
      add r8, rcx
      mov r9, [r8]
      `shr` rcx, 1
      movabs r8, epochBase
      add r8, rcx
      cmp [r8], eax
      jne fwd(slowLbl)
      mov rax, [r9]
      cmp rax, tyObjectStorage
      jne fwd(slowLbl)
      mov r8, [r9 + offValObj]
      test r8, r8
      jz fwd(slowLbl)
      cmp byte [r8], 0
      jne fwd(slowLbl)
      mov r10, [r8 + offObjFields]
      cmp r10, fieldId
      jle fwd(slowLbl)
      movzx eax, byte [r8 + offObjArrKind]
      cmp al, intOnlyK
      jne fwd(tagCheckLbl)
      mov r8, [r8 + offObjFieldsPtr]
      test r8, r8
      jz fwd(slowLbl)
      mov r10, fieldId
      `shl` r10, 4
      add r10, r8
      add r10, blockDataOff
      mov rax, [r10 + offVsInt]
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(tagCheckLbl)
    dynasm a:
      arch x64
      mov r8, [r8 + offObjFieldsPtr]
      test r8, r8
      jz fwd(slowLbl)
      mov r10, fieldId
      `shl` r10, 4
      add r10, r8
      add r10, blockDataOff
      mov rax, [r10]
      cmp rax, tyInt
      jne fwd(slowLbl)
      mov rax, [r10 + offVsInt]
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    nregCallSlot2Imm(a, slowFn, sObj, fieldId.int32, objKind)
    nregStore(a, dst)
    a.localLabel(doneLbl)
  else:
    let rb0 = int(cast[uint64](ringBase) and 0xFFFF'u64)
    let rb1 = int((cast[uint64](ringBase) shr 16) and 0xFFFF'u64)
    let rb2 = int((cast[uint64](ringBase) shr 32) and 0xFFFF'u64)
    let rb3 = int((cast[uint64](ringBase) shr 48) and 0xFFFF'u64)
    let eb0 = int(cast[uint64](epochBase) and 0xFFFF'u64)
    let eb1 = int((cast[uint64](epochBase) shr 16) and 0xFFFF'u64)
    let eb2 = int((cast[uint64](epochBase) shr 32) and 0xFFFF'u64)
    let eb3 = int((cast[uint64](epochBase) shr 48) and 0xFFFF'u64)
    let elemOff = blockDataOff + fieldId * sizeVs
    dynasm a:
      arch aarch64
      ldr x10, [x19, dObj]
      lsr x11, x10, 32
      cbz x11, fwd(slowLbl)
      `and` x12, x10, jitRingMask
      lsl x12, x12, 3
      movz x13, rb0
      movk x13, rb1, lsl, 16
      movk x13, rb2, lsl, 32
      movk x13, rb3, lsl, 48
      add x13, x13, x12
      ldr x14, [x13]
      lsr x12, x12, 1
      movz x13, eb0
      movk x13, eb1, lsl, 16
      movk x13, eb2, lsl, 32
      movk x13, eb3, lsl, 48
      add x13, x13, x12
      ldr w15, [x13]
      cmp w15, w11
      b.ne fwd(slowLbl)
      ldr x13, [x14]
      cmp x13, tyObjectStorage
      b.ne fwd(slowLbl)
      ldr x13, [x14, offValObj]
      cbz x13, fwd(slowLbl)
      ldr w14, [x13]
      `and` w14, w14, 0xFF
      cbnz w14, fwd(slowLbl)
      ldr x14, [x13, offObjFields]
      cmp x14, fieldId
      b.le fwd(slowLbl)
      ldrb w11, [x13, offObjArrKind]
      cmp w11, intOnlyK
      b.ne fwd(tagCheckLbl)
      ldr x15, [x13, offObjFieldsPtr]
      cbz x15, fwd(slowLbl)
      add x14, x15, elemOff
      ldr x11, [x14, offVsInt]
      str x11, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(tagCheckLbl)
    dynasm a:
      arch aarch64
      ldr x15, [x13, offObjFieldsPtr]
      cbz x15, fwd(slowLbl)
      add x14, x15, elemOff
      ldr x11, [x14]
      cmp x11, tyInt
      b.ne fwd(slowLbl)
      ldr x11, [x14, offVsInt]
      str x11, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    nregCallSlot2Imm(a, slowFn, sObj, fieldId.int32, objKind)
    nregStore(a, dst)
    a.localLabel(doneLbl)

proc nregSetF*(a: var Assembler, slowFn: pointer, kinds: int32,
    fieldId: int, sObj, sVal: int, pc: int, tag: string = "") =
  ## [sObj].fieldId = sVal: int fast path slot-direct; every
  ## other value kind marshals to the slow bridge, which
  ## maintains the object kind exactly.
  let slowLbl = "rsS" & $pc & "f" & tag
  let doneLbl = "rsD" & $pc & "f" & tag
  let valKind = ((kinds shr 8) and 0xFF).int32
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let dObj = sObj * 8
  let dVal = sVal * 8
  when defined(amd64):
    if valKind == tyInt.int32:
      dynasm a:
        arch x64
        mov r11, [rbx + dVal]
        mov rsi, [rbx + dObj]
        mov rax, rsi
        `shr` rax, 32
        test eax, eax
        jz fwd(slowLbl)
        mov ecx, esi
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyObjectStorage
        jne fwd(slowLbl)
        mov r8, [r9 + offValObj]
        test r8, r8
        jz fwd(slowLbl)
        cmp byte [r8], 0
        jne fwd(slowLbl)
        mov r10, [r8 + offObjFields]
        cmp r10, fieldId
        jle fwd(slowLbl)
        mov r8, [r8 + offObjFieldsPtr]
        test r8, r8
        jz fwd(slowLbl)
        mov r10, fieldId
        `shl` r10, 4
        add r10, r8
        add r10, blockDataOff
        mov rax, valKind
        mov [r10], rax
        mov [r10 + offVsInt], r11
        jmp fwd(doneLbl)
      a.localLabel(slowLbl)
      nregBridge2i2(a, slowFn, sObj, sVal, fieldId.int32, kinds)
      a.localLabel(doneLbl)
    elif valKind == tyBool.int32:
      dynasm a:
        arch x64
        mov r11, [rbx + dVal]
        mov rsi, [rbx + dObj]
        mov rax, rsi
        `shr` rax, 32
        test eax, eax
        jz fwd(slowLbl)
        mov ecx, esi
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyObjectStorage
        jne fwd(slowLbl)
        mov r8, [r9 + offValObj]
        test r8, r8
        jz fwd(slowLbl)
        cmp byte [r8], 0
        jne fwd(slowLbl)
        mov r10, [r8 + offObjFields]
        cmp r10, fieldId
        jle fwd(slowLbl)
        movzx eax, byte [r8 + offObjArrKind]
        cmp al, arrGeneric.int
        jne fwd(slowLbl)
        mov r8, [r8 + offObjFieldsPtr]
        test r8, r8
        jz fwd(slowLbl)
        mov r10, fieldId
        `shl` r10, 4
        add r10, r8
        add r10, blockDataOff
        mov rax, valKind
        mov [r10], rax
        mov [r10 + offVsInt], r11
        jmp fwd(doneLbl)
      a.localLabel(slowLbl)
      nregBridge2i2(a, slowFn, sObj, sVal, fieldId.int32, kinds)
      a.localLabel(doneLbl)
    else:
      # Unknown/ref/float value kinds: object guard chain, then an
      # int-only value guard (raw slots store as int; tagged ints
      # resolve and store; everything else takes the bridge).
      let rawLbl = "rsR" & $pc & "f" & tag
      dynasm a:
        arch x64
        mov r11, [rbx + dVal]
        mov rsi, [rbx + dObj]
        mov rax, rsi
        `shr` rax, 32
        test eax, eax
        jz fwd(slowLbl)
        mov ecx, esi
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyObjectStorage
        jne fwd(slowLbl)
        mov r8, [r9 + offValObj]
        test r8, r8
        jz fwd(slowLbl)
        cmp byte [r8], 0
        jne fwd(slowLbl)
        mov r10, [r8 + offObjFields]
        cmp r10, fieldId
        jle fwd(slowLbl)
        mov r8, [r8 + offObjFieldsPtr]
        test r8, r8
        jz fwd(slowLbl)
        mov r10, fieldId
        `shl` r10, 4
        add r10, r8
        add r10, blockDataOff
        mov rax, r11
        `shr` rax, 32
        test eax, eax
        jz fwd(rawLbl)
        mov rcx, r11
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs rdx, ringBase
        add rdx, rcx
        mov rdx, [rdx]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(slowLbl)
        test rdx, rdx
        jz fwd(slowLbl)
        mov rax, [rdx]
        cmp rax, tyInt
        jne fwd(slowLbl)
        mov rdx, [rdx + offValObj]
        mov rax, tyInt
        mov [r10], rax
        mov [r10 + offVsInt], rdx
        jmp fwd(doneLbl)
      a.localLabel(rawLbl)
      dynasm a:
        arch x64
        mov rax, tyInt
        mov [r10], rax
        mov [r10 + offVsInt], r11
        jmp fwd(doneLbl)
      a.localLabel(slowLbl)
      nregBridge2i2(a, slowFn, sObj, sVal, fieldId.int32, kinds)
      a.localLabel(doneLbl)
  else:
    let rb0 = int(cast[uint64](ringBase) and 0xFFFF'u64)
    let rb1 = int((cast[uint64](ringBase) shr 16) and 0xFFFF'u64)
    let rb2 = int((cast[uint64](ringBase) shr 32) and 0xFFFF'u64)
    let rb3 = int((cast[uint64](ringBase) shr 48) and 0xFFFF'u64)
    let eb0 = int(cast[uint64](epochBase) and 0xFFFF'u64)
    let eb1 = int((cast[uint64](epochBase) shr 16) and 0xFFFF'u64)
    let eb2 = int((cast[uint64](epochBase) shr 32) and 0xFFFF'u64)
    let eb3 = int((cast[uint64](epochBase) shr 48) and 0xFFFF'u64)
    if valKind == tyInt.int32:
      dynasm a:
        arch aarch64
        ldr x9, [x19, dVal]
        ldr x11, [x19, dObj]
        lsr x12, x11, 32
        cbz x12, fwd(slowLbl)
        `and` x13, x11, jitRingMask
        lsl x13, x13, 3
        movz x14, rb0
        movk x14, rb1, lsl, 16
        movk x14, rb2, lsl, 32
        movk x14, rb3, lsl, 48
        add x14, x14, x13
        ldr x15, [x14]
        lsr x13, x13, 1
        movz x14, eb0
        movk x14, eb1, lsl, 16
        movk x14, eb2, lsl, 32
        movk x14, eb3, lsl, 48
        add x14, x14, x13
        ldr w14, [x14]
        cmp w14, w12
        b.ne fwd(slowLbl)
        ldr x14, [x15]
        cmp x14, tyObjectStorage
        b.ne fwd(slowLbl)
        ldr x14, [x15, offValObj]
        cbz x14, fwd(slowLbl)
        ldr w15, [x14]
        `and` w15, w15, 0xFF
        cbnz w15, fwd(slowLbl)
        ldr x15, [x14, offObjFields]
        cmp x15, fieldId
        b.le fwd(slowLbl)
        ldr x14, [x14, offObjFieldsPtr]
        cbz x14, fwd(slowLbl)
        mov x15, fieldId
        lsl x15, x15, 4
        add x15, x15, x14
        add x15, x15, blockDataOff
        mov x14, valKind
        str x14, [x15]
        str x9, [x15, offVsInt]
        b fwd(doneLbl)
      a.localLabel(slowLbl)
      nregBridge2i2(a, slowFn, sObj, sVal, fieldId.int32, kinds)
      a.localLabel(doneLbl)
    else:
      nregBridge2i2(a, slowFn, sObj, sVal, fieldId.int32, kinds)

proc nregGetDyn*(a: var Assembler, slowFn: pointer, kinds: int32,
    dst, sRecv, sKey: int, pc: int, boxFn: pointer,
    boxSlotFn: pointer, floatElem: bool,
    directItems: int = -1, directLen: int = -1,
    deoptLbl: int = -1, tag: string = "") =
  ## dst = [sRecv][sKey]: slot-direct port of `ngetDyn` fast
  ## paths (raw/float keys, IntOnly arrays, general-array
  ## int/float elements when `floatElem`, ASCII rope strings
  ## boxed via `boxFn(byte)`); marshaled slow bridge otherwise.
  ## ARM64 currently marshals straight to the bridge.
  let slowLbl = "rdS" & $pc & tag
  let doneLbl = "rdD" & $pc & tag
  let strLbl = "rdT" & $pc & tag
  let fltLbl = "rdF" & $pc & tag
  let keyBitsLbl = "gdK" & $pc & "b" & tag
  let keyConvLbl = "gdK" & $pc & "c" & tag
  let keyRawLbl = "gdK" & $pc & "r" & tag
  let keyFailLbl = "gdK" & $pc & "x" & tag
  let genLbl = "gdG" & $pc & tag
  let genFloatLbl = "gdGF" & $pc & tag
  let genTarget = if floatElem: genLbl else: slowLbl
  let dirFloatLbl = "gdDF" & $pc & tag
  let dirDeoptLbl = "gdDD" & $pc & tag
  let deoptStr = "L" & $deoptLbl
  let dirSlowTarget = if deoptLbl >= 0: dirDeoptLbl else: slowLbl
  let keyKind = ((kinds shr 8) and 0xFF).int32
  let boxAddr = cast[int64](boxFn)
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let byteTagsBase = jitByteCharTagsBase()
  let byteBoxLbl = "gdB" & $pc & tag
  let intOnlyK = arrIntOnly.int
  let dDst = dst * 8
  let dRecv = sRecv * 8
  let dKey = sKey * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov r12, [rbx + dKey]
      mov rsi, [rbx + dRecv]
    if keyKind == tyAny.int32:
      # Unknown static key kind: resolve float keys at runtime
      # (tagged float or genuine bits, integral values only),
      # store the converted int back to the key slot, and box
      # the slot on failure so the slow bridge decodes it by tag.
      dynasm a:
        arch x64
        mov rax, r12
        `shr` rax, 32
        test eax, eax
        jz fwd(keyRawLbl)
        mov ecx, r12d
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(keyBitsLbl)
        test r9, r9
        jz fwd(keyFailLbl)
        mov rax, [r9]
        cmp rax, tyFloat
        jne fwd(keyFailLbl)
        movsd xmm0, [r9 + offValObj]
        jmp fwd(keyConvLbl)
      a.localLabel(keyBitsLbl)
      dynasm a:
        arch x64
        mov ecx, eax
        `shr` ecx, 20
        `and` ecx, 0x7ff
        jz fwd(keyFailLbl)
        cmp eax, -1
        je fwd(keyFailLbl)
        movq xmm0, r12
      a.localLabel(keyConvLbl)
      dynasm a:
        arch x64
        cvttsd2si r12, xmm0
        cvtsi2sd xmm1, r12
        ucomisd xmm0, xmm1
        jp fwd(keyFailLbl)
        jne fwd(keyFailLbl)
        mov [rbx + dKey], r12
      a.localLabel(keyRawLbl)
    if keyKind == tyFloat.int32:
      dynasm a:
        arch x64
        mov rax, r12
        `shr` rax, 32
        test eax, eax
        jz fwd(fltLbl)
        mov ecx, r12d
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        je fwd(slowLbl)
      a.localLabel(fltLbl)
      dynasm a:
        arch x64
        movq xmm0, r12
        cvttsd2si r12, xmm0
        cvtsi2sd xmm1, r12
        ucomisd xmm0, xmm1
        jp fwd(slowLbl)
        jne fwd(slowLbl)
    if directItems >= 0:
      # Entry-validated array receiver (fragment specialization):
      # items pointer + length cached in scratch slots at closure
      # entry; bounds still checked per access, exotic elements
      # and out-of-range keys take the shared slow bridge.
      let dItems = directItems * 8
      let dLen = directLen * 8
      dynasm a:
        arch x64
        mov rax, r12
        test rax, rax
        jl fwd(slowLbl)
        cmp rax, [rbx + dLen]
        jae fwd(slowLbl)
        mov rcx, [rbx + dItems]
        `shl` rax, 4
        add rcx, rax
        mov rax, [rcx]
        cmp rax, tyFloat
        je fwd(dirFloatLbl)
        cmp rax, tyInt
        jne fwd(dirSlowTarget)
        mov rax, [rcx + offVsInt]
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
      a.localLabel(dirFloatLbl)
      dynasm a:
        arch x64
        mov rax, [rcx + offVsInt]
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    dynasm a:
      arch x64
      mov rax, r12
      `shr` rax, 32
      test eax, eax
      jnz fwd(slowLbl)
      mov rax, rsi
      `shr` rax, 32
      test eax, eax
      jz fwd(slowLbl)
      mov ecx, esi
      `and` ecx, jitRingMask
      `shl` rcx, 3
      movabs r8, ringBase
      add r8, rcx
      mov r9, [r8]
      `shr` rcx, 1
      movabs r8, epochBase
      add r8, rcx
      cmp [r8], eax
      jne fwd(slowLbl)
      mov rax, [r9]
      cmp rax, tyString
      je fwd(strLbl)
      cmp rax, tyArrayObject
      jne fwd(slowLbl)
      mov r8, [r9 + offValObj]
      test r8, r8
      jz fwd(slowLbl)
      cmp byte [r8], 0
      jne fwd(slowLbl)
      mov r10, [r8 + offObjFields]
      cmp r12, 0
      jl fwd(slowLbl)
      cmp r12, r10
      jge fwd(slowLbl)
      movzx eax, byte [r8 + offObjArrKind]
      cmp al, intOnlyK
      jne fwd(genTarget)
      mov r8, [r8 + offObjFieldsPtr]
      test r8, r8
      jz fwd(slowLbl)
      mov r10, r12
      `shl` r10, 4
      add r10, r8
      add r10, blockDataOff
      mov rax, [r10 + offVsInt]
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    if floatElem:
      # General (non-int-only) array: float/int elements ride raw
      # bits; anything else takes the slow bridge.
      a.localLabel(genLbl)
      dynasm a:
        arch x64
        mov r8, [r8 + offObjFieldsPtr]
        test r8, r8
        jz fwd(slowLbl)
        mov r10, r12
        `shl` r10, 4
        add r10, r8
        add r10, blockDataOff
        mov rax, [r10]
        cmp rax, tyFloat
        je fwd(genFloatLbl)
        cmp rax, tyInt
        jne fwd(dirSlowTarget)
        mov rax, [r10 + offVsInt]
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
      a.localLabel(genFloatLbl)
      dynasm a:
        arch x64
        mov rax, [r10 + offVsInt]
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    a.localLabel(strLbl)
    when defined(windows):
      dynasm a:
        arch x64
        mov r8, [r9 + offValObj]
        test r8, r8
        jz fwd(slowLbl)
        cmp byte [r8 + offRopeAscii], 0
        je fwd(slowLbl)
        cmp byte [r8 + offRopeCacheReady], 0
        je fwd(slowLbl)
        mov r10, [r8 + offRopeCache]
        cmp r12, 0
        jl fwd(slowLbl)
        cmp r12, r10
        jge fwd(slowLbl)
        mov r10, [r8 + offRopeCachePtr]
        add r10, r12
        movzx ecx, byte [r10 + blockDataOff]
        mov r11d, ecx
        movabs r10, byteTagsBase
        `shl` r11, 3
        add r10, r11
        mov rax, [r10]
        test rax, rax
        jz fwd(byteBoxLbl)
        mov edx, eax
        `and` edx, jitRingMask
        `shl` rdx, 3
        `shr` rdx, 1
        movabs r10, epochBase
        add r10, rdx
        mov edx, eax
        `shr` edx, 32
        cmp [r10], edx
        jne fwd(byteBoxLbl)
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
      a.localLabel(byteBoxLbl)
      dynasm a:
        arch x64
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, boxAddr
        call rax
        mov rsp, rbx
        pop rbx
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    else:
      dynasm a:
        arch x64
        mov r8, [r9 + offValObj]
        test r8, r8
        jz fwd(slowLbl)
        cmp byte [r8 + offRopeAscii], 0
        je fwd(slowLbl)
        cmp byte [r8 + offRopeCacheReady], 0
        je fwd(slowLbl)
        mov r10, [r8 + offRopeCache]
        cmp r12, 0
        jl fwd(slowLbl)
        cmp r12, r10
        jge fwd(slowLbl)
        mov r10, [r8 + offRopeCachePtr]
        add r10, r12
        movzx edi, byte [r10 + blockDataOff]
        mov r11d, edi
        movabs r10, byteTagsBase
        `shl` r11, 3
        add r10, r11
        mov rax, [r10]
        test rax, rax
        jz fwd(byteBoxLbl)
        mov ecx, eax
        `and` ecx, jitRingMask
        `shl` rcx, 3
        `shr` rcx, 1
        movabs r10, epochBase
        add r10, rcx
        mov ecx, eax
        `shr` ecx, 32
        cmp [r10], ecx
        jne fwd(byteBoxLbl)
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
      a.localLabel(byteBoxLbl)
      dynasm a:
        arch x64
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, boxAddr
        call rax
        mov rsp, rbx
        pop rbx
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    if deoptLbl >= 0:
      # Snapshot-exit trampoline (direct + general element guards).
      a.localLabel(dirDeoptLbl)
      dynasm a:
        arch x64
        jmp fwd(deoptStr)
    a.localLabel(keyFailLbl)
    nregCallSlotImm(a, boxSlotFn, sKey, tyFloat.int32)
    a.localLabel(slowLbl)
    nregBridge2(a, slowFn, sRecv, sKey, kinds)
    nregStore(a, dst)
    a.localLabel(doneLbl)
  else:
    if directItems >= 0:
      let dItems = directItems * 8
      let dLen = directLen * 8
      dynasm a:
        arch aarch64
        ldr x11, [x19, dKey]
        cmp x11, 0
        b.lt fwd(slowLbl)
        ldr x12, [x19, dLen]
        cmp x11, x12
        b.hs fwd(slowLbl)
        ldr x13, [x19, dItems]
        lsl x14, x11, 4
        add x13, x13, x14
        ldr x14, [x13]
        cmp x14, tyFloat
        b.eq fwd(dirFloatLbl)
        cmp x14, tyInt
        b.ne fwd(dirSlowTarget)
        ldr x9, [x13, offVsInt]
        str x9, [x19, dDst]
        b fwd(doneLbl)
      a.localLabel(dirFloatLbl)
      dynasm a:
        arch aarch64
        ldr x9, [x13, offVsInt]
        str x9, [x19, dDst]
      if deoptLbl >= 0:
        a.localLabel(dirDeoptLbl)
        dynasm a:
          arch aarch64
          b fwd(deoptStr)
      a.localLabel(slowLbl)
      nregBridge2(a, slowFn, sRecv, sKey, kinds)
      nregStore(a, dst)
      a.localLabel(doneLbl)
    else:
      nregBridge2(a, slowFn, sRecv, sKey, kinds)
      nregStore(a, dst)

proc nregSetDyn*(a: var Assembler, slowFn: pointer, kinds: int32,
    dst, sRecv, sKey, sVal: int, pc: int, boxFn: pointer, tag: string = "") =
  ## [sRecv][sKey] = sVal, dst = stored value slot: slot-direct
  ## port of `nsetDyn` fast paths (compiler-proven int values and
  ## runtime-resolved int values into in-bounds plain arrays);
  ## marshaled slow bridge otherwise. ARM64 marshals straight to
  ## the bridge for now.
  let slowLbl = "rdS" & $pc & "s" & tag
  let doneLbl = "rdD" & $pc & "s" & tag
  let valRawLbl = "rdV" & $pc & "r" & tag
  let valOkLbl = "rdV" & $pc & "o" & tag
  let keyFloatLbl = "rdK" & $pc & "f" & tag
  let keyBitsLbl = "rdK" & $pc & "b" & tag
  let keyConvLbl = "rdK" & $pc & "c" & tag
  let keyRawLbl = "rdK" & $pc & "r" & tag
  let keyFailLbl = "rdK" & $pc & "x" & tag
  let valKind = ((kinds shr 16) and 0xFF).int32
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let dDst = dst * 8
  let dRecv = sRecv * 8
  let dKey = sKey * 8
  let dVal = sVal * 8
  when defined(amd64):
    if valKind == tyInt.int32:
      dynasm a:
        arch x64
        mov r11, [rbx + dVal]
        mov r12, [rbx + dKey]
        mov rsi, [rbx + dRecv]
        mov rax, r12
        `shr` rax, 32
        test eax, eax
        jz fwd(keyRawLbl)
        mov ecx, r12d
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(keyBitsLbl)
        test r9, r9
        jz fwd(keyFailLbl)
        mov rax, [r9]
        cmp rax, tyFloat
        jne fwd(keyFailLbl)
        movsd xmm0, [r9 + offValObj]
        jmp fwd(keyConvLbl)
      a.localLabel(keyBitsLbl)
      dynasm a:
        arch x64
        mov ecx, eax
        `shr` ecx, 20
        `and` ecx, 0x7ff
        jz fwd(keyFailLbl)
        cmp eax, -1
        je fwd(keyFailLbl)
        movq xmm0, r12
      a.localLabel(keyConvLbl)
      dynasm a:
        arch x64
        cvttsd2si r12, xmm0
        cvtsi2sd xmm1, r12
        ucomisd xmm0, xmm1
        jp fwd(keyFailLbl)
        jne fwd(keyFailLbl)
        mov [rbx + dKey], r12
      a.localLabel(keyRawLbl)
      dynasm a:
        arch x64
        mov rax, rsi
        `shr` rax, 32
        test eax, eax
        jz fwd(slowLbl)
        mov ecx, esi
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyArrayObject
        jne fwd(slowLbl)
        mov r8, [r9 + offValObj]
        test r8, r8
        jz fwd(slowLbl)
        cmp byte [r8], 0
        jne fwd(slowLbl)
        mov r10, [r8 + offObjFields]
        cmp r12, 0
        jl fwd(slowLbl)
        cmp r12, r10
        jge fwd(slowLbl)
        mov r8, [r8 + offObjFieldsPtr]
        test r8, r8
        jz fwd(slowLbl)
        mov r10, r12
        `shl` r10, 4
        add r10, r8
        add r10, blockDataOff
        mov rax, valKind
        mov [r10], rax
        mov [r10 + offVsInt], r11
        mov [rbx + dDst], r11
        jmp fwd(doneLbl)
      a.localLabel(keyFailLbl)
      nregCallSlotImm(a, boxFn, sKey, tyFloat.int32)
      a.localLabel(slowLbl)
      nregBridge3s(a, slowFn, sRecv, sKey, sVal, kinds)
      nregStore(a, dst)
      a.localLabel(doneLbl)
    else:
      dynasm a:
        arch x64
        mov r11, [rbx + dVal]
        mov r12, [rbx + dKey]
        mov rsi, [rbx + dRecv]
        mov rax, r11
        `shr` rax, 32
        test eax, eax
        jz fwd(valRawLbl)
        mov ecx, r11d
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(slowLbl)
        test r9, r9
        jz fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyInt
        jne fwd(slowLbl)
        mov rdx, [r9 + offValObj]
        jmp fwd(valOkLbl)
      a.localLabel(valRawLbl)
      dynasm a:
        arch x64
        mov rdx, r11
      a.localLabel(valOkLbl)
      dynasm a:
        arch x64
        mov rax, r12
        `shr` rax, 32
        test eax, eax
        jz fwd(keyRawLbl)
        mov ecx, r12d
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(keyBitsLbl)
        test r9, r9
        jz fwd(keyFailLbl)
        mov rax, [r9]
        cmp rax, tyFloat
        jne fwd(keyFailLbl)
        movsd xmm0, [r9 + offValObj]
        jmp fwd(keyConvLbl)
      a.localLabel(keyBitsLbl)
      dynasm a:
        arch x64
        mov ecx, eax
        `shr` ecx, 20
        `and` ecx, 0x7ff
        jz fwd(keyFailLbl)
        cmp eax, -1
        je fwd(keyFailLbl)
        movq xmm0, r12
      a.localLabel(keyConvLbl)
      dynasm a:
        arch x64
        cvttsd2si r12, xmm0
        cvtsi2sd xmm1, r12
        ucomisd xmm0, xmm1
        jp fwd(keyFailLbl)
        jne fwd(keyFailLbl)
        mov [rbx + dKey], r12
      a.localLabel(keyRawLbl)
      dynasm a:
        arch x64
        mov rax, rsi
        `shr` rax, 32
        test eax, eax
        jz fwd(slowLbl)
        mov ecx, esi
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyArrayObject
        jne fwd(slowLbl)
        mov r8, [r9 + offValObj]
        test r8, r8
        jz fwd(slowLbl)
        cmp byte [r8], 0
        jne fwd(slowLbl)
        mov r10, [r8 + offObjFields]
        cmp r12, 0
        jl fwd(slowLbl)
        cmp r12, r10
        jge fwd(slowLbl)
        mov r8, [r8 + offObjFieldsPtr]
        test r8, r8
        jz fwd(slowLbl)
        mov r10, r12
        `shl` r10, 4
        add r10, r8
        add r10, blockDataOff
        mov rax, tyInt
        mov [r10], rax
        mov [r10 + offVsInt], rdx
        mov [rbx + dDst], r11
        jmp fwd(doneLbl)
      a.localLabel(keyFailLbl)
      nregCallSlotImm(a, boxFn, sKey, tyFloat.int32)
      a.localLabel(slowLbl)
      nregBridge3s(a, slowFn, sRecv, sKey, sVal, kinds)
      nregStore(a, dst)
      a.localLabel(doneLbl)
  else:
    nregBridge3s(a, slowFn, sRecv, sKey, sVal, kinds)
    nregStore(a, dst)

proc nregDynIntLaneGuarded*(a: var Assembler, slowFn: pointer,
    op: DynOpId, kinds: int32, dst, sa, sb: int, pc: int, tag: string, dstFloat: bool = false) =
  ## Slot-direct guarded DynOp int lane for arbitrary operands:
  ## both slots resolve to int64s exactly like `emitDynOpIntLane`
  ## (raw small ints trusted by the static-kind gate, tagged
  ## tyInt converts, everything else marshals to the slow bridge),
  ## then the int32/int64 ALU op with overflow and range fallbacks
  ## to the same bridge. Results store straight to the
  ## destination slot.
  let dDst = dst * 8
  let dA = sa * 8
  let dB = sb * 8
  let slowLbl = "rjS" & $pc & tag
  let doneLbl = "rjD" & $pc & tag
  when defined(amd64):
    let ringBase = jitRingBase()
    let epochBase = jitRingEpochBase()
    let bRawL = "rjbR" & $pc & tag
    let bOkL = "rjbO" & $pc & tag
    let aRawL = "rjaR" & $pc & tag
    let aOkL = "rjaO" & $pc & tag
    dynasm a:
      arch x64
      mov r12, [rbx + dB]
      mov rax, r12
      `shr` rax, 32
      test eax, eax
      jz fwd(bRawL)
      mov ecx, r12d
      `and` ecx, jitRingMask
      `shl` rcx, 3
      movabs r8, ringBase
      add r8, rcx
      mov r9, [r8]
      `shr` rcx, 1
      movabs r8, epochBase
      add r8, rcx
      cmp [r8], eax
      jne fwd(slowLbl)
      test r9, r9
      jz fwd(slowLbl)
      mov rax, [r9]
      cmp rax, tyInt
      jne fwd(slowLbl)
      mov r12, [r9 + offValObj]
      jmp fwd(bOkL)
    a.localLabel(bRawL)
    a.localLabel(bOkL)
    dynasm a:
      arch x64
      mov r11, [rbx + dA]
      mov rax, r11
      `shr` rax, 32
      test eax, eax
      jz fwd(aRawL)
      mov ecx, r11d
      `and` ecx, jitRingMask
      `shl` rcx, 3
      movabs r8, ringBase
      add r8, rcx
      mov r9, [r8]
      `shr` rcx, 1
      movabs r8, epochBase
      add r8, rcx
      cmp [r8], eax
      jne fwd(slowLbl)
      test r9, r9
      jz fwd(slowLbl)
      mov rax, [r9]
      cmp rax, tyInt
      jne fwd(slowLbl)
      mov r11, [r9 + offValObj]
      jmp fwd(aOkL)
    a.localLabel(aRawL)
    a.localLabel(aOkL)
    case op
    of dopAdd:
      dynasm a:
        arch x64
        mov rax, r11
        add rax, r12
        jo fwd(slowLbl)
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopSub:
      dynasm a:
        arch x64
        mov rax, r11
        sub rax, r12
        jo fwd(slowLbl)
      if dstFloat:
        dynasm a:
          arch x64
          cvtsi2sd xmm0, rax
          movq [rbx + dDst], xmm0
      else:
        dynasm a:
          arch x64
          mov [rbx + dDst], rax
      dynasm a:
        arch x64
        jmp fwd(doneLbl)
    of dopMul:
      dynasm a:
        arch x64
        mov rax, r11
        imul rax, r12
        jo fwd(slowLbl)
      if dstFloat:
        dynasm a:
          arch x64
          cvtsi2sd xmm0, rax
          movq [rbx + dDst], xmm0
      else:
        dynasm a:
          arch x64
          mov [rbx + dDst], rax
      dynasm a:
        arch x64
        jmp fwd(doneLbl)
    of dopEq:
      dynasm a:
        arch x64
        cmp r11, r12
        sete al
        movzx eax, al
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopNe:
      dynasm a:
        arch x64
        cmp r11, r12
        setne al
        movzx eax, al
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopBitAnd:
      dynasm a:
        arch x64
        mov eax, r11d
        `and` eax, r12d
        `shl` rax, 32
        `sar` rax, 32
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopBitOr:
      dynasm a:
        arch x64
        mov eax, r11d
        `or` eax, r12d
        `shl` rax, 32
        `sar` rax, 32
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopBitXor:
      dynasm a:
        arch x64
        mov eax, r11d
        `xor` eax, r12d
        `shl` rax, 32
        `sar` rax, 32
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopShl:
      dynasm a:
        arch x64
        mov eax, r11d
        mov ecx, r12d
        `and` ecx, 31
        `shl` eax, cl
        `shl` rax, 32
        `sar` rax, 32
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopShr:
      dynasm a:
        arch x64
        mov eax, r11d
        mov ecx, r12d
        `and` ecx, 31
        `sar` eax, cl
        `shl` rax, 32
        `sar` rax, 32
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopUshr:
      dynasm a:
        arch x64
        mov eax, r11d
        mov ecx, r12d
        `and` ecx, 31
        `shr` eax, cl
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    of dopMod:
      dynasm a:
        arch x64
        mov eax, r11d
        `shl` rax, 32
        `sar` rax, 32
        cmp r11, rax
        jne fwd(slowLbl)
        mov eax, r12d
        `shl` rax, 32
        `sar` rax, 32
        cmp r12, rax
        jne fwd(slowLbl)
        mov rcx, rax
        test rcx, rcx
        jz fwd(slowLbl)
        mov rax, r11
        cqo
        idiv rcx
        mov rax, rdx
        mov [rbx + dDst], rax
        jmp fwd(doneLbl)
    else:
      discard
    a.localLabel(slowLbl)
    nregBridge2i2(a, slowFn, sa, sb, kinds, op.int32)
    nregStore(a, dst)
    a.localLabel(doneLbl)
  else:
    let ringBase = jitRingBase()
    let epochBase = jitRingEpochBase()
    let rb0 = int(cast[uint64](ringBase) and 0xFFFF'u64)
    let rb1 = int((cast[uint64](ringBase) shr 16) and 0xFFFF'u64)
    let rb2 = int((cast[uint64](ringBase) shr 32) and 0xFFFF'u64)
    let rb3 = int((cast[uint64](ringBase) shr 48) and 0xFFFF'u64)
    let eb0 = int(cast[uint64](epochBase) and 0xFFFF'u64)
    let eb1 = int((cast[uint64](epochBase) shr 16) and 0xFFFF'u64)
    let eb2 = int((cast[uint64](epochBase) shr 32) and 0xFFFF'u64)
    let eb3 = int((cast[uint64](epochBase) shr 48) and 0xFFFF'u64)
    let bRawL = "rjbR" & $pc & tag
    let bOkL = "rjbO" & $pc & tag
    let aRawL = "rjaR" & $pc & tag
    let aOkL = "rjaO" & $pc & tag
    dynasm a:
      arch aarch64
      ldr x9, [x19, dB]
      lsr x11, x9, 32
      cbz x11, fwd(bRawL)
      `and` x12, x9, jitRingMask
      lsl x12, x12, 3
      movz x13, rb0
      movk x13, rb1, lsl, 16
      movk x13, rb2, lsl, 32
      movk x13, rb3, lsl, 48
      add x13, x13, x12
      ldr x14, [x13]
      lsr x12, x12, 1
      movz x13, eb0
      movk x13, eb1, lsl, 16
      movk x13, eb2, lsl, 32
      movk x13, eb3, lsl, 48
      add x13, x13, x12
      ldr w15, [x13]
      cmp w15, w11
      b.ne fwd(slowLbl)
      cbz x14, fwd(slowLbl)
      ldr x13, [x14]
      cmp x13, tyInt
      b.ne fwd(slowLbl)
      ldr x9, [x14, offValObj]
    a.localLabel(bRawL)
    a.localLabel(bOkL)
    dynasm a:
      arch aarch64
      ldr x10, [x19, dA]
      lsr x11, x10, 32
      cbz x11, fwd(aRawL)
      `and` x12, x10, jitRingMask
      lsl x12, x12, 3
      movz x13, rb0
      movk x13, rb1, lsl, 16
      movk x13, rb2, lsl, 32
      movk x13, rb3, lsl, 48
      add x13, x13, x12
      ldr x14, [x13]
      lsr x12, x12, 1
      movz x13, eb0
      movk x13, eb1, lsl, 16
      movk x13, eb2, lsl, 32
      movk x13, eb3, lsl, 48
      add x13, x13, x12
      ldr w15, [x13]
      cmp w15, w11
      b.ne fwd(slowLbl)
      cbz x14, fwd(slowLbl)
      ldr x13, [x14]
      cmp x13, tyInt
      b.ne fwd(slowLbl)
      ldr x10, [x14, offValObj]
    a.localLabel(aRawL)
    a.localLabel(aOkL)
    case op
    of dopAdd:
      dynasm a:
        arch aarch64
        adds x9, x10, x9
        b.vs fwd(slowLbl)
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of dopSub:
      dynasm a:
        arch aarch64
        subs x10, x10, x9
        b.vs fwd(slowLbl)
      if dstFloat:
        dynasm a:
          arch aarch64
          scvtf d0, x10
          fmov x11, d0
          str x11, [x19, dDst]
      else:
        dynasm a:
          arch aarch64
          str x10, [x19, dDst]
      dynasm a:
        arch aarch64
        b fwd(doneLbl)
    of dopMul:
      dynasm a:
        arch aarch64
        mul x11, x10, x9
        smulh x12, x10, x9
        asr x13, x11, 63
        cmp x12, x13
        b.ne fwd(slowLbl)
      if dstFloat:
        dynasm a:
          arch aarch64
          scvtf d0, x11
          fmov x10, d0
          str x10, [x19, dDst]
      else:
        dynasm a:
          arch aarch64
          str x11, [x19, dDst]
      dynasm a:
        arch aarch64
        b fwd(doneLbl)
    of dopEq:
      dynasm a:
        arch aarch64
        cmp x10, x9
        cset w9, eq
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of dopNe:
      dynasm a:
        arch aarch64
        cmp x10, x9
        cset w9, ne
        str x9, [x19, dDst]
        b fwd(doneLbl)
    of dopBitAnd:
      dynasm a:
        arch aarch64
        `and` x13, x10, x9
        lsl x13, x13, 32
        asr x13, x13, 32
        str x13, [x19, dDst]
        b fwd(doneLbl)
    of dopBitOr:
      dynasm a:
        arch aarch64
        orr x13, x10, x9
        lsl x13, x13, 32
        asr x13, x13, 32
        str x13, [x19, dDst]
        b fwd(doneLbl)
    of dopBitXor:
      dynasm a:
        arch aarch64
        eor x13, x10, x9
        lsl x13, x13, 32
        asr x13, x13, 32
        str x13, [x19, dDst]
        b fwd(doneLbl)
    of dopShl:
      dynasm a:
        arch aarch64
        `and` x13, x9, 31
        lsl x13, x10, x13
        lsl x13, x13, 32
        asr x13, x13, 32
        str x13, [x19, dDst]
        b fwd(doneLbl)
    of dopShr:
      dynasm a:
        arch aarch64
        `and` x13, x9, 31
        lsl x10, x10, 32
        asr x10, x10, 32
        asr x10, x10, x13
        str x10, [x19, dDst]
        b fwd(doneLbl)
    of dopUshr:
      dynasm a:
        arch aarch64
        `and` x13, x9, 31
        lsl x10, x10, 32
        lsr x10, x10, 32
        lsr x10, x10, x13
        str x10, [x19, dDst]
        b fwd(doneLbl)
    of dopMod:
      dynasm a:
        arch aarch64
        lsl x13, x10, 32
        asr x13, x13, 32
        cmp x10, x13
        b.ne fwd(slowLbl)
        lsl x13, x9, 32
        asr x13, x13, 32
        cmp x9, x13
        b.ne fwd(slowLbl)
        cbz x9, fwd(slowLbl)
        sdiv x13, x10, x9
        msub x13, x13, x9, x10
        str x13, [x19, dDst]
        b fwd(doneLbl)
    else:
      discard
    a.localLabel(slowLbl)
    nregBridge2i2(a, slowFn, sa, sb, kinds, op.int32)
    nregStore(a, dst)
    a.localLabel(doneLbl)

proc nregFloorGuarded*(a: var Assembler, slowFn: pointer, kind: int32,
    dst, src: int, pc: int, tag: string, untagged: bool) =
  ## dst = floor(src) with the guarded lane's resolve-first rules for
  ## one operand; anything unresolvable falls back to the
  ## marshaled slow bridge `slowFn(slotValue, kind)`.
  let dDst = dst * 8
  let dSrc = src * 8
  let slowLbl = "rfS" & $pc & tag
  let doneLbl = "rfD" & $pc & tag
  let rawL = "rfR" & $pc & tag
  let convL = "rfC" & $pc & tag
  let flL = "rfF" & $pc & tag
  let okL = "rfO" & $pc & tag
  let expL = "rfE" & $pc & tag
  let signMask = cast[int64](0x8000_0000_0000_0000'u64)
  when defined(amd64):
    let ringBase = jitRingBase()
    let epochBase = jitRingEpochBase()
    dynasm a:
      arch x64
      mov r12, [rbx + dSrc]
      mov rax, r12
      `shr` rax, 32
      test eax, eax
      jz fwd(rawL)
    if untagged:
      dynasm a:
        arch x64
        jmp fwd(expL)
    else:
      dynasm a:
        arch x64
        mov ecx, r12d
        `and` ecx, jitRingMask
        `shl` rcx, 3
        movabs r8, ringBase
        add r8, rcx
        mov r9, [r8]
        `shr` rcx, 1
        movabs r8, epochBase
        add r8, rcx
        cmp [r8], eax
        jne fwd(expL)
        test r9, r9
        jz fwd(slowLbl)
        mov rax, [r9]
        cmp rax, tyInt
        jne fwd(flL)
        mov r12, [r9 + offValObj]
        jmp fwd(convL)
      a.localLabel(flL)
      dynasm a:
        arch x64
        cmp rax, tyFloat
        jne fwd(slowLbl)
        movsd xmm0, [r9 + offValObj]
        jmp fwd(okL)
    a.localLabel(expL)
    dynasm a:
      arch x64
      mov ecx, eax
      `shr` ecx, 20
      `and` ecx, 0x7ff
      jz fwd(slowLbl)
      cmp eax, -1
      je fwd(slowLbl)
      movq xmm0, r12
      jmp fwd(okL)
    a.localLabel(rawL)
    a.localLabel(convL)
    dynasm a:
      arch x64
      cvtsi2sd xmm0, r12
    a.localLabel(okL)
    dynasm a:
      arch x64
      roundsd xmm0, xmm0, 1
      movq rax, xmm0
      mov [rbx + dDst], rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    nregCallSlotImmVal(a, slowFn, src, kind)
    nregStore(a, dst)
    a.localLabel(doneLbl)
  else:
    let ringBase = jitRingBase()
    let epochBase = jitRingEpochBase()
    let rb0 = int(cast[uint64](ringBase) and 0xFFFF'u64)
    let rb1 = int((cast[uint64](ringBase) shr 16) and 0xFFFF'u64)
    let rb2 = int((cast[uint64](ringBase) shr 32) and 0xFFFF'u64)
    let rb3 = int((cast[uint64](ringBase) shr 48) and 0xFFFF'u64)
    let eb0 = int(cast[uint64](epochBase) and 0xFFFF'u64)
    let eb1 = int((cast[uint64](epochBase) shr 16) and 0xFFFF'u64)
    let eb2 = int((cast[uint64](epochBase) shr 32) and 0xFFFF'u64)
    let eb3 = int((cast[uint64](epochBase) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x9, [x19, dSrc]
      lsr x11, x9, 32
      cbz x11, fwd(rawL)
    if untagged:
      dynasm a:
        arch aarch64
        b fwd(expL)
    else:
      dynasm a:
        arch aarch64
        `and` x12, x9, jitRingMask
        lsl x12, x12, 3
        movz x13, rb0
        movk x13, rb1, lsl, 16
        movk x13, rb2, lsl, 32
        movk x13, rb3, lsl, 48
        add x13, x13, x12
        ldr x14, [x13]
        lsr x12, x12, 1
        movz x13, eb0
        movk x13, eb1, lsl, 16
        movk x13, eb2, lsl, 32
        movk x13, eb3, lsl, 48
        add x13, x13, x12
        ldr w15, [x13]
        cmp w15, w11
        b.ne fwd(expL)
        cbz x14, fwd(slowLbl)
        ldr x13, [x14]
        cmp x13, tyInt
        b.ne fwd(flL)
        ldr x9, [x14, offValObj]
        scvtf d0, x9
        b fwd(okL)
      a.localLabel(flL)
      dynasm a:
        arch aarch64
        cmp x13, tyFloat
        b.ne fwd(slowLbl)
        ldr d0, [x14, offValObj]
        b fwd(okL)
    a.localLabel(expL)
    dynasm a:
      arch aarch64
      mvn w12, w11
      cbz w12, fwd(slowLbl)
      lsr w12, w11, 20
      `and` w12, w12, 0x7ff
      cbz w12, fwd(slowLbl)
      fmov d0, x9
      b fwd(okL)
    a.localLabel(rawL)
    dynasm a:
      arch aarch64
      scvtf d0, x9
    a.localLabel(okL)
    dynasm a:
      arch aarch64
      frintm d0, d0
      fmov x9, d0
      str x9, [x19, dDst]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    nregCallSlotImmVal(a, slowFn, src, kind)
    nregStore(a, dst)
    a.localLabel(doneLbl)


proc nregCallFlat*(a: var Assembler, fn: pointer, procArg: int64,
    typesPtr: pointer, slots: seq[int]) =
  ## rax/x0 = fn(procArg, flatArgs, argc, typesPtr) with the flat
  ## argument array built directly from frame slots on the native
  ## stack (the slot-direct counterpart of push staging plus
  ## `ncallInvokeTyped`). The outgoing area is released before
  ## returning; the result stays in rax/x9.
  let nArgs = slots.len
  let fnAddr = cast[int64](fn)
  let typesAddr = cast[int64](typesPtr)
  when defined(amd64):
    if nArgs > 0:
      let bytes = nArgs * 8
      dynasm a:
        arch x64
        sub rsp, bytes
      for i, s in slots:
        let dSlot = s * 8
        let dOff = i * 8
        dynasm a:
          arch x64
          mov rax, [rbx + dSlot]
          mov [rsp + dOff], rax
    when defined(windows):
      dynasm a:
        arch x64
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        lea rdx, [rbx + 8]
        mov r8d, nArgs
        movabs r9, typesAddr
        movabs rcx, procArg
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        lea rsi, [rbx + 8]
        mov edx, nArgs
        movabs rcx, typesAddr
        movabs rdi, procArg
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    if nArgs > 0:
      let bytes = nArgs * 8
      dynasm a:
        arch x64
        add rsp, bytes
  else:
    let allocBytes = ((nArgs * 8 + 15) div 16) * 16
    let t0 = int(cast[uint64](typesAddr) and 0xFFFF'u64)
    let t1 = int((cast[uint64](typesAddr) shr 16) and 0xFFFF'u64)
    let t2 = int((cast[uint64](typesAddr) shr 32) and 0xFFFF'u64)
    let t3 = int((cast[uint64](typesAddr) shr 48) and 0xFFFF'u64)
    let p0 = int(cast[uint64](procArg) and 0xFFFF'u64)
    let p1 = int((cast[uint64](procArg) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](procArg) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](procArg) shr 48) and 0xFFFF'u64)
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    if nArgs > 0:
      for _ in 0 ..< allocBytes div 16:
        dynasm a:
          arch aarch64
          str xzr, [sp, -16], pre
      for i, s in slots:
        let dSlot = s * 8
        let dOff = i * 8
        dynasm a:
          arch aarch64
          ldr x9, [x19, dSlot]
          str x9, [sp, dOff]
    dynasm a:
      arch aarch64
      mov x20, sp
      mov x2, nArgs
      movz x3, t0
      movk x3, t1, lsl, 16
      movk x3, t2, lsl, 32
      movk x3, t3, lsl, 48
      movz x0, p0
      movk x0, p1, lsl, 16
      movk x0, p2, lsl, 32
      movk x0, p3, lsl, 48
      mov x1, x20
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0
    if nArgs > 0:
      for _ in 0 ..< allocBytes div 16:
        dynasm a:
          arch aarch64
          ldr xzr, [sp], 16

proc nregCallDirect*(a: var Assembler, codePtr: pointer,
    frameBase: int, slots: seq[int], wants, haves: seq[int32],
    convFn: pointer, probeInt: seq[bool] = @[], tag: string = "") =
  ## Direct compiled-to-compiled call: arguments convert (or
  ## probe-skip) into the callee frame built in this frame's
  ## scratch region at slot `frameBase`, then the callee native
  ## entry runs with flatArgs pointing at that region. Result
  ## stays in rax/x9. No native stack frame is reserved (the
  ## region is caller frame slots, allocated at compile time).
  let nArgs = slots.len
  let convAddr = cast[int64](convFn)
  let codeAddr = cast[int64](codePtr)
  let frameOff = frameBase * 8
  when defined(amd64):
    for i, s in slots:
      let dSlot = s * 8
      let dOff = frameOff + i * 8
      if i < wants.len and wants[i] != haves[i]:
        when defined(windows):
          if i < probeInt.len and probeInt[i]:
            let rawLbl = "dcP" & tag & "_" & $i & "r"
            let doneLbl = "dcP" & tag & "_" & $i & "d"
            dynasm a:
              arch x64
              mov rcx, [rbx + dSlot]
              mov rax, rcx
              mov r10, rax
              `shr` r10, 32
              test r10d, r10d
              jz fwd(rawLbl)
              mov edx, wants[i]
              mov r8d, haves[i]
              push rbx
              mov rbx, rsp
              `and` rsp, -16
              sub rsp, 32
              movabs rax, convAddr
              call rax
              mov rsp, rbx
              pop rbx
              mov [rbx + dOff], rax
              jmp fwd(doneLbl)
            a.localLabel(rawLbl)
            dynasm a:
              arch x64
              mov [rbx + dOff], rax
            a.localLabel(doneLbl)
          else:
            dynasm a:
              arch x64
              mov rcx, [rbx + dSlot]
              mov edx, wants[i]
              mov r8d, haves[i]
              push rbx
              mov rbx, rsp
              `and` rsp, -16
              sub rsp, 32
              movabs rax, convAddr
              call rax
              mov rsp, rbx
              pop rbx
              mov [rbx + dOff], rax
        else:
          if i < probeInt.len and probeInt[i]:
            let rawLbl = "dcP" & tag & "_" & $i & "r"
            let doneLbl = "dcP" & tag & "_" & $i & "d"
            dynasm a:
              arch x64
              mov rax, [rbx + dSlot]
              mov rcx, rax
              `shr` rcx, 32
              test ecx, ecx
              jz fwd(rawLbl)
              mov rdi, rax
              mov esi, wants[i]
              mov edx, haves[i]
              push rbx
              mov rbx, rsp
              `and` rsp, -16
              movabs rax, convAddr
              call rax
              mov rsp, rbx
              pop rbx
              mov [rbx + dOff], rax
              jmp fwd(doneLbl)
            a.localLabel(rawLbl)
            dynasm a:
              arch x64
              mov [rbx + dOff], rax
            a.localLabel(doneLbl)
          else:
            dynasm a:
              arch x64
              mov rdi, [rbx + dSlot]
              mov esi, wants[i]
              mov edx, haves[i]
              push rbx
              mov rbx, rsp
              `and` rsp, -16
              movabs rax, convAddr
              call rax
              mov rsp, rbx
              pop rbx
              mov [rbx + dOff], rax
      else:
        dynasm a:
          arch x64
          mov rax, [rbx + dSlot]
          mov [rbx + dOff], rax
    when defined(windows):
      dynasm a:
        arch x64
        lea rcx, [rbx + frameOff]
        mov edx, nArgs
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, codeAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        lea rdi, [rbx + frameOff]
        mov esi, nArgs
        movabs rax, codeAddr
        call rax
  else:
    for i, s in slots:
      let dSlot = s * 8
      let dOff = frameOff + i * 8
      if i < wants.len and wants[i] != haves[i]:
        let c0 = int(cast[uint64](convAddr) and 0xFFFF'u64)
        let c1 = int((cast[uint64](convAddr) shr 16) and 0xFFFF'u64)
        let c2 = int((cast[uint64](convAddr) shr 32) and 0xFFFF'u64)
        let c3 = int((cast[uint64](convAddr) shr 48) and 0xFFFF'u64)
        if i < probeInt.len and probeInt[i]:
          let rawLbl = "dcP" & tag & "_" & $i & "r"
          let doneLbl = "dcP" & tag & "_" & $i & "d"
          dynasm a:
            arch aarch64
            ldr x0, [x19, dSlot]
            lsr x1, x0, 32
            cbz x1, fwd(rawLbl)
            mov x1, wants[i]
            mov x2, haves[i]
            movz x16, c0
            movk x16, c1, lsl, 16
            movk x16, c2, lsl, 32
            movk x16, c3, lsl, 48
            blr x16
            str x0, [x19, dOff]
            b fwd(doneLbl)
          a.localLabel(rawLbl)
          dynasm a:
            arch aarch64
            str x0, [x19, dOff]
          a.localLabel(doneLbl)
        else:
          dynasm a:
            arch aarch64
            ldr x0, [x19, dSlot]
            mov x1, wants[i]
            mov x2, haves[i]
            movz x16, c0
            movk x16, c1, lsl, 16
            movk x16, c2, lsl, 32
            movk x16, c3, lsl, 48
            blr x16
            str x0, [x19, dOff]
      else:
        dynasm a:
          arch aarch64
          ldr x9, [x19, dSlot]
          str x9, [x19, dOff]
    let p0 = int(cast[uint64](codeAddr) and 0xFFFF'u64)
    let p1 = int((cast[uint64](codeAddr) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](codeAddr) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](codeAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      add x0, x19, frameOff
      mov x1, nArgs
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48
      blr x16
      mov x9, x0

proc nregCallSelfFlat*(a: var Assembler, convFn: pointer,
    slots: seq[int], wants, haves: seq[int32], frameSlots: int,
    probeInt: seq[bool] = @[], tag: string = ""): int =
  ## Direct self-call with the outgoing frame built directly from
  ## frame slots: reserves the callee frame on the native stack,
  ## converts each argument in flight (jitConvertSlot when the
  ## declared want differs from the baked have), stores args
  ## packed at the frame base, calls the patched self hole, and
  ## releases the area. Result stays in rax/x9. Returns the hole
  ## offset for `ncallSelfPatch`.
  let nArgs = slots.len
  let slotsTotal = max(frameSlots, nArgs)
  let convAddr = cast[int64](convFn)
  when defined(amd64):
    let bytes = slotsTotal * 8
    dynasm a:
      arch x64
      sub rsp, bytes
    for i, s in slots:
      let dSlot = s * 8
      let dOff = i * 8
      if i < wants.len and wants[i] != haves[i]:
        when defined(windows):
          if i < probeInt.len and probeInt[i]:
            let rawLbl = "scP" & tag & "_" & $i & "r"
            let doneLbl = "scP" & tag & "_" & $i & "d"
            dynasm a:
              arch x64
              mov rcx, [rbx + dSlot]
              mov rax, rcx
              mov r10, rax
              `shr` r10, 32
              test r10d, r10d
              jz fwd(rawLbl)
              mov edx, wants[i]
              mov r8d, haves[i]
              push rbx
              mov rbx, rsp
              `and` rsp, -16
              sub rsp, 32
              movabs rax, convAddr
              call rax
              mov rsp, rbx
              pop rbx
              mov [rsp + dOff], rax
              jmp fwd(doneLbl)
            a.localLabel(rawLbl)
            dynasm a:
              arch x64
              mov [rsp + dOff], rax
            a.localLabel(doneLbl)
          else:
            dynasm a:
              arch x64
              mov rcx, [rbx + dSlot]
              mov edx, wants[i]
              mov r8d, haves[i]
              push rbx
              mov rbx, rsp
              `and` rsp, -16
              sub rsp, 32
              movabs rax, convAddr
              call rax
              mov rsp, rbx
              pop rbx
              mov [rsp + dOff], rax
        else:
          if i < probeInt.len and probeInt[i]:
            let rawLbl = "scP" & tag & "_" & $i & "r"
            let doneLbl = "scP" & tag & "_" & $i & "d"
            dynasm a:
              arch x64
              mov rax, [rbx + dSlot]
              mov rcx, rax
              `shr` rcx, 32
              test ecx, ecx
              jz fwd(rawLbl)
              mov rdi, rax
              mov esi, wants[i]
              mov edx, haves[i]
              push rbx
              mov rbx, rsp
              `and` rsp, -16
              movabs rax, convAddr
              call rax
              mov rsp, rbx
              pop rbx
              mov [rsp + dOff], rax
              jmp fwd(doneLbl)
            a.localLabel(rawLbl)
            dynasm a:
              arch x64
              mov [rsp + dOff], rax
            a.localLabel(doneLbl)
          else:
            dynasm a:
              arch x64
              mov rdi, [rbx + dSlot]
              mov esi, wants[i]
              mov edx, haves[i]
              push rbx
              mov rbx, rsp
              `and` rsp, -16
              movabs rax, convAddr
              call rax
              mov rsp, rbx
              pop rbx
              mov [rsp + dOff], rax
      else:
        dynasm a:
          arch x64
          mov rax, [rbx + dSlot]
          mov [rsp + dOff], rax
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, rsp
        mov edx, nArgs
        movabs rax, 0
        call rax
    else:
      dynasm a:
        arch x64
        mov rdi, rsp
        mov esi, nArgs
        movabs rax, 0
        call rax
    result = int(a.offset()) - 10
    assert a.staging[result - 2] == 0x48'u8
    assert a.staging[result - 1] == 0xB8'u8
    dynasm a:
      arch x64
      add rsp, bytes
  else:
    let allocBytes = ((slotsTotal * 8 + 15) div 16) * 16
    for _ in 0 ..< allocBytes div 16:
      dynasm a:
        arch aarch64
        str xzr, [sp, -16], pre
    for i, s in slots:
      let dSlot = s * 8
      let dOff = i * 8
      if i < wants.len and wants[i] != haves[i]:
        let c0 = int(cast[uint64](convAddr) and 0xFFFF'u64)
        let c1 = int((cast[uint64](convAddr) shr 16) and 0xFFFF'u64)
        let c2 = int((cast[uint64](convAddr) shr 32) and 0xFFFF'u64)
        let c3 = int((cast[uint64](convAddr) shr 48) and 0xFFFF'u64)
        if i < probeInt.len and probeInt[i]:
          let rawLbl = "scP" & tag & "_" & $i & "r"
          let doneLbl = "scP" & tag & "_" & $i & "d"
          dynasm a:
            arch aarch64
            ldr x0, [x19, dSlot]
            lsr x1, x0, 32
            cbz x1, fwd(rawLbl)
            mov x1, wants[i]
            mov x2, haves[i]
            movz x16, c0
            movk x16, c1, lsl, 16
            movk x16, c2, lsl, 32
            movk x16, c3, lsl, 48
            blr x16
            str x0, [sp, dOff]
            b fwd(doneLbl)
          a.localLabel(rawLbl)
          dynasm a:
            arch aarch64
            str x0, [sp, dOff]
          a.localLabel(doneLbl)
        else:
          dynasm a:
            arch aarch64
            ldr x0, [x19, dSlot]
            mov x1, wants[i]
            mov x2, haves[i]
            movz x16, c0
            movk x16, c1, lsl, 16
            movk x16, c2, lsl, 32
            movk x16, c3, lsl, 48
            blr x16
            str x0, [sp, dOff]
      else:
        dynasm a:
          arch aarch64
          ldr x9, [x19, dSlot]
          str x9, [sp, dOff]
    dynasm a:
      arch aarch64
      mov x0, sp
      mov x1, nArgs
      movz x16, 0
      movk x16, 0, lsl, 16
      movk x16, 0, lsl, 32
      movk x16, 0, lsl, 48
      blr x16
      mov x9, x0
    result = int(a.offset()) - 24
    assert a.staging[result + 2] == 0x80'u8
    assert a.staging[result + 3] == 0xD2'u8
    for k in 1 ..< 4:
      assert a.staging[result + k * 4 + 2] == (0x80 or (k shl 5)).uint8
      assert a.staging[result + k * 4 + 3] == (0xF2'u8)
    for _ in 0 ..< allocBytes div 16:
      dynasm a:
        arch aarch64
        ldr xzr, [sp], 16

proc nregReturnImm*(a: var Assembler, imm: int64) =
  ## Return an immediate in rax/x0 with the standard frame
  ## teardown (fragment side-exit stubs).
  when defined(amd64):
    dynasm a:
      arch x64
      movabs rax, imm
  else:
    let u = cast[uint64](imm)
    let lo = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x0, lo
      movk x0, p1, lsl, 16
      movk x0, p2, lsl, 32
      movk x0, p3, lsl, 48
  nregReturnVal(a)

when defined(amd64):
  proc nregCallSelfPatch*(base: pointer, hole: int, selfAddr: pointer) =
    ## Write the self address into a hole recorded by
    ## `nregCallSelfFlat` (x64 movabs imm64 field).
    let u = cast[uint64](selfAddr)
    let dst = cast[ptr UncheckedArray[byte]](cast[int](base) + hole)
    for i in 0 ..< 8:
      dst[i] = cast[byte]((u shr (i * 8)) and 0xFF'u64)
else:
  proc nregCallSelfPatch*(base: pointer, hole: int, selfAddr: pointer) =
    ## ARM64 halfword patch for the movz/movk hole sequence (same
    ## encoding dance as the shared `ncallSelfPatch`).
    let u = cast[uint64](selfAddr)
    let dst = cast[ptr UncheckedArray[byte]](cast[int](base) + hole)
    for k in 0 ..< 4:
      let chunk = (u shr (k * 16)) and 0xFFFF'u64
      dst[k * 4] = (dst[k * 4] and 0x1F) or
        cast[byte]((chunk and 0x7) shl 5)
      dst[k * 4 + 1] = cast[byte]((chunk shr 3) and 0xFF)
      dst[k * 4 + 2] = (dst[k * 4 + 2] and 0xE0) or
        cast[byte]((chunk shr 11) and 0x1F)


## Register-backend frame/label/ring helpers ported from the
## shared emitter (same machine code, register-backend names):
## prologue/epilogue conventions and lap ring calls marshal
## through argument registers, never the operand stack.

proc nregLabel*(a: var Assembler, n: int) =
  ## Bind jump-target label number n (VanCode numbering).
  a.localLabel("L" & $n)


type RegJit* = object
  a*: Assembler

proc initRegJit*(): RegJit =
  when defined(amd64):
    result.a = newAssembler(akX64)
  else:
    result.a = newAssembler(akAarch64)

proc regJitFinish*(s: var RegJit): ExecutableBuffer =
  s.a.finalize()

proc nregPrologue*(a: var Assembler, pins: int = 0) =
  ## `pins` > 0 also pushes r13/r14/r15 (callee-saved pin
  ## registers, by count) plus an alignment dummy when parity
  ## requires (see pinPad), preserving 16-byte call alignment.
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Frame setup: save rbp/rbx/r12/rsi/rdi, point rbx at flatArgs.
        # Windows x64 entry: rcx=flatArgs (rdx=argc). rsi/rdi are
        # callee-saved on Windows (caller-saved on SysV) and the guards
        # use rsi as scratch, so both must be preserved; saving both
        # keeps the 5-push frame 16-byte aligned.
        push rbp
        mov rbp, rsp
        push rbx
        push r12
        push rsi
        push rdi
        mov rbx, rcx
    else:
      dynasm a:
        arch x64
        # Frame setup: save rbp/rbx/r12, point rbx at the flatArgs base
        # SysV entry: rdi=flatArgs (rsi=argc)
        push rbp
        mov rbp, rsp
        push rbx
        push r12
        mov rbx, rdi
    if pins > 0:
      if pins >= 1:
        dynasm a:
          arch x64
          push r13
      if pins >= 2:
        dynasm a:
          arch x64
          push r14
      if pins >= 3:
        dynasm a:
          arch x64
          push r15
      if pinPad(pins):
        dynasm a:
          arch x64
          push rcx
  else:
    # ARM64 entry is x0=flatArgs, x1=argc on BOTH SysV and Windows
    # (Windows ARM64 uses X0-X7 like AAPCS64, no shadow space), so no
    # `when defined(windows)` split is needed here or in the x0-x3
    # bridge trampolines below. Both Windows runners in CI execute the
    # x64 emitter above (even windows-11-arm builds amd64 binaries that
    # run emulated), which is why the Windows x64 fix covers both.
    dynasm a:
      arch aarch64
      # Frame setup: save fp/lr plus x19/x20, point x19 at flatArgs
      stp x29, x30, [sp, -48], pre
      mov x29, sp
      str x19, [sp, 16]
      str x20, [sp, 24]
      mov x19, x0


proc nregJumpFwd*(a: var Assembler, target: int) =
  let lbl = "L" & $target
  when defined(amd64):
    dynasm a:
      arch x64
      # Unconditional forward jump to a VanCode-numbered label
      jmp fwd(lbl)
  else:
    dynasm a:
      arch aarch64
      b fwd(lbl)

proc nregJumpBack*(a: var Assembler, target: int) =
  let lbl = "L" & $target
  when defined(amd64):
    dynasm a:
      arch x64
      # Unconditional backward jump (loop back-edge)
      jmp bwd(lbl)
  else:
    dynasm a:
      arch aarch64
      b bwd(lbl)


proc nregRingCheckpoint*(a: var Assembler, fn: pointer) =
  ## Push the ring watermark for a native-to-native call
  ## (`jitRingCheckpoint`). No stack effect; rax is clobbered (no live
  ## value at the call-prep point).
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16


proc nregRingCommit*(a: var Assembler, fn: pointer) =
  ## Re-root the self-call result in rax (`jitRingCommit`): discards the
  ## callee's ring temporaries, keeps ancestor tags alive. No stack
  ## effect (result stays in rax for `ncallFinish`).
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, rax
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        mov rdi, rax
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    # Result arrives in the scratch reg x9 (register-backend
    # convention), the callee takes/returns it in x0: marshal both
    # ways. The stack backend's twin gets away without this because
    # its result register already is rax/x0.
    dynasm a:
      arch aarch64
      mov x0, x9
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      mov x9, x0


proc nregRingLapMark*(a: var Assembler, fn: pointer, site: int32) =
  ## Record the lap-start ring position (`jitRingMarkLap`): emits a
  ## call with the site id as the sole argument. No stack effect and
  ## no live TOS at the emission points (loop headers flush first);
  ## caller-saved regs are clobbered.
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov ecx, site
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        mov edi, site
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      mov x0, site
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16


proc nregRingLapCompactIndexed*(a: var Assembler, fn: pointer, site: int32,
    idxPtr: pointer, nIdx: int) =
  ## Indexed-collect variant of `nregRingLapCompact`
  ## (`jitRingCompactLapIndexed`): passes the frame-slot base, the
  ## immortal slot-index array, its length, and the site id.
  let fnAddr = cast[int64](fn)
  let idxAddr = cast[int64](idxPtr)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, rbx
        movabs rdx, idxAddr
        mov r8d, nIdx
        mov r9d, site
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        mov rdi, rbx
        movabs rsi, idxAddr
        mov edx, nIdx
        mov ecx, site
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    let i0 = int(cast[uint64](idxAddr) and 0xFFFF'u64)
    let i1 = int((cast[uint64](idxAddr) shr 16) and 0xFFFF'u64)
    let i2 = int((cast[uint64](idxAddr) shr 32) and 0xFFFF'u64)
    let i3 = int((cast[uint64](idxAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      mov x0, x19
      movz x1, i0
      movk x1, i1, lsl, 16
      movk x1, i2, lsl, 32
      movk x1, i3, lsl, 48
      mov x2, nIdx
      mov x3, site
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16


proc nregRingLapCompact*(a: var Assembler, fn: pointer, site: int32,
    count: int) =
  ## Compact the lap's ring temporaries (`jitRingCompactLap`): passes
  ## the flatArgs base (rbx on x64, x19 on ARM64) as the frame-slot
  ## array, the slot count, and the site id. No stack effect; the
  ## alignment sequence preserves the base register across the call.
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, rbx
        mov edx, count
        mov r8d, site
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        mov rdi, rbx
        mov esi, count
        mov edx, site
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      mov x0, x19
      mov x1, count
      mov x2, site
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16

proc nregFib*(a: var Assembler) =
  ## Iterative fib(n) with n = [flatLocals], result in rax/x0.
  ## Needs a fresh session (standalone entry point).
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Fast path for n <= 1: fib(0) = 0, fib(1) = 1, return as-is
        # Windows x64 entry: rcx=flatArgs
        mov rax, [rcx]
        test rax, rax
        jz fwd("fib_done")
        cmp rax, 1
        jle fwd("fib_done")
        # Iterative walk: r8 = prev, r9 = current, rcx = steps left
        `xor` r8d, r8d
        mov r9d, 1
        mov rcx, rax
        dec rcx
        label fib_loop
        mov r10, r9
        add r9, r8
        mov r8, r10
        dec rcx
        jnz bwd("fib_loop")
        mov rax, r9
        ret()
        label fib_done
        ret()
    else:
      dynasm a:
        arch x64
        # Fast path for n <= 1: fib(0) = 0, fib(1) = 1, return as-is
        mov rax, [rdi]
        test rax, rax
        jz fwd("fib_done")
        cmp rax, 1
        jle fwd("fib_done")
        # Iterative walk: r8 = prev, r9 = current, rcx = steps left
        `xor` r8d, r8d
        mov r9d, 1
        mov rcx, rax
        dec rcx
        label fib_loop
        mov r10, r9
        add r9, r8
        mov r8, r10
        dec rcx
        jnz bwd("fib_loop")
        mov rax, r9
        ret()
        label fib_done
        ret()
  else:
    dynasm a:
      arch aarch64
      # Same shape: x8 = prev, x9 = current, x10 = steps left.
      # Early-out for n <= 1 (the loop needs >= 1 lap: n=1 would
      # start steps at 0 and count down from -1 forever).
      ldr x0, [x0]
      cmp x0, 1
      b.le fwd("fib_done")
      mov x8, xzr
      mov x9, 1
      mov x10, x0
      sub x10, x10, 1
      label fib_loop
      mov x11, x9
      add x9, x9, x8
      mov x8, x11
      # SUBS sets flags (plain sub does not): b.ne counts steps to zero
      subs x10, x10, 1
      b.ne bwd("fib_loop")
      mov x0, x9
      ret()
      label fib_done
      ret()


proc nregReturnVoid*(a: var Assembler, pins: int = 0) =
  ## Void return: zero the result register, then the standard
  ## frame teardown.
  when defined(amd64):
    dynasm a:
      arch x64
      `xor` eax, eax
  else:
    dynasm a:
      arch aarch64
      mov x0, 0
  nregReturnVal(a, pins)
