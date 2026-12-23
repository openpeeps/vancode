## JIT runtime ownership shared by Baseline and optimizing tiers.
## No Nim managed types.

import dynasm/exec
import ../code
import ./layout

type
  JitRuntimeObj* = object
    ## Owns every compiled code object of one JIT thread state.
    codes*: JitCode
      ## Head of the compiled-code list (newest first).

  JitRuntime* = ptr JitRuntimeObj
    ## Handle to a JIT runtime object.

## Create an empty JIT runtime (no compiled code yet).
proc newJitRuntime*(): JitRuntime =
  let mem = alloc0(sizeof(JitRuntimeObj))
  if mem == nil:
    return nil
  cast[JitRuntime](mem)

## Destroy one compiled code object and its executable buffer (nil-safe).
proc destroyJitCode*(c: JitCode) =
  if c == nil:
    return
  if c.pcTable != nil:
    dealloc(cast[pointer](c.pcTable))
    c.pcTable = nil
  if c.snapBlock != nil:
    dealloc(c.snapBlock)
    c.snapBlock = nil
  if c.rootBlock != nil:
    dealloc(c.rootBlock)
    c.rootBlock = nil
  destroy(c.codeBuf)
  dealloc(cast[pointer](c))

## Destroy a JIT runtime and every compiled code object it owns (nil-safe).
proc destroyJitRuntime*(jit: JitRuntime) =
  if jit == nil:
    return
  var c = jit.codes
  while c != nil:
    let next = cast[JitCode](c.next)
    destroyJitCode(c)
    c = next
  jit.codes = nil
  dealloc(cast[pointer](jit))

## Link a compiled code object into the exec's JIT runtime; false on nil inputs.
proc addJitCode*(exec: JitExec, jitCode: JitCode): bool =
  if exec == nil or jitCode == nil:
    return false
  let jit = cast[JitRuntime](exec.jit)
  if jit == nil:
    return false
  jitCode.next = cast[pointer](jit.codes)
  jit.codes = jitCode
  true
