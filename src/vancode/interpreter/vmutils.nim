# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Shared VM state/types for both backends: the `Vm` base type
## (extended by `StackVm` / `RegisterVm` in the backend modules),
## the unified `CachedOps` record (register-only lanes are left
## empty by the stack decoder), preferences, coroutine and
## profiling types, and stack-size constants. Backend modules
## (`stack/vm.nim`, `register/vm.nim`) import and re-export this
## module; decoders and interpret loops stay per-backend.

import std/[tables, hashes, json, options, math]
import pkg/voodoo/extensibles
import ./chunk, ./value
import ./jit/trace_cache
when defined(features.vancode.writeStackOps):
  import pkg/kapsis/interactive/prompts

const
  jitDeoptBase* = 1_000_000
    ## Fragment snapshot-exit return codes are `-jitDeoptBase - pc`:
    ## the native fragment materialized live slots at `pc` and the VM
    ## resumes interpreting there. Loop-exit pcs return >= 0 and entry
    ## guard failures return -2, so deopt codes never collide.

type
  VMPreferences* = object
    ## Preferences for configuring the VM's behavior. These can be set when creating a new VM instance
    enableHotCodeDetection*: bool
    hotProcThreshold*: int = 10
    hotChunkThreshold*: int = 100
    hotLoopThreshold*: int = 56
    captureStackTraces*: bool = false
      ## Opt-in stack traces: when true, error routing (explicit
      ## `opcThrow` and converted engine defects) snapshots the call
      ## stack into `Vm.lastTrace`, and uncaught errors carry a
      ## formatted trace suffix. Zero cost when false.

  VmControlError* = object of CatchableError
    ## Control-flow exceptions: never converted to handler values, even
    ## with an active `try` region (re-raised by the dispatch guard).
    ## Languages mark their own control flow (early exit, coroutines)
    ## by inheriting this; JIT-internal retries (`RetryBoxed`,
    ## `RetryGuarded`) already do.

  TryHandler* = tuple
    ## One active `try` region: catch-entry op, value-stack depth,
    ## call-stack depth, frame base, and the chunk+script to restore.
    catchOp: int
    stackLen: int
    callDepth: int
    stackBottom: int
    chunk: Chunk
    script: Script

  VmTraceFrame* = tuple
    ## One snapshotted call-stack frame: proc name, source file+position.
    procName: string
    file: string
    ln: int
    col: int

  CallFrame* = tuple
    ## Represents a call frame for function/procedure calls. In the
    ## register backend `stackBottom` is the caller frame's register base
    ## and `dstReg` is the call's result register in that frame (-1 when
    ## the frame writes no result register: imports, callbacks).
    currentChunk: Chunk
    cachedOps: CachedOps
    pcIdx: int
    stackBottom: int
    script: Script
    dstReg: int

  CoroutineState* = enum
    csCreated
    csSuspended
    csRunning
    csCompleted
    csErrored

  Coroutine* {.acyclic.} = ref object
    state*: CoroutineState
    callee*: Proc
    script*: Script
    savedStack*: seq[Value]
    savedCallStack*: seq[CallFrame]
    savedPcIdx*: int
    savedChunk*: Chunk
    savedCachedOps*: CachedOps
    savedStackBottom*: int
    result*: Value

  CoroFrame* = object
    ## One suspended coroutine activation. Holds the interpreter state to
    ## restore when the suspended coroutine is resumed, plus the coroutine
    ## that resumed it (`resumer`), so a coroutine resumed from inside
    ## another coroutine hands control back to the right place.
    ## `resumer` is nil when the resumer is the toplevel activation.
    resumer*: Coroutine
    stack*: seq[Value]
    callStack*: seq[CallFrame]
    pcIdx*: int
    chunk*: Chunk
    co*: CachedOps
    stackBottom*: int
    script*: Script
    dstReg*: int
      ## Resume-site result register in the resumer frame (-1 = none).

  CoroutineResultKind* = enum
    crYielded
    crCompleted
    crErrored

  CoroutineResult* = object
    case kind*: CoroutineResultKind
    of crYielded: yieldedValue*: Value
    of crCompleted: resultValue*: Value
    of crErrored: errorMsg*: string

  ArgKind* = enum
    akNone, akInt, akFloat, akString

  CallSite* = object
    ## Resolved opcCallD target, cached per (chunk, pc). Chunk bytecode is
    ## immutable and module mappings are fixed once compilation finishes,
    ## so a successful resolution never goes stale within a run. Only
    ## populated on success — resolution failures raise before caching.

    resolved*: bool
    target*: Script
    targetProc*: Proc
    calleeOps*: CachedOps
      ## CachedOps for `targetProc.chunk` (native procs only), so repeated
      ## calls skip the `getCachedOps` hash lookup per activation.

  LoopKindProfile* = object
    ## Phase-1 kind profiling for speculative compilation: observed
    ## slot kinds at one loop header (`JumpBack` target), sampled over
    ## interpreted laps. Profiling never changes execution; guarded
    ## entry compilation (Phase 2) consumes `slots` once `stableLaps`
    ## passes the threshold.
    slots*: seq[int32]
      ## Last observed local kind ids (`tyInt`/`tyBool`/`tyFloat`/`tyAny`).
    stableLaps*: int
      ## Consecutive laps matching `slots`.
    totalLaps*: int

  ProcArgProfile* = object
    ## Observed argument kinds for one proc over the warmup window
    ## (frozen after `2 * hotProcThreshold` calls — exactly what method
    ## entry guards, Phase 3, need). Keyed by raw pointer with the same
    ## (procId, name, paramCount) validation as `procParamKinds`, since
    ## ids are not unique across modules or VM generations.
    procId*: int
    name*: string
    paramCount*: int
    kinds*: seq[int32]
    stable*: int

  CachedOps* = ref object
    opcodes*: seq[Opcode]
    arg1*: seq[int64]
    arg2*: seq[int64]
    arg3*: seq[int64]
      ## Register backend only: third operand lane (call argc/file id,
      ## indirect-call argBase companions). Stack chunks never populate it.
    flags*: seq[int16]
    byteOffsets*: seq[int]
    jumpTargets*: seq[int]
    strKeys*: seq[seq[uint16]]
    callSites*: seq[CallSite]
    frameSize*: int
      ## Register backend only: frame high-water mark (max touched
      ## register + 1) computed by the decoder.
    fragTops*: seq[int]
      ## Register backend only: loop-top pcs with a recorded
      ## fragment for this chunk. Empty in the common case, so the
      ## per-step fragment probe is a length check, not a hash.

  Vm* {.acyclic.} = ref object of RootObj
    ## The main VM object that holds the execution state and caches
    lvl*: int
    opCache*: Table[Hash, CachedOps]
    hotCounts*: Table[string, int]
    hotProcCounts*: Table[string, int]
    # Phase-1 kind profiling (speculative JIT): observed slot kinds at
    # loop headers and per-proc arg kinds over the warmup window.
    # Consumed by guarded entry compilation (Phase 2/3); profiling
    # itself never changes execution.
    loopKindProfiles*: Table[(Hash, int), LoopKindProfile]
    procArgProfiles*: Table[pointer, ProcArgProfile]

    preferences*: VMPreferences
    importedModules*: Table[string, Script]
    activeCoroutine*: Coroutine
    coroFrames*: seq[CoroFrame]
      ## Stack of suspended activations, innermost last. Every `resume` of a
      ## coroutine pushes a frame, every yield/completion pops one. This is
      ## what makes coroutines nestable.
    globals*: Table[string, Value]
    jit*: JitHooks
    pendingCallback*: Value
    traceCache*: TraceCache
    lastTrace*: seq[VmTraceFrame]
      ## Most recent routed-error call-stack snapshot (only when
      ## `captureStackTraces` is on; cleared at each `interpret` entry).
    onDefectValue*: proc (name, msg: string): Value {.closure.}
      ## Optional language hook: synthesize the handler value for a
      ## converted engine defect (`name` is a suggested error kind like
      ## "Error", `msg` the Nim message). Nil (default) yields the
      ## message as a plain string.
    onRoutedError*: proc (v: Value) {.closure.}
      ## Optional language hook: invoked with the handler value each
      ## time an error routes to a `try` handler (after the `lastTrace`
      ## snapshot, which the hook may read off the Vm). Languages use
      ## it to attach surface (e.g. an Error `stack` property). Must be
      ## total: raising inside the dispatch guard corrupts routing.

