## Pure-Nim JIT emitter backend for VanCode.
##
## Assembly routines for the method, trace and fib compilers below,
## written against the dynasm-nim DSL. Semantics: same registers, same
## stack discipline on both architectures, but the host-call ABI follows
## the platform (System V on Linux/macOS, Microsoft x64 on Windows):
## x64 entry is rdi=flatArgs, rsi=argc on SysV and rcx=flatArgs,
## rdx=argc on Windows (rax=result, rbx=args-ptr, r12=scratch both);
## arm64 is x0=flatArgs, x1=argc, x0=result, x19=args, x20=scratch on
## both (16-byte operand slots). Every host-bridge trampoline allocates
## the 32-byte Windows shadow space when defined(windows).
##
## Sessions: one NimJit per compiled function. `nFib` needs a fresh
## session (it is a standalone entry point, like vancode_fib).
## Jump targets use VanCode's label numbering ("L" & $n); each number
## is defined exactly once per session.

when not defined(amd64) and not defined(arm64):
  {.error: "vancode Nim JIT needs amd64 or arm64".}

import dynasm
import ../value
import ./jit_layout
import ./jit_values

type
  NimJit* = object
    a*: Assembler

proc initNimJit*(): NimJit =
  when defined(amd64):
    result.a = newAssembler(akX64)
  else:
    result.a = newAssembler(akAarch64)

proc nimJitFinish*(s: var NimJit): ExecutableBuffer =
  s.a.finalize()

proc ndefLabel*(a: var Assembler, n: int) =
  ## Bind jump-target label number n (VanCode numbering).
  a.localLabel("L" & $n)

proc nprologue*(a: var Assembler) =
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
      sub sp, sp, 48
      stp x29, x30, [sp]
      mov x29, sp
      str x19, [sp, 16]
      str x20, [sp, 24]
      mov x19, x0

proc nloadParam*(a: var Assembler, slot: int) =
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      # Push flatArgs[slot] (caller-provided argument) onto the operand stack
      push qword [rbx + disp]
  else:
    dynasm a:
      arch aarch64
      # Same, using a 16-byte operand slot on arm64
      ldr x9, [x19, disp]
      sub sp, sp, 16
      str x9, [sp]

proc npushI*(a: var Assembler, value: int) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Push a signed 64-bit constant (movabs covers the full range)
      mov rax, value
      push rax
  else:
    let lo = value and 0xFFFF
    let hi = (value shr 16) and 0xFFFF
    dynasm a:
      arch aarch64
      # Build a 32-bit constant from two halfwords, then sign-extend it
      movz x9, lo
      movk x9, hi, lsl, 16
      # sxtw x9, w9 via shifts (standalone sxtw not in the ISA yet)
      lsl x9, x9, 32
      asr x9, x9, 32
      sub sp, sp, 16
      str x9, [sp]

proc npushTrue*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Booleans travel raw as 0/1, just like ints
      push 1
  else:
    dynasm a:
      arch aarch64
      mov x9, 1
      sub sp, sp, 16
      str x9, [sp]

proc npushFalse*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # False and nil share the zero slot encoding on the native stack
      push 0
  else:
    dynasm a:
      arch aarch64
      sub sp, sp, 16
      str xzr, [sp]

proc npushNil*(a: var Assembler, fn: pointer) =
  ## Nil pushes a freshly rooted tag (never raw 0: a zero slot re-boxes
  ## as int 0 through `unknown`-kind consumers, miscompiling nil — e.g.
  ## `nil === undefined` read as `0 === undefined`). Net +1.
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
        push rax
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
        push rax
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
      sub sp, sp, 16
      str x0, [sp]

proc npushL*(a: var Assembler, slot: int) =
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      # Push local slot (flatArgs area addressed through rbx)
      push qword [rbx + disp]
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]
      sub sp, sp, 16
      str x9, [sp]

proc npopL*(a: var Assembler, slot: int) =
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      # Pop the top operand back into a local slot
      pop rax
      mov [rbx + disp], rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [sp], 16
      str x9, [x19, disp]

proc nincL*(a: var Assembler, slot: int) =
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      # In-place counter bump, no stack traffic at all
      inc qword [rbx + disp]
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]
      add x9, x9, 1
      str x9, [x19, disp]

proc ndecL*(a: var Assembler, slot: int) =
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      # In-place counter drop, mirrors nincL
      dec qword [rbx + disp]
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]
      sub x9, x9, 1
      str x9, [x19, disp]

proc naddI*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Pop b, a (a was pushed first so it sits deeper); push a + b
      pop rax
      pop r12
      add rax, r12
      push rax
  else:
    dynasm a:
      arch aarch64
      # Same shape with 16-byte slots: x9 = b, x10 = a
      ldr x9, [sp], 16
      ldr x10, [sp], 16
      add x10, x10, x9
      sub sp, sp, 16
      str x10, [sp]

proc nsubI*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Order matters here: pop divisor-side first so rax holds a
      pop r12
      pop rax
      sub rax, r12
      push rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [sp], 16
      ldr x10, [sp], 16
      sub x10, x10, x9
      sub sp, sp, 16
      str x10, [sp]

proc nmulI*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Signed 64-bit multiply, low half kept (wraps like the interpreter)
      pop rax
      pop r12
      imul rax, r12
      push rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [sp], 16
      ldr x10, [sp], 16
      mul x10, x10, x9
      sub sp, sp, 16
      str x10, [sp]

proc ndivI*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Signed divide: sign-extend rax into rdx:rax, quotient lands in rax
      pop r12
      pop rax
      cqo
      idiv r12
      push rax
  else:
    dynasm a:
      arch aarch64
      # sdiv truncates toward zero, matching idiv/Nim div on ints
      ldr x9, [sp], 16
      ldr x10, [sp], 16
      sdiv x10, x10, x9
      sub sp, sp, 16
      str x10, [sp]

proc nmodI*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Same divide setup, but the remainder in rdx is the result
      pop r12
      pop rax
      cqo
      idiv r12
      push rdx
  else:
    # sdiv truncates like x64 idiv, so msub yields the C-style
    # remainder, matching Nim `mod` on ints.
    dynasm a:
      arch aarch64
      # No remainder instruction: quotient via sdiv, then x10 - q*x9
      ldr x9, [sp], 16
      ldr x10, [sp], 16
      sdiv x11, x10, x9
      msub x10, x11, x9, x10
      sub sp, sp, 16
      str x10, [sp]

proc nnegI*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Unary minus in place: pop, negate, push back
      pop rax
      neg rax
      push rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [sp], 16
      neg x9, x9
      sub sp, sp, 16
      str x9, [sp]

proc neqI*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Compare and push 0/1: sete sets the low byte, movzx widens it
      pop rax
      pop r12
      cmp rax, r12
      sete al
      movzx rax, al
      push rax
  else:
    dynasm a:
      arch aarch64
      # cset writes 0/1 directly from the condition flags
      ldr x9, [sp], 16
      ldr x10, [sp], 16
      cmp x10, x9
      cset w9, eq
      sub sp, sp, 16
      str x9, [sp]

proc nlessI*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Signed less-than: compare second-popped against top, push 0/1
      pop rax
      pop r12
      cmp r12, rax
      setl al
      movzx rax, al
      push rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [sp], 16
      ldr x10, [sp], 16
      cmp x10, x9
      cset w9, lt
      sub sp, sp, 16
      str x9, [sp]

proc ngreaterI*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Signed greater-than, same 0/1 push discipline as the other tests
      pop rax
      pop r12
      cmp r12, rax
      setg al
      movzx rax, al
      push rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [sp], 16
      ldr x10, [sp], 16
      cmp x10, x9
      cset w9, gt
      sub sp, sp, 16
      str x9, [sp]

proc ninvB*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Logical not: 0 becomes 1, anything else becomes 0
      pop rax
      test rax, rax
      sete al
      movzx rax, al
      push rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [sp], 16
      cmp x9, 0
      cset w9, eq
      sub sp, sp, 16
      str x9, [sp]

proc ndiscard*(a: var Assembler, n: int) =
  when defined(amd64):
    let bytes = n * 8
    dynasm a:
      arch x64
      # Drop n operand slots by rewinding rsp (8 bytes each on x64)
      add rsp, bytes
  else:
    # Pop into XZR, one 16-byte slot per Discard unit: post-index LDR
    # is the canonical SP bump (the same form nreturnVal uses).
    # Deliberately not `mov x9, bytes; add sp, sp, x9`: an ADD-shifted
    # with SP destination is the one encoding our reference assembler
    # refuses to emit (it canonicalizes `add sp, sp, xN` to the
    # extended form), and on-device fault isolation pointed at it
    # (branch-free code runs; the first sp-arithmetic faults).
    for _ in 0 ..< n:
      dynasm a:
        arch aarch64
        ldr xzr, [sp], 16

proc njumpFwd*(a: var Assembler, target: int) =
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

proc njumpBack*(a: var Assembler, target: int) =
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

proc njumpFwdF*(a: var Assembler, target: int,
    condFn: pointer = nil, kind: int32 = 0, peekTaken: bool = false) =
  let lbl = "L" & $target
  if condFn != nil:
    # Kind-aware condition: preserve the slot in callee-saved scratch,
    # ask the bridge whether the interpreter would branch, then push the
    # slot back only on fall-through (taken paths leave it consumed).
    # With peekTaken the slot is only peeked (chain re-test): nothing is
    # popped or pushed back on either path.
    let fnAddr = cast[int64](condFn)
    when defined(amd64):
      when defined(windows):
        if peekTaken:
          dynasm a:
            arch x64
            mov rcx, [rsp]
            mov r12, rcx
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
            jz fwd(lbl)
        else:
          dynasm a:
            arch x64
            pop rcx
            mov r12, rcx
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
            jz fwd(lbl)
            push r12
      else:
        if peekTaken:
          dynasm a:
            arch x64
            mov rdi, [rsp]
            mov r12, rdi
            mov esi, kind
            push rbx
            mov rbx, rsp
            `and` rsp, -16
            movabs rax, fnAddr
            call rax
            mov rsp, rbx
            pop rbx
            test rax, rax
            jz fwd(lbl)
        else:
          dynasm a:
            arch x64
            pop rdi
            mov r12, rdi
            mov esi, kind
            push rbx
            mov rbx, rsp
            `and` rsp, -16
            movabs rax, fnAddr
            call rax
            mov rsp, rbx
            pop rbx
            test rax, rax
            jz fwd(lbl)
            push r12
    else:
      let fn0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
      let fn1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
      let fn2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
      let fn3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
      if peekTaken:
        dynasm a:
          arch aarch64
          ldr x0, [sp]
          mov x20, x0
          mov x1, kind
          movz x16, fn0
          movk x16, fn1, lsl, 16
          movk x16, fn2, lsl, 32
          movk x16, fn3, lsl, 48
          blr x16
          cbz x0, fwd(lbl)
      else:
        dynasm a:
          arch aarch64
          ldr x0, [sp], 16
          mov x20, x0
          mov x1, kind
          movz x16, fn0
          movk x16, fn1, lsl, 16
          movk x16, fn2, lsl, 32
          movk x16, fn3, lsl, 48
          blr x16
          cbz x0, fwd(lbl)
          sub sp, sp, 16
          str x20, [sp]
    return
  when defined(amd64):
    if peekTaken:
      dynasm a:
        arch x64
        # Chained re-test: the target consumes the condition exactly
        # like the interpreter's peek (no pop/push here).
        mov rax, [rsp]
        test rax, rax
        jz fwd(lbl)
    else:
      dynasm a:
        arch x64
        # Jump-if-false: consume the condition; taken path leaves the stack
        # popped, fallthrough pushes the value back for the trailing Discard.
        pop rax
        test rax, rax
        jz fwd(lbl)
        push rax
  else:
    if peekTaken:
      dynasm a:
        arch aarch64
        ldr x9, [sp]
        cmp x9, 0
        b.eq fwd(lbl)
    else:
      dynasm a:
        arch aarch64
        ldr x9, [sp], 16
        cmp x9, 0
        b.eq fwd(lbl)
        sub sp, sp, 16
        str x9, [sp]

