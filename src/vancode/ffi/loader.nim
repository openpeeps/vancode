## Host-side loader: CompiledScript/CompiledModule -> backend runtime modules,
## code blocks, and execution. Uses the Nim FFI client only; the backend
## implementation is not imported.

import std/[tables]
import ../abi/value, ../abi/types, ../abi/instr
import ../frontend/ast
import ../frontend/compiler
import ../frontend/symbols
import ../frontend/script
import ./client

type
  LoadedModule* = ref object
    ## A loaded script/module: its native runtime, run state, and linked
    ## code blocks, plus the last run's result/status. Destroy with
    ## `closeLoadedModule`.
    rt*: Runtime
      ## Native runtime handle.
    state*: pointer
      ## Run-state handle (JIT thread state).
    codeBlocks*: seq[pointer]
      ## Linked code-block handles (destroyed on close).
    unlinkeds*: seq[pointer]
      ## Unlinked-code handles owned by the code blocks' creation.
    top*: pointer
      ## Top-level (entry init) code-block handle.
    result*: Value
      ## Last execution result value.
    status*: int32
      ## Last `VANCODE_RUN_*` status.
    script*: Script
      ## Frontend script this load came from (nil for bare modules).

  SessionModule* = object
    ## One compiled module loaded into a persistent runtime session.
    moduleId*: uint32
      ## Frontend module id.
    initId*: uint32
      ## Code id of the module init function.
    initCb*: pointer
      ## Linked init code-block handle.
    globalCount*: int
      ## Global slots the runtime module was created with.

  SessionHostCtx = ref object
    script: Script
    externalHost: HostCallProc
    externalExt: ExtensionProc
    externalResolve: HostResolveProc
    externalResolve2: HostResolveProc2
    externalIntrinsic: HostIntrinsicProc
    externalCtx: pointer

  RuntimeSession* = ref object
    ## Persistent runtime that can compile and load additional modules while
    ## keeping globals, GC state, and JIT code alive. Module init functions
    ## may execute reentrantly from host procs (for example `require`).
    rt*: Runtime
      ## Native runtime handle (kept alive across module loads).
    state*: pointer
      ## Run-state handle.
    script*: Script
      ## Frontend script this session compiles against.
    ext*: ExtensionProc
      ## Extension hook forwarded to every run.
    resolve*: HostResolveProc
      ## Host fast-entry resolver forwarded to every run.
    externalHookCtx*: pointer
      ## Host-visible hook context (echoed to external hooks).
    hookHost*: HostCallProc
      ## Dispatching host hook installed on contexts of this session.
    hookCtx: SessionHostCtx
    codeBlocks*: seq[pointer]
      ## Every code block linked into the session runtime.
    unlinkeds*: seq[pointer]
      ## Unlinked-code handles created for the session.
    keyMap: seq[KeyId]
    loadedFns*: Table[uint32, pointer]
      ## Compiled function code ids to linked code-block handles.
    modules*: Table[uint32, SessionModule]
      ## Loaded modules by frontend module id.
    runtimeModules: Table[uint32, int]
    result*: Value
      ## Last execution result on this session.
    status*: int32
      ## Last run status on this session.

## Destroy a session's run state, code blocks, and unlinked code (per-call; also clears its runtime modules' init state).
proc closeRuntimeSession*(session: RuntimeSession)

## Destroy a loaded module's run state and code blocks, releasing it for GC.
proc closeLoadedModule*(lm: LoadedModule) =
  if lm == nil:
    return
  if lm.state != nil:
    destroyRunState(lm.state)
    lm.state = nil
  if lm.rt != nil:
    for cb in lm.codeBlocks:
      destroyCodeBlock(lm.rt, cb)
  lm.codeBlocks.setLen(0)
  for u in lm.unlinkeds:
    destroyUnlinked(u)
  lm.unlinkeds.setLen(0)
  lm.top = nil
  lm.script = nil
  if lm.rt != nil:
    destroyRuntime(lm.rt)
    lm.rt = nil

proc materializeConst(rt: Runtime, c: ConstDesc): Value =
  case c.kind
  of ckBits:
    fromBits(c.bits)
  of ckString:
    hostStringValue(rt, c.str)

