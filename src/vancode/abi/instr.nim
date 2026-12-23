# Shared bytecode instruction and status ABI. No Nim managed types.

import ./types

type
  OpcodeId* = distinct uint16

const
  instrFlagHasKey* = 1'u32 shl 0
  instrFlagIsCall* = 1'u32 shl 1
  instrFlagIsLoopHint* = 1'u32 shl 2
  instrFlagThisBeforeArgs* = 1'u32 shl 3
    ## `opCall` only: the receiver (`this`) sits in the frame slot
    ## immediately before the argument block (`instr.b - 1`); the
    ## callee's `thisValue` comes from there instead of the caller's.

  opNop* = OpcodeId(0)
  opLoadEmpty* = OpcodeId(1)
  opMove* = OpcodeId(2)
  opLoadInt32* = OpcodeId(3)
  opLoadConst* = OpcodeId(4)
  opAddInt32* = OpcodeId(5)
  opSubInt32* = OpcodeId(6)
  opMulInt32* = OpcodeId(7)
  opDivInt32* = OpcodeId(8)
  opModInt32* = OpcodeId(9)
  opAddNumber* = OpcodeId(10)
  opSubNumber* = OpcodeId(11)
  opMulNumber* = OpcodeId(12)
  opDivNumber* = OpcodeId(13)
  opModNumber* = OpcodeId(14)
  opEq* = OpcodeId(15)
  opLt* = OpcodeId(16)
  opLe* = OpcodeId(17)
  opGt* = OpcodeId(18)
  opGe* = OpcodeId(19)
  opJump* = OpcodeId(20)
  opJumpIfFalse* = OpcodeId(21)
  opJumpIfTrue* = OpcodeId(22)
  opReturn* = OpcodeId(23)
  opThrow* = OpcodeId(24)
  opLoopHint* = OpcodeId(25)
  opHalt* = OpcodeId(26)
  opCallHost* = OpcodeId(27)
  opGetLength* = OpcodeId(28)
  opGetIndex* = OpcodeId(29)
  opSetIndex* = OpcodeId(30)
  opGetProperty* = OpcodeId(31)
  opSetProperty* = OpcodeId(32)
  opCall* = OpcodeId(33)
  opBitAnd* = OpcodeId(34)
  opBitOr* = OpcodeId(35)
  opBitXor* = OpcodeId(36)
  opShl* = OpcodeId(37)
  opShr* = OpcodeId(38)
  opUShr* = OpcodeId(39)
  opBitNot* = OpcodeId(40)
  opNe* = OpcodeId(41)
    ## Negated equality (numbers by value, strings by content).

  opExtension* = OpcodeId(1000)
  opLoadGlobal* = OpcodeId(2100)
  opStoreGlobal* = OpcodeId(2101)
  opNewArray* = OpcodeId(2102)
  opNewObject* = OpcodeId(2103)
  opPushHandler* = OpcodeId(2104)
  opPopHandler* = OpcodeId(2105)
  opNewFunction* = OpcodeId(2106)
  opLoadCapture* = OpcodeId(2107)
  opStoreCapture* = OpcodeId(2108)
  opNewEnvScope* = OpcodeId(2109)
  opLoadModuleGlobal* = OpcodeId(2110)
  opStoreModuleGlobal* = OpcodeId(2111)

  runRunning* = 0'i32
  runDone* = 1'i32
  runReturn* = 2'i32
  runUncaughtThrow* = 3'i32
  runError* = 4'i32
  runTierCheck* = 5'i32
  runUnhandledOp* = 6'i32
  runSuspended* = 7'i32
    ## An async/coroutine root stopped at an await point. The exec
    ## context tree stays alive (heap state) for later resumption via
    ## `resumeSuspended`; distinct from every terminal status.

  hostCallUnhandled* = 0'i32
  hostCallHandled* = 1'i32
  hostCallThrow* = 2'i32
    ## Host hooks may signal a language-level throw with the thrown value
    ## in `outValue`; the VM routes it through normal exception handling.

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
    op*: OpcodeId
    dst*: int32
    a*: int32
    b*: int32
    imm*: int64
    key*: KeyId
    site*: int32
    flags*: uint32

proc `==`*(a, b: OpcodeId): bool {.inline.} =
  uint16(a) == uint16(b)
