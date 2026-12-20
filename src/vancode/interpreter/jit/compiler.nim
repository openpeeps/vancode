# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode
## Dispatches `compileProc` to the JIT frontend matching the bytecode
## dialect this binary was built with: the stack frontend
## (`compiler_nim`: native code generation via the dynasm package)
## or the register frontend (`compiler_register`).

import ../[chunk, value, vm]

when defined(features.vancode.registerVm):
  import ./compiler_register

  proc compileProc*(vm: Vm, theProc: Proc,
      isMain = false): ForeignProc =
    compiler_register.compileProcRegister(vm, theProc, isMain)

  proc compileFragment*(vm: Vm, script: Script, main: Chunk,
      fragPtr: pointer): ForeignProc =
    compiler_register.compileFragmentRegister(vm, script, main, fragPtr)

  proc regFibShape*(vm: Vm, theProc: Proc, cached: CachedOps): bool =
    compiler_register.regFibShape(vm, theProc, cached)

  proc compileFibIterative*(): pointer =
    compiler_register.compileFibIterativeRegister()

  proc compileMainHookImpl*(vm: Vm, script: Script,
      main: Chunk): ForeignProc =
    ## Eagerly JIT-compile a main chunk so hosts can run it natively
    ## instead of interpreting. Disabled unless the host provides
    ## `vm.jit.getOutput` (the JIT cannot see interpret()'s `result`
    ## local); nil = interpret. See `compiler_register`.
    compiler_register.compileMainRegister(vm, script, main)
else:
  import ./compiler_nim

  proc compileProc*(vm: Vm, theProc: Proc,
      isMain = false): ForeignProc =
    if theProc == nil or theProc.kind != pkNative or
       theProc.chunk == nil: return nil
    # Attempt ladder, each step strictly more conservative:
    #   1. raw floats + unguarded lanes (D2c candidates),
    #   2. raw floats + guarded lanes (`RetryGuarded`: the provenance
    #      proof could not establish that every writer of a depended-on
    #      slot is raw),
    #   3. boxed floats (`RetryBoxed`: today's exact compile).
    # A boxed attempt is always guarded, and neither retry raises again,
    # so this terminates after at most three attempts.
    try:
      result = compiler_nim.compileProcNim(vm, theProc, isMain, false)
    except RetryGuarded:
      try:
        result = compiler_nim.compileProcNim(vm, theProc, isMain, false, true)
      except RetryBoxed:
        try:
          result = compiler_nim.compileProcNim(vm, theProc, isMain, true, true)
        except RetryBoxed:
          result = nil
    except RetryBoxed:
      try:
        result = compiler_nim.compileProcNim(vm, theProc, isMain, true, true)
      except RetryBoxed:
        result = nil

  proc compileMainHookImpl*(vm: Vm, script: Script, main: Chunk): ForeignProc =
    ## Eagerly JIT-compile a main chunk so hosts can run it natively instead
    ## of interpreting. Disabled unless the host provides `vm.jit.getOutput`
    ## (the JIT cannot see interpret()'s `result` local); nil = interpret.
    if vm.jit.getOutput == nil: return nil
    let fake = Proc(name: "$main", kind: pkNative, chunk: main,
      paramCount: 0, hasResult: true, jitReturnString: true)
    fake.procId = -1
    # Lifetime anchor: the compiled closure captures `fake` as a raw pointer
    # (capturing the ref would be harmless here, but every other JIT closure
    # uses raw captures to avoid ARC-untraced cycles, so this one does too).
    # `fake` is owned by no table (procId -1 skips them) and its only other
    # owner is this frame, which returns before the caller runs the closure;
    # without an anchor the pointer would dangle. `Script.mainProc` exists
    # for exactly this and outlives the interpret() call using the closure.
    script.mainProc = fake
    compileProc(vm, fake, true)
