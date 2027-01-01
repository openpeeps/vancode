## Host-side compiler state and compiled-module representation.
##
## This module is part of the Nim frontend library. It contains Nim managed
## types and is compiled into the host process, not into the `--mm:none`
## backend library. The `Compiled*` types are the hand-off format between
## the frontend (`frontend/codegen`) and the loader (`ffi/loader`): plain
## data the loader materializes into backend code blocks.

import std/tables
import ../abi/types, ../abi/instr

type
  ConstDescKind* = enum
    ## How a `ConstDesc` payload is stored.
    ckBits
      ## Primitive value already encoded in `ConstDesc.bits`.
    ckString
      ## String text in `ConstDesc.str`, materialized by the loader.

  ConstDesc* = object
    ## Constant as produced by the frontend. Primitive values are already
    ## in ABI Value bits; strings are materialized by the loader through the
    ## backend string constructors.
    kind*: ConstDescKind
      ## Payload selector (`ckBits` or `ckString`).
    bits*: uint64
      ## Encoded primitive value bits (for `ckBits`).
    str*: string
      ## String payload (for `ckString`).

  CompiledFunction* = object
    ## One compiled function: instructions plus constant pool, ready for
    ## the loader to link into a backend code block.
    id*: uint32
      ## Script-wide code id (allocated by `allocateCodeId`).
    moduleId*: uint32
      ## Owning module id (0 for the bare frontend).
    paramCount*: int
      ## Number of leading frame slots bound to call arguments.
    frameSize*: int
      ## Total frame slots the function needs.
    instrs*: seq[Instr]
      ## The instruction stream.
    locs*: seq[uint64]
      ## Per-instruction source location, packed `(ln.uint64 shl 32) or
      ## col.uint64`; parallel to `instrs` (0 = unknown). Filled from
      ## AST node positions during codegen for runtime error context.
    sourcePath*: string
      ## Source path of the module this function was compiled from
      ## (`Ast.sourcePath`); paired with `locs` for error reports.
    constants*: seq[ConstDesc]
      ## Constant pool referenced by `opLoadConst` indices.
    isAsync*: bool
      ## Async/coroutine function (compiled from `nkCoroutine`).
    name*: string
      ## Declared proc name ("" for anonymous/top-level). The
      ## loader interns it as the code block's name key.

  CompiledModule* = object
    ## A compiled module: its functions plus the top-level program and
    ## host key table.
    functions*: seq[CompiledFunction]
      ## All functions compiled into this module so far.
    topId*: uint32
      ## Code id of the top-level (module init) function.
    topFrameSize*: int
      ## Frame size of the top-level function.
    globalCount*: int
      ## Number of bare-frontend global slots allocated.
    keys*: seq[string]
      ## Host key table. KeyId(n) in frontend instructions refers to
      ## keys[n - 1]; the loader interns these and remaps instruction keys.

  CompiledHostVar* = object
    ## A host-supplied variable initializer to apply at load time.
    moduleId*: uint32
      ## Module whose global slot receives the value.
    slot*: int32
      ## Global slot index within that module.
    value*: ConstDesc
      ## Initial value (bits or string payload).

  CompiledModuleUnit* = object
    ## Load-time descriptor for one module in a `CompiledScript`.
    moduleId*: uint32
      ## Runtime module id (matches the frontend `Module.id`).
    name*: string
      ## Module name as registered.
    globalCount*: int
      ## Number of global slots the runtime module needs.
    initId*: uint32
      ## Code id of the module init function.
    initFrameSize*: int
      ## Frame size of the init function.

  CompiledScript* = object
    ## A whole compiled script: functions, module units (in init order),
    ## the entry module, the shared key table, and host variables.
    functions*: seq[CompiledFunction]
      ## Every function in the script (script-wide ids).
    modules*: seq[CompiledModuleUnit]
      ## Module units in dependency/init order.
    entryModuleId*: uint32
      ## Module whose init function is the entry point.
    topId*: uint32
      ## Entry module's init function code id.
    topFrameSize*: int
      ## Entry init function's frame size.
    keys*: seq[string]
      ## Shared host key table (see `CompiledModule.keys`).
    hostVars*: seq[CompiledHostVar]
      ## Host variable initializers to apply before module init runs.

  CompilerContext* = ref object
    ## Mutable compilation state shared across modules of one script:
    ## the compiled module accumulator, key/slot interning tables, and
    ## the code-id allocator.
    module*: CompiledModule
      ## Accumulator for the module currently being compiled.
    keyByName: Table[string, uint32]
    globalByName: Table[string, int]
    globalCount*: int
      ## Bare-frontend global slots allocated so far.
    nextCodeId*: uint32
      ## Next script-wide code id to allocate.
    sourcePath*: string
      ## Source path of the module currently being compiled; stamped
      ## onto each `CompiledFunction` by codegen finish.

## Create a fresh compiler context with an empty module accumulator; code ids start at 1.
proc newCompilerContext*(): CompilerContext =
  CompilerContext(
    module: CompiledModule(functions: @[], topId: 0, topFrameSize: 0,
      keys: @[]),
    keyByName: initTable[string, uint32](),
    globalByName: initTable[string, int](),
    globalCount: 0,
    nextCodeId: 1)

## Intern `name` in the module key table, returning its stable `KeyId` (1-based).
proc internKey*(ctx: CompilerContext, name: string): KeyId =
  if name in ctx.keyByName:
    return KeyId(ctx.keyByName[name])
  let id = uint32(ctx.module.keys.len + 1)
  ctx.module.keys.add(name)
  ctx.keyByName[name] = id
  KeyId(id)

## Allocate (or look up) a bare-frontend global slot for `name`. Asserts the `globalSlotCount` cap.
proc globalSlot*(ctx: CompilerContext, name: string): int =
  if name in ctx.globalByName:
    return ctx.globalByName[name]
  assert ctx.globalCount < globalSlotCount
  result = ctx.globalCount
  ctx.globalByName[name] = result
  inc ctx.globalCount

## Allocate the next script-wide code id.
proc allocateCodeId*(ctx: CompilerContext): uint32 =
  result = ctx.nextCodeId
  inc ctx.nextCodeId

## Append a compiled function to the current module accumulator.
proc addFunction*(ctx: CompilerContext, fn: CompiledFunction) =
  ctx.module.functions.add(fn)

## Copy the accumulated functions out (used when assembling a `CompiledScript`).
proc snapshotFunctions*(ctx: CompilerContext): seq[CompiledFunction] =
  result = newSeq[CompiledFunction](ctx.module.functions.len)
  for i in 0 ..< ctx.module.functions.len:
    result[i] = ctx.module.functions[i]