const
  VMInitialPreallocatedStackSize* {.intdefine.} = 64
    ## initial size of the VM's evaluation stack. this is just an optimization to avoid
    ## frequent resizing during execution of small chunks. it can grow dynamically if needed.
  VMPreallocatedStackSize* {.intdefine.} = 16
    ## number of stack slots to preallocate when growing the stack. this is just an optimization to avoid
    ## frequent resizing during execution of small chunks. it can grow dynamically if needed.

# ---------------------------------------------------------------------------
# Shared helpers (identical in both backends; decoder/interp-dependent
# ones take the backend proc as a parameter — see With variants).

const
  maxProfileSlots* = 32
    ## Slots sampled per loop header (frame slice cap).
  maxProfileEntries* = 1024
    ## Table cap: pathological programs cannot grow profiles unboundedly.
  profileStableThreshold* = 8
    ## Consecutive matching laps/calls before a profile counts as stable.

macro conditionalPlaceholder*(id: static string, blockScope: static bool = true) =
  if ExtendableProcBodies.contains(id):
    result =
      if blockScope:
        nnkBlockStmt.newTree(
          ident("VoodooInjectedSnippet_" & id),
          ExtendableProcBodies[id]
        )
      else: ExtendableProcBodies[id]
  else:
    result = newStmtList()

