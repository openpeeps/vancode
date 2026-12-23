# JIT runtime ownership and hook wiring. No Nim managed types.

import dynasm/exec
import ../heap, ../code, ../feedback, ../vm
import ./layout, ./helpers, ./baseline, ./state

export state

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
  let jitCode = compileBaseline(cb, exec)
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

proc jitCompileHook*(jitThread: pointer, rt: Runtime,
    cb: CodeBlock): cint {.cdecl.} =
  discard rt
  if jitThread == nil:
    return 0
  compileCode(cast[JitExec](jitThread), cb)

proc jitEnsureCompiledHook*(jitThread: pointer, rt: Runtime,
    cb: CodeBlock): cint {.cdecl.} =
  discard rt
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
