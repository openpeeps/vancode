# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Top-level JIT orchestration for VanCode. Provides automatic detection of
## procedures with recursive-arithmetic patterns and compiles them iteratively
## to native code. Coordinates the compiler, cache, and bridge subsystems.
import pkg/threading/channels
import std/tables
import ../[chunk, vm, value]
import ./compiler, ./cache, ./compiler_bridge, ./trace_types
when not defined(features.vancode.registerVm):
  import ./compiler_nim

var globalBackend {.global.}: pointer = nil
var globalVm {.global.}: Vm = nil

proc detectRecursiveAndCompile*(vm: Vm; enableJit: bool = true) =
  if not enableJit: return
  when defined(features.vancode.registerVm):
    # Register backend: fib-shaped procs get the guarded iterative
    # fast path (same guard + generic fallback as the stack
    # frontend's dynamic-fib detector); everything else goes
    # through the whole-proc register compiler.
    for scriptPath in keys(vm.importedModules):
      let s = vm.importedModules[scriptPath]
      for p in s.procs:
        if p.kind == pkNative and p.chunk != nil and
           p.jitForeign == nil:
          let cached = vm.getCachedOps(p.chunk)
          if cached != nil and regFibShape(vm, p, cached):
            let genericFn = compileProc(vm, p)
            let code = compileFibIterative()
            if code == nil:
              if genericFn != nil:
                p.jitForeign = genericFn
              continue
            let ownerScript = s
            let pChunk = p.chunk
            type JitFn = proc (locals: ptr int64, count: cint): int64 {.cdecl.}
            p.jitForeign = proc (args: StackView, argc: int): Value {.closure.} =
              if argc == 1 and args[0] != nil and
                  args[0].typeId == tyInt and args[0].intVal < 93:
                var flatLocals = newSeq[int64](1)
                flatLocals[0] = args[0].intVal
                let fn = cast[JitFn](code)
                let resultI = fn(addr flatLocals[0], argc.cint)
                result = initValue(resultI)
              elif genericFn != nil:
                result = genericFn(args, argc)
              else:
                var fargs = newSeq[Value](argc)
                for i in 0 ..< argc: fargs[i] = args[i]
                result = interpret(globalVm, ownerScript, pChunk, fargs)
            continue
          let fn = compileProc(vm, p)
          if fn != nil:
            p.jitForeign = fn
    return
  else:
    for scriptPath in keys(vm.importedModules):
      let s = vm.importedModules[scriptPath]
      for p in s.procs:
        if p.kind == pkNative and p.chunk != nil and p.jitForeign == nil:
          let cached = vm.getCachedOps(p.chunk)
          if cached != nil and hasBinaryRecursiveArith(cached, p.procId):
            let code = compileRecursiveIterativeNim(cached)
            if code != nil:
              let nLocals = p.paramCount
              type JitFn = proc (locals: ptr int64, count: cint): int64 {.cdecl.}
              p.jitForeign = proc (args: StackView, argc: int): Value {.closure.} =
                var flatLocals = newSeq[int64](max(nLocals, 1))
                for i in 0..<min(argc, nLocals):
                  if args[i] != nil and args[i].typeId == tyInt:
                    flatLocals[i] = args[i].intVal
                  else:
                    flatLocals[i] = 0
                let fn = cast[JitFn](code)
                let resultI = fn(addr flatLocals[0], argc.cint)
                result = initValue(resultI)
          elif cached != nil and isDynamicFibShape(vm, p, cached):
            # Dynamic fib (host lt/sub/add calls or core
            # dopSub/dopAdd/dopLt dynops): same iterative code, but
            # guarded — only single int args below the overflow boundary
            # take it (exact: the host's int path computes the same sums).
            # Anything else (floats, strings, huge ints, wrong arity) runs
            # the exact generic compile, so behavior never diverges. If the
            # generic body fails to compile (e.g. a divergent diamond bails
            # the method compiler), the guarded fast path still installs
            # and the fallback interprets the chunk — exact by construction.
            let genericFn = compileProc(vm, p)
            let code = compileRecursiveIterativeNim(cached)
            if code == nil:
              continue
            let nLocals = p.paramCount
            let ownerScript = s
            let pChunk = p.chunk
            type JitFn = proc (locals: ptr int64, count: cint): int64 {.cdecl.}
            p.jitForeign = proc (args: StackView, argc: int): Value {.closure.} =
              if argc == nLocals and nLocals == 1 and args[0] != nil and
                  args[0].typeId == tyInt and args[0].intVal < 93:
                var flatLocals = newSeq[int64](max(nLocals, 1))
                flatLocals[0] = args[0].intVal
                let fn = cast[JitFn](code)
                let resultI = fn(addr flatLocals[0], argc.cint)
                result = initValue(resultI)
              elif genericFn != nil:
                result = genericFn(args, argc)
              else:
                var fargs = newSeq[Value](argc)
                for i in 0 ..< argc: fargs[i] = args[i]
                result = interpret(globalVm, ownerScript, pChunk, fargs)

proc installJit*(vm: Vm) =
  globalBackend = cast[pointer](1)
  globalVm = vm
  setJitVm(vm)
  compileProcHook = proc (vm: Vm, theProc: Proc): ForeignProc {.nimcall.} =
    compileProc(vm, theProc)
  jitRecompileHook = nil
  vm.jit = JitHooks(
    getForeign: nil,
    queueCompile: nil,
    setGlobalsPtr: setJitGlobalsPtr,
    # No captured refs in these hooks: `compileTrace` goes through the
    # process-global VM handle (same pattern as the generic bridge's
    # `setJitVm` fallback). Capturing `vm` here would close a cycle
    # ARC never collects (`Vm` is `{.acyclic.}`), leaking the whole VM
    # per generation.
    compileTrace: proc (trace: pointer): pointer =
      when defined(features.vancode.registerVm):
        # Register trace recording does not exist yet (the register VM
        # never starts a trace), so this hook is never reached; keep
        # it total anyway.
        discard trace
        result = nil
      else:
        let tb = cast[TraceBuffer](trace)
        result = compileTraceNim(globalVm, tb),
    compileProcHook: proc (vmPtr: pointer, procPtr: pointer): ForeignProc {.nimcall.} =
      compileProc(cast[Vm](vmPtr), cast[Proc](procPtr)),
    compileMainHook: proc (vmPtr: pointer, scriptPtr: pointer,
        chunkPtr: pointer): ForeignProc {.nimcall.} =
      compileMainHookImpl(cast[Vm](vmPtr), cast[Script](scriptPtr),
        cast[Chunk](chunkPtr)),
    getOutput: nil
  )
  when defined(features.vancode.registerVm):
    vm.jit.compileFragmentHook =
      proc (vmPtr: pointer, scriptPtr: pointer, chunkPtr: pointer,
          fragPtr: pointer): ForeignProc {.nimcall.} =
        compileFragment(cast[Vm](vmPtr), cast[Script](scriptPtr),
          cast[Chunk](chunkPtr), fragPtr)