var globalHotChunkCounts {.global.}: Table[string, int]

proc getHotProcCount*(vm: Vm, procName: string): int =
  vm.hotProcCounts.getOrDefault(procName)

proc getHotChunkCount*(vm: Vm, chunk: Chunk): int =
  vm.hotCounts.getOrDefault($chunk)

proc read*[T](code: ptr UncheckedArray[uint8], offset: int): T =
  result = cast[ptr T](code[offset].unsafeAddr)[]

proc push*(stack: var Stack, val: Value) =
  let i = stack.len
  stack.setLen(i + 1)
  stack[i] = val
  
  # additional debug output for stack operations
  when defined(features.vancode.writeStackOps):
    display(span("push", fgCyan), span($stack))

proc pop*(stack: var Stack): Value =
  # additional debug output for stack operations
  when defined(features.vancode.writeStackOps):
    display(span("pop", fgCyan), span($stack[^1]))

  result = stack[^1]
  stack.setLen(stack.len - 1)

proc peek*(stack: Stack): Value =
  result = stack[^1]

template inc*[T](p: ptr UncheckedArray[T], offset = 1) =
  p = cast[ptr UncheckedArray[T]](cast[int](p) + offset)

template dec*[T](p: ptr UncheckedArray[T], offset = 1) =
  p = cast[ptr UncheckedArray[T]](cast[int](p) - offset)

# Bit helpers
template packFlags*(a1, a2: ArgKind): int16 =
  (ord(a1) or (ord(a2) shl 2)).int16

template arg1Kind*(f: int16): ArgKind = ArgKind((f and 0b11).int)

template arg2Kind*(f: int16): ArgKind = ArgKind(((f shr 2) and 0b11).int)

# Hot code detection
proc markHot*(vm: Vm, currentChunk: Chunk) =
  if vm.preferences.enableHotCodeDetection and currentChunk != nil:
    vm.hotCounts.mgetOrPut($currentChunk, 0).inc

