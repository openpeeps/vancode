# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) iLiquid, 2019-2020
#     https://github.com/liquidev/
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## A stack-based Virtual Machine that executes bytecode produced by the
## VanCode code generator. The VM features a cached opcode decoder, hot code
## detection with optional JIT compilation, trace-based JIT for hot
## loops, coroutine support (create/resume/yield), an FFI bridge for foreign
## functions, tail-call optimization, and a module import system. It is designed
## to be embeddable in any Nim application for building DSL features on top of
## the VanCode framework.

import std/[strutils, tables, critbits, algorithm,
          json, options, hashes, sysatomics, math, unicode]
when not defined(wasm):
  import std/dynlib

import pkg/voodoo/extensibles
import ./chunk, ./value
import ./jit/trace_types, ./jit/trace_cache, ./jit/jit_values

when defined(hayaVmWriteStackOps):
  import pkg/kapsis/interactive/prompts

macro conditionalPlaceholder(id: static string, blockScope: static bool = true) =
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

type
  VMPreferences* = object
    ## Preferences for configuring the VM's behavior. These can be set when creating a new VM instance
    enableHotCodeDetection*: bool
    hotProcThreshold*: int = 10
    hotChunkThreshold*: int = 100
    hotLoopThreshold*: int = 500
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
    ## Represents a call frame for function/procedure calls.
    currentChunk: Chunk
    cachedOps: CachedOps
    pcIdx: int
    stackBottom: int
    script: Script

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

  CoroutineResultKind* = enum
    crYielded
    crCompleted
    crErrored

  CoroutineResult* = object
    case kind*: CoroutineResultKind
    of crYielded: yieldedValue*: Value
    of crCompleted: resultValue*: Value
    of crErrored: errorMsg*: string

  ArgKind = enum
    akNone, akInt, akFloat, akString

  CallSite = object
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
    flags*: seq[int16]
    byteOffsets*: seq[int]
    jumpTargets*: seq[int]
    strKeys*: seq[seq[uint16]]
    callSites*: seq[CallSite]

  Vm* {.acyclic.} = ref object
    ## The main VM object that holds the execution state and caches
    lvl: int
    opCache: Table[Hash, CachedOps]
    hotCounts*: Table[string, int]
    hotProcCounts*: Table[string, int]
    # Phase-1 kind profiling (speculative JIT): observed slot kinds at
    # loop headers and per-proc arg kinds over the warmup window.
    # Consumed by guarded entry compilation (Phase 2/3); profiling
    # itself never changes execution.
    loopKindProfiles*: Table[(Hash, int), LoopKindProfile]
    procArgProfiles*: Table[pointer, ProcArgProfile]

    preferences: VMPreferences
    importedModules*: Table[string, Script]
    activeCoroutine*: Coroutine
    coroFrames: seq[CoroFrame]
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

# Host-injected helper procs (registered via voodoo `extendProc
# "interpreter/vm.nim"`). Types above are visible to them; they must be
# self-contained module-level procs (no access to interpret() locals).
injectHandles()

const
  VMInitialPreallocatedStackSize* {.intdefine.} = 64
    ## initial size of the VM's evaluation stack. this is just an optimization to avoid
    ## frequent resizing during execution of small chunks. it can grow dynamically if needed.
  VMPreallocatedStackSize* {.intdefine.} = 16
    ## number of stack slots to preallocate when growing the stack. this is just an optimization to avoid
    ## frequent resizing during execution of small chunks. it can grow dynamically if needed.

proc newVm*(): Vm =
  result = Vm(traceCache: newTraceCache())

proc getHotProcCount*(vm: Vm, procName: string): int =
  vm.hotProcCounts.getOrDefault(procName)

proc getHotChunkCount*(vm: Vm, chunk: Chunk): int =
  vm.hotCounts.getOrDefault($chunk)

proc newVirtualMachine*(prefs: VMPreferences): Vm =
  ## Create a new VM instance with optional preferences. If preferences are not
  ## provided, defaults will be used.
  result = VM(preferences: prefs, traceCache: newTraceCache())

when defined(vancodeP0Profile):
  ## P0 value-range profiler (JSC-lite spec phase). Gated, zero effect
  ## when off. Aggregates per-PC intermediate value ranges, safe-int
  ## violations, -0/non-finite counts, and per-loop-header live sets +
  ## body effect verdicts. Dumped via exit proc to /tmp/p0profile.txt
  ## and /tmp/p0loops.txt. Temporary: removed before any P1 emitter.
  import std/exitprocs
  const P0SafeMax* = 9007199254740991.0
    ## 2^53-1: float64 represents integers exactly only within +-this.
  type P0Entry* = object
    total*: int
    intCount*: int
    floatCount*: int
    otherCount*: int
    intMin*: int64
    intMax*: int64
    hasInt*: bool
    floatMin*: float64
    floatMax*: float64
    hasFloat*: bool
    safeViol*: int
    negZero*: int
    nonFinite*: int
  type P0Loop* = object
    hits*: int
    maxDepth*: int
    sigs*: seq[string]
    sigExtra*: int
    bodyVerdict*: string
    bodyDone*: bool
  var p0Table* {.global.}: Table[string, P0Entry]
  var p0Loops* {.global.}: Table[string, P0Loop]
  proc p0SafeF(x: float64): bool =
    if x != x: return false
    if x == Inf or x == -Inf: return false
    if abs(x) > P0SafeMax: return false
    if trunc(x) != x: return false
    true
  proc p0KindChar(v: Value): char =
    if v == nil: return 'N'
    case v.typeId
    of tyInt: 'I'
    of tyFloat: 'F'
    of tyBool: 'B'
    else: 'O'
  proc p0RecordF(key: string, x: float64) =
    try:
      var e = p0Table.getOrDefault(key)
      inc e.total
      inc e.floatCount
      if not e.hasFloat: e.floatMin = x; e.floatMax = x; e.hasFloat = true
      else:
        if x < e.floatMin: e.floatMin = x
        if x > e.floatMax: e.floatMax = x
      if x == 0.0 and (1.0 / x) == -Inf: inc e.negZero
      if x != x or x == Inf or x == -Inf: inc e.nonFinite
      elif not p0SafeF(x): inc e.safeViol
      p0Table[key] = e
    except CatchableError: discard
  proc p0RecordI(key: string, v: int64) =
    try:
      var e = p0Table.getOrDefault(key)
      inc e.total
      inc e.intCount
      if not e.hasInt: e.intMin = v; e.intMax = v; e.hasInt = true
      else:
        if v < e.intMin: e.intMin = v
        if v > e.intMax: e.intMax = v
      if abs(v.float) > P0SafeMax: inc e.safeViol
      p0Table[key] = e
    except CatchableError: discard
  proc p0RecordO(key: string) =
    try:
      var e = p0Table.getOrDefault(key)
      inc e.total
      inc e.otherCount
      p0Table[key] = e
    except CatchableError: discard
  proc p0ScanBody(co: CachedOps, tgt, jumpPc: int): string =
    ## One-off body inventory for a loop [tgt..jumpPc]: opcode histogram
    ## plus call targets and an effect verdict. Runs once per loop (on a
    ## late hit, so call sites are resolved). Never raises.
    try:
      var hist = initTable[string, int]()
      var calls: seq[string] = @[]
      var effects: seq[string] = @[]
      for pc in tgt .. jumpPc:
        if pc < 0 or pc >= co.opcodes.len: continue
        let oname = $co.opcodes[pc]
        hist.mgetOrPut(oname, 0).inc
        case co.opcodes[pc]
        of opcSetF, opcSetI, opcSetJ, opcPopG, opcConstrObj, opcConstrArray,
            opcThrow, opcImportModule, opcCreateCoro, opcCoroResume,
            opcCoroYield:
          if oname notin effects: effects.add(oname)
        of opcCallD:
          var cn = "unresolved"
          if pc < co.callSites.len and co.callSites[pc].resolved and
              co.callSites[pc].targetProc != nil:
            cn = co.callSites[pc].targetProc.name
          if cn notin calls: calls.add("D:" & cn)
        of opcCallI:
          if "I:indirect" notin calls: calls.add("I:indirect")
        else: discard
      var hs: seq[string] = @[]
      for k in hist.keys: hs.add(k & "=" & $hist[k])
      sort(hs)
      result = "ops[" & hs.join(",") & "] calls[" & calls.join(",") & "]"
      if effects.len > 0:
        result &= " EFFECTS[" & effects.join(",") & "]"
      else:
        result &= " EFFECTFREE-otherwise"
    except CatchableError:
      result = "scan-failed"
  proc p0RecordLoop(cid: int, tgt, jumpPc, depth: int, sig: string,
      co: CachedOps): string =
    ## Returns a body verdict string only on the scan hit (100th), else "".
    ## Never raises; all failures yield "".
    try:
      let key = "c" & $cid & "@" & $tgt & "<-" & $jumpPc
      var e = p0Loops.getOrDefault(key)
      inc e.hits
      if depth > e.maxDepth: e.maxDepth = depth
      if e.sigs.len < 8:
        if sig notin e.sigs: e.sigs.add(sig)
      else:
        if sig notin e.sigs: inc e.sigExtra
      result = ""
      if not e.bodyDone and e.hits >= 100:
        result = p0ScanBody(co, tgt, jumpPc)
        e.bodyVerdict = result
        e.bodyDone = true
      p0Loops[key] = e
    except CatchableError:
      result = ""
  proc p0Dump() =
    try:
      if p0Table.len > 0:
        var keys: seq[string] = @[]
        for k in p0Table.keys: keys.add(k)
        sort(keys)
        var f = open("/tmp/p0profile.txt", fmWrite)
        for k in keys:
          let e = p0Table[k]
          f.writeLine(k & " total=" & $e.total &
            " int=" & $e.intCount &
            (if e.hasInt: " [" & $e.intMin & ".." & $e.intMax & "]" else: "") &
            " float=" & $e.floatCount &
            (if e.hasFloat: " [" & $e.floatMin & ".." & $e.floatMax & "]"
              else: "") &
            " other=" & $e.otherCount &
            " safeViol=" & $e.safeViol & " negZero=" & $e.negZero &
            " nonFinite=" & $e.nonFinite)
        f.close()
      if p0Loops.len > 0:
        var lkeys: seq[string] = @[]
        for k in p0Loops.keys: lkeys.add(k)
        sort(lkeys)
        var g = open("/tmp/p0loops.txt", fmWrite)
        for k in lkeys:
          let e = p0Loops[k]
          g.writeLine(k &
            " hits=" & $e.hits & " maxDepth=" & $e.maxDepth &
            " sigs=" & $e.sigs & " extra=" & $e.sigExtra &
            " body=" & e.bodyVerdict)
        g.close()
      stderr.writeLine("[p0] dumped " & $p0Table.len & " value sites, " &
        $p0Loops.len & " loops")
    except CatchableError: discard
  addExitProc(p0Dump)

proc `{}`[T](x: seq[T], i: int): ptr UncheckedArray[T] =
  result = cast[ptr UncheckedArray[T]](x[i].unsafeAddr)

proc `{}`[T](x: seq[T], i: BackwardsIndex): ptr UncheckedArray[T] =
  result = x{x.len - i.int}

proc read[T](code: ptr UncheckedArray[uint8], offset: int): T =
  result = cast[ptr T](code[offset].unsafeAddr)[]

proc push(stack: var Stack, val: Value) =
  let i = stack.len
  stack.setLen(i + 1)
  stack[i] = val
  
  # additional debug output for stack operations
  when defined(hayaVmWriteStackOps):
    display(span("push", fgCyan), span($stack))

proc pop(stack: var Stack): Value =
  # additional debug output for stack operations
  when defined(hayaVmWriteStackOps):
    display(span("pop", fgCyan), span($stack[^1]))

  result = stack[^1]
  stack.setLen(stack.len - 1)

proc peek(stack: Stack): Value =
  result = stack[^1]

template inc[T](p: ptr UncheckedArray[T], offset = 1) =
  p = cast[ptr UncheckedArray[T]](cast[int](p) + offset)

template dec[T](p: ptr UncheckedArray[T], offset = 1) =
  p = cast[ptr UncheckedArray[T]](cast[int](p) - offset)

# Bit helpers
template packFlags(a1, a2: ArgKind): int16 =
  (ord(a1) or (ord(a2) shl 2)).int16

template arg1Kind(f: int16): ArgKind = ArgKind((f and 0b11).int)
template arg2Kind(f: int16): ArgKind = ArgKind(((f shr 2) and 0b11).int)

#
# Forward declarations
#
proc parseChunk(currentChunk: Chunk): CachedOps

# proc ffiTypeFor(typeId: TypeId): ptr Type =
#   # FFI helpers
#   case typeId
#   of tyBool, tyInt: addr type_sint64
#   of tyFloat: addr type_double
#   of tyString: addr type_pointer
#   of tyPointer: addr type_pointer
#   else: addr type_void