proc njumpFwdT*(a: var Assembler, target: int,
    condFn: pointer = nil, kind: int32 = 0, peekTaken: bool = false) =
  let lbl = "L" & $target
  if condFn != nil:
    let fnAddr = cast[int64](condFn)
    when defined(amd64):
      when defined(windows):
        if peekTaken:
          dynasm a:
            arch x64
            mov rcx, [rsp]
            mov r12, rcx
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
            jnz fwd(lbl)
        else:
          dynasm a:
            arch x64
            pop rcx
            mov r12, rcx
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
            jnz fwd(lbl)
            push r12
      else:
        if peekTaken:
          dynasm a:
            arch x64
            mov rdi, [rsp]
            mov r12, rdi
            mov esi, kind
            push rbx
            mov rbx, rsp
            `and` rsp, -16
            movabs rax, fnAddr
            call rax
            mov rsp, rbx
            pop rbx
            test rax, rax
            jnz fwd(lbl)
        else:
          dynasm a:
            arch x64
            pop rdi
            mov r12, rdi
            mov esi, kind
            push rbx
            mov rbx, rsp
            `and` rsp, -16
            movabs rax, fnAddr
            call rax
            mov rsp, rbx
            pop rbx
            test rax, rax
            jnz fwd(lbl)
            push r12
    else:
      let fn0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
      let fn1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
      let fn2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
      let fn3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
      if peekTaken:
        dynasm a:
          arch aarch64
          ldr x0, [sp]
          mov x20, x0
          mov x1, kind
          movz x16, fn0
          movk x16, fn1, lsl, 16
          movk x16, fn2, lsl, 32
          movk x16, fn3, lsl, 48
          blr x16
          cbnz x0, fwd(lbl)
      else:
        dynasm a:
          arch aarch64
          ldr x0, [sp], 16
          mov x20, x0
          mov x1, kind
          movz x16, fn0
          movk x16, fn1, lsl, 16
          movk x16, fn2, lsl, 32
          movk x16, fn3, lsl, 48
          blr x16
          cbnz x0, fwd(lbl)
          sub sp, sp, 16
          str x20, [sp]
    return
  when defined(amd64):
    if peekTaken:
      dynasm a:
        arch x64
        # Chained re-test: the target consumes the condition exactly
        # like the interpreter's peek (no pop/push here).
        mov rax, [rsp]
        test rax, rax
        jnz fwd(lbl)
    else:
      dynasm a:
        arch x64
        # Jump-if-true: mirror of the false case, branching on nonzero
        pop rax
        test rax, rax
        jnz fwd(lbl)
        push rax
  else:
    if peekTaken:
      dynasm a:
        arch aarch64
        ldr x9, [sp]
        cmp x9, 0
        b.ne fwd(lbl)
    else:
      dynasm a:
        arch aarch64
        ldr x9, [sp], 16
        cmp x9, 0
        b.ne fwd(lbl)
        sub sp, sp, 16
        str x9, [sp]

proc nconvertArgAt*(a: var Assembler, depthBytes: int, fn: pointer,
    want: int32, have: int32) =
  ## Rewrite the operand at `[rsp + depthBytes]` through `jitConvertSlot`.
  ## The trampoline restores rsp, so the slot address stays valid.
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        mov rcx, [rsp + depthBytes]
        mov edx, want
        mov r8d, have
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        mov [rsp + depthBytes], rax
    else:
      dynasm a:
        arch x64
        mov rdi, [rsp + depthBytes]
        mov esi, want
        mov edx, have
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        mov [rsp + depthBytes], rax
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x0, [sp, depthBytes]
      mov x1, want
      mov x2, have
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      str x0, [sp, depthBytes]

proc nringCheckpoint*(a: var Assembler, fn: pointer) =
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

proc nringCommit*(a: var Assembler, fn: pointer) =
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
    dynasm a:
      arch aarch64
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16

proc nringLapMark*(a: var Assembler, fn: pointer, site: int32) =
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

proc nringLapCompact*(a: var Assembler, fn: pointer, site: int32,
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

proc nringLapCompactIndexed*(a: var Assembler, fn: pointer, site: int32,
    idxPtr: pointer, nIdx: int) =
  ## Indexed-collect variant of `nringLapCompact`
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

proc ntoFloatBits*(a: var Assembler, fn: pointer, kind: int32) =
  ## Resolve the top operand to raw float bits (`jitToFloatBits`, used
  ## for float-declared proc returns whose static kind is imprecise).
  ## Net stack effect 0.
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        pop rcx
        mov edx, kind
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
    else:
      dynasm a:
        arch x64
        pop rdi
        mov esi, kind
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x0, [sp], 16
      mov x1, kind
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      sub sp, sp, 16
      str x0, [sp]

proc nboxSlot*(a: var Assembler, fn: pointer, kind: int32) =
  ## Replace the top operand with its tagged-convention encoding
  ## (`jitBoxSlot`, used for string/ref/any returns). Net stack effect 0.
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        pop rcx
        mov edx, kind
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
    else:
      dynasm a:
        arch x64
        pop rdi
        mov esi, kind
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      # Same pair through x0/x1: slot, then kind
      ldr x0, [sp], 16
      mov x1, kind
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      sub sp, sp, 16
      str x0, [sp]

proc nreturnVal*(a: var Assembler) =
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Return the top operand in rax, then tear down the 5-push frame
        pop rax
        pop rdi
        pop rsi
        pop r12
        pop rbx
        pop rbp
        ret()
    else:
      dynasm a:
        arch x64
        # Return the top operand in rax, then tear down the frame
        pop rax
        pop r12
        pop rbx
        pop rbp
        ret()
  else:
    dynasm a:
      arch aarch64
      # Same: result to x0, restore saved regs and frame in reverse order
      ldr x0, [sp], 16
      ldp x19, x20, [sp, 16]
      ldp x29, x30, [sp], 48
      ret()

proc nreturnVoid*(a: var Assembler) =
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Void return reports 0; 5-push frame teardown like nreturnVal
        `xor` eax, eax
        pop rdi
        pop rsi
        pop r12
        pop rbx
        pop rbp
        ret()
    else:
      dynasm a:
        arch x64
        # Void return reports 0; frame teardown identical to nreturnVal
        `xor` eax, eax
        pop r12
        pop rbx
        pop rbp
        ret()
  else:
    dynasm a:
      arch aarch64
      mov x0, 0
      ldp x19, x20, [sp, 16]
      ldp x29, x30, [sp], 48
      ret()

proc ntraceExit*(a: var Assembler) =
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Trace side-exit: 5-push teardown; VM resumes the interpreter
        pop rdi
        pop rsi
        pop r12
        pop rbx
        pop rbp
        `xor` eax, eax
        ret()
    else:
      dynasm a:
        arch x64
        # Trace side-exit: same teardown as a void return; the VM resumes
        # the interpreter past the loop instead of returning a value
        pop r12
        pop rbx
        pop rbp
        `xor` eax, eax
        ret()
  else:
    dynasm a:
      arch aarch64
      mov x0, 0
      ldp x19, x20, [sp, 16]
      ldp x29, x30, [sp], 48
      ret()

proc ntraceSideExit*(a: var Assembler, flagFn: pointer) =
  ## Guard-failure exit: records the bailout flag, then tears down
  ## exactly like ntraceExit. Cold path only (a guard just failed), so
  ## the bridge call cost is irrelevant; the frame teardown must match
  ## ntraceExit or the caller's stack is corrupt. The VM spills the
  ## native frame (the operand array doubles as the spill area) and
  ## resumes interpreting at the loop header.
  let fnAddr = cast[int64](flagFn)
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
        pop rdi
        pop rsi
        pop r12
        pop rbx
        pop rbp
        `xor` eax, eax
        ret()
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
        pop r12
        pop rbx
        pop rbp
        `xor` eax, eax
        ret()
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
      mov x0, 0
      ldp x19, x20, [sp, 16]
      ldp x29, x30, [sp], 48
      ret()

proc nmethodBail*(a: var Assembler, flagFn: pointer) =
  ## D2d P1 version-loop bail: records `methodBailFlag`, then tears down
  ## exactly like `nreturnVoid` (method frame, operand stack must be empty
  ## at the dispatch — loop headers are stack-balanced). Cold path only,
  ## so the bridge call cost is irrelevant. The host entry points check
  ## the flag after the native call and run the whole proc via the
  ## interpreter instead — exact whole-proc fallback.
  let fnAddr = cast[int64](flagFn)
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
        pop rdi
        pop rsi
        pop r12
        pop rbx
        pop rbp
        `xor` eax, eax
        ret()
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
        pop r12
        pop rbx
        pop rbp
        `xor` eax, eax
        ret()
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
      mov x0, 0
      ldp x19, x20, [sp, 16]
      ldp x29, x30, [sp], 48
      ret()

proc nmethodDispatchOneSlot*(a: var Assembler, slot: int,
    vIntLbl, vFloatLbl, bailLbl: string) =
  ## D2d P1 per-lap dispatch for one loop-carried slot (frame slot,
  ## native frame must be live, operand stack empty at the header).
  ## Routes raw ints (hi32 0 or 0xFFFFFFFF) to V_int, genuine float bits
  ## to V_float, and live tags to BAIL (whole-proc interpreter fallback).
  ## Sound: hi32 0/0xFFFFFFFF are never live tags (epoch 0 never issued);
  ## anything else is tag-checked via the ring/epoch tables (a colliding
  ## raw float only bails, never misroutes to the wrong version).
  when defined(amd64):
    let disp = slot * 8
    let ringBase = jitRingBase()
    let epochBase = jitRingEpochBase()
    dynasm a:
      arch x64
      mov rax, [rbx + disp]
      mov rcx, rax
      `shr` rcx, 32
      test ecx, ecx
      jz fwd(vIntLbl)
      cmp ecx, 4294967295
      je fwd(vIntLbl)
      mov ecx, eax
      `and` ecx, jitRingMask
      `shl` rcx, 3
      movabs r8, ringBase
      add r8, rcx
      mov r9, [r8]
      `shr` rcx, 1
      movabs r8, epochBase
      add r8, rcx
      cmp [r8], eax
      jne fwd(vFloatLbl)
      test r9, r9
      jz fwd(bailLbl)
      jmp fwd(bailLbl)
  else:
    let disp = slot * 8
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
      ldr x9, [x19, disp]
      lsr x10, x9, 32
      cbz x10, fwd(vIntLbl)
      movz x11, 0xffff
      movk x11, 0xffff, lsl, 16
      cmp w10, w11
      b.eq fwd(vIntLbl)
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
      cmp w15, w10
      b.ne fwd(vFloatLbl)
      cbz x14, fwd(bailLbl)
      b fwd(bailLbl)

proc nversionConvertSlot*(a: var Assembler, slot: int, fn: pointer,
    bailLbl: string) =
  ## P2 versioning entry conversion: call the conversion bridge on
  ## the address of frame `slot` (once per invocation, at the end of
  ## the preheader where the operand stack is empty); a negative
  ## return (non-numeric loop-carried arrival) jumps to the
  ## whole-proc bail label.
  let disp = slot * 8
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        lea rcx, [rbx + disp]
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        test eax, eax
        js fwd(bailLbl)
    else:
      dynasm a:
        arch x64
        lea rdi, [rbx + disp]
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        test eax, eax
        js fwd(bailLbl)
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      add x0, x19, disp
      movz x16, f0
      movk x16, f1, lsl, 16
      movk x16, f2, lsl, 32
      movk x16, f3, lsl, 48
      blr x16
      cmp w0, wzr
      b.lt fwd(bailLbl)

proc ntraceKindGuard*(a: var Assembler, slot: int, wantBool: bool,
    sideLbl, tag: string) =
  ## Back-edge kind guard for one loop-carried slot. Int slots pass
  ## raw values whose high32 reads 0 (proven raw: epoch 0 is never
  ## issued, so no live tag reads that way) or 0xFFFFFFFF (raw
  ## negative int); anything else (tagged values, raw float bits,
  ## stale indices) fails safe to the interpreter, which resolves by
  ## exact type. Bool slots pass only raw 0/1 via a single unsigned
  ## compare (tagged values, raw ints, and raw floats all read as >1).
  ## Raw static consumers (`nincL`, raw lanes) cannot resolve tags, so
  ## even a type-matching tagged value must exit — the walk baked
  ## raw-only assumptions.
  ## `slot` addresses the native frame (rbx/x19); x64 slots are 8 bytes,
  ## ARM64 slots 16 bytes. Labels are tag-suffixed per guard site.
  let passLbl = "tgP" & tag
  when defined(amd64):
    let disp = slot * 8
    if wantBool:
      # Bools travel raw only as 0/1: a single unsigned compare
      # covers raw ints/floats (huge), negative raws, and tags (all
      # read as large unsigned) — anything but 0/1 exits.
      dynasm a:
        arch x64
        mov rax, [rbx + disp]
        cmp rax, 1
        ja fwd(sideLbl)
    else:
      dynasm a:
        arch x64
        # High32 0: proven raw (no live tag reads epoch 0). High32
        # 0xFFFFFFFF (4294967295): raw negative int, also passes.
        # Anything else (tagged values, raw float bits, stale
        # indices) exits: raw static consumers cannot resolve tags.
        mov rax, [rbx + disp]
        mov rcx, rax
        `shr` rcx, 32
        test ecx, ecx
        jz fwd(passLbl)
        cmp ecx, 4294967295
        jne fwd(sideLbl)
    a.localLabel(passLbl)
  else:
    let disp = slot * 16
    if wantBool:
      dynasm a:
        arch aarch64
        ldr x9, [x19, disp]
        cmp x9, 1
        b.hi fwd(sideLbl)
    else:
      dynasm a:
        arch aarch64
        ldr x9, [x19, disp]
        lsr x10, x9, 32
        cbz x10, fwd(passLbl)
        movz x11, 0xffff
        movk x11, 0xffff, lsl, 16
        cmp w10, w11
        b.ne fwd(sideLbl)
    a.localLabel(passLbl)

proc ntraceKindGuardFloat*(a: var Assembler, slot: int,
    sideLbl, tag: string) =
  ## Back-edge float guard for one hoisted float global (D2a). Passes
  ## genuine float bits (nonzero high32 that is not 0xFFFFFFFF);
  ## anything else — raw ints (an int flip, including int 0), tags,
  ## stale indices, +0.0/denormals (zero high32, indistinguishable
  ## from int 0) — fails safe to the interpreter via the side exit
  ## (spill decodes the tripped slot as float bits, exact except for
  ## the documented denormal non-case). Guarded float consumers
  ## resolve-first and stay exact for any encoding, so the guard only
  ## protects the spill decoder (and future unguarded lanes, D2b).
  ## Hoisted slots are written only by kind-checked in-trace pops, so
  ## a trip means an int flip or a +0.0/denormal lap: rare and exact.
  let passLbl = "tgF" & tag
  when defined(amd64):
    let disp = slot * 8
    dynasm a:
      arch x64
      # Genuine float bits carry a nonzero exponent (high32 0 and
      # 0xFFFFFFFF are raw ints, never float bits a lane would emit;
      # a live tag with a huge epoch could also pass, but guarded
      # consumers and the spill resolve tags first, so it stays exact).
      mov rax, [rbx + disp]
      mov rcx, rax
      `shr` rcx, 32
      test ecx, ecx
      jz fwd(sideLbl)
      cmp ecx, 4294967295
      je fwd(sideLbl)
    a.localLabel(passLbl)
  else:
    let disp = slot * 16
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]
      lsr x10, x9, 32
      cbz x10, fwd(sideLbl)
      movz x11, 0xffff
      movk x11, 0xffff, lsl, 16
      cmp w10, w11
      b.eq fwd(sideLbl)
    a.localLabel(passLbl)

