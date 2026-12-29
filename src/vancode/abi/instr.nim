## Shared bytecode instruction and status ABI.
##
## This module contains no Nim managed types and is safe to build
## standalone with `--mm:none`.

import ./types

type
  OpcodeId* = distinct uint16
    ## Bytecode opcode identity. Core ids are < 1000; host-extension
    ## ids start at `opExtension` (1000). Custom frontend opcodes
    ## are allocated by the host above that range.

const
  instrFlagHasKey* = 1'u32 shl 0 ## Instruction carries a valid `key` (property/global name id).
  instrFlagIsCall* = 1'u32 shl 1 ## Instruction is a call (feedback/JIT may specialize call sites).
  instrFlagIsLoopHint* = 1'u32 shl 2 ## Instruction is a loop hint (tier/OSR charge point).
  instrFlagThisBeforeArgs* = 1'u32 shl 3
    ## `opCall` only: the receiver (`this`) sits in the frame slot
    ## immediately before the argument block (`instr.b - 1`); the
    ## callee's `thisValue` comes from there instead of the caller's.
  instrFlagDynFallback* = 1'u32 shl 4
    ## Fused jumps (`opJumpIf*`) only: the instruction carries
    ## dynamic-fallback scratch slots for the interpreter's
    ## extension-first compare replication. Immediate form: result
    ## scratch slot in `b`, bound-materialization scratch slot in
    ## `key`. Slot form: result scratch slot in `imm`. Without the
    ## flag, non-number operands are unhandled (static contract).

  opNop* = OpcodeId(0) ## No operation.
  opLoadEmpty* = OpcodeId(1) ## `dst := empty` (uninitialized slot fills).
  opMove* = OpcodeId(2) ## `dst := a` (frame slot copy).
  opLoadInt32* = OpcodeId(3) ## `dst := imm` as int32 immediate.
  opLoadConst* = OpcodeId(4) ## `dst := constants[imm]`.
  opAddInt32* = OpcodeId(5) ## `dst := int32(a) + int32(b)`, double on overflow.
  opSubInt32* = OpcodeId(6) ## `dst := int32(a) - int32(b)`, double on overflow.
  opMulInt32* = OpcodeId(7) ## `dst := int32(a) * int32(b)`, double on overflow.
  opDivInt32* = OpcodeId(8) ## `dst := int32(a) / int32(b)` truncated; x/0 = NaN.
  opModInt32* = OpcodeId(9) ## `dst := int32(a) mod int32(b)`; x mod 0 = NaN.
  opAddNumber* = OpcodeId(10) ## `dst := number(a) + number(b)` (int32 fast path, else double; extension may coerce).
  opSubNumber* = OpcodeId(11) ## `dst := number(a) - number(b)`.
  opMulNumber* = OpcodeId(12) ## `dst := number(a) * number(b)`.
  opDivNumber* = OpcodeId(13) ## `dst := number(a) / number(b)` (IEEE double division).
  opModNumber* = OpcodeId(14) ## `dst := number(a) mod number(b)` (JS-style remainder).
  opEq* = OpcodeId(15) ## `dst := (a == b)` (numeric value, string content, else identity; extension may coerce).
  opLt* = OpcodeId(16) ## `dst := number(a) < number(b)`.
  opLe* = OpcodeId(17) ## `dst := number(a) <= number(b)`.
  opGt* = OpcodeId(18) ## `dst := number(a) > number(b)`.
  opGe* = OpcodeId(19) ## `dst := number(a) >= number(b)`.
  opJump* = OpcodeId(20) ## Unconditional jump to pc `imm`.
  opJumpIfFalse* = OpcodeId(21) ## Jump to pc `imm` when slot `a` is falsy.
  opJumpIfTrue* = OpcodeId(22) ## Jump to pc `imm` when slot `a` is truthy.
  opReturn* = OpcodeId(23) ## Return slot `a` from the current function.
  opThrow* = OpcodeId(24) ## Throw slot `a` through the handler stack.
  opLoopHint* = OpcodeId(25) ## Tier/OSR charge point at loop heads (`imm` = charge amount).
  opHalt* = OpcodeId(26) ## Stop execution (top-level halt, no result).
  opCallHost* = OpcodeId(27) ## Host hook call: callee slot `a` holds the host id constant, args at `b`.
  opGetLength* = OpcodeId(28) ## `dst := length(a)` (string/array/buffer length).
  opGetIndex* = OpcodeId(29) ## `dst := a[b]` (index read; undefined when out of range).
  opSetIndex* = OpcodeId(30) ## `a[b] := dst` (index write; `dst` is the value slot).
  opGetProperty* = OpcodeId(31) ## `dst := a.key` (property read by interned `key`).
  opSetProperty* = OpcodeId(32) ## `a.key := dst` (property write by interned `key`).
  opCall* = OpcodeId(33) ## Script call: callee in `a`, args at `b`, `imm` = argc.
  opBitAnd* = OpcodeId(34) ## `dst := int32(a) bitand int32(b)` (extension may handle string concat).
  opBitOr* = OpcodeId(35) ## `dst := int32(a) bitor int32(b)`.
  opBitXor* = OpcodeId(36) ## `dst := int32(a) bitxor int32(b)`.
  opShl* = OpcodeId(37) ## `dst := int32(a) shl int32(b)`.
  opShr* = OpcodeId(38) ## `dst := int32(a) shr int32(b)` (arithmetic).
  opUShr* = OpcodeId(39) ## `dst := uint32(a) shr uint32(b)` (logical).
  opBitNot* = OpcodeId(40) ## `dst := bitnot int32(a)`.
  opNe* = OpcodeId(41)
    ## Negated equality (numbers by value, strings by content).
  opIsNumber* = OpcodeId(42) ## `dst := isNumber(a)` (int32 or double immediate test).
  opDefineAccessor* = OpcodeId(43)
    ## `a.key := accessor{get: b, set: dst}`: define an accessor
    ## property on the object in `a`. The key is the baked `key`
    ## when flag bit 0 (`instrFlagHasKey`) is set, else the slot in
    ## `imm` holds the key value. An undefined immediate in the
    ## getter/setter slot means "absent side": on redefinition the
    ## previous side is kept, on a fresh key it stays undefined.
  opNegNumber* = OpcodeId(44)
    ## `dst := -number(a)`: numeric negation (int32 negated in int64
    ## range, double negated directly). Non-numbers are unhandled
    ## here: the extension hook decides coercion semantics.
  opNot* = OpcodeId(45)
    ## `dst := not truthy(a)`: JS-style logical not over every
    ## value kind (core truthiness, no hook involved).
  opTypeof* = OpcodeId(46)
    ## `dst := typeof(a)`: JS typeof result string for every value
    ## kind (core-defined; no hook involved).
  opJumpIfLtImm* = OpcodeId(47)
  opJumpIfLeImm* = OpcodeId(48)
  opJumpIfGtImm* = OpcodeId(49)
  opJumpIfGeImm* = OpcodeId(50)
  opJumpIfEqImm* = OpcodeId(51)
  opJumpIfNeImm* = OpcodeId(52)
    ## Fused compare-and-branch against an immediate bound:
    ## `if number(a) <rel> imm then pc := dst`. `imm` holds the
    ## float64 bits of the bound; `dst` holds the target pc (NOT a
    ## slot; a deviation from the usual imm=target convention, chosen
    ## so the bound needs no constant-pool load). Statically-numeric
    ## operands only by construction: non-number `a` records an
    ## exitBadType and returns runUnhandledOp in the interpreter.
  opJumpIfLt* = OpcodeId(53)
  opJumpIfLe* = OpcodeId(54)
  opJumpIfGt* = OpcodeId(55)
  opJumpIfGe* = OpcodeId(56)
  opJumpIfEq* = OpcodeId(57)
  opJumpIfNe* = OpcodeId(58)
    ## Fused compare-and-branch, slot-slot form: `if number(a) <rel>
    ## number(b) then pc := dst` (`dst` = target pc). Same
    ## statically-numeric contract as the immediate forms.
  opAddNumberImm* = OpcodeId(59)
  opSubNumberImm* = OpcodeId(60)
  opMulNumberImm* = OpcodeId(61)
  opDivNumberImm* = OpcodeId(62)
  opModNumberImm* = OpcodeId(63)
    ## `dst := number(a) <op> imm` where `imm` holds float64 bits.
    ## Semantics mirror the corresponding `op*Number` exactly
    ## (double-tagged result, extension dispatch for non-numbers in
    ## the interpreter), with the right operand immediate.
  opExtension* = OpcodeId(1000) ## First host-extension opcode id; extension opcodes dispatch to the extension hook.
  opCustom* = OpcodeId(1001)
    ## `dst := custom(key, a, b, imm)`: frontend-defined operation
    ## identified by the interned `key`. The host binds identifiers
    ## to generic `CustomOpKind` behaviors per runtime (see
    ## `registerCustomOp`); unregistered identifiers dispatch to
    ## the extension hook like any other extension opcode.
  opLoadGlobal* = OpcodeId(2100) ## `dst := moduleGlobals[imm]` of the executing code's module.
  opStoreGlobal* = OpcodeId(2101) ## `moduleGlobals[imm] := a` (source slot in `a`).
  opNewArray* = OpcodeId(2102) ## `dst := new array of `imm` elements copied from slot block `a`.
  opNewObject* = OpcodeId(2103) ## `dst := new empty object`.
  opPushHandler* = OpcodeId(2104) ## Push an exception handler (catch slot `a`, handler pc in `imm`).
  opPopHandler* = OpcodeId(2105) ## Pop the innermost exception handler.
  opNewFunction* = OpcodeId(2106) ## `dst := new function value for code id `imm`, capturing env slot `a`.
  opLoadCapture* = OpcodeId(2107) ## `dst := env[a].key` (closure capture read by interned `key`).
  opStoreCapture* = OpcodeId(2108) ## `env[a].key := dst` (closure capture write; `dst` is the value slot).
  opNewEnvScope* = OpcodeId(2109) ## `dst := new empty capture-environment object`.
  opLoadModuleGlobal* = OpcodeId(2110) ## `dst := module[imm].globals[a]` (cross-module global read; module id in `imm`).
  opStoreModuleGlobal* = OpcodeId(2111) ## `module[imm].globals[a] := dst` (cross-module global write; `dst` is the value slot).

  runRunning* = 0'i32 ## Execution in progress.
  runDone* = 1'i32 ## Halted without a result value.
  runReturn* = 2'i32 ## Returned normally; the result slot/out value holds the value.
  runUncaughtThrow* = 3'i32 ## Throw escaped all handlers; the result slot/out value holds the thrown value.
  runError* = 4'i32 ## Hard runtime error (invalid operands, step exhaustion, ...).
  runTierCheck* = 5'i32 ## Step budget spent at a tier boundary; re-running resumes.
  runUnhandledOp* = 6'i32 ## An extension opcode was declined by every hook.
  runSuspended* = 7'i32
    ## An async/coroutine root stopped at an await point. The exec
    ## context tree stays alive (heap state) for later resumption via
    ## `resumeSuspended`; distinct from every terminal status.

  hostCallUnhandled* = 0'i32 ## Host hook declined the operation.
  hostCallHandled* = 1'i32 ## Host hook handled the operation; `outValue` written.
  hostCallThrow* = 2'i32
    ## Host hooks may signal a language-level throw with the thrown value
    ## in `outValue`; the VM routes it through normal exception handling.