proc recordLoopKinds*(vm: Vm, key: (Hash, int), stack: seq[Value],
    base, count: int) =
  ## Sample frame-slot kinds at a loop back-edge (Phase-1 profiling).
  ## Interpreter-only, JIT-gated, zero effect on execution.
  if not vm.preferences.enableHotCodeDetection:
    return
  if vm.loopKindProfiles.len >= maxProfileEntries and
      not vm.loopKindProfiles.hasKey(key):
    return
  if base < 0 or count <= 0 or base + min(count, maxProfileSlots) > stack.len:
    return
  let n = min(count, maxProfileSlots)
  var prof = vm.loopKindProfiles.getOrDefault(key)
  # Compare without allocating: stable laps (the common case after
  # warmup) must not burn a seq alloc per back-edge.
  var same = prof.slots.len == n
  if same:
    for i in 0 ..< n:
      let v = stack[base + i]
      let k =
        if v == nil: tyAny.int32
        else:
          case v.typeId
          of tyInt: tyInt.int32
          of tyBool: tyBool.int32
          of tyFloat: tyFloat.int32
          else: tyAny.int32
      if k != prof.slots[i]:
        same = false
        break
  if same:
    prof.stableLaps.inc
  else:
    var kinds = newSeq[int32](n)
    for i in 0 ..< n:
      let v = stack[base + i]
      kinds[i] =
        if v == nil: tyAny.int32
        else:
          case v.typeId
          of tyInt: tyInt.int32
          of tyBool: tyBool.int32
          of tyFloat: tyFloat.int32
          else: tyAny.int32
    prof.slots = kinds
    prof.stableLaps = 1
  prof.totalLaps.inc
  when defined(features.vancode.jitLog):
    if prof.stableLaps == profileStableThreshold:
      stderr.writeLine("[jit] kinds stable loop=", key[1],
        " kinds=", prof.slots)
  vm.loopKindProfiles[key] = prof

proc recordProcArgKinds*(vm: Vm, p: Proc, stack: seq[Value]) =
  ## Sample argument typeIds for one proc (Phase-1 profiling). Bounded:
  ## only during the warmup window, frozen once the method compiler
  ## takes over — exactly the sample Phase-3 entry guards need.
  if not vm.preferences.enableHotCodeDetection:
    return
  if p == nil or p.kind != pkNative or p.paramCount <= 0:
    return
  if p.jitCallCount >= vm.preferences.hotProcThreshold * 2:
    return
  if stack.len < p.paramCount:
    return
  let key = cast[pointer](p)
  if vm.procArgProfiles.len >= maxProfileEntries and
      not vm.procArgProfiles.hasKey(key):
    return
  var kinds = newSeq[int32](p.paramCount)
  for i in 0 ..< p.paramCount:
    let v = stack[stack.len - p.paramCount + i]
    kinds[i] =
      if v == nil: tyAny.int32
      else:
        case v.typeId
        of tyInt: tyInt.int32
        of tyBool: tyBool.int32
        of tyFloat: tyFloat.int32
        else: tyAny.int32
  let e = vm.procArgProfiles.getOrDefault(key)
  if e.paramCount == p.paramCount and e.procId == p.procId and
      e.name == p.name:
    var upd = e
    if upd.kinds == kinds:
      upd.stable.inc
    else:
      upd.kinds = kinds
      upd.stable = 1
    when defined(features.vancode.jitLog):
      if upd.stable == profileStableThreshold:
        stderr.writeLine("[jit] kinds stable proc=", p.name,
          " kinds=", kinds)
    vm.procArgProfiles[key] = upd
  else:
    vm.procArgProfiles[key] = ProcArgProfile(procId: p.procId,
      name: p.name, paramCount: p.paramCount, kinds: kinds, stable: 1)

proc markHotProc*(vm: Vm, theProc: Proc) =
  # Only native procs can JIT-compile (threshold + queue below); foreign
  # calls (e.g. `len` in a hot loop, millions of hits) skip the accounting
  # table entirely instead of burning a string hash per call.
  if vm.preferences.enableHotCodeDetection and theProc != nil and
      theProc.kind == pkNative:
    theProc.jitCallCount.inc
    vm.hotProcCounts.mgetOrPut(theProc.name, 0).inc
    if theProc.jitCallCount == vm.preferences.hotProcThreshold:
      if vm.jit.queueCompile != nil:
        vm.jit.queueCompile(cast[pointer](theProc))
      elif vm.jit.getForeign != nil:
        let jitFn = vm.jit.getForeign(cast[pointer](theProc))
        if jitFn != nil:
          theProc.jitForeign = jitFn

  ## Process-wide main-chunk run counts, keyed by chunk file path. Per-VM
  ## `hotCounts` cannot observe watch-mode recompiles: each save builds a
  ## fresh Chunk (new id) on a fresh VM, so a per-VM counter never passes 1.
  ## The file path is stable across saves of the same entry.