proc nfib*(a: var Assembler) =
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

proc nhalt*(a: var Assembler) =
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Halt the chunk: report 0 and tear down the 5-push frame
        `xor` eax, eax
        pop rdi
        pop rsi
        pop r12
        pop rbx
        pop rbp
        ret()
    else:
      dynasm a:
        arch x64
        # Halt the chunk: report 0 and tear down like a void return
        `xor` eax, eax
        pop r12
        pop rbx
        pop rbp
        ret()
  else:
    dynasm a:
      arch aarch64
      mov x0, 0
      ldp x19, x20, [sp, 16]
      ldp x29, x30, [sp], 48
      ret()

proc npushG*(a: var Assembler, namePtr: pointer, bridgeFn: pointer) =
  let nameAddr = cast[int64](namePtr)
  let bridgeAddr = cast[int64](bridgeFn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Windows x64: first arg in rcx, plus 32-byte shadow space.
        # The bridge result (raw int or tagged ring index) is pushed.
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rcx, nameAddr
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
    else:
      dynasm a:
        arch x64
        # Call the host bridge with the immortalized global name in rdi;
        # rbx is parked so the 16-byte stack alignment survives the call.
        # The bridge result (raw int or tagged ring index) is pushed.
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rdi, nameAddr
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
  else:
    let p0 = int(cast[uint64](namePtr) and 0xFFFF'u64)
    let p1 = int((cast[uint64](namePtr) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](namePtr) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](namePtr) shr 48) and 0xFFFF'u64)
    let r0 = int(cast[uint64](bridgeFn) and 0xFFFF'u64)
    let r1 = int((cast[uint64](bridgeFn) shr 16) and 0xFFFF'u64)
    let r2 = int((cast[uint64](bridgeFn) shr 32) and 0xFFFF'u64)
    let r3 = int((cast[uint64](bridgeFn) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      # Same call through x0/x16; 64-bit addresses need four movz/movk
      # halfwords each because arm64 has no movabs
      movz x0, p0
      movk x0, p1, lsl, 16
      movk x0, p2, lsl, 32
      movk x0, p3, lsl, 48
      movz x16, r0
      movk x16, r1, lsl, 16
      movk x16, r2, lsl, 32
      movk x16, r3, lsl, 48
      blr x16
      sub sp, sp, 16
      str x0, [sp]

proc npushS*(a: var Assembler, strPtr: pointer, bridgeFn: pointer) =
  ## Push a string constant: the bridge interns the immortal C string
  ## once, boxes a fresh Value, and returns a rooted tag. Same shape as
  ## `npushG` (net +1).
  let strAddr = cast[int64](strPtr)
  let bridgeAddr = cast[int64](bridgeFn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rcx, strAddr
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
    else:
      dynasm a:
        arch x64
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rdi, strAddr
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
  else:
    let p0 = int(cast[uint64](strPtr) and 0xFFFF'u64)
    let p1 = int((cast[uint64](strPtr) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](strPtr) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](strPtr) shr 48) and 0xFFFF'u64)
    let r0 = int(cast[uint64](bridgeFn) and 0xFFFF'u64)
    let r1 = int((cast[uint64](bridgeFn) shr 16) and 0xFFFF'u64)
    let r2 = int((cast[uint64](bridgeFn) shr 32) and 0xFFFF'u64)
    let r3 = int((cast[uint64](bridgeFn) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x0, p0
      movk x0, p1, lsl, 16
      movk x0, p2, lsl, 32
      movk x0, p3, lsl, 48
      movz x16, r0
      movk x16, r1, lsl, 16
      movk x16, r2, lsl, 32
      movk x16, r3, lsl, 48
      blr x16
      sub sp, sp, 16
      str x0, [sp]

proc npopG*(a: var Assembler, namePtr: pointer, bridgeFn: pointer,
    kind: int32) =
  let nameAddr = cast[int64](namePtr)
  let bridgeAddr = cast[int64](bridgeFn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Windows x64: name in rcx, value in rdx, kind in r8, plus shadow.
        pop rdx
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rcx, nameAddr
        mov r8d, kind
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        # Pop the value into rsi, pass name + baked slot kind so the bridge
        # boxes raw slots exactly; nothing is pushed back (net -1).
        # The bridge call needs the same rbx-parked 16-byte alignment as
        # every other bridge trampoline: the pop above flips rsp parity,
        # so calling bare faults inside the bridge (movaps) depending on
        # the loop's stack depth at this site.
        pop rsi
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rdi, nameAddr
        mov edx, kind
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let p0 = int(cast[uint64](namePtr) and 0xFFFF'u64)
    let p1 = int((cast[uint64](namePtr) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](namePtr) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](namePtr) shr 48) and 0xFFFF'u64)
    let r0 = int(cast[uint64](bridgeFn) and 0xFFFF'u64)
    let r1 = int((cast[uint64](bridgeFn) shr 16) and 0xFFFF'u64)
    let r2 = int((cast[uint64](bridgeFn) shr 32) and 0xFFFF'u64)
    let r3 = int((cast[uint64](bridgeFn) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      # Same triple (name in x0, value in x1, kind in x2), no push back
      ldr x1, [sp], 16
      movz x0, p0
      movk x0, p1, lsl, 16
      movk x0, p2, lsl, 32
      movk x0, p3, lsl, 48
      mov x2, kind
      movz x16, r0
      movk x16, r1, lsl, 16
      movk x16, r2, lsl, 32
      movk x16, r3, lsl, 48
      blr x16

proc npopHost*(a: var Assembler, namePtr: pointer, bridgeFn: pointer) =
  let nameAddr = cast[int64](namePtr)
  let bridgeAddr = cast[int64](bridgeFn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Windows x64: value in rdx, name in rcx, plus shadow.
        pop rdx
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rcx, nameAddr
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        # Pop-and-store variant of npushG: value in rsi, name in rdi,
        # no result is pushed back
        pop rsi
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rdi, nameAddr
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let p0 = int(cast[uint64](namePtr) and 0xFFFF'u64)
    let p1 = int((cast[uint64](namePtr) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](namePtr) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](namePtr) shr 48) and 0xFFFF'u64)
    let r0 = int(cast[uint64](bridgeFn) and 0xFFFF'u64)
    let r1 = int((cast[uint64](bridgeFn) shr 16) and 0xFFFF'u64)
    let r2 = int((cast[uint64](bridgeFn) shr 32) and 0xFFFF'u64)
    let r3 = int((cast[uint64](bridgeFn) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x1, [sp], 16
      movz x0, p0
      movk x0, p1, lsl, 16
      movk x0, p2, lsl, 32
      movk x0, p3, lsl, 48
      movz x16, r0
      movk x16, r1, lsl, 16
      movk x16, r2, lsl, 32
      movk x16, r3, lsl, 48
      blr x16

proc nbridge2*(a: var Assembler, fn: pointer) =
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Windows x64: a in rcx, b in rdx, plus shadow; result pushed.
        pop rdx
        pop rcx
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
    else:
      dynasm a:
        arch x64
        # Two stack slots become rdi/rsi for a host call; result is pushed
        pop rsi
        pop rdi
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
  else:
    let p0 = int(cast[uint64](fn) and 0xFFFF'u64)
    let p1 = int((cast[uint64](fn) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](fn) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](fn) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x1, [sp], 16
      ldr x0, [sp], 16
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48
      blr x16
      sub sp, sp, 16
      str x0, [sp]

proc nbridge3Void*(a: var Assembler, fn: pointer) =
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Windows x64: a in rcx, b in rdx, c in r8, plus shadow.
        pop r8
        pop rdx
        pop rcx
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
        # Three slots into rdi/rsi/rdx, result discarded (void host call)
        pop rdx
        pop rsi
        pop rdi
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let p0 = int(cast[uint64](fn) and 0xFFFF'u64)
    let p1 = int((cast[uint64](fn) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](fn) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](fn) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x2, [sp], 16
      ldr x1, [sp], 16
      ldr x0, [sp], 16
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48
      blr x16

proc nbridge3*(a: var Assembler, fn: pointer) =
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Windows x64: a in rcx, b in rdx, c in r8, plus shadow.
        pop r8
        pop rdx
        pop rcx
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
    else:
      dynasm a:
        arch x64
        # Three slots into rdi/rsi/rdx, result pushed back
        pop rdx
        pop rsi
        pop rdi
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
  else:
    let p0 = int(cast[uint64](fn) and 0xFFFF'u64)
    let p1 = int((cast[uint64](fn) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](fn) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](fn) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x2, [sp], 16
      ldr x1, [sp], 16
      ldr x0, [sp], 16
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48
      blr x16
      sub sp, sp, 16
      str x0, [sp]

proc nbridge4*(a: var Assembler, fn: pointer) =
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Windows x64: a in rcx, b in rdx, c in r8, d in r9, plus shadow.
        pop r9
        pop r8
        pop rdx
        pop rcx
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
    else:
      dynasm a:
        arch x64
        # Four slots into rdi/rsi/rdx/rcx, result pushed back
        pop rcx
        pop rdx
        pop rsi
        pop rdi
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, fnAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
  else:
    let p0 = int(cast[uint64](fn) and 0xFFFF'u64)
    let p1 = int((cast[uint64](fn) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](fn) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](fn) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      ldr x3, [sp], 16
      ldr x2, [sp], 16
      ldr x1, [sp], 16
      ldr x0, [sp], 16
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48
      blr x16
      sub sp, sp, 16
      str x0, [sp]

proc ncallAlloc*(a: var Assembler, nArgs: int) =
  when defined(amd64):
    let bytes = nArgs * 8
    dynasm a:
      arch x64
      # Reserve room below the operands for the flatArgs array the bridge reads
      sub rsp, bytes
  else:
    # Round up to 16 bytes (Apple Silicon faults on misaligned
    # sp at blr, which nArgs*8 caused for odd arities).
    # Reserve via XZR pre-index stores (the same canonical form
    # npushI/nreturnVal use). Deliberately not `mov x9, bytes;
    # sub sp, sp, x9`: ADD/SUB-shifted with SP destination is the
    # encoding our reference assembler refuses (see ndiscard) and
    # on-device isolation faults on the first such SP-arithmetic
    # (void-call SIGBUS with everything else proven).
    let bytes = ((nArgs * 8 + 15) div 16) * 16
    for _ in 0 ..< bytes div 16:
      dynasm a:
        arch aarch64
        sub sp, sp, 16
        str xzr, [sp]

proc ncallMoveOne*(a: var Assembler, srcDisp: int, dstDisp: int) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Shuffle one operand down into its flatArgs slot (deepest first)
      mov rax, [rsp + srcDisp]
      mov [rsp + dstDisp], rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [sp, srcDisp]
      str x9, [sp, dstDisp]

proc ncallPopSlot*(a: var Assembler, slot: int) =
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      # Pop the top operand into a reserved frame slot below it
      pop rax
      mov [rsp + disp], rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [sp], 16
      str x9, [sp, disp]

proc ncallInvoke*(a: var Assembler, nArgs: int, procId: int,
    bridgeFn: pointer) =
  let bridgeAddr = cast[int64](bridgeFn)
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Windows x64: procId in ecx, flatArgs in rdx, argc in r8,
        # arg-types nil in r9, plus 32-byte shadow.
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        lea rdx, [rbx + 8]
        mov r8d, nArgs
        `xor` r9d, r9d
        mov ecx, procId
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        # Bridge ABI: procId in edi, flatArgs base in rsi, argc in edx,
        # arg-types nil (untyped call: everything boxes as int or unpacks)
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        lea rsi, [rbx + 8]
        mov edx, nArgs
        `xor` ecx, ecx
        mov edi, procId
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let r0 = int(cast[uint64](bridgeFn) and 0xFFFF'u64)
    let r1 = int((cast[uint64](bridgeFn) shr 16) and 0xFFFF'u64)
    let r2 = int((cast[uint64](bridgeFn) shr 32) and 0xFFFF'u64)
    let r3 = int((cast[uint64](bridgeFn) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      # Same ABI through x0-x3: procId, flatArgs, argc, nil types.
      # x20 snapshots sp because blr needs the array base in x1.
      mov x20, sp
      mov x2, nArgs
      mov x3, 0
      mov x0, procId
      mov x1, x20
      movz x16, r0
      movk x16, r1, lsl, 16
      movk x16, r2, lsl, 32
      movk x16, r3, lsl, 48
      blr x16

proc ncallFinish*(a: var Assembler, dropBytes: int) =
  when defined(amd64):
    dynasm a:
      arch x64
      # Drop the flatArgs array plus the stale operand slots above it,
      # then push the bridge result sitting in rax
      add rsp, dropBytes
      push rax
  else:
    # Drop via XZR post-index loads (the canonical SP bump ndiscard
    # and nreturnVal use). Deliberately not `mov x9, dropBytes;
    # add sp, sp, x9` (see ncallAlloc/ndiscard: the shifted-register
    # SP encoding faults on-device; void-call SIGBUS).
    for _ in 0 ..< dropBytes div 16:
      dynasm a:
        arch aarch64
        ldr xzr, [sp], 16
    dynasm a:
      arch aarch64
      sub sp, sp, 16
      str x0, [sp]

proc ncallFinishVoid*(a: var Assembler, dropBytes: int) =
  ## Like `ncallFinish` but pushes nothing: for `CallD` to a `void` callee
  ## (e.g. `array.add`), where the interpreter leaves no result behind.
  ## Emitting the pushing variant here would leak one phantom slot per
  ## call and corrupt the native operand stack.
  when defined(amd64):
    dynasm a:
      arch x64
      # Same cleanup, but the bridge result in rax is simply dropped
      add rsp, dropBytes
  else:
    # Same XZR-pop cleanup as ncallFinish (see above): no
    # `mov x9, dropBytes; add sp, sp, x9` SP-arithmetic.
    for _ in 0 ..< dropBytes div 16:
      dynasm a:
        arch aarch64
        ldr xzr, [sp], 16

proc ncallSelf*(a: var Assembler, nArgs: int, selfAddr: int64) =
  ## selfAddr is the final JIT buffer address. When it is not known
  ## yet, pass 0 and patch the movabs afterwards (see Phase 3).
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Direct self-call: rsp-relative frame plus arg count, no bridge.
        # Reuses the caller's operand area as the callee frame.
        # Windows x64 JIT-to-JIT: rcx=flatArgs, edx=argc (no shadow:
        # callee is our own code, not a Windows ABI function).
        mov rcx, rsp
        mov edx, nArgs
        movabs rax, selfAddr
        call rax
    else:
      dynasm a:
        arch x64
        # Direct self-call: rsp-relative frame plus arg count, no bridge.
        # Reuses the caller's operand area as the callee frame.
        mov rdi, rsp
        mov esi, nArgs
        movabs rax, selfAddr
        call rax
  else:
    let p0 = int(cast[uint64](selfAddr) and 0xFFFF'u64)
    let p1 = int((cast[uint64](selfAddr) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](selfAddr) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](selfAddr) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      mov x0, sp
      mov x1, nArgs
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48
      blr x16

when defined(amd64):
  proc ncallSelfHole*(a: var Assembler, nArgs: int): int =
    ## Emit a self-call with a zero address; returns the final-buffer
    ## offset of the 8-byte address field for `ncallSelfPatch`.
    ncallSelf(a, nArgs, 0)
    # movabs is 10 bytes and `call rax` follows it: the imm64 field
    # starts 10 bytes before the end.
    result = int(a.offset()) - 10
    # movabs rax is REX.W + B8 + imm64; assert the shape so a future
    # encoder change fails loudly instead of patching the wrong bytes.
    assert a.staging[result - 2] == 0x48'u8
    assert a.staging[result - 1] == 0xB8'u8

  proc ncallSelfPatch*(base: pointer, hole: int, selfAddr: pointer) =
    ## Write the self address into a hole recorded by `ncallSelfHole`.
    ## Applies to the final buffer; the caller owns the RW/RX transitions.
    let u = cast[uint64](selfAddr)
    let dst = cast[ptr UncheckedArray[byte]](cast[int](base) + hole)
    for i in 0 ..< 8:
      dst[i] = cast[byte]((u shr (i * 8)) and 0xFF'u64)
else:
  proc ncallSelfHole*(a: var Assembler, nArgs: int): int =
    ## Emit a self-call with a zero address; returns the final-buffer
    ## offset of the 16-byte movz/movk sequence for `ncallSelfPatch`.
    ncallSelf(a, nArgs, 0)
    # The movz/movk sequence is 16 bytes and `blr x16` follows it:
    # the sequence starts 20 bytes before the end.
    result = int(a.offset()) - 20
    # movz x16 followed by 3x movk x16; op halfwords are fixed, and the
    # hw field (byte 2, bits 6-5) selects the halfword: 0, 1, 2, 3 for
    # shifts 0, 16, 32, 48. A zero hole immediate keeps all payload
    # bits clear, so byte 2 reads 0x80 | hw << 5 exactly.
    assert a.staging[result + 2] == 0x80'u8
    assert a.staging[result + 3] == 0xD2'u8
    for k in 1 ..< 4:
      assert a.staging[result + k * 4 + 2] == (0x80 or (k shl 5)).uint8
      assert a.staging[result + k * 4 + 3] == 0xF2'u8

  proc ncallSelfPatch*(base: pointer, hole: int, selfAddr: pointer) =
    ## Write the self address into a hole recorded by `ncallSelfHole`.
    ## Each movz/movk carries one 16-bit halfword in bits 20-5, so the
    ## patch preserves Rd (byte 0, low 5 bits), hw + opcode bit (byte 2,
    ## high 3 bits) and the opcode byte, writing imm[2:0] into byte 0's
    ## high 3 bits, imm[10:3] into byte 1, imm[15:11] into byte 2's low
    ## 5 bits. Blanket byte writes would clobber the register field.
    let u = cast[uint64](selfAddr)
    let dst = cast[ptr UncheckedArray[byte]](cast[int](base) + hole)
    for k in 0 ..< 4:
      let chunk = (u shr (k * 16)) and 0xFFFF'u64
      dst[k * 4] = (dst[k * 4] and 0x1F) or
        cast[byte]((chunk and 0x7) shl 5)
      dst[k * 4 + 1] = cast[byte]((chunk shr 3) and 0xFF)
      dst[k * 4 + 2] = (dst[k * 4 + 2] and 0xE0) or
        cast[byte]((chunk shr 11) and 0x1F)

proc ngetI*(a: var Assembler, slowFn: pointer, kinds: int32, pc: int) =
  ## Indexed load `a[i]`: inline tagged-array/int-index/int-element fast
  ## path, slow bridge otherwise. Net stack effect -1. Labels are
  ## pc-suffixed (`pc` is unique per session). `kinds` packs the
  ## compiler-baked slot kinds (arr in bits 0-7, idx in bits 8-15) for
  ## the slow bridge, which reproduces `opcGetI` semantics exactly.
  let slowLbl = "giS" & $pc
  let doneLbl = "giD" & $pc
  let tagCheckLbl = "giT" & $pc
  let slowAddr = cast[int64](slowFn)
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let intOnlyK = arrIntOnly.int
  when defined(amd64):
    dynasm a:
      arch x64
      # Pop index (r12) and container slot (rsi, kept for the slow path)
      pop r12
      pop rsi
      # Stage 1: split the tagged slot; epoch 0 means a raw int, not a ref
      mov rax, rsi
      `shr` rax, 32
      test eax, eax
      jz fwd(slowLbl)
      # Stage 2: resolve the ring slot and validate its epoch inline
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
      # Stage 3: container must be a live non-foreign array object
      mov rax, [r9]
      cmp rax, tyArrayObject
      jne fwd(slowLbl)
      mov r8, [r9 + offValObj]
      test r8, r8
      jz fwd(slowLbl)
      cmp byte [r8], 0
      jne fwd(slowLbl)
      # Stage 4: bounds check against the inline length (no seq deref yet)
      mov r10, [r8 + offObjFields]
      cmp r12, 0
      jl fwd(slowLbl)
      cmp r12, r10
      jge fwd(slowLbl)
      # Stage 4b: IntOnly kind lane (JSC IndexingType-style): homogeneous
      # int arrays skip the per-element tag check entirely. The kind byte
      # is maintained by every array store (see arrNoteStore); anything
      # else falls through to the tag-checked lane below, never wrong.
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
      push rax
      jmp fwd(doneLbl)
    a.localLabel(tagCheckLbl)
    dynasm a:
      arch x64
      # Stage 5: element address = block + idx * 16 + data offset;
      # generic lane serves int elements via tag check, rest to the bridge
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
      push rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    when defined(windows):
      dynasm a:
        arch x64
        # Slow path: full opcGetI semantics (incl. raised defects) via bridge
        # Windows x64: container in rcx, index in rdx, kinds in r8.
        mov rcx, rsi
        mov rdx, r12
        mov r8d, kinds
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, slowAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
    else:
      dynasm a:
        arch x64
        # Slow path: full opcGetI semantics (incl. raised defects) via bridge
        mov rdi, rsi
        mov rsi, r12
        mov edx, kinds
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, slowAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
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
    let sb0 = int(cast[uint64](slowAddr) and 0xFFFF'u64)
    let sb1 = int((cast[uint64](slowAddr) shr 16) and 0xFFFF'u64)
    let sb2 = int((cast[uint64](slowAddr) shr 32) and 0xFFFF'u64)
    let sb3 = int((cast[uint64](slowAddr) shr 48) and 0xFFFF'u64)
    let kk0 = int(kinds and 0xFFFF)
    dynasm a:
      arch aarch64
      # Same five stages as x64: pop idx (x9) and slot (x10), epoch check,
      # ring resolve, container checks, bounds, element load
      ldr x9, [sp], 16
      ldr x10, [sp], 16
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
      # IntOnly kind lane: homogeneous int arrays skip the tag check.
      ldrb w11, [x13, offObjArrKind]
      cmp w11, intOnlyK
      b.ne fwd(tagCheckLbl)
      ldr x15, [x13, offObjFieldsPtr]
      cbz x15, fwd(slowLbl)
      lsl x14, x9, 4
      add x14, x14, x15
      add x14, x14, blockDataOff
      ldr x11, [x14, offVsInt]
      sub sp, sp, 16
      str x11, [sp]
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
      sub sp, sp, 16
      str x11, [sp]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    dynasm a:
      arch aarch64
      # Slow path: object slot in x0, index in x1, packed kinds in x2
      mov x0, x10
      mov x1, x9
      movz x2, kk0
      movz x16, sb0
      movk x16, sb1, lsl, 16
      movk x16, sb2, lsl, 32
      movk x16, sb3, lsl, 48
      blr x16
      sub sp, sp, 16
      str x0, [sp]
    a.localLabel(doneLbl)

proc ngetDyn*(a: var Assembler, slowFn: pointer, kinds: int32, pc: int,
    boxFn: pointer = nil) =
  ## Dynamic get `recv[key]`: inline fast paths for plain arrays with
  ## raw-int indices and homogeneous int elements, and (when `boxFn`
  ## is given) for ASCII strings with raw-int indices and a
  ## materialized rope cache (byte read boxed via `boxFn`); everything
  ## else (misses, objects, JSON, exotic keys) falls through to the
  ## bridge, which returns nil like the interpreter. Net stack
  ## effect -1. Labels are pc-suffixed.
  let slowLbl = "gdS" & $pc
  let doneLbl = "gdD" & $pc
  let strLbl = "gdT" & $pc
  let fltLbl = "gdF" & $pc
  let keyKind = ((kinds shr 8) and 0xFF).int32
  let slowAddr = cast[int64](slowFn)
  let boxAddr = cast[int64](boxFn)
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let intOnlyK = arrIntOnly.int
  when defined(amd64):
    dynasm a:
      arch x64
      # Pop key (r12) and container slot (rsi, kept for the slow path).
      # Fast path needs a raw-int key (epoch 0 = untagged int payload).
      pop r12
      pop rsi
    if keyKind == tyFloat.int32:
      dynasm a:
        arch x64
        # Float-key conversion: live tags (boxed floats) go slow; the
        # ring probe decides. Untagged bits convert only when exactly
        # integral and in int64 range (back-conversion must compare
        # equal), after which r12 is a raw int key for the stages
        # below. NaN/overflow fail the compare into the slow path.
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
    dynasm a:
      arch x64
      mov rax, r12
      `shr` rax, 32
      test eax, eax
      jnz fwd(slowLbl)
      # Container must be a live non-foreign array object (same resolve
      # chain as `ngetI`).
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
    if boxFn != nil:
      dynasm a:
        arch x64
        cmp rax, tyString
        je fwd(strLbl)
    dynasm a:
      arch x64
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
      # IntOnly kind lane: homogeneous int arrays load the int payload
      # directly; anything else goes through the bridge (which also
      # covers misses with nil, like the interpreter).
      movzx eax, byte [r8 + offObjArrKind]
      cmp al, intOnlyK
      jne fwd(slowLbl)
      mov r8, [r8 + offObjFieldsPtr]
      test r8, r8
      jz fwd(slowLbl)
      mov r10, r12
      `shl` r10, 4
      add r10, r8
      add r10, blockDataOff
      mov rax, [r10 + offVsInt]
      push rax
      jmp fwd(doneLbl)
    if boxFn != nil:
      a.localLabel(strLbl)
      when defined(windows):
        dynasm a:
          arch x64
          # String stage: container Value in r9, raw-int key in r12,
          # container slot in rsi (kept for the slow path). ASCII +
          # materialized cache only; boxing via boxFn (byte in ecx).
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
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, boxAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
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
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, boxAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
          jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    when defined(windows):
      dynasm a:
        arch x64
        # Slow path: container in rcx, key in rdx, kinds in r8.
        mov rcx, rsi
        mov rdx, r12
        mov r8d, kinds
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, slowAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
    else:
      dynasm a:
        arch x64
        # Slow path: container in rdi, key in rsi, kinds in rdx.
        mov rdi, rsi
        mov rsi, r12
        mov edx, kinds
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, slowAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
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
    let sb0 = int(cast[uint64](slowAddr) and 0xFFFF'u64)
    let sb1 = int((cast[uint64](slowAddr) shr 16) and 0xFFFF'u64)
    let sb2 = int((cast[uint64](slowAddr) shr 32) and 0xFFFF'u64)
    let sb3 = int((cast[uint64](slowAddr) shr 48) and 0xFFFF'u64)
    let bb0 = int(cast[uint64](boxAddr) and 0xFFFF'u64)
    let bb1 = int((cast[uint64](boxAddr) shr 16) and 0xFFFF'u64)
    let bb2 = int((cast[uint64](boxAddr) shr 32) and 0xFFFF'u64)
    let bb3 = int((cast[uint64](boxAddr) shr 48) and 0xFFFF'u64)
    let kk0 = int(kinds and 0xFFFF)
    dynasm a:
      arch aarch64
      # Same shape as x64: pop key (x9) and slot (x10); the key must
      # be a raw int, the container a live array object, then the
      # IntOnly lane loads the payload directly.
      ldr x9, [sp], 16
      ldr x10, [sp], 16
    if keyKind == tyFloat.int32:
      dynasm a:
        arch aarch64
        # Float-key conversion (mirrors x64): live tags go slow via
        # the ring probe; untagged bits convert only when exactly
        # integral and in int64 range.
        lsr x11, x9, 32
        cbz x11, fwd(fltLbl)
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
        ldr w14, [x13]
        cmp w14, w11
        b.eq fwd(slowLbl)
      a.localLabel(fltLbl)
      dynasm a:
        arch aarch64
        fmov d0, x9
        fcvtzs x9, d0
        scvtf d1, x9
        fcmp d0, d1
        b.ne fwd(slowLbl)
        b.vs fwd(slowLbl)
    dynasm a:
      arch aarch64
      lsr x11, x9, 32
      cbnz x11, fwd(slowLbl)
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
      lsr x11, x10, 32
      cbz x11, fwd(slowLbl)
      cmp w15, w11
      b.ne fwd(slowLbl)
      ldr x13, [x14]
    if boxFn != nil:
      dynasm a:
        arch aarch64
        cmp x13, tyString
        b.eq fwd(strLbl)
    dynasm a:
      arch aarch64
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
      b.ne fwd(slowLbl)
      ldr x15, [x13, offObjFieldsPtr]
      cbz x15, fwd(slowLbl)
      lsl x14, x9, 4
      add x14, x14, x15
      add x14, x14, blockDataOff
      ldr x11, [x14, offVsInt]
      sub sp, sp, 16
      str x11, [sp]
      b fwd(doneLbl)
    if boxFn != nil:
      a.localLabel(strLbl)
      dynasm a:
        arch aarch64
        # String stage: container Value in x14, raw-int key in x9,
        # container slot in x10 (kept for the slow path).
        ldr x11, [x14, offValObj]
        cbz x11, fwd(slowLbl)
        ldrb w12, [x11, offRopeAscii]
        cbz w12, fwd(slowLbl)
        ldrb w12, [x11, offRopeCacheReady]
        cbz w12, fwd(slowLbl)
        ldr x12, [x11, offRopeCache]
        cmp x9, 0
        b.lt fwd(slowLbl)
        cmp x9, x12
        b.ge fwd(slowLbl)
        ldr x13, [x11, offRopeCachePtr]
        add x13, x13, x9
        ldrb w9, [x13, blockDataOff]
        mov x0, x9
        movz x16, bb0
        movk x16, bb1, lsl, 16
        movk x16, bb2, lsl, 32
        movk x16, bb3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]
        b fwd(doneLbl)
    a.localLabel(slowLbl)
    dynasm a:
      arch aarch64
      # Slow path: container in x0, key in x1, packed kinds in x2.
      mov x0, x10
      mov x1, x9
      movz x2, kk0
      movz x16, sb0
      movk x16, sb1, lsl, 16
      movk x16, sb2, lsl, 32
      movk x16, sb3, lsl, 48
      blr x16
      sub sp, sp, 16
      str x0, [sp]
    a.localLabel(doneLbl)

proc nsetI*(a: var Assembler, slowFn: pointer, kinds: int32, pc: int) =
  ## Indexed store `a[i] = v`: inline fast path when the compiler proves
  ## the stored value is int (raw slot stored with the int tag), slow
  ## bridge otherwise. Int-only so the array kind needs no update: an int
  ## store preserves `Empty`/`IntOnly`/`Numeric`/`Generic` alike (`Empty`
  ## never reaches here — bounds fail first — and bool/float/nil/ref
  ## stores widen the kind via the bridge). Net stack effect -3
  ## (pops val+idx+arr). Guard chain is identical to `ngetI`.
  let slowLbl = "siS" & $pc
  let doneLbl = "siD" & $pc
  let slowAddr = cast[int64](slowFn)
  let valKind = ((kinds shr 16) and 0xFF).int32
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  when defined(amd64):
    if valKind == tyInt.int32:
      dynasm a:
        arch x64
        # Pop value (r11), index (r12), container (rsi); same resolve +
        # bounds chain as ngetI, then store tag + payload inline
        pop r11
        pop r12
        pop rsi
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
        # Store the compiler-proven tag plus the raw payload, no boxing
        mov rax, valKind
        mov [r10], rax
        mov [r10 + offVsInt], r11
        jmp fwd(doneLbl)
      a.localLabel(slowLbl)
      when defined(windows):
        dynasm a:
          arch x64
          # Slow path: container, index, value plus packed kinds to bridge
          # Windows x64: rcx, rdx, r8, r9 plus shadow.
          mov rcx, rsi
          mov rdx, r12
          mov r8, r11
          mov r9d, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
      else:
        dynasm a:
          arch x64
          # Slow path: container, index, value plus packed kinds to bridge
          mov rdi, rsi
          mov rsi, r12
          mov rdx, r11
          mov ecx, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
      a.localLabel(doneLbl)
    else:
      when defined(windows):
        dynasm a:
          arch x64
          # Non-int/bool values always go through the bridge (needs rooting)
          # Windows x64: rcx, rdx, r8, r9 plus shadow.
          pop r11
          pop r12
          pop rsi
          mov rcx, rsi
          mov rdx, r12
          mov r8, r11
          mov r9d, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
      else:
        dynasm a:
          arch x64
          # Non-int/bool values always go through the bridge (needs rooting)
          pop r11
          pop r12
          pop rsi
          mov rdi, rsi
          mov rsi, r12
          mov rdx, r11
          mov ecx, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
  else:
    let rb0 = int(cast[uint64](ringBase) and 0xFFFF'u64)
    let rb1 = int((cast[uint64](ringBase) shr 16) and 0xFFFF'u64)
    let rb2 = int((cast[uint64](ringBase) shr 32) and 0xFFFF'u64)
    let rb3 = int((cast[uint64](ringBase) shr 48) and 0xFFFF'u64)
    let eb0 = int(cast[uint64](epochBase) and 0xFFFF'u64)
    let eb1 = int((cast[uint64](epochBase) shr 16) and 0xFFFF'u64)
    let eb2 = int((cast[uint64](epochBase) shr 32) and 0xFFFF'u64)
    let eb3 = int((cast[uint64](epochBase) shr 48) and 0xFFFF'u64)
    let sb0 = int(cast[uint64](slowAddr) and 0xFFFF'u64)
    let sb1 = int((cast[uint64](slowAddr) shr 16) and 0xFFFF'u64)
    let sb2 = int((cast[uint64](slowAddr) shr 32) and 0xFFFF'u64)
    let sb3 = int((cast[uint64](slowAddr) shr 48) and 0xFFFF'u64)
    let kk0 = int(kinds and 0xFFFF)
    let kk1 = int((kinds shr 16) and 0xFFFF)
    if valKind == tyInt.int32:
      dynasm a:
        arch aarch64
        # Pops: value x9, index x10, container x11; then the ngetI-style
        # resolve + bounds chain, ending with an inline tag + payload store
        ldr x9, [sp], 16
        ldr x10, [sp], 16
        ldr x11, [sp], 16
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
      dynasm a:
        arch aarch64
        # Slow path: container x0, index x1, value x2, kinds x3
        mov x0, x11
        mov x1, x10
        mov x2, x9
        movz x3, kk0
        movk x3, kk1, lsl, 16
        movz x16, sb0
        movk x16, sb1, lsl, 16
        movk x16, sb2, lsl, 32
        movk x16, sb3, lsl, 48
        blr x16
      a.localLabel(doneLbl)
    else:
      dynasm a:
        arch aarch64
        # Non-int/bool values always go through the bridge (needs rooting)
        ldr x9, [sp], 16
        ldr x10, [sp], 16
        ldr x11, [sp], 16
        mov x0, x11
        mov x1, x10
        mov x2, x9
        movz x3, kk0
        movk x3, kk1, lsl, 16
        movz x16, sb0
        movk x16, sb1, lsl, 16
        movk x16, sb2, lsl, 32
        movk x16, sb3, lsl, 48
        blr x16

proc nsetDyn*(a: var Assembler, slowFn: pointer, kinds: int32, pc: int) =
  ## Dynamic store `recv[key] = v`: inline fast path for plain arrays
  ## with raw-int keys and in-bounds access. Int values store inline
  ## when compiler-proven (`valKind == tyInt`) or when they resolve to
  ## a tyInt at runtime (tagged payload or raw bits); int into any
  ## array kind needs no kind update, like `nsetI`. Everything else
  ## (growth, objects, `length`, misses, exotic keys, non-int values)
  ## falls through to the bridge, which pushes the stored value like
  ## the interpreter. Net stack effect -2. Labels are pc-suffixed.
  let slowLbl = "sdS" & $pc
  let doneLbl = "sdD" & $pc
  let sdVR = "sdVR" & $pc
  let sdVO = "sdVO" & $pc
  let slowAddr = cast[int64](slowFn)
  let valKind = ((kinds shr 16) and 0xFF).int32
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  when defined(amd64):
    if valKind == tyInt.int32:
      dynasm a:
        arch x64
        # Pop value (r11), key (r12) and container slot (rsi, kept for
        # the slow path). Fast path needs a raw-int key (epoch 0 =
        # untagged int payload) and a raw-int value (compiler-proven).
        pop r11
        pop r12
        pop rsi
        mov rax, r12
        `shr` rax, 32
        test eax, eax
        jnz fwd(slowLbl)
        # Container must be a live non-foreign array object (same resolve
        # chain as `nsetI`).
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
        # Store the compiler-proven tag plus the raw payload, then push
        # the raw value back (the stored value, like the interpreter).
        mov rax, valKind
        mov [r10], rax
        mov [r10 + offVsInt], r11
        push r11
        jmp fwd(doneLbl)
      a.localLabel(slowLbl)
      when defined(windows):
        dynasm a:
          arch x64
          # Slow path: container in rcx, key in rdx, value in r8, kinds
          # in r9; the bridge returns the stored-value slot in rax.
          mov rcx, rsi
          mov rdx, r12
          mov r8, r11
          mov r9d, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      else:
        dynasm a:
          arch x64
          # Slow path: container in rdi, key in rsi, value in rdx, kinds
          # in ecx; the bridge returns the stored-value slot in rax.
          mov rdi, rsi
          mov rsi, r12
          mov rdx, r11
          mov ecx, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      a.localLabel(doneLbl)
    else:
      dynasm a:
        arch x64
        # Runtime-resolved int fast path: pop value (r11, kept intact
        # for the slow path and the stored-value push), key (r12) and
        # container (rsi); resolve the value payload into rdx (r13
        # would clobber a callee-saved register the prologue does not
        # save; rdx is unused by the rest of the stage).
        pop r11
        pop r12
        pop rsi
        mov rax, r11
        `shr` rax, 32
        test eax, eax
        jz fwd(sdVR)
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
        jmp fwd(sdVO)
      a.localLabel(sdVR)
      dynasm a:
        arch x64
        mov rdx, r11
      a.localLabel(sdVO)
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
        push r11
        jmp fwd(doneLbl)
      a.localLabel(slowLbl)
      when defined(windows):
        dynasm a:
          arch x64
          # Slow path: container in rcx, key in rdx, value in r8, kinds
          # in r9; the bridge returns the stored-value slot in rax.
          mov rcx, rsi
          mov rdx, r12
          mov r8, r11
          mov r9d, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      else:
        dynasm a:
          arch x64
          # Slow path: container in rdi, key in rsi, value in rdx, kinds
          # in ecx; the bridge returns the stored-value slot in rax.
          mov rdi, rsi
          mov rsi, r12
          mov rdx, r11
          mov ecx, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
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
    let sb0 = int(cast[uint64](slowAddr) and 0xFFFF'u64)
    let sb1 = int((cast[uint64](slowAddr) shr 16) and 0xFFFF'u64)
    let sb2 = int((cast[uint64](slowAddr) shr 32) and 0xFFFF'u64)
    let sb3 = int((cast[uint64](slowAddr) shr 48) and 0xFFFF'u64)
    let kk0 = int(kinds and 0xFFFF)
    let kk1 = int((kinds shr 16) and 0xFFFF)
    if valKind == tyInt.int32:
      dynasm a:
        arch aarch64
        # Pops: value x9, key x10, container x11; then the nsetI-style
        # resolve + bounds chain, ending with an inline tag + payload
        # store plus pushing the raw value back (the stored value).
        ldr x9, [sp], 16
        ldr x10, [sp], 16
        ldr x11, [sp], 16
        lsr x12, x10, 32
        cbnz x12, fwd(slowLbl)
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
        sub sp, sp, 16
        str x9, [sp]
        b fwd(doneLbl)
      a.localLabel(slowLbl)
      dynasm a:
        arch aarch64
        # Slow path: container x0, key x1, value x2, kinds x3; the
        # bridge returns the stored-value slot in x0, pushed below.
        mov x0, x11
        mov x1, x10
        mov x2, x9
        movz x3, kk0
        movk x3, kk1, lsl, 16
        movz x16, sb0
        movk x16, sb1, lsl, 16
        movk x16, sb2, lsl, 32
        movk x16, sb3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]
      a.localLabel(doneLbl)
    else:
      dynasm a:
        arch aarch64
        # Runtime-resolved int fast path (mirrors x64): original value
        # saved in x16 (slow-path arg and stored-value push), payload
        # resolved into x9. Pops: value x9, key x10, container x11.
        ldr x9, [sp], 16
        mov x16, x9
        ldr x10, [sp], 16
        ldr x11, [sp], 16
        lsr x13, x9, 32
        cbz x13, fwd(sdVR)
        `and` x12, x9, jitRingMask
        lsl x12, x12, 3
        movz x14, rb0
        movk x14, rb1, lsl, 16
        movk x14, rb2, lsl, 32
        movk x14, rb3, lsl, 48
        add x14, x14, x12
        ldr x15, [x14]
        lsr x12, x12, 1
        movz x14, eb0
        movk x14, eb1, lsl, 16
        movk x14, eb2, lsl, 32
        movk x14, eb3, lsl, 48
        add x14, x14, x12
        ldr w14, [x14]
        cmp w14, w13
        b.ne fwd(slowLbl)
        cbz x15, fwd(slowLbl)
        ldr x12, [x15]
        cmp x12, tyInt
        b.ne fwd(slowLbl)
        ldr x9, [x15, offValObj]
        b fwd(sdVO)
      a.localLabel(sdVR)
      a.localLabel(sdVO)
      dynasm a:
        arch aarch64
        lsr x12, x10, 32
        cbnz x12, fwd(slowLbl)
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
        mov x14, tyInt
        str x14, [x15]
        str x9, [x15, offVsInt]
        sub sp, sp, 16
        str x16, [sp]
        b fwd(doneLbl)
      a.localLabel(slowLbl)
      dynasm a:
        arch aarch64
        # Slow path: container x0, key x1, value x2, kinds x3; the
        # bridge returns the stored-value slot in x0, pushed below.
        mov x0, x11
        mov x1, x10
        mov x2, x16
        movz x3, kk0
        movk x3, kk1, lsl, 16
        movz x16, sb0
        movk x16, sb1, lsl, 16
        movk x16, sb2, lsl, 32
        movk x16, sb3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]
      a.localLabel(doneLbl)

proc nDynOp*(a: var Assembler, slowFn: pointer, opId: int32,
    kinds: int32, pc: int) =
  ## Dynamic operator: bridge-only lowering (the shared `value.nim`
  ## semantics via `jitDynOpSlow`), binary ops pop two operands and
  ## push the result (net -1), unary ops pop one and push the result
  ## (net 0). `kinds` packs a/b slot kinds (bits 0-7/8-15; b dummy for
  ## unary). No inline fast lane yet: dynamically-typed operands are
  ## by construction not statically provable, and the bridge resolve
  ## is the exact interpreter semantics.
  let slowAddr = cast[int64](slowFn)
  let isBin = opId < dopNeg.int32  # unary ids start at dopNeg
  when defined(amd64):
    if isBin:
      when defined(windows):
        dynasm a:
          arch x64
          # Slow path: a in rcx, b in rdx, kinds in r8, opId in r9;
          # the bridge returns the packed result slot in rax.
          pop r11
          pop rsi
          mov rcx, rsi
          mov rdx, r11
          mov r8d, kinds
          mov r9d, opId
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      else:
        dynasm a:
          arch x64
          # Slow path: a in rdi, b in rsi, kinds in rdx, opId in rcx.
          pop r11
          pop rsi
          mov rdi, rsi
          mov rsi, r11
          mov edx, kinds
          mov ecx, opId
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
    else:
      when defined(windows):
        dynasm a:
          arch x64
          # Unary: a in rcx, b dummy 0 in rdx, kinds in r8, opId in r9.
          pop rsi
          mov rcx, rsi
          `xor` edx, edx
          mov r8d, kinds
          mov r9d, opId
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      else:
        dynasm a:
          arch x64
          # Unary: a in rdi, b dummy 0 in rsi, kinds in rdx, opId in rcx.
          pop rsi
          mov rdi, rsi
          `xor` esi, esi
          mov edx, kinds
          mov ecx, opId
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
  else:
    let sb0 = int(cast[uint64](slowAddr) and 0xFFFF'u64)
    let sb1 = int((cast[uint64](slowAddr) shr 16) and 0xFFFF'u64)
    let sb2 = int((cast[uint64](slowAddr) shr 32) and 0xFFFF'u64)
    let sb3 = int((cast[uint64](slowAddr) shr 48) and 0xFFFF'u64)
    let kk0 = int(kinds and 0xFFFF)
    let kk1 = int((kinds shr 16) and 0xFFFF)
    let op0 = int(opId and 0xFFFF)
    if isBin:
      dynasm a:
        arch aarch64
        # Pops: b x9, a x10; slow path args a x0, b x1, kinds x2,
        # opId x3; the bridge returns the packed result in x0.
        ldr x9, [sp], 16
        ldr x10, [sp], 16
        mov x0, x10
        mov x1, x9
        movz x2, kk0
        movk x2, kk1, lsl, 16
        movz x3, op0
        movz x16, sb0
        movk x16, sb1, lsl, 16
        movk x16, sb2, lsl, 32
        movk x16, sb3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]
    else:
      dynasm a:
        arch aarch64
        # Unary: pop a x9; args a x0, b dummy x1=0, kinds x2, opId x3.
        ldr x9, [sp], 16
        mov x0, x9
        movz x1, 0
        movz x2, kk0
        movk x2, kk1, lsl, 16
        movz x3, op0
        movz x16, sb0
        movk x16, sb1, lsl, 16
        movk x16, sb2, lsl, 32
        movk x16, sb3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]

proc nPatOp*(a: var Assembler, slowFn: pointer, opId: int32,
    kinds: int32, pc: int) =
  ## Pattern shape operation: bridge-only lowering (the shared
  ## `value.nim` semantics via `jitPatOpSlow`), binary ops pop two
  ## operands and push the result (net -1), unary ops pop one and
  ## push the result (net 0). `kinds` packs a/b slot kinds (bits
  ## 0-7/8-15; b dummy for unary). No inline fast lane: shape checks
  ## and copies are bridge-shaped by nature, and the bridge resolve
  ## is the exact interpreter semantics (throws included).
  let slowAddr = cast[int64](slowFn)
  let isBin = opId >= popArrTail.int32
  when defined(amd64):
    if isBin:
      when defined(windows):
        dynasm a:
          arch x64
          pop r11
          pop rsi
          mov rcx, rsi
          mov rdx, r11
          mov r8d, kinds
          mov r9d, opId
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      else:
        dynasm a:
          arch x64
          pop r11
          pop rsi
          mov rdi, rsi
          mov rsi, r11
          mov edx, kinds
          mov ecx, opId
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
    else:
      when defined(windows):
        dynasm a:
          arch x64
          pop rsi
          mov rcx, rsi
          `xor` edx, edx
          mov r8d, kinds
          mov r9d, opId
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      else:
        dynasm a:
          arch x64
          pop rsi
          mov rdi, rsi
          `xor` esi, esi
          mov edx, kinds
          mov ecx, opId
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
  else:
    let sb0 = int(cast[uint64](slowAddr) and 0xFFFF'u64)
    let sb1 = int((cast[uint64](slowAddr) shr 16) and 0xFFFF'u64)
    let sb2 = int((cast[uint64](slowAddr) shr 32) and 0xFFFF'u64)
    let sb3 = int((cast[uint64](slowAddr) shr 48) and 0xFFFF'u64)
    let kk0 = int(kinds and 0xFFFF)
    let kk1 = int((kinds shr 16) and 0xFFFF)
    let op0 = int(opId and 0xFFFF)
    if isBin:
      dynasm a:
        arch aarch64
        ldr x9, [sp], 16
        ldr x10, [sp], 16
        mov x0, x10
        mov x1, x9
        movz x2, kk0
        movk x2, kk1, lsl, 16
        movz x3, op0
        movz x16, sb0
        movk x16, sb1, lsl, 16
        movk x16, sb2, lsl, 32
        movk x16, sb3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]
    else:
      dynasm a:
        arch aarch64
        ldr x9, [sp], 16
        mov x0, x9
        movz x1, 0
        movz x2, kk0
        movk x2, kk1, lsl, 16
        movz x3, op0
        movz x16, sb0
        movk x16, sb1, lsl, 16
        movk x16, sb2, lsl, 32
        movk x16, sb3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]

proc ngetF*(a: var Assembler, slowFn: pointer, objKind: int32,
    fieldId: int, pc: int) =
  ## Field load `o.f`: inline tagged-object/int-element fast path, slow
  ## bridge otherwise. Net stack effect 0 (pops obj, pushes value). Same
  ## container layout as arrays; the guard requires `tyObjectStorage`
  ## while the bridge reproduces `opcGetF` exactly (arrays included).
  let slowLbl = "gfS" & $pc
  let doneLbl = "gfD" & $pc
  let tagCheckLbl = "gfT" & $pc
  let slowAddr = cast[int64](slowFn)
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let intOnlyK = arrIntOnly.int
  when defined(amd64):
    dynasm a:
      arch x64
      # Pop the container (kept in rsi for the slow path); no index slot
      # here, the field id is baked in as an immediate below
      pop rsi
      # Stage 1: split the tag; epoch 0 means a raw int, not a ref
      mov rax, rsi
      `shr` rax, 32
      test eax, eax
      jz fwd(slowLbl)
      # Stage 2: resolve the ring slot and validate its epoch inline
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
      # Stage 3: field access needs an object (arrays go to the bridge,
      # which reproduces opcGetF on them exactly)
      mov rax, [r9]
      cmp rax, tyObjectStorage
      jne fwd(slowLbl)
      mov r8, [r9 + offValObj]
      test r8, r8
      jz fwd(slowLbl)
      cmp byte [r8], 0
      jne fwd(slowLbl)
      # Stage 4: field id against the inline length (always >= 0,
      # it comes from a uint8 operand)
      mov r10, [r8 + offObjFields]
      cmp r10, fieldId
      jle fwd(slowLbl)
      # Stage 4b: IntOnly kind lane — homogeneous int objects skip the
      # per-field tag check (same contract as the array lane).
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
      push rax
      jmp fwd(doneLbl)
    a.localLabel(tagCheckLbl)
    dynasm a:
      arch x64
      # Stage 5: static element offset (fieldId * 16 + data); generic lane
      # serves int fields via tag check, rest to the bridge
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
      push rax
      jmp fwd(doneLbl)
    a.localLabel(slowLbl)
    when defined(windows):
      dynasm a:
        arch x64
        # Slow path: container, field id, and baked obj kind to the bridge
        # Windows x64: rcx, rdx, r8 plus shadow.
        mov rcx, rsi
        mov edx, fieldId
        mov r8d, objKind
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        movabs rax, slowAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
    else:
      dynasm a:
        arch x64
        # Slow path: container, field id, and baked obj kind to the bridge
        mov rdi, rsi
        mov esi, fieldId
        mov edx, objKind
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        movabs rax, slowAddr
        call rax
        mov rsp, rbx
        pop rbx
        push rax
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
    let sb0 = int(cast[uint64](slowAddr) and 0xFFFF'u64)
    let sb1 = int((cast[uint64](slowAddr) shr 16) and 0xFFFF'u64)
    let sb2 = int((cast[uint64](slowAddr) shr 32) and 0xFFFF'u64)
    let sb3 = int((cast[uint64](slowAddr) shr 48) and 0xFFFF'u64)
    let elemOff = blockDataOff + fieldId * sizeVs
    dynasm a:
      arch aarch64
      # Same five stages as x64: container in x10, baked field id,
      # object guard, inline length check, static element offset
      ldr x10, [sp], 16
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
      # IntOnly kind lane: homogeneous int objects skip the tag check.
      ldrb w11, [x13, offObjArrKind]
      cmp w11, intOnlyK
      b.ne fwd(tagCheckLbl)
      ldr x15, [x13, offObjFieldsPtr]
      cbz x15, fwd(slowLbl)
      add x14, x15, elemOff
      ldr x11, [x14, offVsInt]
      sub sp, sp, 16
      str x11, [sp]
      b fwd(doneLbl)
    a.localLabel(tagCheckLbl)
    dynasm a:
      arch aarch64
      ldr x15, [x13, offObjFieldsPtr]
      cbz x15, fwd(slowLbl)
      # Static offset (fieldId * 16 + data) fits an add immediate
      add x14, x15, elemOff
      ldr x11, [x14]
      cmp x11, tyInt
      b.ne fwd(slowLbl)
      ldr x11, [x14, offVsInt]
      sub sp, sp, 16
      str x11, [sp]
      b fwd(doneLbl)
    a.localLabel(slowLbl)
    dynasm a:
      arch aarch64
      # Slow path: container x0, field id x1, baked kind x2
      mov x0, x10
      mov x1, fieldId
      movz x2, objKind
      movz x16, sb0
      movk x16, sb1, lsl, 16
      movk x16, sb2, lsl, 32
      movk x16, sb3, lsl, 48
      blr x16
      sub sp, sp, 16
      str x0, [sp]
    a.localLabel(doneLbl)

proc nsetF*(a: var Assembler, slowFn: pointer, kinds: int32,
    fieldId: int, pc: int) =
  ## Field store `o.f = v`: inline fast path when the compiler proves the
  ## stored value is int or bool, slow bridge otherwise. Ints preserve any
  ## object kind (no update needed); bools only stay fast on `Generic`
  ## objects (a bool widens `IntOnly`/`Numeric`, so those go through the
  ## bridge, which maintains the kind). Float/nil/ref widen via the
  ## bridge. Net stack effect -2 (pops val+obj).
  ## `kinds` packs obj/val slot kinds (bits 0-7/8-15).
  let slowLbl = "sfS" & $pc
  let doneLbl = "sfD" & $pc
  let slowAddr = cast[int64](slowFn)
  let valKind = ((kinds shr 8) and 0xFF).int32
  let ringBase = jitRingBase()
  let epochBase = jitRingEpochBase()
  let genericK = arrGeneric.int
  when defined(amd64):
    if valKind == tyInt.int32:
      dynasm a:
        arch x64
        # Pop value (r11) and container (rsi); same resolve + bounds
        # chain as ngetF, then store tag + payload inline, no boxing.
        # Ints preserve any object kind, so no kind update is needed.
        pop r11
        pop rsi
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
      when defined(windows):
        dynasm a:
          arch x64
          # Slow path: container, value, field id plus packed kinds
          # Windows x64: rcx, rdx, r8, r9 plus shadow.
          mov rcx, rsi
          mov rdx, r11
          mov r8d, fieldId
          mov r9d, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
      else:
        dynasm a:
          arch x64
          # Slow path: container, value, field id plus packed kinds
          mov rdi, rsi
          mov rsi, r11
          mov edx, fieldId
          mov ecx, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
      a.localLabel(doneLbl)
    elif valKind == tyBool.int32:
      dynasm a:
        arch x64
        # Bool store: same chain, plus a kind guard — a bool widens
        # `IntOnly`/`Numeric` objects, so only `Generic` stays inline
        # (no update needed there); the rest take the maintaining bridge.
        pop r11
        pop rsi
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
        cmp al, genericK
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
      when defined(windows):
        dynasm a:
          arch x64
          # Slow path: container, value, field id plus packed kinds
          # Windows x64: rcx, rdx, r8, r9 plus shadow.
          mov rcx, rsi
          mov rdx, r11
          mov r8d, fieldId
          mov r9d, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
      else:
        dynasm a:
          arch x64
          # Slow path: container, value, field id plus packed kinds
          mov rdi, rsi
          mov rsi, r11
          mov edx, fieldId
          mov ecx, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
      a.localLabel(doneLbl)
    else:
      # JSC PutByIdReplace analog for unknown/ref values: same object
      # guard chain as the int fast path, then an int-only value guard
      # (raw slots store as int like the bridge; tagged ints resolve and
      # store; everything else — nil, bool, float, refs — takes the exact
      # slow bridge). Net stack effect -2.
      let rawLbl = "sfR" & $pc
      dynasm a:
        arch x64
        pop r11
        pop rsi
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
        # Value guard: raw slots are ints (bridge boxes them as int);
        # tagged slots must resolve to tyInt, else slow.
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
      when defined(windows):
        dynasm a:
          arch x64
          # Slow path: container, value, field id plus packed kinds
          # Windows x64: rcx, rdx, r8, r9 plus shadow.
          mov rcx, rsi
          mov rdx, r11
          mov r8d, fieldId
          mov r9d, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
      else:
        dynasm a:
          arch x64
          # Slow path: container, value, field id plus packed kinds
          mov rdi, rsi
          mov rsi, r11
          mov edx, fieldId
          mov ecx, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, slowAddr
          call rax
          mov rsp, rbx
          pop rbx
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
    let sb0 = int(cast[uint64](slowAddr) and 0xFFFF'u64)
    let sb1 = int((cast[uint64](slowAddr) shr 16) and 0xFFFF'u64)
    let sb2 = int((cast[uint64](slowAddr) shr 32) and 0xFFFF'u64)
    let sb3 = int((cast[uint64](slowAddr) shr 48) and 0xFFFF'u64)
    let kk0 = int(kinds and 0xFFFF)
    let elemOffS = blockDataOff + fieldId * sizeVs
    if valKind == tyInt.int32:
      dynasm a:
        arch aarch64
        # Pops: value x9, container x11; resolve + bounds, inline store
        ldr x9, [sp], 16
        ldr x11, [sp], 16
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
        # Static element offset again, then tag + payload store
        add x15, x14, elemOffS
        mov x14, valKind
        str x14, [x15]
        str x9, [x15, offVsInt]
        b fwd(doneLbl)
      a.localLabel(slowLbl)
      dynasm a:
        arch aarch64
        # Slow path: container x0, value x1, field id x2, kinds x3
        mov x0, x11
        mov x1, x9
        mov x2, fieldId
        movz x3, kk0
        movz x16, sb0
        movk x16, sb1, lsl, 16
        movk x16, sb2, lsl, 32
        movk x16, sb3, lsl, 48
        blr x16
      a.localLabel(doneLbl)
    else:
      dynasm a:
        arch aarch64
        # Non-int/bool values always go through the bridge (needs rooting)
        ldr x9, [sp], 16
        ldr x11, [sp], 16
        mov x0, x11
        mov x1, x9
        mov x2, fieldId
        movz x3, kk0
        movz x16, sb0
        movk x16, sb1, lsl, 16
        movk x16, sb2, lsl, 32
        movk x16, sb3, lsl, 48
        blr x16

proc ncallInvokeTyped*(a: var Assembler, nArgs: int, procId: int,
    bridgeFn: pointer, typesPtr: pointer, procRef: pointer = nil) =
  ## Like `ncallInvoke` but passes a baked arg-kind array (`jitImmortalTypes`)
  ## so the bridge boxes raw slots with exact types (int/bool/float) instead
  ## of defaulting everything to `tyInt`. Nil `typesPtr` == `ncallInvoke`.
  ##
  ## `procRef`, when non-nil, is the resolved callee `Proc` pointer and is
  ## passed in place of the per-script `procId`. The compiler resolves the
  ## callee once; baking its identity into the call site keeps the bridge
  ## from aliasing another module's proc that happens to share the id.
  let bridgeAddr = cast[int64](bridgeFn)
  let typesAddr = cast[int64](typesPtr)
  let procRefAddr = cast[int64](procRef)
  let procArg = if procRef != nil: procRefAddr else: procId.int64
  when defined(amd64):
    when defined(windows):
      dynasm a:
        arch x64
        # Windows x64: proc in rcx, flatArgs in rdx, argc in r8,
        # kinds array in r9, plus 32-byte shadow.
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        sub rsp, 32
        lea rdx, [rbx + 8]
        mov r8d, nArgs
        movabs r9, typesAddr
        movabs rcx, procArg
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
    else:
      dynasm a:
        arch x64
        # Same shape as ncallInvoke, but rcx carries the kinds array
        # instead of nil so the bridge can box each slot exactly
        push rbx
        mov rbx, rsp
        `and` rsp, -16
        lea rsi, [rbx + 8]
        mov edx, nArgs
        movabs rcx, typesAddr
        movabs rdi, procArg
        movabs rax, bridgeAddr
        call rax
        mov rsp, rbx
        pop rbx
  else:
    let r0 = int(cast[uint64](bridgeFn) and 0xFFFF'u64)
    let r1 = int((cast[uint64](bridgeFn) shr 16) and 0xFFFF'u64)
    let r2 = int((cast[uint64](bridgeFn) shr 32) and 0xFFFF'u64)
    let r3 = int((cast[uint64](bridgeFn) shr 48) and 0xFFFF'u64)
    let t0 = int(cast[uint64](typesAddr) and 0xFFFF'u64)
    let t1 = int((cast[uint64](typesAddr) shr 16) and 0xFFFF'u64)
    let t2 = int((cast[uint64](typesAddr) shr 32) and 0xFFFF'u64)
    let t3 = int((cast[uint64](typesAddr) shr 48) and 0xFFFF'u64)
    let p0 = int(cast[uint64](procArg) and 0xFFFF'u64)
    let p1 = int((cast[uint64](procArg) shr 16) and 0xFFFF'u64)
    let p2 = int((cast[uint64](procArg) shr 32) and 0xFFFF'u64)
    let p3 = int((cast[uint64](procArg) shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      # Same triple as ncallInvoke, but x3 carries the kinds array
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
      movz x16, r0
      movk x16, r1, lsl, 16
      movk x16, r2, lsl, 32
      movk x16, r3, lsl, 48
      blr x16

proc npushF*(a: var Assembler, bits: int64) =
  ## Push a float constant as raw bits (bit-cast doubles travel on the
  ## int64 native stack; arithmetic happens in float bridges or, later,
  ## native SSE). Net stack effect +1.
  when defined(amd64):
    dynasm a:
      arch x64
      # Any 64-bit pattern embeds directly, NaNs included
      movabs rax, bits
      push rax
  else:
    # NOTE: named fb* on purpose — b0..b3 are ARM FP registers and the
    # DSL would read them as such instead of our immediates.
    let fbu = cast[uint64](bits)
    let fb0 = int(fbu and 0xFFFF'u64)
    let fb1 = int((fbu shr 16) and 0xFFFF'u64)
    let fb2 = int((fbu shr 32) and 0xFFFF'u64)
    let fb3 = int((fbu shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      # Same four-halfword build as any other baked 64-bit address
      movz x9, fb0
      movk x9, fb1, lsl, 16
      movk x9, fb2, lsl, 32
      movk x9, fb3, lsl, 48
      sub sp, sp, 16
      str x9, [sp]

proc nfloatBinop*(a: var Assembler, fn: pointer, kinds: int32,
    topInReg = false) =
  ## Float binary op through a bridge (`jitFloatAdd/Sub/Mul/Div/Eq/Less/
  ## Greater`): pops b, a; calls fn(a, b, kinds); pushes the bit-cast
  ## result (0/1 for comparisons). Net stack effect -1. `kinds` packs the
  ## compiler-baked operand kinds (a in bits 0-7, b in bits 8-15) so
  ## mixed int/float operands convert exactly like the interpreter.
  ## With `topInReg` (B2 TOS cache) b arrives in rax/x9 instead of on top:
  ## only a is popped, the result is pushed as usual (memory top, so the
  ## walk clears `tosLive`).
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      if topInReg:
        dynasm a:
          arch x64
          # Windows x64: a in rcx (popped), b in rdx (cached); shadow.
          pop rcx
          mov rdx, rax
          mov r8d, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, fnAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      else:
        dynasm a:
          arch x64
          # Windows x64: a in rcx, b in rdx, kinds in r8, plus shadow.
          pop rdx
          pop rcx
          mov r8d, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, fnAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
    else:
      if topInReg:
        dynasm a:
          arch x64
          # SysV: a in rdi (popped), b in rsi (cached top).
          pop rdi
          mov rsi, rax
          mov edx, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, fnAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      else:
        dynasm a:
          arch x64
          # Pop b (rsi) then a (rdi) for the (a, b, kinds) bridge; the bit-cast
          # result comes back in rax and is pushed
          pop rsi
          pop rdi
          mov edx, kinds
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, fnAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    let kk0 = int(kinds and 0xFFFF)
    if topInReg:
      dynasm a:
        arch aarch64
        # a in x0 (popped), b in x1 (cached top), then packed kinds.
        ldr x0, [sp], 16
        mov x1, x9
        movz x2, kk0
        movz x16, f0
        movk x16, f1, lsl, 16
        movk x16, f2, lsl, 32
        movk x16, f3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]
    else:
      dynasm a:
        arch aarch64
        # Same triple through x0/x1/x2: a, b, then packed kinds
        ldr x1, [sp], 16
        ldr x0, [sp], 16
        movz x2, kk0
        movz x16, f0
        movk x16, f1, lsl, 16
        movk x16, f2, lsl, 32
        movk x16, f3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]

proc nfloatNeg*(a: var Assembler, fn: pointer, kind: int32,
    topInReg = false) =
  ## Float negation through `jitFloatNeg`: pops a; calls fn(a, kind);
  ## pushes the bit-cast result. Net stack effect 0.
  ## With `topInReg` (B2 TOS cache) the operand arrives in rax/x9: no
  ## stack traffic at all, the result is pushed as usual.
  let fnAddr = cast[int64](fn)
  when defined(amd64):
    when defined(windows):
      if topInReg:
        dynasm a:
          arch x64
          # Windows x64: slot in rcx (cached), kind in edx, plus shadow.
          mov rcx, rax
          mov edx, kind
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, fnAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      else:
        dynasm a:
          arch x64
          # Windows x64: slot in rcx, kind in edx, plus shadow.
          pop rcx
          mov edx, kind
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          sub rsp, 32
          movabs rax, fnAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
    else:
      if topInReg:
        dynasm a:
          arch x64
          # SysV: cached slot in rdi, baked kind in esi.
          mov rdi, rax
          mov esi, kind
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, fnAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
      else:
        dynasm a:
          arch x64
          # Unary variant: popped slot in rdi, baked kind in esi
          pop rdi
          mov esi, kind
          push rbx
          mov rbx, rsp
          `and` rsp, -16
          movabs rax, fnAddr
          call rax
          mov rsp, rbx
          pop rbx
          push rax
  else:
    let f0 = int(cast[uint64](fnAddr) and 0xFFFF'u64)
    let f1 = int((cast[uint64](fnAddr) shr 16) and 0xFFFF'u64)
    let f2 = int((cast[uint64](fnAddr) shr 32) and 0xFFFF'u64)
    let f3 = int((cast[uint64](fnAddr) shr 48) and 0xFFFF'u64)
    if topInReg:
      dynasm a:
        arch aarch64
        # Cached slot through x0, then kind.
        mov x0, x9
        mov x1, kind
        movz x16, f0
        movk x16, f1, lsl, 16
        movk x16, f2, lsl, 32
        movk x16, f3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]
    else:
      dynasm a:
        arch aarch64
        # Same pair through x0/x1: slot, then kind
        ldr x0, [sp], 16
        mov x1, kind
        movz x16, f0
        movk x16, f1, lsl, 16
        movk x16, f2, lsl, 32
        movk x16, f3, lsl, 48
        blr x16
        sub sp, sp, 16
        str x0, [sp]

# --- B1: volatile TOS cache (SLJIT-style manual reg discipline) ---
#
# The method compiler keeps the top operand-stack slot in a caller-saved
# scratch (rax on x64, x9 on ARM64) across straight-line runs instead of
# round-tripping it through memory per op (baseline `naddI` is pop/pop/
# push = 3 mem ops; cached it is 1 pop). No frame change: the reg is
# volatile across calls, so every bridge/call/label/jump/return flushes
# (`ntosFlush`) first and the stack invariant is restored at each
# observable point. Semantics bit-identical: only where the top value
# transiently lives changes. ARM64 slots are 16 bytes, x64 slots 8.
proc ntosFlush*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      push rax
  else:
    dynasm a:
      arch aarch64
      sub sp, sp, 16
      str x9, [sp]

proc ntosLoadImm*(a: var Assembler, value: int) =
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, value
  else:
    let lo = value and 0xFFFF
    let hi = (value shr 16) and 0xFFFF
    dynasm a:
      arch aarch64
      movz x9, lo
      movk x9, hi, lsl, 16
      lsl x9, x9, 32
      asr x9, x9, 32

proc ntosLoadTrue*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, 1
  else:
    dynasm a:
      arch aarch64
      mov x9, 1

proc ntosLoadFalse*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      `xor` eax, eax
  else:
    dynasm a:
      arch aarch64
      mov x9, xzr

proc ntosLoadLocal*(a: var Assembler, slot: int) =
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov rax, [rbx + disp]
  else:
    dynasm a:
      arch aarch64
      ldr x9, [x19, disp]

proc ntosStoreLocal*(a: var Assembler, slot: int) =
  let disp = slot * 8
  when defined(amd64):
    dynasm a:
      arch x64
      mov [rbx + disp], rax
  else:
    dynasm a:
      arch aarch64
      str x9, [x19, disp]

proc ntosRefill*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      pop rax
  else:
    dynasm a:
      arch aarch64
      ldr x9, [sp], 16

proc ntosAdd*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      pop r12
      add rax, r12
  else:
    dynasm a:
      arch aarch64
      ldr x10, [sp], 16
      add x9, x10, x9

proc ntosSub*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      pop r12
      sub r12, rax
      mov rax, r12
  else:
    dynasm a:
      arch aarch64
      ldr x10, [sp], 16
      sub x9, x10, x9

proc ntosMul*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      pop r12
      imul rax, r12
  else:
    dynasm a:
      arch aarch64
      ldr x10, [sp], 16
      mul x9, x10, x9

proc ntosDiv*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      # TOS(divisor) in rax, dividend on stack top: quotient = a/b.
      mov r12, rax
      pop rax
      cqo
      idiv r12
  else:
    dynasm a:
      arch aarch64
      mov x10, x9
      ldr x9, [sp], 16
      sdiv x9, x9, x10

proc ntosMod*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      mov r12, rax
      pop rax
      cqo
      idiv r12
      mov rax, rdx
  else:
    dynasm a:
      arch aarch64
      mov x10, x9
      ldr x9, [sp], 16
      sdiv x11, x9, x10
      msub x9, x11, x10, x9

proc ntosNeg*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      neg rax
  else:
    dynasm a:
      arch aarch64
      neg x9, x9

proc ntosEq*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      pop r12
      cmp r12, rax
      sete al
      movzx rax, al
  else:
    dynasm a:
      arch aarch64
      ldr x10, [sp], 16
      cmp x10, x9
      cset w9, eq

proc ntosLess*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      pop r12
      cmp r12, rax
      setl al
      movzx rax, al
  else:
    dynasm a:
      arch aarch64
      ldr x10, [sp], 16
      cmp x10, x9
      cset w9, lt

proc ntosGreater*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      pop r12
      cmp r12, rax
      setg al
      movzx rax, al
  else:
    dynasm a:
      arch aarch64
      ldr x10, [sp], 16
      cmp x10, x9
      cset w9, gt

proc ntosInv*(a: var Assembler) =
  when defined(amd64):
    dynasm a:
      arch x64
      test rax, rax
      sete al
      movzx rax, al
  else:
    dynasm a:
      arch aarch64
      cmp x9, 0
      cset w9, eq

proc ntosJumpFwdT*(a: var Assembler, target: int) =
  ## Jump-if-true on the TOS register (rax/x9) directly: no stack
  ## pop/pushback. The TOS value stays in the register on both
  ## paths (callers treat the condition as consumed).
  let lbl = "L" & $target
  when defined(amd64):
    dynasm a:
      arch x64
      test rax, rax
      jnz fwd(lbl)
  else:
    dynasm a:
      arch aarch64
      cmp x9, 0
      b.ne fwd(lbl)

proc ntosJumpFwdF*(a: var Assembler, target: int) =
  ## Jump-if-false on the TOS register (see `ntosJumpFwdT`).
  let lbl = "L" & $target
  when defined(amd64):
    dynasm a:
      arch x64
      test rax, rax
      jz fwd(lbl)
  else:
    dynasm a:
      arch aarch64
      cmp x9, 0
      b.eq fwd(lbl)

proc nlaneDropPush*(a: var Assembler, dropTwoSlots: bool) =
  ## Lane epilogue helper (B2, ARM64 only): drop one or two 16-byte
  ## operand slots, then push x9. Literals only — a variable SP
  ## immediate risks the shifted-register form this assembler rejects
  ## on device (see `ndiscard`). x64 lanes use `add rsp, dfDrop` with a
  ## Nim int instead (x86 accepts arbitrary immediates).
  when defined(amd64):
    discard
  else:
    if dropTwoSlots:
      dynasm a:
        arch aarch64
        add sp, sp, 32
        sub sp, sp, 16
        str x9, [sp]
    else:
      dynasm a:
        arch aarch64
        add sp, sp, 16
        sub sp, sp, 16
        str x9, [sp]