# Hot code detection
proc markHot(vm: Vm, currentChunk: Chunk) =
  if vm.preferences.enableHotCodeDetection and currentChunk != nil:
    vm.hotCounts.mgetOrPut($currentChunk, 0).inc
const
  maxProfileSlots* = 32
    ## Slots sampled per loop header (frame slice cap).
  maxProfileEntries* = 1024
    ## Table cap: pathological programs cannot grow profiles unboundedly.
  profileStableThreshold* = 8
    ## Consecutive matching laps/calls before a profile counts as stable.

proc recordLoopKinds(vm: Vm, key: (Hash, int), stack: seq[Value],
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
  when defined(vancodeJitLog):
    if prof.stableLaps == profileStableThreshold:
      stderr.writeLine("[jit] kinds stable loop=", key[1],
        " kinds=", prof.slots)
  vm.loopKindProfiles[key] = prof

proc recordProcArgKinds(vm: Vm, p: Proc, stack: seq[Value]) =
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
    when defined(vancodeJitLog):
      if upd.stable == profileStableThreshold:
        stderr.writeLine("[jit] kinds stable proc=", p.name,
          " kinds=", kinds)
    vm.procArgProfiles[key] = upd
  else:
    vm.procArgProfiles[key] = ProcArgProfile(procId: p.procId,
      name: p.name, paramCount: p.paramCount, kinds: kinds, stable: 1)

proc markHotProc(vm: Vm, theProc: Proc) =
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

var globalHotChunkCounts {.global.}: Table[string, int]
  ## Process-wide main-chunk run counts, keyed by chunk file path. Per-VM
  ## `hotCounts` cannot observe watch-mode recompiles: each save builds a
  ## fresh Chunk (new id) on a fresh VM, so a per-VM counter never passes 1.
  ## The file path is stable across saves of the same entry.

proc hotChunkKey(c: Chunk): string =
  if c == nil: return ""
  if c.file.len > 0: return c.file
  $c

proc markHotChunkGlobal(c: Chunk) =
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

proc parseChunk(currentChunk: Chunk): CachedOps =
  # Parsing raw bytecode into operations
  var pc = currentChunk.code{0}
  let base = cast[int](pc)
  let codeLen = currentChunk.code.len

  proc readArg[T](pc: var ptr UncheckedArray[uint8]): T =
    # reads an argument of type T and advances the pointer
    result = pc.read[:T](0); inc(pc, sizeof(T))

  proc seekArg[T](pc: var ptr UncheckedArray[uint8]): T =
    # reads an argument of type T without advancing the pointer
    result = pc.read[:T](0)

  var
    opcodes: seq[Opcode]
    arg1: seq[int64]
    arg2: seq[int64]
    flags: seq[int16]
    byteOffsets: seq[int]
    jumpTargets: seq[int]
    strKeys: seq[seq[uint16]]

  template addOp(oc: Opcode, a1: int64 = 0'i64, a2: int64 = 0'i64,
              k1: ArgKind = akNone, k2: ArgKind = akNone) =
    opcodes.add(oc)
    arg1.add(a1)
    arg2.add(a2)
    flags.add(packFlags(k1, k2))
    byteOffsets.add(opByteOffset)
    jumpTargets.add(-1)
    strKeys.add(@[])

  while cast[int](pc) - base < codeLen:
    let opByteOffset = cast[int](pc) - base
    let oc = Opcode(pc[0])
    inc(pc)
    extendableCase "vmParseChunkCase":
      case oc
      of opcPushNil:
        let id = readArg[uint16](pc) # object id
        addOp(oc, id.int64, 0, akInt)
      of opcPushI:
        let v = readArg[int](pc)
        addOp(oc, v.int64, 0, akInt)
      of opcPushF:
        let v = readArg[float64](pc)
        addOp(oc, cast[int64](v), 0, akFloat)
      of opcPushS:
        let sid = readArg[uint16](pc)
        addOp(oc, sid.int64, 0, akString)
      of opcPushPointer:
        discard readArg[pointer](pc)
        addOp(oc)
      of opcPushJNil:
        discard readArg[uint16](pc) # json storage type id
        addOp(oc)
      of opcPushTrue, opcPushFalse, opcConcatStr:
        addOp(oc)
      of opcPushG, opcPopG:
        let sid = readArg[uint16](pc)
        addOp(oc, sid.int64, 0, akString)
      of opcPushL, opcPopL, opcIncL, opcDecL:
        let idx = readArg[uint8](pc).int
        addOp(oc, idx.int64, 0, akInt)
      of opcJumpFwd, opcJumpFwdT, opcJumpFwdF, opcJumpBack:
        let dist = readArg[uint16](pc).int
        addOp(oc, dist.int64, 0, akInt)
      of opcTryBegin:
        let dist = readArg[uint16](pc).int
        addOp(oc, dist.int64, 0, akInt)
      of opcTryEnd, opcThrow:
        addOp(oc)
      of opcCallD:
        let filePathIdx = readArg[uint16](pc)
        let pid = readArg[uint16](pc).int
        addOp(oc, filePathIdx.int64, pid.int64, akString, akInt)
      of opcPushProc:
        let filePathIdx = readArg[uint16](pc)
        let pid = readArg[uint16](pc).int
        addOp(oc, filePathIdx.int64, pid.int64, akString, akInt)
      of opcCallI:
        let argc = readArg[uint8](pc).int
        addOp(oc, argc.int64, 0, akInt)
      of opcConstrArray:
        let cnt = readArg[uint16](pc).int
        addOp(oc, cnt.int64, 0, akInt)
      of opcConstrObj:
        let cnt = readArg[uint16](pc).int
        addOp(oc, cnt.int64, 0, akInt)
        var keys: seq[uint16]
        for i in 0..<cnt:
          keys.add(readArg[uint16](pc))
        strKeys[^1] = keys
      of opcDiscard:
        let n = readArg[uint8](pc).int
        addOp(oc, n.int64, 0, akInt)
      of opcGetF, opcSetF:
        let f = readArg[uint8](pc).int
        addOp(oc, f.int64, 0, akInt)
      # of opcFFIGetProc:
      #   let sid = readArg[uint16](pc)
      #   let argc = readArg[uint8](pc).int
      #   addOp(oc, sid.int64, argc.int64, akString, akInt)
      of opcImportModule:
        let sid = readArg[uint16](pc)
        addOp(oc, sid.int64, 0, akString)
      of opcCreateCoro:
        let pid = readArg[uint16](pc)
        addOp(oc, pid.int64, 0, akInt)
      else:
        addOp(oc)

  # Precompute jump targets
  var byteToOp = newSeq[int](codeLen)
  for i in 0..<codeLen:
    byteToOp[i] = -1
  
  for i, b in byteOffsets:
    if b >= 0 and b < codeLen:
      byteToOp[b] = i

  for i, oc in opcodes:
    case oc
    of opcJumpFwd, opcJumpFwdT, opcJumpFwdF:
      let dist = arg1[i].int
      let operandStart = byteOffsets[i] + 1
      let targetByte = operandStart + (dist - 1)
      if targetByte >= 0 and targetByte < codeLen:
        let j = byteToOp[targetByte]
        if j != -1: jumpTargets[i] = j
    of opcJumpBack:
      let dist = arg1[i].int
      let targetByte = byteOffsets[i] - dist
      if targetByte >= 0 and targetByte < codeLen:
        let j = byteToOp[targetByte]
        if j != -1: jumpTargets[i] = j
    else: discard # no jump target

  # sanity check — ensure all arrays are same length
  if opcodes.len != arg1.len or opcodes.len != arg2.len or opcodes.len != flags.len or opcodes.len != byteOffsets.len or opcodes.len != jumpTargets.len or opcodes.len != strKeys.len:
    raise newException(IndexDefect, "parseChunk: cached ops arrays out-of-sync: opcodes=" & $opcodes.len &
            " arg1=" & $arg1.len & " arg2=" & $arg2.len & " flags=" & $flags.len & " off=" & $byteOffsets.len & " jmp=" & $jumpTargets.len & " keys=" & $strKeys.len)

  result = CachedOps(
    opcodes: opcodes,
    arg1: arg1,
    arg2: arg2,
    flags: flags,
    byteOffsets: byteOffsets,
    jumpTargets: jumpTargets,
    strKeys: strKeys,
    callSites: newSeq[CallSite](opcodes.len)
  )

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

proc getCachedOps*(vm: Vm, currentChunk: Chunk): CachedOps =
  # let key = cast[pointer](currentChunk)
  let hashed = hash(currentChunk)
  if vm.opCache.contains(hashed):
    when defined(hayaVmWriteStackOps):
      display(span("cached_ops:", fgGreen), span("chunk=" & $currentChunk))
    return vm.opCache[hashed] # already cached
  result = parseChunk(currentChunk)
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

template pushConst(co: CachedOps, i: int, currentChunk: Chunk, stack: var Stack) =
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
  when defined(hayaVmWriteStackOps):
    echo "PushConst: opcode=", oc, " value=", stack[^1]

proc prewarmScriptOpsRec(vm: Vm, s: Script, seen: var Table[Hash, bool]) =
  # Recursively prewarm cached ops for all chunks
  # in the script and its imports.
  if s.isNil: return
  let h = hash(s)
  if seen.hasKey(h): return # already prewarmed this script (handles cycles in imports)
  seen[h] = true

  if not s.mainChunk.isNil:
    vm.importedModules[s.mainChunk.file] = s
    discard vm.getCachedOps(s.mainChunk)

  for p in s.procs:
    if p.kind == pkNative and not p.chunk.isNil:
      discard vm.getCachedOps(p.chunk)

  for modPath, modScript in s.scripts:
    vm.importedModules[modPath] = modScript
    vm.prewarmScriptOpsRec(modScript, seen)

proc prewarmScriptOps*(vm: Vm, s: Script) =
  ## Call this once after loading from persistent cache
  ## (or after compile) to prewarm the VM's opcode cache
  ## with all chunks in the script and its imports
  var seen = initTable[Hash, bool]()
  vm.prewarmScriptOpsRec(s, seen)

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
    else: $v.floatVal
  of tyString:
    if v.stringVal == nil: "" else: v.stringVal[]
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
              f.stringVal[]
            else: ""
          if k == "message": em = s
          elif k == "name": en = s
      if em.len > 0 and en.len > 0: en & ": " & em
      elif em.len > 0: em
      else: "[object Object]"
  else: "[object Object]"

proc formatVmTrace*(frames: seq[VmTraceFrame]): string =
  ## "  at name (file:ln:col)" lines for a captured trace (position
  ## omitted when the chunk carries no line info). Shared by the
  ## uncaught-error suffix and language `Error.stack` surfaces.
  var s = ""
  for f in frames:
    if f.file.len == 0 and f.ln == 0:
      s.add("\n  at " & f.procName)
    elif f.ln == 0:
      s.add("\n  at " & f.procName & " (" & f.file & ")")
    else:
      s.add("\n  at " & f.procName & " (" & f.file & ":" &
        $f.ln & ":" & $f.col & ")")
  s

proc dynArrayPos(idx: Value): tuple[ok: bool, n: int64] =
  ## Normalize a subscript to an array position: ints directly,
  ## integral floats that fit, and canonical numeric strings
  ## (`a["0"]`). Anything else is not a position.
  if idx == nil:
    return (false, 0)
  case idx.typeId
  of tyInt:
    result = (true, idx.intVal)
  of tyFloat:
    if idx.floatVal == trunc(idx.floatVal) and
        abs(idx.floatVal) < 9223372036854775807.0:
      result = (true, idx.floatVal.int64)
    else:
      result = (false, 0)
  of tyString:
    result = (false, 0)
    if idx.stringVal != nil:
      let s = idx.stringVal[]
      if s.len > 0 and s.len <= 18:
        try:
          let n = parseBiggestInt(s)
          if $n == s:
            result = (true, n)
        except ValueError:
          discard
  else:
    result = (false, 0)

proc dynObjectKey(idx: Value): tuple[ok: bool, key: string] =
  ## Normalize a subscript to an object key: ints stringify, integral
  ## floats stringify as ints, strings pass through.
  if idx == nil:
    return (false, "")
  case idx.typeId
  of tyInt:
    result = (true, $idx.intVal)
  of tyFloat:
    if idx.floatVal == trunc(idx.floatVal) and
        abs(idx.floatVal) < 9223372036854775807.0:
      result = (true, $idx.floatVal.int64)
    else:
      result = (false, "")
  of tyString:
    if idx.stringVal == nil: result = (false, "")
    else: result = (true, idx.stringVal[])
  else:
    result = (false, "")

proc dynGetProp(recv, key: Value): Value =
  ## Dynamic nil-safe property read (`opcGetDyn`): nil base or miss
  ## yields nil, never raises. Arrays take int/integral-float/
  ## canonical-numeric-string positions (out of range -> nil);
  ## objects take int/stringified keys; strings index by rune;
  ## parsed JSON reads either shape. `length` synthesizes the rune or
  ## element count on arrays, strings, and JSON arrays (stored fields
  ## otherwise win, so expandos keep working).
  if recv == nil:
    return nil
  case recv.typeId
  of tyArrayObject:
    if recv.objectVal == nil:
      return nil
    if key != nil and key.typeId == tyString and key.stringVal != nil and
        key.stringVal[] == "length":
      return initValue(recv.objectVal.fields.len.int64)
    let (ok, n) = dynArrayPos(key)
    if ok and n >= 0 and n < recv.objectVal.fields.len.int64:
      return recv.objectVal.fields[n.int].toValue()
    return nil
  of tyObjectStorage:
    if recv.objectVal == nil:
      return nil
    let (ok, k) = dynObjectKey(key)
    if not ok:
      return nil
    for i, kk in recv.objectVal.keys.pairs:
      if kk == k and i < recv.objectVal.fields.len:
        return recv.objectVal.fields[i].toValue()
    return nil
  of tyString:
    if recv.stringVal == nil:
      return nil
    if key != nil and key.typeId == tyString and key.stringVal != nil and
        key.stringVal[] == "length":
      return initValue(strRuneLen(recv))
    let (ok, n) = dynArrayPos(key)
    if not ok or n < 0:
      return nil
    let meta = strMeta(recv)
    if meta.ascii:
      if n < recv.stringVal[].len.int64:
        return initValue($recv.stringVal[][n.int])
      return nil
    var pos = 0'i64
    for r in recv.stringVal[].runes():
      if pos == n:
        return initValue($r)
      inc pos
    return nil
  of tyJsonStorage:
    if recv.jsonVal == nil:
      return nil
    if recv.jsonVal.kind == JArray:
      if key != nil and key.typeId == tyString and key.stringVal != nil and
          key.stringVal[] == "length":
        return initValue(recv.jsonVal.len.int64)
      let (ok, n) = dynArrayPos(key)
      if ok and n >= 0 and n < recv.jsonVal.len:
        let jv = recv.jsonVal[n.int]
        return if jv == nil: nil else: initValue(jv)
      return nil
    elif recv.jsonVal.kind == JObject:
      let (ok, k) = dynObjectKey(key)
      if not ok:
        return nil
      for kk, vv in recv.jsonVal.pairs:
        if kk == k:
          return if vv == nil: nil else: initValue(vv)
      return nil
    else:
      return nil
  else:
    return nil

proc interpret*(vm: Vm, script: Script, startChunk: Chunk,
        args: openArray[Value] = [],
        staticString: Option[string] = none(string),
        globaldata = newJObject(),
        localData = newJObject(),
        stepping: Coroutine = nil): Value {.discardable.} =
  ## Interpret the given chunk in the context of the provided script.
  ## If `stepping` is provided, the VM runs the coroutine from its saved state
  ## until it yields or completes, then returns the yielded/completed value.
  var
    stack: Stack = newSeqOfCap[Value](VMInitialPreallocatedStackSize)
    callStack: seq[CallFrame] = newSeqOfCap[CallFrame](256)
    script = script
    currentChunk  = startChunk
    cached = vm.getCachedOps(currentChunk)
    co = cached
    opcodes = co.opcodes
    pcIdx  = 0
    stackBottom = 0
    frameChanged = false
    traceState: TraceState = tsIdle
    traceBuf: TraceBuffer = nil
    traceStartPc: int = 0
    loopHotCount: int = 0
    traceNumLocals: int = 0
    traceFlatLocals: seq[int64] = @[]
    traceCurrentProc: int = -1  # procId of current function (-1 = main/unknown)
    tryHandlers: seq[TryHandler] = @[]
      ## Active `try` regions (generic exception engine), innermost last.
  for a in args:
    stack.add(a)
  if stepping == nil:
    vm.lastTrace = @[]

  # If stepping a coroutine, override state from the coroutine
  if stepping != nil:
    case stepping.state
    of csSuspended:
      stack = stepping.savedStack
      callStack = stepping.savedCallStack
      pcIdx = stepping.savedPcIdx
      currentChunk = stepping.savedChunk
      co = stepping.savedCachedOps
      cached = co
      opcodes = co.opcodes
      stackBottom = stepping.savedStackBottom
      script = stepping.script
    of csCreated:
      let p = stepping.callee
      if stepping.savedStack.len > 0:
        stack = stepping.savedStack
        callStack = stepping.savedCallStack
        stackBottom = stepping.savedStackBottom
      else:
        stack = newSeqOfCap[Value](VMInitialPreallocatedStackSize)
        callStack = newSeqOfCap[CallFrame](256)
        stackBottom = 0
      currentChunk = p.chunk
      co = vm.getCachedOps(currentChunk)
      cached = co
      opcodes = co.opcodes
      pcIdx = 0
      script = stepping.script
    else:
      raise newException(ValueError,
        "interpret: cannot step a coroutine in state " & $stepping.state)
    stepping.state = csRunning

  # initialize globals with provided data
  # globals are stored on the VM so they persist across interpret() calls,
  # enabling stateful REPL sessions
  # if vm.globals.len == 0:
  #   vm.globals = Table[string, Value]()
  when defined(vancodeJitNim):
    if vm.jit.setGlobalsPtr != nil:
      vm.jit.setGlobalsPtr(addr vm.globals)

  template unary(expr) =
    let a {.inject.} = stack.pop()
    stack.push(initValue(expr))
    
    # additional debug output for stack operations
    when defined(hayaVmWriteStackOps):
      echo "unary op: ", expr, " a=", a

  template binary(someVal, op) =
    let b {.inject.} = stack.pop()
    let a {.inject.} = stack.pop()
    if a.typeId == tyInt and b.typeId == tyInt:
      stack.push(initValue(op(a.someVal, b.someVal)))
    elif a.typeId == tyFloat and b.typeId == tyFloat:
      stack.push(initValue(op(a.someVal, b.someVal)))
    elif a.typeId == tyInt and b.typeId == tyFloat:
      stack.push(initValue(op(a.intVal.float, b.floatVal)))
    elif a.typeId == tyFloat and b.typeId == tyInt:
      stack.push(initValue(op(a.floatVal, b.intVal.float)))
    else:
      stack.push(initValue(op(a.someVal, b.someVal)))
    
    # additional debug output for stack operations
    when defined(hayaVmWriteStackOps):
      echo "binary op: ", op, " a=", a, " b=", b

  template binaryInplNumber(someVal, op) =
    let b {.inject.} = stack.pop()
    let a {.inject.} = stack.pop()
    if a.typeId == tyInt and b.typeId == tyFloat:
      stack.push(initValue(`op`(a.intVal.float, b.floatVal)))
    elif a.typeId == tyFloat and b.typeId == tyInt:
      stack.push(initValue(`op`(a.floatVal, b.intVal.float)))
    else:
      stack.push(initValue(`op`(a.someVal, b.someVal)))
    
    # additional debug output for stack operations
    when defined(hayaVmWriteStackOps):
      echo "binary in-place op: ", op, " a=", a, " b=", b

  template storeFrame() =
    # additional debug output for stack operations
    when defined(hayaVmWriteStackOps):
      display(span("store_frame:", fgYellow),
          span("pcIdx=" & $pcIdx & " stackBottom=" & $stackBottom &
               " currentChunk=" & $currentChunk))
    callStack.add(
      (
        currentChunk: currentChunk,
        cachedOps: co,
        pcIdx: pcIdx,
        stackBottom: stackBottom,
        script: script
      )
    )
  
  template restoreFrame() =
    stack.setLen(stackBottom)
    let frame = callStack.pop()
    currentChunk = frame.currentChunk
    script = frame.script
    co = frame.cachedOps
    cached = co
    pcIdx = frame.pcIdx
    stackBottom = frame.stackBottom

  template pushCoroActivation(savedStack: seq[Value]) =
    ## Suspend the current activation so a coroutine can run in its place.
    ## `vm.activeCoroutine` at this point is the resumer, and becomes the
    ## frame's owner so a nested resume restores the right coroutine.
    vm.coroFrames.add(
      CoroFrame(
        resumer: vm.activeCoroutine,
        stack: savedStack,
        callStack: callStack,
        pcIdx: pcIdx,
        chunk: currentChunk,
        co: co,
        stackBottom: stackBottom,
        script: script
      )
    )

  template restoreCoroActivation() =
    ## Return control to the innermost suspended activation, popping its frame.
    ## When the stack is empty the coroutine was resumed from toplevel, so
    ## control goes back to the main activation and `activeCoroutine` clears.
    if vm.coroFrames.len == 0:
      vm.activeCoroutine = nil
    else:
      let frame = vm.coroFrames[^1]
      vm.coroFrames.setLen(vm.coroFrames.len - 1)
      stack = frame.stack
      callStack = frame.callStack
      pcIdx = frame.pcIdx
      currentChunk = frame.chunk
      co = frame.co
      cached = co
      opcodes = co.opcodes
      stackBottom = frame.stackBottom
      script = frame.script
      vm.activeCoroutine = frame.resumer

    # Defensive: ensure pcIdx is valid
    if pcIdx < 0 or pcIdx >= co.opcodes.len:
      pcIdx = co.opcodes.len - 1

    when defined(hayaVmWriteStackOps):
      display(span("restore_frame:", fgYellow),
              span("pcIdx=" & $pcIdx & " stackBottom=" & $stackBottom & " currentChunk=" & $currentChunk))

  template reloadChunk(newChunk: Chunk, newScript: Script) =
    # switch to a new chunk and script
    currentChunk = newChunk
    script = newScript
    cached = vm.getCachedOps(currentChunk)
    co = cached
    pcIdx = 0
    frameChanged = true
    
    # additional debug output for stack operations
    when defined(hayaVmWriteStackOps):
      echo "Reloaded currentChunk: ", currentChunk, " script=", script, " pcIdx=", pcIdx

  proc ensureLocal(idx: int) =
    let needed = stackBottom + idx
    while stack.len <= needed:
      stack.push(initValue(999)) # placeholder
    
    # additional debug output for stack operations
    when defined(hayaVmWriteStackOps):
      display(span("Ensure local:", fgCyan),
        span("idx=" & $idx & " stackLen=" & $stack.len))

  # Voodoo placeholder for injecting custom code at the start of the main loop
  conditionalPlaceholder "VanCodeVMBeforeMainLoop", false

  when defined(vancodeJitNim):
    # Main-chunk JIT: run natively instead of interpreting when the host
    # enabled it (compileMainHook + getOutput), the entry ran hot, and the
    # chunk compiles. Placed after the snippet so host state (globals,
    # output alias) is initialized; nil = interpret normally.
    # The run is counted before the gate so threshold N means native from
    # the Nth run of the same entry file.
    if stepping == nil and vm.preferences.enableHotCodeDetection:
      vm.markHot(startChunk)
      markHotChunkGlobal(startChunk)
    if stepping == nil and vm.jit.compileMainHook != nil and
        vm.preferences.enableHotCodeDetection and
        getGlobalHotChunkCount(startChunk) >= vm.preferences.hotChunkThreshold:
      let mainFn = vm.jit.compileMainHook(cast[pointer](vm),
        cast[pointer](script), cast[pointer](startChunk))
      if mainFn != nil:
        return mainFn(nil, 0)

  when defined(vancodeJitNim):
    template recordNotTakenPath(traceBuf: TraceBuffer, traceNumLocals: var int, co: CachedOps, pcIdx, tgt: int) =
      for p in pcIdx + 1 ..< tgt:
        traceBuf.pcs.add(p)
        let notTakenOc = co.opcodes[p]
        if notTakenOc in {opcPushL, opcPopL, opcIncL, opcDecL}:
          let nidx = co.getArg1Int(p)
          if nidx + 1 > traceNumLocals: traceNumLocals = nidx + 1
        if notTakenOc notin {opcPushI, opcPushTrue, opcPushFalse, opcPushNil,
                             opcPushL, opcPopL, opcIncL, opcDecL,
                             opcPushG, opcPopG,
                             opcPushF, opcNegF,
                             opcAddF, opcSubF, opcMultF, opcDivF,
                             opcEqF, opcLessF, opcGreaterF,
                             opcAddI, opcSubI, opcMultI, opcDivI, opcModI, opcNegI,
                             opcEqI, opcLessI, opcGreaterI,
                             opcInvB, opcDiscard,
                             opcGetI, opcSetI,
                             opcGetF, opcSetF,
                             opcJumpFwd, opcJumpFwdF, opcJumpFwdT,
                             opcCallD, opcReturnVal, opcReturnVoid, opcHalt,
                             opcNoop}:
          traceState = tsIdle
          break

  template captureVmTrace() =
    ## Snapshot the call stack into `vm.lastTrace` (only when
    ## `captureStackTraces` is on; error paths only, so the walk and
    ## reverse proc lookup cost nothing otherwise). Innermost frame
    ## first, capped for pathological depth.
    if vm.preferences.captureStackTraces:
      var frames: seq[VmTraceFrame] = @[]
      var nm0 = ""
      for pr in script.procs:
        if pr.kind == pkNative and pr.chunk == currentChunk:
          nm0 = pr.name
          break
      if nm0.len == 0:
        nm0 = "main"
      let pos0 = currentChunk.lineAt(co.byteOffsets[pcIdx])
      let fr0: VmTraceFrame = (nm0, pos0.file, pos0.ln, pos0.col)
      frames.add(fr0)
      for i in countdown(callStack.len - 1, 0):
        if frames.len >= 128:
          break
        let f = callStack[i]
        var nm = ""
        for pr in f.script.procs:
          if pr.kind == pkNative and pr.chunk == f.currentChunk:
            nm = pr.name
            break
        if nm.len == 0:
          nm = "main"
        let pos = f.currentChunk.lineAt(f.cachedOps.byteOffsets[f.pcIdx])
        let fr: VmTraceFrame = (nm, pos.file, pos.ln, pos.col)
        frames.add(fr)
      vm.lastTrace = frames

  template defectValue(excName, msg: string): Value =
    ## Handler value for a converted engine defect: the language hook
    ## when set, else the message as a plain string.
    if vm.onDefectValue != nil:
      vm.onDefectValue(excName, msg)
    else:
      initValue(msg)

  template unwindToHandler(v: Value): bool =
    ## Pop the top handler, unwind frames and stack to it, push `v`
    ## and jump to its catch entry. Returns false when no handler is
    ## active (callers re-raise). The trace snapshots BEFORE truncation
    ## so caught values keep the full error-site frames; trace state
    ## resets so JIT recording never spans an unwind. `onRoutedError`
    ## lets languages attach surface (e.g. an Error `stack`) to the
    ## caught value; hooks must be total (never raise).
    ## NOTE: `v` binds once — the template mentions it twice (`push`
    ## plus hook), so an expression argument (like `defectValue(...)`)
    ## must not evaluate per mention (two objects: one pushed, one
    ## attached).
    if tryHandlers.len == 0:
      false
    else:
      let h = tryHandlers.pop()
      captureVmTrace()
      while callStack.len > h.callDepth:
        discard callStack.pop()
      stack.setLen(h.stackLen)
      stackBottom = h.stackBottom
      if h.chunk != currentChunk:
        reloadChunk(h.chunk, h.script)
      else:
        script = h.script
      let routed = v
      stack.push(routed)
      if vm.onRoutedError != nil:
        vm.onRoutedError(routed)
      pcIdx = h.catchOp - 1
      traceState = tsIdle
      true

  template vmTraceSuffix(): string =
    ## "  at name (file:ln:col)" lines for the last captured trace
    ## (position omitted when the chunk carries no line info).
    formatVmTrace(vm.lastTrace)

  template interpretStep() {.dirty.} =
    # Dirty (verbatim injection): the body keeps the exact name bindings
    # it had inline (`result` inside nested closures still binds to the
    # closure, `break`/`continue`/`return` hit the loop/proc). A
    # hygienic template would rebind `result` to the enclosing proc and
    # break the JIT closure below.
    # {.computedGoto.}
    frameChanged = false
    if pcIdx < 0 or pcIdx >= co.opcodes.len: break
    let oc = co.opcodes[pcIdx]
    
    when defined(vancodeJitNim):
      if traceState == tsRecording:
        if currentChunk != cast[Chunk](traceBuf.chunk):
          traceState = tsIdle
        elif oc == opcJumpBack and
            co.jumpTargets[pcIdx] != traceStartPc and
            traceBuf.selfProcId == -1:
          # Nested loop inside a plain loop recording: the compiler only
          # accepts single-back-edge traces, so drop this window now
          # instead of recording tens of thousands of pcs that are
          # rejected at completion anyway.
          traceState = tsIdle
        else:
          traceBuf.pcs.add(pcIdx)
          if oc in {opcPushL, opcPopL, opcIncL, opcDecL}:
            let idx = co.getArg1Int(pcIdx)
            if idx + 1 > traceNumLocals:
              traceNumLocals = idx + 1
          if oc notin {opcPushI, opcPushTrue, opcPushFalse, opcPushNil,
                       opcPushL, opcPopL, opcIncL, opcDecL,
                       opcPushG, opcPopG,
                       opcPushF, opcNegF,
                       opcAddF, opcSubF, opcMultF, opcDivF,
                       opcEqF, opcLessF, opcGreaterF,
                       opcAddI, opcSubI, opcMultI, opcDivI, opcModI, opcNegI,
                       opcEqI, opcLessI, opcGreaterI,
                       opcInvB, opcDiscard,
                       opcGetI, opcSetI,
                       opcGetF, opcSetF,
                       opcJumpFwd, opcJumpFwdF, opcJumpFwdT, opcJumpBack,
                       opcCallD, opcReturnVal, opcReturnVoid, opcHalt,
                       opcNoop}:
            traceState = tsIdle
    # single debug output for opcode/stack at top of loop
    when defined(hayaVmWriteStackOps):
      display(span("OPCODE:", fgMagenta),
              span($oc), span("chunk=" & $currentChunk & " pcIdx=" & $pcIdx & " stack=" & $stack))
    
    # Main opcode dispatch
    extendableCase "vmInterpretCase":
      case oc
      #
      # Constants / simple pushes
      #
      of opcPushNil:
        stack.push(initObject(co.getArg1Int(pcIdx).uint16, nilObject))
      of opcPushI, opcPushF, opcPushS:
        co.pushConst(pcIdx, currentChunk, stack)
      of opcPushJNil:
        # an optional json parameter omitted at the call site
        stack.push(initValue(newJNull()))
      of opcPushTrue:
        stack.push(initValue(true))
      of opcPushFalse:
        stack.push(initValue(false))
      of opcPushProc:
        let procScript = co.getArg1Str(pcIdx, currentChunk)
        let pid = co.arg2[pcIdx].int
        stack.push(initValue(pid, procScript))
      #
      # Variables
      #
      of opcPushG:
        # The `opcPushG` pushes a global variable onto the stack.
        stack.push(vm.globals[co.getArg1Str(pcIdx, currentChunk)])
      of opcPopG:
        # The `opcPopG` pops the top of the stack and stores it in a global variable.
        let val = stack.pop()
        vm.globals[co.getArg1Str(pcIdx, currentChunk)] = val
      of opcPushL:
        let idx = co.getArg1Int(pcIdx)
        ensureLocal(idx)
        stack.push(stack[stackBottom + idx])
        when false:
          let debugProcName = if currentChunk != nil and currentChunk.file.len > 0: currentChunk.file else: "?"
          stderr.writeLine "  PUSHL ", idx, " → stack.len=", stack.len, " val.typeId=", stack[^1].typeId, " val.intVal=", stack[^1].intVal, " chunk=", debugProcName
      of opcPopL:
        let idx = co.getArg1Int(pcIdx)
        let val = stack.pop()
        ensureLocal(idx)
        stack[stackBottom + idx] = val
      of opcIncL:
        let idx = co.getArg1Int(pcIdx)
        ensureLocal(idx)
        let sIncL = cast[ptr UncheckedArray[Value]](addr stack[0])
        stack[stackBottom + idx] = initValue(sIncL[stackBottom + idx].intVal + 1)
      of opcDecL:
        let idx = co.getArg1Int(pcIdx)
        ensureLocal(idx)
        let sDecL = cast[ptr UncheckedArray[Value]](addr stack[0])
        stack[stackBottom + idx] = initValue(sDecL[stackBottom + idx].intVal - 1)
      #
      # Arrays / Objects
      #
      of opcConstrArray:
        let count = co.getArg1Int(pcIdx)
        var arr = initArray(count)
        if count > 0:
          let vals = stack{^count}
          for i in 0..<count:
            arr.objectVal.fields[i] = vals[i].toStorage
          # Bulk literal: exact kind from contents (int literals stay
          # `IntOnly` for the tag-free JIT lane; mixed stays truthful).
          arrKindRecompute(arr.objectVal)
          stack.setLen(stack.len - count)
        stack.push(arr)
      of opcGetI:
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in opcGetI")
        let sGetI = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nGetI = stack.len
        let idxGetI = sGetI[nGetI - 1].intVal
        stack[nGetI - 2] = sGetI[nGetI - 2].objectVal.fields[idxGetI].toValue
        stack.setLen(nGetI - 1)
      of opcSetI:
        if stack.len < 3:
          raise newException(IndexDefect, "stack underflow in opcSetI")
        let sSetI = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nSetI = stack.len
        let idxSetI = sSetI[nSetI - 2].intVal
        # Inline toStorage with raw reads: no temp retains. Value fields
        # are value-copied; only a stored ref takes exactly one retain.
        # Every lane maintains the array kind (the JIT trusts `IntOnly`).
        case sSetI[nSetI - 1].typeId
        of tyInt:
          sSetI[nSetI - 3].objectVal.fields[idxSetI] =
            ValueStorage(typeId: tyInt, intVal: sSetI[nSetI - 1].intVal)
          arrNoteStore(sSetI[nSetI - 3].objectVal, tyInt)
        of tyBool:
          sSetI[nSetI - 3].objectVal.fields[idxSetI] =
            ValueStorage(typeId: tyBool, boolVal: sSetI[nSetI - 1].boolVal)
          arrNoteStore(sSetI[nSetI - 3].objectVal, tyBool)
        of tyFloat:
          sSetI[nSetI - 3].objectVal.fields[idxSetI] =
            ValueStorage(typeId: tyFloat, floatVal: sSetI[nSetI - 1].floatVal)
          arrNoteStore(sSetI[nSetI - 3].objectVal, tyFloat)
        of tyNil:
          sSetI[nSetI - 3].objectVal.fields[idxSetI] = ValueStorage(typeId: tyNil)
          arrNoteStore(sSetI[nSetI - 3].objectVal, tyNil)
        else:
          let vvSetI = sSetI[nSetI - 1]
          sSetI[nSetI - 3].objectVal.fields[idxSetI] =
            ValueStorage(typeId: vvSetI.typeId, refVal: vvSetI)
          arrNoteStore(sSetI[nSetI - 3].objectVal, vvSetI.typeId)
        stack.setLen(nSetI - 3)
      of opcConstrObj:
        let count = co.getArg1Int(pcIdx)
        var obj = initObject(tyObjectStorage, count)
        if count > 0:
          if stack.len < count:
            raise newException(IndexDefect,
              "opcConstrObj stack underflow: need " & $count & " values, have " & $stack.len)
          let keys = co.strKeys[pcIdx]
          let vals = stack{^count}
          for i in 0 ..< count:
            if i < keys.len:
              obj.objectVal.keys.add(currentChunk.strings[keys[i]])
            obj.objectVal.fields[i] = vals[i].toStorage
          # Exact kind for literals (`{x:0,y:0}` stays `IntOnly`).
          arrKindRecompute(obj.objectVal)
          stack.setLen(stack.len - count)
        stack.push(obj)
      
      of opcGetF:
        if stack.len < 1:
          raise newException(IndexDefect, "stack underflow in opcGetF")
        let fld = co.getArg1Int(pcIdx)
        let sGetF = cast[ptr UncheckedArray[Value]](addr stack[0])
        stack[stack.len - 1] = sGetF[stack.len - 1].objectVal.fields[fld].toValue

      of opcSetF:
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in opcSetF")
        let fld = co.getArg1Int(pcIdx)
        let sSetF = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nSetF = stack.len
        case sSetF[nSetF - 1].typeId
        of tyInt:
          sSetF[nSetF - 2].objectVal.fields[fld] =
            ValueStorage(typeId: tyInt, intVal: sSetF[nSetF - 1].intVal)
          arrNoteStore(sSetF[nSetF - 2].objectVal, tyInt)
        of tyBool:
          sSetF[nSetF - 2].objectVal.fields[fld] =
            ValueStorage(typeId: tyBool, boolVal: sSetF[nSetF - 1].boolVal)
          arrNoteStore(sSetF[nSetF - 2].objectVal, tyBool)
        of tyFloat:
          sSetF[nSetF - 2].objectVal.fields[fld] =
            ValueStorage(typeId: tyFloat, floatVal: sSetF[nSetF - 1].floatVal)
          arrNoteStore(sSetF[nSetF - 2].objectVal, tyFloat)
        of tyNil:
          sSetF[nSetF - 2].objectVal.fields[fld] = ValueStorage(typeId: tyNil)
          arrNoteStore(sSetF[nSetF - 2].objectVal, tyNil)
        else:
          let vvSetF = sSetF[nSetF - 1]
          sSetF[nSetF - 2].objectVal.fields[fld] =
            ValueStorage(typeId: vvSetF.typeId, refVal: vvSetF)
          arrNoteStore(sSetF[nSetF - 2].objectVal, vvSetF.typeId)
        stack.setLen(nSetF - 2)
      
      #
      # JSON (placeholders)
      #
      of opcGetJ:
        let key = stack.pop()
        let obj = stack.pop()
        var jsonValue: JsonNode # the value to be pushed onto the stack
        case key.typeId
        of tyInt:
          jsonValue = obj.jsonVal[key.intVal.int]
        of tyString:
          jsonValue = obj.jsonVal[key.stringVal[]]
        else: discard
        stack.push(initValue(jsonValue))
      of opcSetJ:
        # JSON element/field store: pops value, key, receiver (mirrors
        # `opcGetJ`'s pop/pop/push shape, minus the push). Objects add
        # or replace string keys; arrays set in-bounds integer
        # positions. Anything else (non-JSON receiver, out-of-range,
        # invalid key) raises, like the unchecked SetI/SetF lanes.
        if stack.len < 3:
          raise newException(IndexDefect, "stack underflow in opcSetJ")
        let valS = stack.pop()
        let keyS = stack.pop()
        let recvS = stack.pop()
        if recvS == nil or recvS.typeId != tyJsonStorage or
            recvS.jsonVal == nil:
          raise newException(FieldDefect, "opcSetJ on non-JSON value")
        let jv = recvS.jsonVal
        if jv.kind == JObject:
          let (ok, k) = dynObjectKey(keyS)
          if not ok:
            raise newException(FieldDefect, "opcSetJ: invalid object key")
          jv[k] = jsonOfValue(valS)
        elif jv.kind == JArray:
          let (ok, n) = dynArrayPos(keyS)
          if not ok or n < 0 or n >= jv.len:
            raise newException(IndexDefect,
              "opcSetJ: array index out of range")
          jv.elems[n.int] = jsonOfValue(valS)
        else:
          raise newException(FieldDefect, "opcSetJ on non-container JSON")
      of opcGetDyn:
        # Dynamic nil-safe property read: pops key + receiver, pushes
        # the value or nil on miss (nil base, unknown key, out of
        # range). Stack-imbalanced callers cannot occur: codegen always
        # evaluates exactly two operands before emitting this.
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in opcGetDyn")
        let keyD = stack.pop()
        let recvD = stack.pop()
        stack.push(dynGetProp(recvD, keyD))
      #
      # Discard
      #
      of opcDiscard:
        let n = co.getArg1Int(pcIdx)
        if n > 0 and stack.len >= n:
          stack.setLen(stack.len - n)
      #
      # Arithmetic
      #
      of opcNegI:
        # Fast path: same FieldDefect behavior as pop/push on mistyped
        # values, but no pop/push calls, one length change, no slot churn.
        # Raw slot reads skip ARC retain/release pairs (atomic under
        # --threads:on); the result alloc is still required because stack
        # slots may alias locals (pushL shares the ref), so in-place
        # mutation of operands would be observable. See Ph1 notes.
        if stack.len < 1:
          raise newException(IndexDefect, "stack underflow in opcNegI")
        let sNegI = cast[ptr UncheckedArray[Value]](addr stack[0])
        stack[stack.len - 1] = initValue(-sNegI[stack.len - 1].intVal)
        when defined(vancodeP0Profile):
          p0RecordI("c" & $currentChunk.id & "@" & $pcIdx & ":" & $oc,
            stack[stack.len - 1].intVal)
      of opcAddI, opcSubI, opcMultI, opcDivI, opcModI:
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in int arithmetic")
        let sAI = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nAI = stack.len
        let bAI = sAI[nAI - 1].intVal
        let aAI = sAI[nAI - 2].intVal
        let rAI = case oc
          of opcAddI: aAI + bAI
          of opcSubI: aAI - bAI
          of opcMultI: aAI * bAI
          of opcDivI: aAI div bAI
          of opcModI: aAI mod bAI
          else: 0
        when defined(vancodeP0Profile):
          p0RecordI("c" & $currentChunk.id & "@" & $pcIdx & ":" & $oc, rAI)
        # Operands fully consumed into locals before any store, so
        # div-by-zero/overflow leave the stack untouched, as before.
        stack[nAI - 2] = initValue(rAI)
        stack.setLen(nAI - 1)
      of opcNegF:
        if stack.len < 1:
          raise newException(IndexDefect, "stack underflow in opcNegF")
        let sNegF = cast[ptr UncheckedArray[Value]](addr stack[0])
        stack[stack.len - 1] = initValue(-sNegF[stack.len - 1].floatVal)
        when defined(vancodeP0Profile):
          p0RecordF("c" & $currentChunk.id & "@" & $pcIdx & ":" & $oc,
            stack[stack.len - 1].floatVal)
      of opcAddF, opcSubF, opcMultF, opcDivF:
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in float arithmetic")
        let sAF = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nAF = stack.len
        let bAF = sAF[nAF - 1]
        let aAF = sAF[nAF - 2]
        let av = if aAF.typeId == tyInt: aAF.intVal.float else: aAF.floatVal
        let bv = if bAF.typeId == tyInt: bAF.intVal.float else: bAF.floatVal
        let rAF = case oc
          of opcAddF: av + bv
          of opcSubF: av - bv
          of opcMultF: av * bv
          of opcDivF: av / bv
          else: 0.0
        when defined(vancodeP0Profile):
          p0RecordF("c" & $currentChunk.id & "@" & $pcIdx & ":" & $oc &
            ":a" & $p0KindChar(aAF) & "b" & $p0KindChar(bAF), rAF)
        stack[nAF - 2] = initValue(rAF)
        stack.setLen(nAF - 1)
      #
      # String operations
      #
      of opcConcatStr:
        let b = stack.pop()
        let a = stack.pop()
        var result = Value(typeId: tyString)
        new(result.stringVal)
        result.stringVal[] = a.stringVal[] & b.stringVal[]
        if a != nil and b != nil and a.typeId == tyString and
            b.typeId == tyString:
          strCombineMeta(result, a, b)
        stack.push(result)
      #
      # Logic
      #
      of opcInvB:
        if stack.len < 1:
          raise newException(IndexDefect, "stack underflow in opcInvB")
        let sInvB = cast[ptr UncheckedArray[Value]](addr stack[0])
        stack[stack.len - 1] = initValue(not sInvB[stack.len - 1].boolVal)
      of opcEqB:
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in opcEqB")
        let sEqB = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nEqB = stack.len
        let rEqB = sEqB[nEqB - 2].boolVal == sEqB[nEqB - 1].boolVal
        stack[nEqB - 2] = initValue(rEqB)
        stack.setLen(nEqB - 1)
      of opcEqI:
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in opcEqI")
        let sEqI = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nEqI = stack.len
        when defined(vancodeP0Profile):
          let p0kEqI = "c" & $currentChunk.id & "@" & $pcIdx & ":" & $oc
          p0RecordI(p0kEqI & ":a", sEqI[nEqI - 2].intVal)
          p0RecordI(p0kEqI & ":b", sEqI[nEqI - 1].intVal)
        let rEqI = sEqI[nEqI - 2].intVal == sEqI[nEqI - 1].intVal
        stack[nEqI - 2] = initValue(rEqI)
        stack.setLen(nEqI - 1)
      of opcLessI:
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in opcLessI")
        let sLessI = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nLessI = stack.len
        when defined(vancodeP0Profile):
          let p0kLessI = "c" & $currentChunk.id & "@" & $pcIdx & ":" & $oc
          p0RecordI(p0kLessI & ":a", sLessI[nLessI - 2].intVal)
          p0RecordI(p0kLessI & ":b", sLessI[nLessI - 1].intVal)
        let rLessI = sLessI[nLessI - 2].intVal < sLessI[nLessI - 1].intVal
        stack[nLessI - 2] = initValue(rLessI)
        stack.setLen(nLessI - 1)
      of opcGreaterI:
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in opcGreaterI")
        let sGreaterI = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nGreaterI = stack.len
        when defined(vancodeP0Profile):
          let p0kGreaterI = "c" & $currentChunk.id & "@" & $pcIdx & ":" & $oc
          p0RecordI(p0kGreaterI & ":a", sGreaterI[nGreaterI - 2].intVal)
          p0RecordI(p0kGreaterI & ":b", sGreaterI[nGreaterI - 1].intVal)
        let rGreaterI = sGreaterI[nGreaterI - 2].intVal > sGreaterI[nGreaterI - 1].intVal
        stack[nGreaterI - 2] = initValue(rGreaterI)
        stack.setLen(nGreaterI - 1)
      of opcEqF, opcLessF, opcGreaterF:
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in float comparison")
        let sCmpF = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nCmpF = stack.len
        let bCmpF = sCmpF[nCmpF - 1]
        let aCmpF = sCmpF[nCmpF - 2]
        let
          av = if aCmpF.typeId == tyInt: aCmpF.intVal.float else: aCmpF.floatVal
          bv = if bCmpF.typeId == tyInt: bCmpF.intVal.float else: bCmpF.floatVal
        when defined(vancodeP0Profile):
          let p0kCmpF = "c" & $currentChunk.id & "@" & $pcIdx & ":" & $oc &
            ":a" & $p0KindChar(aCmpF) & "b" & $p0KindChar(bCmpF)
          p0RecordF(p0kCmpF & ":a", av)
          p0RecordF(p0kCmpF & ":b", bv)
        let rCmpF = case oc
          of opcEqF: av == bv
          of opcLessF: av < bv
          else: av > bv
        stack[nCmpF - 2] = initValue(rCmpF)
        stack.setLen(nCmpF - 1)
      of opcEqS:
        if stack.len < 2:
          raise newException(IndexDefect, "stack underflow in opcEqS")
        let sEqS = cast[ptr UncheckedArray[Value]](addr stack[0])
        let nEqS = stack.len
        let rEqS = sEqS[nEqS - 2].stringVal[] == sEqS[nEqS - 1].stringVal[]
        stack[nEqS - 2] = initValue(rEqS)
        stack.setLen(nEqS - 1)
      #
      # Modules
      #
      of opcImportModule:
        let chunkPath = co.getArg1Str(pcIdx, currentChunk)
        let other = script.scripts[chunkPath]
        storeFrame()
        
        stackBottom = stack.len
        inc(vm.lvl) # increase module import level
        
        # switch to the imported module's main chunk
        reloadChunk(other.mainChunk, other)

        when defined(hayaVmWriteStackOps):
          display(span("import:", fgGreen), span(chunkPath), span($currentChunk))
        
        continue # jump to new chunk
      #
      # Control Flow
      #
      of opcJumpFwd:
        let tgt = co.jumpTargets[pcIdx]
        if tgt >= 0: pcIdx = tgt - 1
      of opcJumpFwdT:
        # jump if true
        let val = stack.peek()
        let cond = 
          case val.typeId
          of tyBool: val.boolVal
          of tyJsonStorage:
            val.jsonVal != nil and val.jsonVal.kind == JBool and val.jsonVal.bVal
          else: false
        if cond:
          let tgt = co.jumpTargets[pcIdx]
          if tgt >= 0:
            when defined(vancodeJitNim):
              if traceState == tsRecording:
                recordNotTakenPath(traceBuf, traceNumLocals, co, pcIdx, tgt)
            pcIdx = tgt - 1
          when defined(hayaVmWriteStackOps):
            echo "JumpFwdT: tgt=", tgt, " cond=", cond
      of opcJumpFwdF:
        # jump if false
        let val = stack.peek()
        let cond = 
          case val.typeId
          of tyBool: val.boolVal
          of tyJsonStorage:
            val.jsonVal != nil and val.jsonVal.kind == JBool and val.jsonVal.bVal
          else: false
        if not cond:
          let tgt = co.jumpTargets[pcIdx]
          if tgt >= 0:
            when defined(vancodeJitNim):
              if traceState == tsRecording:
                recordNotTakenPath(traceBuf, traceNumLocals, co, pcIdx, tgt)
            pcIdx = tgt - 1
          when defined(hayaVmWriteStackOps):
            echo "JumpFwdF: tgt=", tgt, " cond=", cond
      of opcJumpBack:
        let tgt = co.jumpTargets[pcIdx]
        if tgt >= 0:
          # Phase-1 kind profiling: sample frame-slot kinds at the loop
          # back-edge (bounded slice, zero effect on execution).
          vm.recordLoopKinds((hash(currentChunk), tgt), stack,
            stackBottom, stack.len - stackBottom)
          when defined(vancodeP0Profile):
            let p0depth = max(stack.len - stackBottom, 0)
            var p0sig = ""
            for i in 0 ..< min(p0depth, 16):
              p0sig.add(p0KindChar(stack[stackBottom + i]))
            discard p0RecordLoop(currentChunk.id, tgt, pcIdx, p0depth,
              $p0depth & ":" & p0sig, co)
          when defined(vancodeJitNim):
            if traceState == tsIdle and vm.preferences.enableHotCodeDetection and vm.traceCache != nil and vm.traceCache.probe(tgt, cast[pointer](currentChunk)) == 1:
              let entry = vm.traceCache.get(tgt, cast[pointer](currentChunk))
              when defined(vancodeJitLog):
                stderr.writeLine("[jit] enter anchor=", tgt,
                  " locals=", entry.numLocals)
              let numLocals = entry.numLocals
              let numHoisted = entry.hoisted.len
              let frameSize = numLocals + numHoisted + entry.inlineSlots
              var entryKindsMatch = entry.entryKinds.len == numLocals
              if entryKindsMatch:
                for i in 0..<numLocals:
                  let idx = stackBottom + i
                  let cur =
                    if idx < stack.len:
                      case stack[idx].typeId
                      of tyInt: tyInt.int32
                      of tyBool: tyBool.int32
                      of tyFloat: tyFloat.int32
                      else: tyAny.int32
                    else: tyInt.int32
                  # A recorded `any` (unknown at record time, e.g. a slot
                  # not yet materialized at loop top) matches anything:
                  # the compiler treats unknown kinds generically, so the
                  # native code is exact regardless of the live type.
                  if cur != entry.entryKinds[i] and
                      entry.entryKinds[i] != tyAny.int32:
                    entryKindsMatch = false
                    break
              if entryKindsMatch:
                # Hoisted globals must hold their recorded kind at entry
                # (the native frame keeps them raw for the whole run; a
                # miss or a different kind skips the trace so the
                # interpreter observes the exact state, including
                # missing-key errors). Ints travel raw, floats as raw
                # bits — same convention as hoisted-slot writes.
                for h in 0..<numHoisted:
                  let gv = vm.globals.getOrDefault(entry.hoisted[h], nil)
                  if gv == nil:
                    entryKindsMatch = false
                    break
                  let hk = if h < entry.hoistedKinds.len:
                    entry.hoistedKinds[h] else: tyInt.int32
                  let gk = case gv.typeId
                    of tyInt: tyInt.int32
                    of tyBool: tyBool.int32
                    of tyFloat: tyFloat.int32
                    else: tyAny.int32
                  if gk != hk:
                    entryKindsMatch = false
                    break
              if not entryKindsMatch:
                # The trace was recorded with different local kinds
                # (e.g. an int lap of a value that later became a float).
                # Its native frame would misinterpret them: keep
                # interpreting this lap and try again on the next one.
                when defined(vancodeJitLog):
                  stderr.writeLine("[jit] skip anchor=", tgt,
                    " entry types changed")
                pcIdx = tgt - 1
              else:
                if traceFlatLocals.len < frameSize:
                  traceFlatLocals = newSeq[int64](max(frameSize, 1))
                # Inlined-leaf scratch slots carry nothing across laps or
                # runs (each inline writes params before reading): zero
                # them for determinism, like a fresh method frame.
                for i in numLocals + numHoisted ..< frameSize:
                  traceFlatLocals[i] = 0
                var traceOrigTypes = newSeq[TypeId](numLocals)
                for i in 0..<numLocals:
                  let idx = stackBottom + i
                  traceOrigTypes[i] =
                    if idx < stack.len: stack[idx].typeId
                    else: tyInt
                  traceFlatLocals[i] =
                    if idx < stack.len:
                      case stack[idx].typeId
                      of tyInt: stack[idx].intVal
                      of tyBool: stack[idx].boolVal.ord.int64
                      of tyFloat: cast[int64](stack[idx].floatVal)
                      else: jitRootValue(stack[idx])
                    else: 999 # mirror ensureLocal's placeholder int
                # Depth snapshot before the native run: the resume logic
                # below needs the pre-existing interpreter depth to
                # reconcile trailing loop-exit discards (see below).
                let preSyncDepth = stack.len - stackBottom
                type TraceFn = proc (locals: ptr int64, count: cint): int64 {.cdecl.}
                let fnPtr = cast[TraceFn](entry.code)
                if frameSize > 0:
                  for h in 0..<numHoisted:
                    let hgv = vm.globals[entry.hoisted[h]]
                    let hk = if h < entry.hoistedKinds.len:
                      entry.hoistedKinds[h] else: tyInt.int32
                    # Entry kinds were validated above, so the live
                    # value matches the recorded kind: pack raw.
                    traceFlatLocals[numLocals + h] =
                      if hk == tyFloat.int32: cast[int64](hgv.floatVal)
                      else: hgv.intVal
                  discard fnPtr(addr traceFlatLocals[0], frameSize.cint)
                else:
                  # Zero-local traces (globals-only loops) still execute for
                  # effects: pass a dummy frame, never nil (rbx must point
                  # somewhere valid even if no slot is addressed).
                  var traceNoLocals: int64 = 0
                  discard fnPtr(addr traceNoLocals, 0)
                if traceSideExitFlag:
                  # A back-edge kind guard failed mid-run: the native
                  # frame holds current loop state. Spill it exactly
                  # like the normal writeback (resolve-first, recorded
                  # kinds as fallback), then resume interpreting AT the
                  # loop header instead of past it — no trailing-discard
                  # reconcile (that only applies to loop exits).
                  traceSideExitFlag = false
                  when defined(vancodeJitLog):
                    stderr.writeLine("[jit] side exit anchor=", tgt)
                  for j in 0..<numLocals:
                    let idx = stackBottom + j
                    while stack.len <= idx:
                      stack.push(initValue(999))
                    let (wv, wok) = jitTryUnroot(traceFlatLocals[j])
                    if wok:
                      stack[idx] = wv
                    else:
                      # Raw slot: decode with the recorded entry kind,
                      # unless the back-edge guard tripped for this slot
                      # (live value no longer matches it — exactly why we
                      # are exiting). A tripped int/bool slot holds either
                      # a conditional flip the single-pass walk already
                      # saw (use the back-edge walk kind) or garbage; a
                      # tripped slot with an unknown walk kind reads as
                      # float (an int flip reads back equivalent, a float
                      # flip exact, garbage stays garbage).
                      let sv = traceFlatLocals[j]
                      let recK =
                        if j < entry.entryKinds.len: entry.entryKinds[j]
                        else: tyAny.int32
                      let hu = cast[uint64](sv) shr 32
                      var tripped = false
                      if recK == tyInt.int32:
                        tripped = hu != 0 and hu != 0xFFFFFFFF'u64
                      elif recK == tyBool.int32:
                        tripped = sv != 0 and sv != 1
                      if tripped:
                        let wk =
                          if j < entry.spillKinds.len:
                            entry.spillKinds[j]
                          else: tyFloat.int32
                        case wk
                        of tyInt.int32:
                          stack[idx] = initValue(sv)
                        of tyBool.int32:
                          stack[idx] = initValue(sv != 0)
                        else:
                          stack[idx] = initValue(jitDecodeFloatBits(sv))
                      elif recK == tyInt.int32:
                        stack[idx] = initValue(sv)
                      elif recK == tyBool.int32:
                        stack[idx] = initValue(sv != 0)
                      elif recK == tyFloat.int32:
                        # Raw ints under a float entry kind (walk-ahead or
                        # merged-join ints; float slots are unguarded so no
                        # trip fires) convert — same convention as the
                        # lanes, or the spill disagrees with them.
                        stack[idx] = initValue(jitDecodeFloatBits(sv))
                      else:
                        stack[idx] = initValue(sv)
                  for h in 0..<numHoisted:
                    # Resolve-first writeback: a tripped float slot may
                    # hold int bits (guard fired on the flip) or a live
                    # tag; decode like the locals above (int flips read
                    # back equivalent, +0.0 stays exact, denormals are
                    # the documented non-case).
                    let hslot = traceFlatLocals[numLocals + h]
                    let hkk = if h < entry.hoistedKinds.len:
                      entry.hoistedKinds[h] else: tyInt.int32
                    let (hwv, hwok) = jitTryUnroot(hslot)
                    if hwok:
                      vm.globals[entry.hoisted[h]] = hwv
                    elif hkk == tyFloat.int32:
                      vm.globals[entry.hoisted[h]] =
                        initValue(jitDecodeFloatBits(hslot))
                    else:
                      vm.globals[entry.hoisted[h]] = initValue(hslot)
                  if stack.len > stackBottom + numLocals:
                    stack.setLen(stackBottom + numLocals)
                  pcIdx = tgt - 1
                else:
                  for j in 0..<numLocals:
                    let idx = stackBottom + j
                    # Materialize missing slots exactly like the interpreter
                    # does on first touch (ensureLocal): a traced loop that
                    # popped a local below the stack top (ordinary Discard /
                    # frame-truncate churn) would otherwise leave it stale or
                    # missing here, while nojit regrows it. The native frame
                    # holds the true value, so grow first, then write it
                    # back unconditionally.
                    while stack.len <= idx:
                      stack.push(initValue(999))
                    # Resolve-first: bridge-produced values (floats from
                    # CallD/GetF slow paths, refs) travel as tagged ring
                    # indices; unconditionally casting the slot bits by the
                    # entry type reinterprets tags as raw values (denormal
                    # garbage for floats). Untagged slots keep the exact
                    # previous behavior.
                    let (wv, wok) = jitTryUnroot(traceFlatLocals[j])
                    if wok:
                      stack[idx] = wv
                    else:
                      case traceOrigTypes[j]
                      of tyInt: stack[idx] = initValue(traceFlatLocals[j])
                      of tyBool: stack[idx] = initValue(traceFlatLocals[j] != 0)
                      of tyFloat:
                        # Same walk-stale convention as the side-exit spill:
                        # a raw int under a float entry kind converts.
                        stack[idx] =
                          initValue(jitDecodeFloatBits(traceFlatLocals[j]))
                      else:
                        # Ref locals (arrays, objects): the native code mutates
                        # them in place and never reassigns the slot, so the
                        # tagged entry index still resolves to the same Value.
                        # A replaced slot resolves to its new Value; a raw int
                        # left behind boxes as before.
                        stack[idx] = initValue(traceFlatLocals[j])
                  # Write hoisted globals back to the live table once per
                  # trace run (not per lap): the native frame held the only
                  # copy. Slots are raw by construction (entry-guarded per
                  # recorded kind, all write sites kind-checked, calls in
                  # between are foreign-only and never touch the table).
                  for h in 0..<numHoisted:
                    let hslot = traceFlatLocals[numLocals + h]
                    let hkk = if h < entry.hoistedKinds.len:
                      entry.hoistedKinds[h] else: tyInt.int32
                    let (hwv, hwok) = jitTryUnroot(hslot)
                    if hwok:
                      vm.globals[entry.hoisted[h]] = hwv
                    elif hkk == tyFloat.int32:
                      vm.globals[entry.hoisted[h]] =
                        initValue(jitDecodeFloatBits(hslot))
                    else:
                      vm.globals[entry.hoisted[h]] = initValue(hslot)
                  # Reconcile trailing loop-exit discards. In nojit the exit
                  # lap pushes the condition triple and these discards pop it
                  # plus the loop's now-dead temps, landing exactly on the
                  # live base. The native run evaluated the exit on its own
                  # stack, so the interpreter triple was never pushed — but
                  # the dead temps below ARE still here and must go, or every
                  # later base-relative slot read resolves off-by-debris.
                  # Pop count = (missing slots regrown above) + K - 1 (the
                  # condition the guard consumed): m==0,K==1 (plain while)
                  # pops 0, m==1,K==3 (for/range with a scratch) pops all 3.
                  var scanPc = pcIdx + 1
                  while scanPc < co.opcodes.len and co.opcodes[scanPc] == opcDiscard:
                    inc scanPc
                  let trailK = scanPc - (pcIdx + 1)
                  let missingM = max(0, numLocals - preSyncDepth)
                  var popN = 0
                  if trailK > 0:
                    popN = max(0, missingM + trailK - 1)
                  if popN > 0 and stack.len >= popN:
                    stack.setLen(stack.len - popN)
                  if scanPc > pcIdx + 1:
                    pcIdx = scanPc - 1  # will be inc'd by inc(pcIdx)
            elif traceState == tsRecording and tgt == traceStartPc:
              traceBuf.anchorPc = tgt
              traceBuf.numLocals = traceNumLocals
              # Sample steady-state local types at the loop top for the
              # compiler's type seeding (loop-carried locals keep the
              # observed types across laps; ints/bools/floats seed
              # precise kinds, everything else stays unknown).
              traceBuf.initLocalKinds = newSeq[int32](traceNumLocals)
              traceBuf.entryTypes = newSeq[int32](traceNumLocals)
              for li in 0 ..< traceNumLocals:
                let lidx = stackBottom + li
                traceBuf.initLocalKinds[li] =
                  if lidx < stack.len:
                    case stack[lidx].typeId
                    of tyInt: tyInt.int32
                    of tyBool: tyBool.int32
                    of tyFloat: tyFloat.int32
                    else: tyAny.int32
                  else: tyAny.int32
                traceBuf.entryTypes[li] =
                  if lidx < stack.len: stack[lidx].typeId.int32
                  else: tyInt.int32
              let code =
                if vm.jit.compileTrace != nil:
                  vm.jit.compileTrace(cast[pointer](traceBuf))
                else:
                  nil
              discard
              when defined(vancodeJitLog):
                stderr.writeLine("[jit] compile anchor=", tgt, " code=",
                  code != nil, " fail=", traceBuf.failKind,
                  " pcs=", traceBuf.pcs.len)
              if code != nil:
                if vm.traceCache == nil:
                  vm.traceCache = newTraceCache()
                vm.traceCache.add(TraceEntry(code: code, anchorPc: tgt,
                  numLocals: traceNumLocals,
                  chunk: cast[pointer](currentChunk),
                  entryKinds: traceBuf.initLocalKinds,
                  hoisted: traceBuf.hoistedGlobals,
                  hoistedKinds: traceBuf.hoistedKinds,
                  inlineSlots: traceBuf.inlineFrameMax,
                  spillKinds: traceBuf.spillKinds))
              else:
                # Stable compile failures (unsupported opcode in the loop
                # body, resource exhaustion): every recording of this loop
                # fails the same way, so leave a negative marker and never
                # re-record it. Without this every back-edge re-ran the
                # full JIT attempt (mmap/codegen/munmap). Shape failures
                # (branch-dependent) are retried while cheap — a later
                # window may capture a compilable path — but total futile
                # work per anchor is bounded, so permanently one-sided or
                # nested loops stop being re-recorded.
                if traceBuf.failKind in {tfOpcode, tfResource}:
                  if vm.traceCache == nil:
                    vm.traceCache = newTraceCache()
                  vm.traceCache.addFailed(tgt, cast[pointer](currentChunk))
                elif traceBuf.failKind == tfShape:
                  if vm.traceCache == nil:
                    vm.traceCache = newTraceCache()
                  if vm.traceCache.noteTraceWork(tgt,
                      cast[pointer](currentChunk), traceBuf.pcs.len):
                    vm.traceCache.addFailed(tgt, cast[pointer](currentChunk))
              traceState = tsIdle
              pcIdx = tgt - 1
            elif traceState == tsIdle and vm.preferences.enableHotCodeDetection:
              loopHotCount += 1
              let hotThreshold = 50
              if loopHotCount >= hotThreshold and
                 (vm.traceCache == nil or vm.traceCache.probe(tgt, cast[pointer](currentChunk)) == 0):
                when defined(vancodeJitLog):
                  stderr.writeLine("[jit] record anchor=", tgt,
                    " chunk=", currentChunk.file)
                traceState = tsRecording
                traceStartPc = tgt
                traceBuf = TraceBuffer(pcs: @[], anchorPc: tgt, cached: cast[pointer](co), chunk: cast[pointer](currentChunk), selfProcId: -1)
                traceNumLocals = 0
              pcIdx = tgt - 1
            else:
              pcIdx = tgt - 1
          else:
            pcIdx = tgt - 1
        when defined(hayaVmWriteStackOps):
          stderr.writeLine "jumpBack: pc=", pcIdx, " stack.len=", stack.len
      of opcTryBegin:
        # Push a handler: resolve the u16 catch distance to an op index
        # (binary search over ascending byte offsets; computed once per
        # entry — try bodies are not hot paths).
        let dist = co.arg1[pcIdx].int
        let targetByte = co.byteOffsets[pcIdx] + 1 + (dist - 1)
        var targetOp = -1
        var loB = 0
        var hiB = co.byteOffsets.len - 1
        while loB <= hiB:
          let midB = (loB + hiB) shr 1
          if co.byteOffsets[midB] == targetByte:
            targetOp = midB
            break
          elif co.byteOffsets[midB] < targetByte:
            loB = midB + 1
          else:
            hiB = midB - 1
        if targetOp < 0:
          raise newException(ValueError, "opcTryBegin: bad catch target")
        tryHandlers.add((catchOp: targetOp, stackLen: stack.len,
          callDepth: callStack.len, stackBottom: stackBottom,
          chunk: currentChunk, script: script))
      of opcTryEnd:
        # Codegen balances every begin; tolerate strays (abrupt paths
        # pop through their own wrapped ends, never double-pop here).
        if tryHandlers.len > 0:
          discard tryHandlers.pop()
      of opcThrow:
        let thrownVal =
          if stack.len > 0: stack.pop()
          else: nil
        if not unwindToHandler(thrownVal):
          # Uncaught: surface like a JS uncaught exception (with a trace
          # suffix when stack tracing is on).
          captureVmTrace()
          raise newException(CatchableError,
            throwDisplay(thrownVal) & vmTraceSuffix())
      of opcCallD:
        # The `opcCallD` calls a procedure defined
        # in the current or another chunk. Resolution (string interning,
        # path compare, module tables, bounds checks) runs once per site;
        # steady-state calls hit the cache below.
        var targetScript: Script
        var p: Proc
        let procId = co.arg2[pcIdx].int
        if co.callSites[pcIdx].resolved:
          targetScript = co.callSites[pcIdx].target
          p = co.callSites[pcIdx].targetProc
        else:
          let chunkPath = co.getArg1Str(pcIdx, currentChunk)
          # Resolve initial target script by path or current
          targetScript =
            if chunkPath == currentChunk.file: script
            else:
              if chunkPath in script.scripts:
                script.scripts[chunkPath]
              else:
                # fallback to vm.importedModules if present
                if chunkPath in vm.importedModules:
                  vm.importedModules[chunkPath]
                elif procId >= 0 and procId < script.procs.len:
                  # Shared stdlib/iterator symbols (native `&` overloads,
                  # the inlined `..`/`items` iterators, ...) carry the
                  # creating script's path, so calls emitted from an
                  # importing chunk reference a path the root script never
                  # registers under its own map. The callee lives in the
                  # shared proc prefix, so the root script is its owner.
                  script
                else:
                  raise newException(ValueError,
                    "opcCallD: target module not found: " & chunkPath)

          # Bounds-check rather than let the index raise. A wrong script here used
          # to surface as a bare IndexDefect, which said nothing about which
          # script was asked for which proc.
          if procId < 0 or procId >= targetScript.procs.len:
            raise newException(ValueError,
              "opcCallD: proc " & $procId & " not found in '" & chunkPath &
              "' (" & $targetScript.procs.len & " procs)")
          p = targetScript.procs[procId]
          co.callSites[pcIdx].target = targetScript
          co.callSites[pcIdx].targetProc = p
          if p.kind == pkNative and p.chunk != nil:
            co.callSites[pcIdx].calleeOps = vm.getCachedOps(p.chunk)
          co.callSites[pcIdx].resolved = true
        vm.markHotProc(p)
        # Phase-1 kind profiling: sample argument types for future
        # method entry guards (bounded warmup window, zero effect).
        vm.recordProcArgKinds(p, stack)
        when defined(vancodeJitNim):
          if p.kind == pkNative and p.jitForeign == nil and
             atomicLoadN(addr p.jitCodePtr, AtomicAcquire) == nil:
            if traceState == tsRecording:
              traceState = tsPaused
            elif traceState == tsIdle and vm.preferences.enableHotCodeDetection:
              if p.jitCallCount >= 50:
                # Whole-proc trace recording compiles an int-only closure
                # (raw int args, `initValue(resultI)`): only admit procs
                # that are int in and int out. Anything else is covered
                # by the method compiler or stays interpreted.
                let pk = getProcParamKinds(p)
                var intOnly = not (p.jitReturnBool or p.jitReturnFloat or
                  p.jitReturnString or p.jitReturnRef)
                if intOnly:
                  for k in pk:
                    if k != tyInt.int32:
                      intOnly = false
                      break
                if intOnly and p.chunk == currentChunk:
                  traceState = tsPending
            elif traceState == tsPending and p.chunk != currentChunk:
              traceState = tsRecording
              traceStartPc = 0
              traceBuf = TraceBuffer(pcs: @[], anchorPc: -1, cached: cast[pointer](co), chunk: cast[pointer](currentChunk), selfProcId: procId, selfParamCount: p.paramCount, selfHasResult: p.hasResult)
              traceNumLocals = 0
              traceCurrentProc = procId
        # Tail-call optimization: reuse the current frame for self-recursive
        # calls in tail position (next opcode is opcReturnVal).
        if p.kind == pkNative and p.chunk == currentChunk and
           pcIdx + 1 < co.opcodes.len and co.opcodes[pcIdx + 1] == opcReturnVal:
          if stack.len < p.paramCount:
            raise newException(ValueError,
              "Not enough arguments on stack for call to " & p.name & ": need " & $p.paramCount & ", have " & $stack.len)
          # Hot-proc JIT: a tail loop never leaves this frame, so the
          # compile trigger on the normal path below never fires for
          # self-recursive procs (the count only ever equals the
          # threshold here). Attempt compilation exactly once — nil
          # keeps interpreting without retrying, same as below.
          if p.jitForeign == nil and vm.jit.compileProcHook != nil and
              p.jitCallCount == vm.preferences.hotProcThreshold:
            let hookFn = vm.jit.compileProcHook(cast[pointer](vm),
              cast[pointer](p))
            if hookFn != nil:
              p.jitForeign = hookFn
          if p.jitForeign != nil:
            # Run the whole remaining tail loop natively: self tail
            # calls inside are a loop back-edge, so this returns the
            # final value. Same frame discipline as the normal path.
            storeFrame()
            let callResult =
              if p.paramCount > 0:
                p.jitForeign(stack{^p.paramCount}, p.paramCount)
              else:
                p.jitForeign(nil, 0)
            restoreFrame()
            if p.hasResult:
              stack.push(callResult)
            inc(pcIdx)
            continue
          stackBottom = stack.len - p.paramCount
          currentChunk = p.chunk
          let siteOpsTail = co.callSites[pcIdx].calleeOps
          cached = if siteOpsTail != nil: siteOpsTail
                   else: vm.getCachedOps(currentChunk)
          co = cached
          pcIdx = 0
          continue
        storeFrame()
        if stack.len < p.paramCount:
          raise newException(ValueError,
            "Not enough arguments on stack for call to " & p.name & ": need " & $p.paramCount & ", have " & $stack.len)
        stackBottom = stack.len - p.paramCount

        # JIT fast path — use pre-compiled version if available
        if p.jitForeign != nil:
          let callResult =
            if p.paramCount > 0:
              p.jitForeign(stack{^p.paramCount}, p.paramCount)
            else:
              p.jitForeign(nil, 0)
          restoreFrame()
          if p.hasResult:
            stack.push(callResult)
          inc(pcIdx)
          continue
        # Async JIT fast path — check atomically-set code pointer.
        # Same native-stack convention as the closure: raw int64 for
        # ints/bools, tagged ring index for everything else.
        let jitFnPtr = atomicLoadN(addr p.jitCodePtr, AtomicAcquire)
        if jitFnPtr != nil:
          type AsyncJitFn = proc (flatArgs: ptr int64, argc: int): int64 {.cdecl.}
          let fn = cast[AsyncJitFn](jitFnPtr)
          # Stack buffer for small frames: this path runs per call and the
          # old newSeq allocated on every invocation.
          const jitSmallFrame = 8
          let needArgs = max(max(p.jitMaxLocal, p.paramCount), 1)
          let pkinds = getProcParamKinds(p)
          let hasDeclaredVm = pkinds.len > 0
          template fillFlat(buf: untyped) =
            for i in 0..<p.paramCount:
              let a = stack[stack.len - p.paramCount + i]
              # Declared-kind convention (mirrors the JIT closure).
              let pk = if i < pkinds.len: pkinds[i] else: tyAny.int32
              buf[i] = nativeParamSlot(a, pk, hasDeclaredVm)
          var resultI: int64
          if needArgs <= jitSmallFrame:
            var smallBuf: array[jitSmallFrame, int64]
            fillFlat(smallBuf)
            resultI = fn(addr smallBuf[0], p.paramCount)
          else:
            var flatArgs = newSeq[int64](needArgs)
            fillFlat(flatArgs)
            resultI = fn(addr flatArgs[0], p.paramCount)
          # D2d P1 whole-proc bail: versioned dispatch saw a tagged seed.
          # Fall back to interpreting the callee (same as the pkNative
          # path below: keep the stored frame, switch chunks).
          if methodBailFlag:
            methodBailFlag = false
            currentChunk = p.chunk
            let siteOpsB = co.callSites[pcIdx].calleeOps
            cached = if siteOpsB != nil: siteOpsB
                     else: vm.getCachedOps(currentChunk)
            co = cached
            pcIdx = 0
            continue
          restoreFrame()
          if p.hasResult:
            if p.jitReturnBool:
              stack.push(Value(typeId: tyBool, boolVal: resultI != 0))
            elif p.jitReturnString or p.jitReturnRef:
              stack.push(jitUnrootValue(resultI))
            elif p.jitReturnFloat:
              stack.push(initValue(cast[float64](resultI)))
            else:
              stack.push(initValue(resultI))
          inc(pcIdx)
          continue
        # Hot-proc JIT: compile callable native procs inline once hot.
        # Fires exactly at the threshold (markHotProc counted this call);
        # nil = unsupported shape, keep interpreting without retrying.
        if p.kind == pkNative and p.jitForeign == nil and
            vm.jit.compileProcHook != nil and
            p.jitCallCount == vm.preferences.hotProcThreshold:
          let hookFn = vm.jit.compileProcHook(cast[pointer](vm), cast[pointer](p))
          if hookFn != nil:
            p.jitForeign = hookFn
            let callResult =
              if p.paramCount > 0:
                hookFn(stack{^p.paramCount}, p.paramCount)
              else:
                hookFn(nil, 0)
            restoreFrame()
            if p.hasResult:
              stack.push(callResult)
            inc(pcIdx)
            continue

        when defined(hayaVmWriteStackOps):
          display(span("opc:", fgGreen), span("<" & $opcCallD & ">"),
            span(" procId=" & $procId & " name=" & p.name & " paramCount=" & $p.paramCount)) 
        case p.kind
        of pkNative:
          currentChunk = p.chunk
          let siteOps = co.callSites[pcIdx].calleeOps
          cached = if siteOps != nil: siteOps
                   else: vm.getCachedOps(currentChunk)
          co = cached
          pcIdx = 0
          continue
        of pkForeign:
          when defined(vancodeP0Profile):
            let p0Fk = "c" & $currentChunk.id & "@" & $pcIdx & ":callD:" & p.name
          let callResult =
            if p.paramCount > 0:
              p.foreign(stack{^p.paramCount}, p.paramCount)
            else:
              p.foreign(nil, 0)
          restoreFrame() # after foreign call
          if p.hasResult:
            stack.push(callResult)
            when defined(vancodeP0Profile):
              if callResult != nil:
                case callResult.typeId
                of tyInt: p0RecordI(p0Fk, callResult.intVal)
                of tyFloat: p0RecordF(p0Fk, callResult.floatVal)
                else: p0RecordO(p0Fk)
              else: p0RecordO(p0Fk)
          when defined(hayaVmWriteStackOps):
            if callResult != nil:
              echo "Foreign call result: ", callResult
            else:
              echo "Foreign call result: nil"
      of opcCallI:
        let argc = co.getArg1Int(pcIdx)
        let procBase = stack.len - argc - 1
        let procVal = stack[procBase]
        if procVal.typeId != tyProc:
          raise newException(ValueError, "opcCallI: expected a proc value")
        let pId = procVal.procVal.procId
        let pScript = procVal.procVal.procScript
        stack.delete(procBase)
        var targetScript: Script = nil
        if pScript == currentChunk.file: targetScript = script
        elif pScript in script.scripts: targetScript = script.scripts[pScript]
        elif pScript in vm.importedModules: targetScript = vm.importedModules[pScript]
        elif pId >= 0 and pId < script.procs.len:
          # Same shared-symbol case as opcCallD: a proc value carrying
          # the creating script's path resolves against the root script.
          targetScript = script
        if targetScript == nil or pId < 0 or pId >= targetScript.procs.len:
          raise newException(ValueError, "opcCallI: target proc not found")
        let p = targetScript.procs[pId]
        vm.markHotProc(p)
        storeFrame()
        if stack.len < p.paramCount:
          raise newException(ValueError,
            "Not enough arguments on stack for call to " & p.name)
        stackBottom = stack.len - p.paramCount
        case p.kind
        of pkNative:
          currentChunk = p.chunk
          cached = vm.getCachedOps(currentChunk)
          co = cached
          pcIdx = 0
          continue
        of pkForeign:
          let callResult =
            if p.paramCount > 0:
              p.foreign(stack{^p.paramCount}, p.paramCount)
            else:
              p.foreign(nil, 0)
          restoreFrame()
          if vm.pendingCallback != nil:
            let cb = vm.pendingCallback
            vm.pendingCallback = nil
            if p.hasResult:
              stack.push(callResult)
            let cbId = cb.procVal.procId
            let cbScriptStr = cb.procVal.procScript
            var cbScript: Script = nil
            if cbScriptStr == currentChunk.file: cbScript = script
            elif cbScriptStr in script.scripts: cbScript = script.scripts[cbScriptStr]
            elif cbScriptStr in vm.importedModules: cbScript = vm.importedModules[cbScriptStr]
            if cbScript != nil and cbId >= 0 and cbId < cbScript.procs.len:
              let cbProc = cbScript.procs[cbId]
              if cbProc.kind == pkNative:
                storeFrame()
                stackBottom = stack.len - cbProc.paramCount
                currentChunk = cbProc.chunk
                cached = vm.getCachedOps(currentChunk)
                co = cached
                pcIdx = 0
                continue
          if p.hasResult:
            stack.push(callResult)
      of opcReturnVal:
        let rv = stack.pop()
        if stepping != nil:
          stepping.state = csCompleted
          stepping.result = rv
          return rv
        if callStack.len == 0:
          if vm.activeCoroutine != nil:
            let coro = vm.activeCoroutine
            coro.state = csCompleted
            coro.result = rv
            # control returns to whoever resumed this coroutine
            restoreCoroActivation()
            stack.push(rv)
          else:
            return rv
        else:
          restoreFrame()
          when defined(vancodeJitNim):
            if traceState == tsPaused:
              traceState = tsRecording
            elif traceState == tsRecording and traceCurrentProc >= 0:
              # Finished recording a function body — compile and set as ForeignProc
              traceBuf.anchorPc = -1
              traceBuf.numLocals = traceNumLocals
              let code =
                if vm.jit.compileTrace != nil:
                  vm.jit.compileTrace(cast[pointer](traceBuf))
                else:
                  nil
              var pcStr = ""
              for p in traceBuf.pcs: pcStr.add($p & ",")
              #stderr.writeLine "[trace] FUNC compile result=" & (if code != nil: "ok" else: "nil") & " procId=" & $traceCurrentProc & " pcs=" & pcStr
              if code != nil:
                let theProc = script.procs[traceCurrentProc]
                if theProc != nil:
                  type JitFn = proc (locals: ptr int64, count: cint): int64 {.cdecl.}
                  let jitCode = code
                  let nLocals = traceNumLocals
                  theProc.jitForeign = proc (args: StackView, argc: int): Value {.closure.} =
                    var flatLocals = newSeq[int64](max(nLocals, 1))
                    for i in 0..<min(argc, nLocals):
                      if args[i].typeId == tyInt:
                        flatLocals[i] = args[i].intVal
                      else:
                        flatLocals[i] = 0
                    let fn = cast[JitFn](jitCode)
                    let resultI = fn(addr flatLocals[0], argc.cint)
                    # Resolve-first like the method-native wrappers: a
                    # tagged float/nil result is the real Value, only a
                    # raw slot boxes as int.
                    let (frv, frok) = jitTryUnroot(resultI)
                    result = if frok: frv else: initValue(resultI)
              traceState = tsIdle
              traceCurrentProc = -1
          stack.push(rv)
      of opcReturnVoid:
        if stepping != nil:
          stepping.state = csCompleted
          stepping.result = Value(typeId: tyNil)
          return Value(typeId: tyNil)
        if callStack.len == 0 and vm.activeCoroutine != nil:
          let coro = vm.activeCoroutine
          coro.state = csCompleted
          restoreCoroActivation()
        else:
          restoreFrame()
        when defined(hayaVmWriteStackOps):
          display(span("return:", fgGreen), span("void", fgCyan))
      #
      # Coroutines
      #
      of opcCreateCoro:
        let pid = co.getArg1Int(pcIdx)
        if pid < 0 or pid >= script.procs.len:
          raise newException(ValueError,
            "opcCreateCoro: invalid proc id " & $pid)
        let p = script.procs[pid]
        if p.kind != pkNative:
          raise newException(ValueError,
            "opcCreateCoro: only native procs can be used as coroutines")
        let coro = Coroutine(state: csCreated, callee: p, script: script)
        stack.push(initValue[Coroutine](tyCoroutine, coro))
      of opcCoroResume:
        if stack.len == 0:
          raise newException(ValueError,
            "opcCoroResume: stack is empty")
        let coroVal = stack.pop()
        if coroVal.typeId != tyCoroutine:
          raise newException(ValueError,
            "opcCoroResume: expected a coroutine value, got typeId " & $coroVal.typeId)
        if coroVal.objectVal == nil or coroVal.objectVal.foreign.data == nil:
          raise newException(ValueError,
            "opcCoroResume: invalid coroutine value")
        let coro = cast[Coroutine](coroVal.objectVal.foreign.data)
        case coro.state
        of csCreated:
          let paramCount = coro.callee.paramCount
          if stack.len < paramCount:
            raise newException(ValueError,
              "opcCoroResume: not enough arguments on stack for coroutine" &
              " (need " & $paramCount & ", have " & $stack.len & ")")
          let argsStart = stack.len - paramCount
          pushCoroActivation(stack[0..<argsStart])
          vm.activeCoroutine = coro
          var coroStack = newSeqOfCap[Value](VMInitialPreallocatedStackSize)
          for i in 0..<paramCount:
            coroStack.add(stack[argsStart + i])
          stack = coroStack
          stackBottom = 0
          callStack = newSeqOfCap[CallFrame](256)
          let p = coro.callee
          script = coro.script
          currentChunk = p.chunk
          cached = vm.getCachedOps(currentChunk)
          co = cached
          opcodes = co.opcodes
          pcIdx = 0
          coro.state = csRunning
          continue
        of csSuspended:
          pushCoroActivation(stack)
          stack = coro.savedStack
          callStack = coro.savedCallStack
          pcIdx = coro.savedPcIdx
          currentChunk = coro.savedChunk
          co = coro.savedCachedOps
          cached = co
          opcodes = co.opcodes
          stackBottom = coro.savedStackBottom
          script = coro.script
          vm.activeCoroutine = coro
          coro.state = csRunning
          continue
        of csRunning:
          raise newException(ValueError,
            "opcCoroResume: coroutine is already running")
        of csCompleted, csErrored:
          raise newException(ValueError,
            "opcCoroResume: coroutine is already completed")
      of opcCoroYield:
        if stepping != nil:
          let val = stack.pop()
          stepping.savedStack = stack
          stepping.savedCallStack = callStack
          stepping.savedPcIdx = pcIdx + 1
          stepping.savedChunk = currentChunk
          stepping.savedCachedOps = co
          stepping.savedStackBottom = stackBottom
          stepping.state = csSuspended
          stepping.result = val
          return val
        if vm.activeCoroutine == nil:
          raise newException(ValueError,
            "opcCoroYield: yield outside of a coroutine")
        if stack.len == 0:
          raise newException(ValueError,
            "opcCoroYield: stack is empty")
        let val = stack.pop()
        let coro = vm.activeCoroutine
        coro.savedStack = stack
        coro.savedCallStack = callStack
        coro.savedPcIdx = pcIdx + 1
        coro.savedChunk = currentChunk
        coro.savedCachedOps = co
        coro.savedStackBottom = stackBottom
        coro.state = csSuspended
        # hand control back to whoever resumed this coroutine
        restoreCoroActivation()
        stack.push(val)
      of opcHalt:
        if stepping != nil:
          stepping.state = csCompleted
          if stack.len > 0:
            stepping.result = stack[^1]
            return stepping.result
          else:
            stepping.result = Value(typeId: tyNil)
            return stepping.result
        when defined(hayaVmWriteStackOps):
          if stack.len > 0:
            echo "Warning: stack not empty at halt, contains ", stack.len, " items."
          display(span("*** halt", fgRed), span("lvl=" & $vm.lvl))
        if vm.lvl == 0:
          break # top-level halt
        else:
          restoreFrame()
          dec(vm.lvl)
      of opcNoop: discard
      else: discard # unhandled opcode (should not happen if parser is correct)
    inc(pcIdx)

  # Main execution loop. Dispatch lives in `interpretStep` so the
  # guarded path can wrap one iteration: with an active `try` region,
  # Nim errors convert to handler jumps; otherwise the bare step runs
  # (one predictable branch — negligible next to dispatch).
  # NOTE: `inc(pcIdx)` lives at the end of `interpretStep`. A step that
  # raises skips it, so the guarded path re-applies it after a
  # successful unwind (the `opcThrow` path needs none: its step
  # completes and falls through to the in-step increment).
  while true:
    if tryHandlers.len == 0:
      interpretStep()
    else:
      try:
        interpretStep()
      except VmControlError:
        raise
      except CatchableError as e:
        if unwindToHandler(defectValue("Error", e.msg)):
          inc(pcIdx)
        else:
          raise
      except FieldDefect as e:
        if unwindToHandler(defectValue("TypeError", e.msg)):
          inc(pcIdx)
        else:
          raise
  
  if stepping != nil and stepping.state == csRunning:
    stepping.state = csCompleted
    stepping.result = if stack.len > 0: stack[^1] else: Value(typeId: tyNil)
    return stepping.result

  if result == nil or result.typeId == tyNil:
    if stack.len > 0:
      # when defined(vancodeJitNim):
      #   stderr.writeLine "DEBUG: stack.len at end = " & $stack.len & " last.typeId = " & $stack[^1].typeId
      return stack[^1]
    else:
      return Value(typeId: tyNil)

proc stepCoroutine*(vm: Vm, coro: Coroutine): CoroutineResult =
  if coro.state notin {csCreated, csSuspended}:
    return CoroutineResult(kind: crErrored,
      errorMsg: "stepCoroutine: coroutine is in invalid state " & $coro.state)
  let startChunk =
    if coro.state == csSuspended: coro.savedChunk
    else: coro.callee.chunk
  var r: Value
  {.cast(gcsafe).}:
    r = vm.interpret(coro.script, startChunk, stepping = coro)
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