proc hotChunkKey*(c: Chunk): string =
  if c == nil: return ""
  if c.file.len > 0: return c.file
  $c

proc markHotChunkGlobal*(c: Chunk) =
  ## Record one interpreted run of the main chunk `c` in the process table.
  if c == nil: return
  globalHotChunkCounts.mgetOrPut(hotChunkKey(c), 0).inc

proc getGlobalHotChunkCount*(c: Chunk): int =
  ## How many times the entry behind `c` has run in this process.
  if c == nil: return 0
  globalHotChunkCounts.getOrDefault(hotChunkKey(c))

proc resetGlobalHotChunkCounts*() =
  ## Clear the process-wide run counts (test isolation).
  globalHotChunkCounts.clear()

#
# Cache layer uses new parse
#
proc getStableProcArgKinds*(vm: Vm, p: Proc): seq[int32] =
  ## Phase-1 observed argument kinds for `p`, but only once the sample is
  ## stable (>= `profileStableThreshold` consecutive identical calls) and
  ## the (procId, name, paramCount) triple still matches — the same
  ## validation as `procParamKinds`, since ids are not unique across
  ## modules or VM generations. Empty = no trustworthy sample.
  if vm == nil or p == nil: return @[]
  let e = vm.procArgProfiles.getOrDefault(cast[pointer](p))
  if e.kinds.len == p.paramCount and e.procId == p.procId and
      e.name == p.name and e.stable >= profileStableThreshold:
    result = e.kinds
  else:
    result = @[]

proc procGuardKinds*(vm: Vm, p: Proc): seq[int32] =
  ## Entry-guard kinds for a method-compiled proc (Phase 3, used by the
  ## D2c provenance proof): declared numeric kinds as-is, plus `tyInt`
  ## for a declared-`any` parameter whose Phase-1 sample is a stable
  ## int. Everything else stays `tyAny` (unguarded: the callee sees the
  ## open convention). Guards are enforced before any native code runs
  ## (bridge slot check / closure Value check), so a guarded param is
  ## always raw at native entry — the fact provenance relies on.
  result = newSeq[int32](max(p.paramCount, 0))
  if p == nil: return
  let declared = getProcParamKinds(p)
  for i in 0 ..< p.paramCount:
    result[i] = if i < declared.len: declared[i] else: tyAny.int32
  let obs = getStableProcArgKinds(vm, p)
  for i in 0 ..< min(obs.len, p.paramCount):
    if obs[i] == tyInt.int32 and result[i] == tyAny.int32:
      result[i] = tyInt.int32

proc getCachedOpsWith*(vm: Vm, currentChunk: Chunk,
    decoder: proc (c: Chunk): CachedOps {.nimcall.}): CachedOps =
  # let key = cast[pointer](currentChunk)
  let hashed = hash(currentChunk)
  if vm.opCache.contains(hashed):
    when defined(features.vancode.writeStackOps):
      display(span("cached_ops:", fgGreen), span("chunk=" & $currentChunk))
    return vm.opCache[hashed] # already cached
  result = decoder(currentChunk)
  vm.opCache[hashed] = result

#
# Decoders
#
template getArg1Int*(co: CachedOps, i: int): int =
  co.arg1[i].int

template getArg1Float*(co: CachedOps, i: int): float64 =
  cast[float64](co.arg1[i])

template getArg1Str*(co: CachedOps, i: int, currentChunk: Chunk): string =
  let id = co.arg1[i].uint16
  if id < uint16(currentChunk.strings.len):
    currentChunk.strings[id]
  else:
    raise newException(IndexDefect, "String index " & $id & " out of bounds for chunk " & $currentChunk)

template pushConst*(co: CachedOps, i: int, currentChunk: Chunk, stack: var Stack) =
  let k = co.flags[i].arg1Kind
  case k
  of akInt:
    stack.push(initValue(co.getArg1Int(i)))
  of akFloat:
    stack.push(initValue(co.getArg1Float(i)))
  of akString:
    stack.push(initValue(co.getArg1Str(i, currentChunk)))
  else: discard
  
  # additional debug output for stack operations
  when defined(features.vancode.writeStackOps):
    echo "PushConst: opcode=", oc, " value=", stack[^1]