type
  CustomOpKind* = enum
    ## Generic behaviors a host can bind to an `opCustom`
    ## identifier (per runtime, register-once; see
    ## `registerCustomOp`). Kinds are core-implemented pure loads:
    ## they cannot decline, throw, or deopt once registered.
    ## Append new kinds at the end; registered bindings and the
    ## C ABI ordinal space stay stable.
    ckEntryThis
      ## `dst :=` the current call's receiver (`thisValue` from
      ## the entry args, threaded through every tier).
    ckEntryCallee
      ## `dst :=` the current call's callee (`callee` from the
      ## entry args) when the activation was invoked via `new`
      ## (`isNew`), else `undefined` (`new.target`).

proc isRunOk*(s: int32): bool {.inline.} =
  ## True for the ordinary run-completion statuses (done/return).
  s == runDone or s == runReturn

proc isRunOkOrSuspended*(s: int32): bool {.inline.} =
  ## True when a run completed without an infrastructure failure:
  ## done/return, or suspended (async parked, not a failure).
  s == runDone or s == runReturn or s == runSuspended

proc isRunOkOrThrow*(s: int32): bool {.inline.} =
  ## True for done/return and a caught-at-host uncaught throw.
  s == runDone or s == runReturn or s == runUncaughtThrow

type
  Instr* = object
    ## One bytecode instruction (40 bytes; the C ABI asserts this layout).
    op*: OpcodeId
      ## Opcode id (`op*` constants).
    dst*: int32
      ## Destination frame slot, or -1 when the instruction stores nowhere.
    a*: int32
      ## First source slot (or argument-block base for calls).
    b*: int32
      ## Second source slot.
    imm*: int64
      ## Immediate operand: literal, jump target pc, argument count, or
      ## constant-pool index, depending on the opcode.
    key*: KeyId
      ## Interned key id for property/global/capture operations.
    site*: int32
      ## Feedback site id (normally the instruction's own pc).
    flags*: uint32
      ## Modifier flags (`instrFlag*` constants).

