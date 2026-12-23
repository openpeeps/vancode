# Host-side compiler state and compiled-module representation.
#
# This module is part of the Nim frontend library. It contains Nim managed
# types and is compiled into the host process, not into the --mm:none
# backend library.

import std/tables
import ../abi/types, ../abi/instr

type
  ConstDescKind* = enum
    ckBits, ckString

  ConstDesc* = object
    ## Constant as produced by the frontend. Primitive values are already
    ## in ABI Value bits; strings are materialized by the loader through the
    ## backend string constructors.
    kind*: ConstDescKind
    bits*: uint64
    str*: string

  CompiledFunction* = object
    id*: uint32
    moduleId*: uint32
    paramCount*: int
    frameSize*: int
    instrs*: seq[Instr]
    constants*: seq[ConstDesc]
    isAsync*: bool
      ## Async/coroutine function (compiled from `nkCoroutine`).

  CompiledModule* = object
    functions*: seq[CompiledFunction]
    topId*: uint32
    topFrameSize*: int
    globalCount*: int
    keys*: seq[string]
      ## Host key table. KeyId(n) in frontend instructions refers to
      ## keys[n - 1]; the loader interns these and remaps instruction keys.

  CompiledHostVar* = object
    moduleId*: uint32
    slot*: int32
    value*: ConstDesc

  CompiledModuleUnit* = object
    moduleId*: uint32
    name*: string
    globalCount*: int
    initId*: uint32
    initFrameSize*: int

  CompiledScript* = object
    functions*: seq[CompiledFunction]
    modules*: seq[CompiledModuleUnit]
    entryModuleId*: uint32
    topId*: uint32
    topFrameSize*: int
    keys*: seq[string]
    hostVars*: seq[CompiledHostVar]

  CompilerContext* = ref object
    module*: CompiledModule
    keyByName: Table[string, uint32]
    globalByName: Table[string, int]
    globalCount*: int
    nextCodeId*: uint32

proc newCompilerContext*(): CompilerContext =
  CompilerContext(
    module: CompiledModule(functions: @[], topId: 0, topFrameSize: 0,
      keys: @[]),
    keyByName: initTable[string, uint32](),
    globalByName: initTable[string, int](),
    globalCount: 0,
    nextCodeId: 1)

proc internKey*(ctx: CompilerContext, name: string): KeyId =
  if name in ctx.keyByName:
    return KeyId(ctx.keyByName[name])
  let id = uint32(ctx.module.keys.len + 1)
  ctx.module.keys.add(name)
  ctx.keyByName[name] = id
  KeyId(id)

proc globalSlot*(ctx: CompilerContext, name: string): int =
  if name in ctx.globalByName:
    return ctx.globalByName[name]
  assert ctx.globalCount < globalSlotCount
  result = ctx.globalCount
  ctx.globalByName[name] = result
  inc ctx.globalCount

proc allocateCodeId*(ctx: CompilerContext): uint32 =
  result = ctx.nextCodeId
  inc ctx.nextCodeId

proc addFunction*(ctx: CompilerContext, fn: CompiledFunction) =
  ctx.module.functions.add(fn)

proc snapshotFunctions*(ctx: CompilerContext): seq[CompiledFunction] =
  result = newSeq[CompiledFunction](ctx.module.functions.len)
  for i in 0 ..< ctx.module.functions.len:
    result[i] = ctx.module.functions[i]