proc prewarmScriptOpsRecWith*(vm: Vm, s: Script,
    seen: var Table[Hash, bool],
    decoder: proc (c: Chunk): CachedOps {.nimcall.}) =
  # Recursively prewarm cached ops for all chunks
  # in the script and its imports.
  if s.isNil: return
  let h = hash(s)
  if seen.hasKey(h): return # already prewarmed this script (handles cycles in imports)
  seen[h] = true

  if not s.mainChunk.isNil:
    vm.importedModules[s.mainChunk.file] = s
    discard getCachedOpsWith(vm, s.mainChunk, decoder)

  for p in s.procs:
    if p.kind == pkNative and not p.chunk.isNil:
      discard getCachedOpsWith(vm, p.chunk, decoder)

  for modPath, modScript in s.scripts:
    vm.importedModules[modPath] = modScript
    prewarmScriptOpsRecWith(vm, modScript, seen, decoder)

proc prewarmScriptOpsWith*(vm: Vm, s: Script,
    decoder: proc (c: Chunk): CachedOps {.nimcall.}) =
  ## Call this once after loading from persistent cache
  ## (or after compile) to prewarm the VM's opcode cache
  ## with all chunks in the script and its imports
  var seen = initTable[Hash, bool]()
  prewarmScriptOpsRecWith(vm, s, seen, decoder)

proc throwDisplay*(v: Value): string =
  ## Display for uncaught thrown values (JS-style): nil -> "undefined",
  ## integral floats without decimals, error-like objects (`message`,
  ## optional `name`) as `Name: message`, anything else a generic tag.
  if v == nil:
    return "undefined"
  case v.typeId
  of tyNil: "undefined"
  of tyBool: $v.boolVal
  of tyInt: $v.intVal
  of tyFloat:
    if v.floatVal != v.floatVal: "NaN"
    elif v.floatVal == Inf: "Infinity"
    elif v.floatVal == -Inf: "-Infinity"
    elif v.floatVal == trunc(v.floatVal) and
        abs(v.floatVal) < 9007199254740991.0: $v.floatVal.int64
    else: jsFloatString(v.floatVal)
  of tyString:
    strFlat(v)
  of tyObjectStorage:
    if v.objectVal == nil:
      "[object Object]"
    else:
      var em = ""
      var en = ""
      for i, k in v.objectVal.keys.pairs:
        if i < v.objectVal.fields.len:
          let f = v.objectVal.fields[i].toValue()
          let s =
            if f != nil and f.typeId == tyString and f.stringVal != nil:
              strFlat(f)
            else: ""
          if k == "message": em = s
          elif k == "name": en = s
      if em.len > 0 and en.len > 0: en & ": " & em
      elif em.len > 0: em
      else: "[object Object]"
  else: "[object Object]"

type
  InterpretProc* = proc (vm: Vm, script: Script, startChunk: Chunk,
    args: openArray[Value] = [], staticString: Option[string] = none(string),
    globaldata: JsonNode = newJObject(), localData: JsonNode = newJObject(),
    stepping: Coroutine = nil): Value {.nimcall.}
    ## Backend `interpret` signature as a value type, so shared
    ## helpers (stepCoroutineWith) can be handed the backend's
    ## entry proc. Defaults mirror both backend signatures.

proc stepCoroutineWith*(vm: Vm, coro: Coroutine,
    interp: InterpretProc): CoroutineResult =
  if coro.state notin {csCreated, csSuspended}:
    return CoroutineResult(kind: crErrored,
      errorMsg: "stepCoroutine: coroutine is in invalid state " & $coro.state)
  let startChunk =
    if coro.state == csSuspended: coro.savedChunk
    else: coro.callee.chunk
  var r: Value
  {.cast(gcsafe).}:
    r = interp(vm, coro.script, startChunk, stepping = coro)
  case coro.state
  of csSuspended:
    CoroutineResult(kind: crYielded, yieldedValue: r)
  of csCompleted:
    CoroutineResult(kind: crCompleted, resultValue: r)
  of csErrored:
    CoroutineResult(kind: crErrored)
  else:
    CoroutineResult(kind: crErrored,
      errorMsg: "stepCoroutine: unexpected final state " & $coro.state)