## `==` for opcode ids (raw comparison).
proc `==`*(a, b: OpcodeId): bool {.inline.} =
  uint16(a) == uint16(b)

proc isFusedJumpImmOp*(op: OpcodeId): bool {.inline.} =
  ## True for the immediate-bound fused compare-and-branch opcodes.
  uint16(op) >= 47'u16 and uint16(op) <= 52'u16

proc isFusedJumpOp*(op: OpcodeId): bool {.inline.} =
  ## True for the slot-slot fused compare-and-branch opcodes
  ## (immediate forms included).
  uint16(op) >= 47'u16 and uint16(op) <= 58'u16

proc isNumberImmOp*(op: OpcodeId): bool {.inline.} =
  ## True for the immediate-operand number arithmetic opcodes.
  uint16(op) >= 59'u16 and uint16(op) <= 63'u16

proc fusedJumpRelation*(op: OpcodeId): int32 {.inline.} =
  ## Relation kind for a fused jump opcode, matching the generic
  ## compare numbering: 0=eq, 1=ne, 2=lt, 3=le, 4=gt, 5=ge.
  ## Undefined for non-fused opcodes.
  let base = if isFusedJumpImmOp(op): 47'u16 else: 53'u16
  case uint16(op) - base
  of 4'u16: 0'i32 # EqImm/Eq
  of 5'u16: 1'i32 # NeImm/Ne
  of 0'u16: 2'i32 # LtImm/Lt
  of 1'u16: 3'i32 # LeImm/Le
  of 2'u16: 4'i32 # GtImm/Gt
  else: 5'i32 # GeImm/Ge

proc numberImmKind*(op: OpcodeId): int32 {.inline.} =
  ## Arithmetic kind for a number-immediate opcode: 0=add, 1=sub,
  ## 2=mul, 3=div, 4=mod (matching `numberArith`). Undefined for
  ## non-immediate opcodes.
  int32(uint16(op) - 59'u16)
