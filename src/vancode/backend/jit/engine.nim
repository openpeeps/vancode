## JIT runtime ownership and hook wiring. No Nim managed types.

import dynasm/exec
from dynasm/types import DynasmError
import ../heap, ../code, ../feedback, ../vm
import ./layout, ./helpers, ./baseline, ./state

export state

## Create JIT exec state for `rt` with the given hooks/JIT runtime (nil on allocation failure).
proc newJitExec*(rt: Runtime, hooks: VmHooks, hookCtx: pointer,
    jit: JitRuntime): JitExec =
  let mem = alloc0(sizeof(JitExecObj))
  if mem == nil:
    return nil
  result = cast[JitExec](mem)
  result.rt = rt
  result.globals = if rt != nil: rt.globals else: nil
  result.hooks = hooks
  result.hookCtx = hookCtx
  result.jit = cast[pointer](jit)

## Destroy JIT exec state and its handler stack (nil-safe; compiled code is owned by the `JitRuntime`).
proc destroyJitExec*(exec: JitExec) =
  if exec != nil:
    when defined(features.vancode.jitLog):
      reportJitProfile()
    if exec.handlers != nil:
      dealloc(cast[pointer](exec.handlers))
      exec.handlers = nil
    dealloc(cast[pointer](exec))

proc compileCode(exec: JitExec, cb: CodeBlock): cint =
  if exec == nil or exec.rt == nil or cb == nil:
    return 0
  if isAsyncCode(cb):
    # Async bodies may suspend at await points; native tiers cannot
    # represent that, so they stay interpreter-only forever.
    return 0
  if cb.jitCode != nil:
    return 1
  if cb.tier.failed:
    return 0
  var jitCode: JitCode
  try:
    jitCode = compileBaseline(cb, exec)
  except DynasmError:
    # Emission failures (e.g. an immediate Dynasm cannot encode on
    # this target) degrade to the interpreter, never a hard error.
    cb.tier.failed = true
    inc cb.tier.compileFailures
    return 0
  if jitCode == nil:
    cb.tier.failed = true
    inc cb.tier.compileFailures
    return 0
  if not addJitCode(exec, jitCode):
    destroyJitCode(jitCode)
    return 0
  cb.jitCode = cast[pointer](jitCode)
  cb.tier.tier = tierBaseline
  markTierSuccess(cb.tier)
  resetTierCounter(cb.tier, thresholdForOptimizing)
  cb.tier.optDisabled = false
  1

## `VmHooks.jitCompile` adapter: compile `cb` now (nonzero = compiled code available).
proc jitCompileHook*(jitThread: pointer, rt: Runtime,
    cb: CodeBlock): cint {.cdecl.} =
  if jitThread == nil:
    return 0
  compileCode(cast[JitExec](jitThread), cb)

## `VmHooks.jitEnsureCompiled` adapter: charge one execution and compile when the tier threshold is reached.
proc jitEnsureCompiledHook*(jitThread: pointer, rt: Runtime,
    cb: CodeBlock): cint {.cdecl.} =
  if jitThread == nil or cb == nil:
    return 0
  let exec = cast[JitExec](jitThread)
  if cb.jitCode != nil:
    return 1
  if cb.tier.failed:
    return 0
  if addExecution(cb.tier, 1):
    return compileCode(exec, cb)
  0

proc installJitHooks*(exec: JitExec): VmHooks =
  ## Return the hook table installed on an execution context. The JIT hook
  ## fields are also copied into `exec.hooks` so interpreter fallbacks can
  ## still call back into compiled callees.
  if exec == nil:
    return default(VmHooks)
  var hooks = exec.hooks
  hooks.jitThread = cast[pointer](exec)
  hooks.jitCall = jitCallHook
  hooks.jitEnter = jitEnterHook
  hooks.jitCompile = jitCompileHook
  hooks.jitEnsureCompiled = jitEnsureCompiledHook
  exec.hooks = hooks
  hooks