proc sessionHostCall(ctx: pointer, rt: Runtime, callee: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Combined host hook for a runtime session: Script host procs take
  ## precedence for int32 host ids, then the caller-supplied language host
  ## hook handles everything else.
  if ctx == nil:
    return hostCallUnhandled
  let hc = cast[SessionHostCtx](ctx)
  if hc.script != nil and isInt32(callee):
    let hostId = int(asInt32(callee))
    if hostId >= 0 and hostId < hc.script.hostProcs.len:
      let def = hc.script.hostProcs[hostId]
      if def.impl != nil:
        let res = def.impl(cast[pointer](rt), args, argc, outValue)
        if res != hostCallUnhandled:
          return res
  if hc.externalHost != nil:
    return hc.externalHost(hc.externalCtx, rt, callee, args, argc, outValue)
  hostCallUnhandled

proc hostFast2TrampolineLoader(ctx: pointer, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Adapter from a legacy context-free fast entry (carried in `ctx`)
  ## to the ctx-carrying `HostFastProc2` signature.
  if ctx == nil:
    return 0
  cast[HostFastProc](ctx)(rt, args, argc, outValue)

proc sessionResolve2Call(ctx: pointer, rt: Runtime, callee: Value,
    argc: int32, outCtx: ptr pointer): HostFastProc2 {.cdecl.} =
  ## Ctx-carrying fast-entry resolver for a runtime session: unwraps
  ## the session context to the caller's external context (mirroring
  ## `sessionHostCall`), preferring the ctx-carrying resolver and
  ## falling back to the legacy resolver via the trampoline.
  if outCtx != nil:
    outCtx[] = nil
  if ctx == nil:
    return nil
  let hc = cast[SessionHostCtx](ctx)
  if hc.externalResolve2 != nil:
    let r = hc.externalResolve2(hc.externalCtx, rt, callee, argc, outCtx)
    return r
  if hc.externalResolve != nil:
    let oldFn = hc.externalResolve(hc.externalCtx, rt, callee, argc)
    if oldFn != nil:
      if outCtx != nil:
        outCtx[] = cast[pointer](oldFn)
      return cast[HostFastProc2](cast[pointer](hostFast2TrampolineLoader))
  nil

proc sessionIntrinsicCall(ctx: pointer, rt: Runtime, callee: Value,
    argc: int32): HostIntrinsic {.cdecl.} =
  ## Intrinsic classifier for a runtime session: unwraps the session
  ## context to the caller's external context, mirroring
  ## `sessionExtCall`, so host intrinsic classifiers observe the same
  ## external context as host/extension hooks.
  if ctx == nil:
    return hiNone
  let hc = cast[SessionHostCtx](ctx)
  if hc.externalIntrinsic != nil:
    return hc.externalIntrinsic(hc.externalCtx, rt, callee, argc)
  hiNone

proc sessionExtCall(ctx: pointer, rt: Runtime, execCtx: pointer,
    instr: ptr Instr, outValue: ptr Value): cint {.cdecl.} =
  ## Combined extension hook for a runtime session: unwraps the
  ## session context to the caller's external context, mirroring
  ## `sessionHostCall`, so language extension hooks observe the same
  ## external context as host hooks.
  if ctx == nil:
    return 0
  let hc = cast[SessionHostCtx](ctx)
  if hc.externalExt != nil:
    return hc.externalExt(hc.externalCtx, rt, execCtx, instr, outValue)
  0

proc keyFor(session: RuntimeSession, oldId: int): KeyId =
  while session.keyMap.len <= oldId:
    let hostIndex = session.keyMap.len
    let name =
      if hostIndex >= 1 and
          hostIndex - 1 < session.script.ctx.module.keys.len:
        session.script.ctx.module.keys[hostIndex - 1]
      else:
        ""
    session.keyMap.add(internKeyZ(session.rt, name.cstring))
  session.keyMap[oldId]

proc ensureSessionRuntimeModule(session: RuntimeSession, moduleId: uint32,
    globalCount: int): bool =
  let current = session.runtimeModules.getOrDefault(moduleId, -1)
  if current < 0 or globalCount > current:
    let want = max(globalCount, current)
    if not createModule(session.rt, uint64(moduleId), want):
      return false
    session.runtimeModules[moduleId] = want
  true

proc loadFunction(session: RuntimeSession, fn: CompiledFunction): pointer =
  if fn.id in session.loadedFns:
    return session.loadedFns[fn.id]
  var instrs = newSeq[Instr](fn.instrs.len)
  for i, ins in fn.instrs:
    var copy = ins
    if copy.key != KeyId(0):
      let oldId = int(uint32(copy.key))
      if oldId > 0:
        copy.key = session.keyFor(oldId)
    instrs[i] = copy

  var constVals = newSeq[uint64](fn.constants.len)
  var rootCount = 0
  for i, c in fn.constants:
    let v = materializeConst(session.rt, c)
    constVals[i] = bitsOf(v)
    discard pushRoot(session.rt, v)
    inc rootCount

  let instrPtr =
    if instrs.len > 0: cast[pointer](addr instrs[0]) else: nil
  let constPtr =
    if constVals.len > 0: cast[pointer](addr constVals[0]) else: nil
  # Declared function name for `.name` reads; parser gensyms
  # (double-underscore temps) stay anonymous.
  let nameKey = if fn.name.len > 2 and fn.name[0] == '_' and
      fn.name[1] == '_':
    0'u64
  elif fn.name.len > 0:
    uint64(uint32(internKeyZ(session.rt, fn.name.cstring)))
  else:
    0'u64
  let unlinked = createUnlinkedLoc(instrPtr, int64(instrs.len),
    int64(fn.paramCount), int64(fn.frameSize), nameKey, fn.isAsync,
    fn.locs, fn.sourcePath)
  var cb: pointer = nil
  if unlinked != nil:
    if not session.ensureSessionRuntimeModule(fn.moduleId, 0):
      destroyUnlinked(unlinked)
    else:
      cb = createCodeBlockInModule(session.rt, uint64(fn.moduleId),
        uint64(fn.id), unlinked, constPtr, int64(constVals.len))
      if cb == nil:
        destroyUnlinked(unlinked)
  for i in 0 ..< rootCount:
    discard popRoot(session.rt)
  if cb != nil:
    session.unlinkeds.add(unlinked)
    session.codeBlocks.add(cb)
    session.loadedFns[fn.id] = cb
  cb

proc loadPendingFunctions(session: RuntimeSession): bool =
  for fn in session.script.ctx.module.functions:
    if fn.id notin session.loadedFns:
      if session.loadFunction(fn) == nil:
        return false
  true

proc loadCompiledModule(session: RuntimeSession, module: Module,
    unit: CompiledModuleUnit): SessionModule =
  if not session.ensureSessionRuntimeModule(unit.moduleId, unit.globalCount):
    raise newException(ValueError, "vancode session: failed to create module")
  let initCb =
    if unit.initId != 0'u32: session.loadedFns.getOrDefault(unit.initId, nil)
    else: nil
  result = SessionModule(
    moduleId: unit.moduleId,
    initId: unit.initId,
    initCb: initCb,
    globalCount: unit.globalCount)
  session.modules[unit.moduleId] = result
  discard module

proc newRuntimeSession*(script: Script, ext: ExtensionProc = nil,
    host: HostCallProc = nil, resolve: HostResolveProc = nil,
    intrinsic: pointer = nil, stringAddConcat: bool = false,
    resolve2: HostResolveProc2 = nil,
    externalHookCtx: pointer = nil,
    asyncMint: AsyncMintProc = nil,
    asyncSettle: AsyncSettleProc = nil,
    asyncSuspended: SuspendedProc = nil,
    gcKind: GcKind = gcMarkSweep,
    arenaThresholdBytes: int = 0): RuntimeSession =
  ## Create a persistent runtime session for `script`. Modules may be
  ## compiled and loaded later with `compileAndLoadModule`; execution can
  ## reenter the session from a host proc. `gcKind = gcArena` selects
  ## deferred reclamation until the arena threshold projection crosses
  ## (0 = default finite cutoff), then flips one-way to mark-sweep.
  result = RuntimeSession(
    script: script,
    ext: sessionExtCall,
    resolve: resolve,
    externalHookCtx: externalHookCtx,
    codeBlocks: @[],
    unlinkeds: @[],
    keyMap: @[KeyId(0)],
    loadedFns: initTable[uint32, pointer](),
    modules: initTable[uint32, SessionModule](),
    runtimeModules: initTable[uint32, int](),
    result: emptyValue(),
    status: runError)
  result.rt = newRuntime()
  if result.rt == nil:
    return nil
  if gcKind != gcMarkSweep and
      not setGcMode(result.rt, gcKind, arenaThresholdBytes):
    destroyRuntime(result.rt)
    result.rt = nil
    return nil
  result.state = createRunState(result.rt)
  if result.state == nil:
    closeRuntimeSession(result)
    return nil
  if intrinsic != nil:
    setHostIntrinsic(result.state, cast[pointer](sessionIntrinsicCall))
  if resolve != nil or resolve2 != nil:
    setHostResolve2(result.state, cast[pointer](sessionResolve2Call))
  if stringAddConcat:
    setStringAddConcat(result.state, true)
  if asyncMint != nil:
    discard setAsyncHooks(result.state, externalHookCtx, asyncMint,
      asyncSettle, asyncSuspended)
  result.hookCtx = SessionHostCtx(script: script, externalHost: host,
    externalExt: ext, externalResolve: resolve,
    externalResolve2: resolve2,
    externalIntrinsic: (if intrinsic != nil:
      cast[HostIntrinsicProc](intrinsic) else: nil),
    externalCtx: externalHookCtx)
  result.hookHost = sessionHostCall

## Destroy a session's run state, code blocks, and unlinked code (per-call; also clears its runtime modules' init state).
proc closeRuntimeSession*(session: RuntimeSession) =
  if session == nil:
    return
  if session.state != nil:
    destroyRunState(session.state)
    session.state = nil
  if session.rt != nil:
    for cb in session.codeBlocks:
      destroyCodeBlock(session.rt, cb)
    session.codeBlocks.setLen(0)
    for u in session.unlinkeds:
      destroyUnlinked(u)
    session.unlinkeds.setLen(0)
    destroyRuntime(session.rt)
    session.rt = nil
  session.loadedFns.clear()
  session.modules.clear()
  session.runtimeModules.clear()
  session.keyMap.setLen(0)
  session.hookCtx = nil
  session.hookHost = nil
  session.script = nil

proc compileAndLoadModule*(session: RuntimeSession, module: Module,
    program: Ast): SessionModule =
  ## Compile `module` (and any statically imported modules) into the
  ## session's script and load the new functions into its live runtime.
  if session == nil or session.script == nil or module == nil:
    raise newException(ValueError, "vancode session: invalid module compile")
  discard compileModule(session.script, module, program)
  if not session.loadPendingFunctions():
    raise newException(ValueError,
      "vancode session: failed to load compiled functions")
  for m in session.script.moduleList:
    if m.compiled and m.id notin session.modules:
      discard session.loadCompiledModule(m, m.compiledUnit)
  if module.id notin session.modules:
    raise newException(ValueError, "vancode session: module was not loaded")
  session.modules[module.id]

proc executeModule*(session: RuntimeSession,
    loaded: SessionModule): tuple[result: Value, status: int32] =
  ## Execute one loaded module init function. Safe to call reentrantly from
  ## a host proc while another module init is running.
  if session == nil or session.rt == nil or session.state == nil or
      loaded.initCb == nil:
    return (emptyValue(), runError)
  discard setModuleInitState(session.rt, uint64(loaded.moduleId), 1)
  var outBits: uint64 = 0
  let status = executeRaw(session.state, loaded.initCb,
    cast[pointer](session.hookCtx), cast[pointer](session.ext),
    cast[pointer](session.hookHost), cast[pointer](session.resolve),
    addr outBits)
  let value = fromBits(outBits)
  session.status = status
  session.result = value
  if status == runReturn or status == runDone:
    discard setModuleInitState(session.rt, uint64(loaded.moduleId), 2)
  else:
    discard setModuleInitState(session.rt, uint64(loaded.moduleId), 3)
  (value, status)

proc executeFunction*(session: RuntimeSession, fn: Value,
    args: openArray[Value], thisValue: Value = emptyValue(),
    maxSteps: int64 = 0): tuple[result: Value, status: int32] =
  ## Invoke a function value out-of-VM on the session runtime with
  ## the session's hooks (event loops, embedded drivers). Safe to
  ## call between module executions, not reentrantly mid-run (use
  ## `callFunction` from host hooks for that).
  if session == nil or session.rt == nil or session.state == nil:
    return (emptyValue(), runError)
  executeFunction(session.state, fn, args, thisValue, maxSteps,
    cast[pointer](session.hookCtx), session.ext, session.hookHost,
    session.resolve)

proc executeFunctionPtr*(session: RuntimeSession, fn: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    thisValue: Value = emptyValue(), maxSteps: int64 = 0):
    tuple[result: Value, status: int32] =
  ## Pointer+argc variant of `executeFunction` (no intermediate
  ## seq allocation on either side of the FFI boundary).
  if session == nil or session.rt == nil or session.state == nil:
    return (emptyValue(), runError)
  executeFunctionPtr(session.state, fn, args, argc, thisValue, maxSteps,
    cast[pointer](session.hookCtx), session.ext, session.hookHost,
    session.resolve)

proc executeFunctionSuspended*(session: RuntimeSession, fn: Value,
    args: openArray[Value], thisValue: Value = emptyValue(),
    maxSteps: int64 = 0): tuple[result: Value, status: int32,
    handle: uint64] =
  ## `executeFunction` plus the parked-tree handle for async
  ## functions whose first segment suspended (`runSuspended`).
  if session == nil or session.rt == nil or session.state == nil:
    return (emptyValue(), runError, 0'u64)
  executeFunctionSuspended(session.state, fn, args, thisValue, maxSteps,
    cast[pointer](session.hookCtx), session.ext, session.hookHost,
    session.resolve)

proc resumeSuspended*(session: RuntimeSession, handle: uint64,
    mode: int32, v: Value, maxSteps: int64 = 0):
    tuple[result: Value, status: int32, handle: uint64] =
  ## Drive one segment of a parked async root on this session.
  ## `mode` 0 delivers `v`, 1 unwinds it as the rejection.
  if session == nil or session.rt == nil or session.state == nil:
    return (emptyValue(), runError, 0'u64)
  resumeSuspended(session.state, handle, mode, v, maxSteps,
    cast[pointer](session.hookCtx), session.ext, session.hookHost,
    session.resolve)

proc destroySuspended*(session: RuntimeSession, handle: uint64) =
  ## Release a parked async root without settling it.
  if handle != 0:
    destroySuspended(handle)

proc scriptHostCall(ctx: pointer, rt: Runtime, callee: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## C-ABI trampoline dispatching host calls to Script Nim closures by
  ## host proc id encoded as an int32 callee value.
  if ctx == nil or outValue == nil:
    return 0
  let script = cast[Script](ctx)
  if not isInt32(callee):
    return 0
  let hostId = int(asInt32(callee))
  if hostId < 0 or hostId >= script.hostProcs.len:
    return 0
  let def = script.hostProcs[hostId]
  if def.impl == nil:
    return 0
  def.impl(cast[pointer](rt), args, argc, outValue)

## Load a `CompiledScript` into a fresh runtime/run state and return the loaded module (init not yet run).
proc runCompiledScript*(module: CompiledScript,
    ext: ExtensionProc = nil, host: HostCallProc = nil,
    resolve: HostResolveProc = nil,
    intrinsic: pointer = nil,
    stringAddConcat: bool = false,
    script: Script = nil,
    resolve2: HostResolveProc2 = nil,
    gcKind: GcKind = gcMarkSweep,
    arenaThresholdBytes: int = 0): LoadedModule =
  result = LoadedModule(
    rt: newRuntime(),
    state: nil,
    codeBlocks: @[],
    unlinkeds: @[],
    top: nil,
    result: emptyValue(),
    status: runError,
    script: script)
  if result.rt == nil:
    return nil
  if gcKind != gcMarkSweep and
      not setGcMode(result.rt, gcKind, arenaThresholdBytes):
    closeLoadedModule(result)
    return nil
  result.state = createRunState(result.rt)
  if result.state == nil:
    closeLoadedModule(result)
    return nil
  if intrinsic != nil:
    setHostIntrinsic(result.state, intrinsic)
  if resolve2 != nil:
    setHostResolve2(result.state, cast[pointer](resolve2))
  if stringAddConcat:
    setStringAddConcat(result.state, true)
  let usingScriptHost = script != nil and host != nil and
    host == scriptHostCall
  let hookCtxPtr = if usingScriptHost: cast[pointer](script) else: nil

  var keyMap = newSeq[KeyId](module.keys.len + 1)
  for i, name in module.keys:
    keyMap[i + 1] = internKeyZ(result.rt, name.cstring)

  var unitByModule = initTable[uint32, CompiledModuleUnit]()
  for unit in module.modules:
    unitByModule[unit.moduleId] = unit
    if not createModule(result.rt, uint64(unit.moduleId), unit.globalCount):
      closeLoadedModule(result)
      return nil

  var cbById = initTable[uint32, pointer]()
  for fn in module.functions:
    var instrs = newSeq[Instr](fn.instrs.len)
    for i, ins in fn.instrs:
      var copy = ins
      if copy.key != KeyId(0):
        let oldId = int(uint32(copy.key))
        if oldId > 0 and oldId < keyMap.len:
          copy.key = keyMap[oldId]
      instrs[i] = copy

    var constVals = newSeq[uint64](fn.constants.len)
    var rootCount = 0
    for i, c in fn.constants:
      let v = materializeConst(result.rt, c)
      constVals[i] = bitsOf(v)
      discard pushRoot(result.rt, v)
      inc rootCount

    let instrPtr =
      if instrs.len > 0: cast[pointer](addr instrs[0]) else: nil
    let constPtr =
      if constVals.len > 0: cast[pointer](addr constVals[0]) else: nil
    let nameKey = if fn.name.len > 2 and fn.name[0] == '_' and
        fn.name[1] == '_':
      0'u64
    elif fn.name.len > 0:
      uint64(uint32(internKeyZ(result.rt, fn.name.cstring)))
    else:
      0'u64
    let unlinked = createUnlinkedLoc(instrPtr, int64(instrs.len),
      int64(fn.paramCount), int64(fn.frameSize), nameKey, false,
      fn.locs, fn.sourcePath)
    var cb: pointer = nil
    if unlinked != nil:
      let moduleId = fn.moduleId
      if not createModule(result.rt, uint64(moduleId), 0):
        # Module already exists; createModule returns true for existing.
        discard
      cb = createCodeBlockInModule(result.rt, uint64(moduleId),
        uint64(fn.id), unlinked, constPtr, int64(constVals.len))
    for i in 0 ..< rootCount:
      discard popRoot(result.rt)
    if unlinked == nil or cb == nil:
      if unlinked != nil:
        destroyUnlinked(unlinked)
      closeLoadedModule(result)
      return nil
    result.unlinkeds.add(unlinked)
    result.codeBlocks.add(cb)
    cbById[fn.id] = cb
    if fn.id == module.topId:
      result.top = cb

  # Initialize host variables in their owning module namespaces.
  for hv in module.hostVars:
    let v = materializeConst(result.rt, hv.value)
    discard pushRoot(result.rt, v)
    let ok = moduleSetGlobal(result.rt, uint64(hv.moduleId),
      int(hv.slot), v)
    discard popRoot(result.rt)
    if not ok:
      closeLoadedModule(result)
      return nil

  if module.modules.len == 0:
    if result.top == nil:
      closeLoadedModule(result)
      return nil
    var outBits: uint64 = 0
    result.status = executeRaw(result.state, result.top, hookCtxPtr,
      cast[pointer](ext), cast[pointer](host), cast[pointer](resolve),
      addr outBits)
    result.result = fromBits(outBits)
    return result

  # Execute module init functions once in dependency order. The entry
  # module's init function supplies the script result/status.
  var ranEntry = false
  for unit in module.modules:
    if unit.initId == 0'u32:
      continue
    let cb = cbById.getOrDefault(unit.initId, nil)
    if cb == nil:
      closeLoadedModule(result)
      return nil
    discard setModuleInitState(result.rt, uint64(unit.moduleId), 1)
    var outBits: uint64 = 0
    let status = executeRaw(result.state, cb, hookCtxPtr,
      cast[pointer](ext), cast[pointer](host), cast[pointer](resolve),
      addr outBits)
    if status == runReturn or status == runDone:
      discard setModuleInitState(result.rt, uint64(unit.moduleId), 2)
    else:
      discard setModuleInitState(result.rt, uint64(unit.moduleId), 3)
      result.status = status
      result.result = fromBits(outBits)
      return result
    if unit.moduleId == module.entryModuleId:
      ranEntry = true
      result.status = status
      result.result = fromBits(outBits)
  if not ranEntry:
    closeLoadedModule(result)
    return nil
  return result

## Load a compiled `Script` (see `runCompiledScript`); nil when the script has not been compiled.
proc runScript*(script: Script, ext: ExtensionProc = nil,
    host: HostCallProc = nil, resolve: HostResolveProc = nil,
    intrinsic: pointer = nil,
    stringAddConcat: bool = false,
    gcKind: GcKind = gcMarkSweep,
    arenaThresholdBytes: int = 0): LoadedModule =
  if script == nil or not script.hasCompiled:
    return nil
  var hostHook = host
  if hostHook == nil and script.hostProcs.len > 0:
    hostHook = scriptHostCall
  result = runCompiledScript(script.compiled, ext, hostHook, resolve,
    intrinsic, stringAddConcat, script,
    gcKind = gcKind, arenaThresholdBytes = arenaThresholdBytes)

## Load a single bare-frontend `CompiledModule` as a one-module script.
proc runCompiledModule*(module: CompiledModule,
    ext: ExtensionProc = nil, host: HostCallProc = nil,
    resolve: HostResolveProc = nil,
    intrinsic: pointer = nil,
    stringAddConcat: bool = false,
    gcKind: GcKind = gcMarkSweep,
    arenaThresholdBytes: int = 0): LoadedModule =
  var cs = CompiledScript(
    functions: module.functions,
    entryModuleId: 0'u32,
    topId: module.topId,
    topFrameSize: module.topFrameSize,
    keys: module.keys,
    modules: @[CompiledModuleUnit(
      moduleId: 0'u32,
      name: "<module>",
      globalCount: max(module.globalCount, globalSlotCount),
      initId: module.topId,
      initFrameSize: module.topFrameSize)])
  result = runCompiledScript(cs, ext, host, resolve, intrinsic,
    stringAddConcat, gcKind = gcKind,
    arenaThresholdBytes = arenaThresholdBytes)

proc interpret*(script: Script, gcKind: GcKind = gcMarkSweep,
    arenaThresholdBytes: int = 0): Value =
  ## Friendly one-shot run (legacy `interpret` shape): execute the
  ## script's compiled program in a fresh runtime and return the
  ## completion value. Raises CatchableError on load failure, on
  ## an uncaught throw (message from the thrown string value when
  ## available), or on a non-completion run status. `gcKind` selects
  ## the lifetime policy for the one-shot runtime.
  if script == nil:
    raise newException(CatchableError, "interpret: nil script")
  let loaded = runScript(script, gcKind = gcKind,
    arenaThresholdBytes = arenaThresholdBytes)
  if loaded == nil:
    raise newException(CatchableError, "interpret: failed to load script")
  let status = loaded.status
  let res = loaded.result
  var uncaughtMsg = ""
  if status == runUncaughtThrow and isCell(res) and
      kindOfCell(res) == cellString:
    uncaughtMsg = stringVal(res)
  closeLoadedModule(loaded)
  if status == runUncaughtThrow:
    raise newException(CatchableError,
      if uncaughtMsg.len > 0: uncaughtMsg
      else: "interpret: uncaught throw")
  if not isRunOk(status):
    raise newException(CatchableError,
      "interpret: runtime error (status " & $status & ")")
  res
