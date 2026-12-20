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

proc nregBinInt*(a: var Assembler, op: int32, dst, sa, sb: int) =
  ## dst = sa `op` sb on raw slot bits. Op: 0 add, 1 sub, 2 mul,
  ## 3 div, 4 mod, 5 eq, 6 lt, 7 gt. Div/mod mirror the stack
  ## frontend's typed semantics exactly (idiv/sdiv on raw bits).
  let dDst = dst * 8
  let dA = sa * 8
  let dB = sb * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + dA]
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
    dynasm a:
      arch aarch64
      ldr x0, [x19, dA]
      ldr x1, [x19, dB]
      mov x2, kinds
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
