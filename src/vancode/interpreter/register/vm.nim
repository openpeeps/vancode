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

## A register-based Virtual Machine that executes bytecode produced by the
## register code generator (`register/codegen.nim`, selected at compile
## time with `-d:features.vancode.registerVm`). Frames are windows into one
## flat register file (params at R0.., then locals, then temps). The VM
## features a cached opcode decoder, coroutine support
## (create/resume/yield), an FFI bridge for foreign functions (arguments in
## consecutive registers, passed zero-copy as a `StackView`), tail-call
## optimization for self-recursive calls, and a module import system.
## The Voodoo extension points mirror the stack backend
## (`vmParseChunkCase`, `vmInterpretCase`): host-defined opcodes
## decode into the same `CachedOps` packing (registers in `arg1`,
## immediates/extra register in `arg2`/`arg3`) and execute against
## the register file. JIT compilation is supported through the
## shared IR frontend (`jit/compiler_register.nim`, opt-in via
## `vancodeJitNim`).

import std/[strutils, tables, critbits,
          json, options, hashes, math, unicode]

import pkg/voodoo/extensibles
import ../chunk, ../value
import ../jit/trace_cache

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

  LoopFragment* = object
    ## A validated loop fragment: pcs topPc..backPc with internal
    ## forward jumps, inner back-edges (nested loops), and one or
    ## more exits past the back-edge (conditionals or breaks);
    ## JumpBack at backPc returns to topPc. The compiled closure
    ## returns the exit pc it took. `kinds` samples each frame
    ## slot's TypeId at loop top on the recorded lap (the entry
    ## guard for later compilation).
    topPc*: int
    backPc*: int
    exitPcs*: seq[int]
    frameSize*: int
    kinds*: seq[int32]
    fn*: ForeignProc
      ## Compiled fragment closure (nil until first execution
      ## attempt; see `JitHooks.compileFragmentHook`).
    failed*: bool
      ## Compilation failed; never retry.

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
    loopHotCounts*: Table[(int, int), int]
      ## Back-edge executions per (chunk identity, loop-top pc):
      ## drives hot-loop promotion to whole-proc JIT compilation
      ## (the register analogue of the stack VM's trace recording
      ## trigger; the compiled unit is the enclosing proc).
    loopFragments*: Table[(int, int), LoopFragment]
      ## Validated straight-line loop fragments recorded at hot
      ## loop tops, keyed by (chunk identity, top pc). Compilation
      ## and guarded execution are layered on this table.
    loopFragmentBad*: Table[(int, int), bool]
      ## Loop tops whose recorded shape is structurally unfit for
      ## fragmentation (calls, branches, returns inside the body);
      ## never re-recorded.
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

when defined(vancodeP0Profile) and not defined(features.vancode.registerVm):
  # Stack-only profiler (consumes stack bytecode positions); never in the
  # register backend.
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
        of opcSetF, opcSetI, opcSetJ, opcSetDyn, opcPopG, opcConstrObj, opcConstrArray,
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

template regDst*(co: CachedOps, i: int): int =
  ## First packed register (dst / src / sole operand) of instruction `i`.
  co.arg1[i].int and 0xFFFF

template regA*(co: CachedOps, i: int): int =
  ## Second packed register of instruction `i`.
  (co.arg1[i] shr 16).int and 0xFFFF

template regB*(co: CachedOps, i: int): int =
  ## Third packed register of instruction `i` (0xFFFF when unused).
  (co.arg1[i] shr 32).int and 0xFFFF

template getArg2Str*(co: CachedOps, i: int, currentChunk: Chunk): string =
  ## String-table lookup for operands packed into `arg2` (mirrors
  ## `getArg1Str` for the stack decoder).
  let id = co.arg2[i].uint16
  if id < uint16(currentChunk.strings.len):
    currentChunk.strings[id]
  else:
    raise newException(IndexDefect, "String index " & $id & " out of bounds for chunk " & $currentChunk)

proc parseChunk(currentChunk: Chunk): CachedOps =
  # Register-bytecode decoder. Produces the same CachedOps arrays as the
  # stack decoder, with `arg1` packing up to three u16 register indexes
  # (dst | a<<16 | b<<32), `arg2`/`arg3` carrying immediates and call
  # operands, and `frameSize` as the frame high-water mark (max touched
  # register + 1) used to size register windows at call entry.
  var pc = currentChunk.code{0}
  let base = cast[int](pc)
  let codeLen = currentChunk.code.len

  proc readArg[T](pc: var ptr UncheckedArray[uint8]): T =
    result = pc.read[:T](0); inc(pc, sizeof(T))

  var
    opcodes: seq[Opcode]
    arg1: seq[int64]
    arg2: seq[int64]
    arg3: seq[int64]
    flags: seq[int16]
    byteOffsets: seq[int]
    jumpTargets: seq[int]
    strKeys: seq[seq[uint16]]
    frameSize = 1

  template touch(r: int) =
    if r + 1 > frameSize: frameSize = r + 1

  template pack2(a, b: int): int64 =
    a.int64 or (b.int64 shl 16)

  template pack3(a, b, c: int): int64 =
    a.int64 or (b.int64 shl 16) or (c.int64 shl 32)

  template addOp(oc: Opcode, a1: int64 = 0'i64, a2: int64 = 0'i64,
                 a3: int64 = 0'i64, k1: ArgKind = akNone, k2: ArgKind = akNone) =
    opcodes.add(oc)
    arg1.add(a1)
    arg2.add(a2)
    arg3.add(a3)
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
      of opcRNoop, opcRTryEnd, opcRReturnVoid:
        addOp(oc)
      of opcRLoadTrue, opcRLoadFalse:
        let d = readArg[uint16](pc).int
        touch(d)
        addOp(oc, d.int64)
      of opcRLoadNil, opcRLoadJNil, opcRLoadPointer:
        let d = readArg[uint16](pc).int
        let t = readArg[uint16](pc).int
        touch(d)
        addOp(oc, d.int64, t.int64, 0, akInt)
      of opcRLoadI:
        let d = readArg[uint16](pc).int
        let v = readArg[int64](pc)
        touch(d)
        addOp(oc, d.int64, v, 0, akInt)
      of opcRLoadF:
        let d = readArg[uint16](pc).int
        let v = readArg[float64](pc)
        touch(d)
        addOp(oc, d.int64, cast[int64](v), 0, akFloat)
      of opcRLoadS, opcRLoadG:
        let d = readArg[uint16](pc).int
        let sid = readArg[uint16](pc).int
        touch(d)
        addOp(oc, d.int64, sid.int64, 0, akString)
      of opcRLoadProc:
        let d = readArg[uint16](pc).int
        let fid = readArg[uint16](pc).int
        let pid = readArg[uint16](pc).int
        touch(d)
        addOp(oc, d.int64, fid.int64, pid.int64, akString, akInt)
      of opcRMove:
        let d = readArg[uint16](pc).int
        let s = readArg[uint16](pc).int
        touch(d); touch(s)
        addOp(oc, pack2(d, s))
      of opcRStoreG:
        let s = readArg[uint16](pc).int
        let sid = readArg[uint16](pc).int
        touch(s)
        addOp(oc, s.int64, sid.int64, 0, akString)
      of opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI,
         opcRAddF, opcRSubF, opcRMultF, opcRDivF,
         opcREqB, opcREqI, opcRLessI, opcRGreaterI,
         opcREqF, opcRLessF, opcRGreaterF, opcREqS, opcRConcatStr:
        let d = readArg[uint16](pc).int
        let a = readArg[uint16](pc).int
        let b = readArg[uint16](pc).int
        touch(d); touch(a); touch(b)
        addOp(oc, pack3(d, a, b))
      of opcRNegI, opcRNegF, opcRInvB:
        let d = readArg[uint16](pc).int
        let a = readArg[uint16](pc).int
        touch(d); touch(a)
        addOp(oc, pack2(d, a))
      of opcRInc, opcRDec:
        let r = readArg[uint16](pc).int
        touch(r)
        addOp(oc, r.int64)
      of opcRGetF:
        let d = readArg[uint16](pc).int
        let recv = readArg[uint16](pc).int
        let fld = readArg[uint16](pc).int
        touch(d); touch(recv)
        addOp(oc, pack2(d, recv), fld.int64)
      of opcRSetF:
        let recv = readArg[uint16](pc).int
        let val = readArg[uint16](pc).int
        let fld = readArg[uint16](pc).int
        touch(recv); touch(val)
        addOp(oc, pack2(recv, val), fld.int64)
      of opcRGetI:
        let d = readArg[uint16](pc).int
        let recv = readArg[uint16](pc).int
        let idx = readArg[uint16](pc).int
        touch(d); touch(recv); touch(idx)
        addOp(oc, pack2(d, recv), idx.int64)
      of opcRSetI:
        let recv = readArg[uint16](pc).int
        let idx = readArg[uint16](pc).int
        let val = readArg[uint16](pc).int
        touch(recv); touch(idx); touch(val)
        addOp(oc, pack2(recv, idx), val.int64)
      of opcRConstrArray:
        let d = readArg[uint16](pc).int
        let first = readArg[uint16](pc).int
        let cnt = readArg[uint16](pc).int
        touch(d)
        if cnt > 0: touch(first + cnt - 1)
        addOp(oc, pack2(d, first), cnt.int64)
      of opcRConstrObj:
        let d = readArg[uint16](pc).int
        let first = readArg[uint16](pc).int
        let cnt = readArg[uint16](pc).int
        touch(d)
        if cnt > 0: touch(first + cnt - 1)
        addOp(oc, pack2(d, first), cnt.int64)
        var keys: seq[uint16]
        for i in 0..<cnt:
          keys.add(readArg[uint16](pc))
        strKeys[^1] = keys
      of opcRGetJ:
        let d = readArg[uint16](pc).int
        let recv = readArg[uint16](pc).int
        let key = readArg[uint16](pc).int
        touch(d); touch(recv); touch(key)
        addOp(oc, pack2(d, recv), key.int64)
      of opcRSetJ:
        let recv = readArg[uint16](pc).int
        let key = readArg[uint16](pc).int
        let val = readArg[uint16](pc).int
        touch(recv); touch(key); touch(val)
        addOp(oc, pack2(recv, key), val.int64)
      of opcRGetDyn:
        let d = readArg[uint16](pc).int
        let recv = readArg[uint16](pc).int
        let key = readArg[uint16](pc).int
        touch(d); touch(recv); touch(key)
        addOp(oc, pack2(d, recv), key.int64)
      of opcRSetDyn:
        let d = readArg[uint16](pc).int
        let recv = readArg[uint16](pc).int
        let key = readArg[uint16](pc).int
        let val = readArg[uint16](pc).int
        touch(d); touch(recv); touch(key); touch(val)
        addOp(oc, pack3(d, recv, key), val.int64)
      of opcRDynOp, opcRPatOp:
        let d = readArg[uint16](pc).int
        let a = readArg[uint16](pc).int
        let b = readArg[uint16](pc).int
        let op = readArg[uint8](pc).int
        if b != 0xFFFF: touch(b)
        touch(d); touch(a)
        addOp(oc, pack3(d, a, b), op.int64)
      of opcRJump, opcRJumpBack, opcRTryBegin:
        let dist = readArg[uint16](pc).int
        addOp(oc, 0, dist.int64)
      of opcRJumpIfTrue, opcRJumpIfFalse:
        let r = readArg[uint16](pc).int
        let dist = readArg[uint16](pc).int
        touch(r)
        addOp(oc, r.int64, dist.int64)
      of opcRCallD:
        let d = readArg[uint16](pc).int
        let argBase = readArg[uint16](pc).int
        let argc = readArg[uint8](pc).int
        let fid = readArg[uint16](pc).int
        let pid = readArg[uint16](pc).int
        touch(d)
        if argc > 0: touch(argBase + argc - 1)
        addOp(oc, pack2(d, argBase), pid.int64,
              argc.int64 or (fid.int64 shl 16))
      of opcRCallI:
        let d = readArg[uint16](pc).int
        let callee = readArg[uint16](pc).int
        let argBase = readArg[uint16](pc).int
        let argc = readArg[uint8](pc).int
        touch(d); touch(callee)
        if argc > 0: touch(argBase + argc - 1)
        addOp(oc, pack2(d, callee), argBase.int64, argc.int64)
      of opcRReturnVal, opcRThrow, opcRCoroYield, opcRCatchValue:
        let r = readArg[uint16](pc).int
        touch(r)
        addOp(oc, r.int64)
      of opcRImportModule:
        let sid = readArg[uint16](pc).int
        addOp(oc, 0, sid.int64, 0, akString)
      of opcRHalt:
        let src = readArg[uint16](pc).int
        if src != 0xFFFF: touch(src)
        addOp(oc, src.int64)
      of opcRCreateCoro:
        let d = readArg[uint16](pc).int
        let pid = readArg[uint16](pc).int
        touch(d)
        addOp(oc, d.int64, pid.int64)
      of opcRCoroResume:
        let d = readArg[uint16](pc).int
        let coroR = readArg[uint16](pc).int
        let argBase = readArg[uint16](pc).int
        let argc = readArg[uint8](pc).int
        touch(d); touch(coroR)
        if argc > 0: touch(argBase + argc - 1)
        addOp(oc, pack2(d, coroR), argBase.int64, argc.int64)
      else:
        addOp(oc)

  # Precompute jump targets (same byte-distance algebra as the stack
  # decoder; conditional jumps carry their condition register first).
  var byteToOp = newSeq[int](codeLen)
  for i in 0..<codeLen:
    byteToOp[i] = -1

  for i, b in byteOffsets:
    if b >= 0 and b < codeLen:
      byteToOp[b] = i

  for i, oc in opcodes:
    case oc
    of opcRJump:
      let dist = arg2[i].int
      let targetByte = byteOffsets[i] + 1 + (dist - 1)
      if targetByte >= 0 and targetByte < codeLen:
        let j = byteToOp[targetByte]
        if j != -1: jumpTargets[i] = j
    of opcRJumpIfTrue, opcRJumpIfFalse:
      let dist = arg2[i].int
      let targetByte = byteOffsets[i] + 1 + 2 + (dist - 1)
      if targetByte >= 0 and targetByte < codeLen:
        let j = byteToOp[targetByte]
        if j != -1: jumpTargets[i] = j
    of opcRJumpBack:
      let dist = arg2[i].int
      let targetByte = byteOffsets[i] - dist
      if targetByte >= 0 and targetByte < codeLen:
        let j = byteToOp[targetByte]
        if j != -1: jumpTargets[i] = j
    else: discard # no jump target

  # sanity check — ensure all arrays are same length
  if opcodes.len != arg1.len or opcodes.len != arg2.len or opcodes.len != arg3.len or opcodes.len != flags.len or opcodes.len != byteOffsets.len or opcodes.len != jumpTargets.len or opcodes.len != strKeys.len:
    raise newException(IndexDefect, "parseChunk: cached ops arrays out-of-sync: opcodes=" & $opcodes.len &
            " arg1=" & $arg1.len & " arg2=" & $arg2.len & " arg3=" & $arg3.len & " flags=" & $flags.len & " off=" & $byteOffsets.len & " jmp=" & $jumpTargets.len & " keys=" & $strKeys.len)

  result = CachedOps(
    opcodes: opcodes,
    arg1: arg1,
    arg2: arg2,
    arg3: arg3,
    flags: flags,
    byteOffsets: byteOffsets,
    jumpTargets: jumpTargets,
    strKeys: strKeys,
    callSites: newSeq[CallSite](opcodes.len),
    frameSize: frameSize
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

const traceRecordableOps* = {opcRLoadI, opcRLoadTrue, opcRLoadFalse, opcRLoadNil,
  opcRLoadS,
  opcRMove, opcRInc, opcRDec,
  opcRLoadG, opcRStoreG,
  opcRLoadF, opcRNegF,
  opcRAddF, opcRSubF, opcRMultF, opcRDivF,
  opcREqF, opcRLessF, opcRGreaterF,
  opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI, opcRNegI,
  opcREqI, opcRLessI, opcRGreaterI,
  opcRInvB,
  opcRGetI, opcRSetI,
  opcRGetF, opcRSetF,
  opcRGetDyn, opcRSetDyn, opcRDynOp, opcRPatOp,
  opcRJump, opcRJumpIfTrue, opcRJumpIfFalse, opcRJumpBack,
  opcRCallD, opcRReturnVal, opcRReturnVoid, opcRHalt,
  opcRNoop}
  ## Opcodes the trace recorder may capture, taken path and
  ## not-taken path alike. One shared set: the two sites drifted
  ## apart once (PushS/GetDyn/DynOp missing from the not-taken
  ## list), which silently aborted recording for every loop whose
  ## not-taken region contained a dynamic access.

proc storeFieldValue(recv: Value, fld: int, val: Value) =
  ## Shared field/index store (mirrors the stack VM's `opcSetF`/`opcSetI`
  ## storage switch): raw storage for scalar kinds, one retain for refs,
  ## and the array-kind note every lane maintains for the JIT.
  case val.typeId
  of tyInt:
    recv.objectVal.fields[fld] =
      ValueStorage(typeId: tyInt, intVal: val.intVal)
    arrNoteStore(recv.objectVal, tyInt)
  of tyBool:
    recv.objectVal.fields[fld] =
      ValueStorage(typeId: tyBool, boolVal: val.boolVal)
    arrNoteStore(recv.objectVal, tyBool)
  of tyFloat:
    recv.objectVal.fields[fld] =
      ValueStorage(typeId: tyFloat, floatVal: val.floatVal)
    arrNoteStore(recv.objectVal, tyFloat)
  of tyNil:
    recv.objectVal.fields[fld] = ValueStorage(typeId: tyNil)
    arrNoteStore(recv.objectVal, tyNil)
  else:
    recv.objectVal.fields[fld] =
      ValueStorage(typeId: val.typeId, refVal: val)
    arrNoteStore(recv.objectVal, val.typeId)

proc interpret*(vm: Vm, script: Script, startChunk: Chunk,
        args: openArray[Value] = [],
        staticString: Option[string] = none(string),
        globaldata = newJObject(),
        localData = newJObject(),
        stepping: Coroutine = nil): Value {.discardable.} =
  ## Interpret register bytecode in the context of the provided script.
  ## Frames are windows into one flat register file: params at R0.., then
  ## locals, then temps (the codegen allocates frame slots via
  ## `varStackPos`). If `stepping` is provided, the VM runs the coroutine
  ## from its saved state until it yields or completes.
  var
    regs: seq[Value] = newSeqOfCap[Value](VMInitialPreallocatedStackSize)
    callStack: seq[CallFrame] = newSeqOfCap[CallFrame](256)
    script = script
    currentChunk  = startChunk
    cached = vm.getCachedOps(currentChunk)
    co = cached
    pcIdx  = 0
    frameBase = 0
    tryHandlers: seq[TryHandler] = @[]
      ## Active `try` regions, innermost last.
    routedValue: Value = nil
      ## Value routed to the current catch entry (`opcRCatchValue` source).
    haltResult: Value = nil
    hasHalt = false
    restoredDst = -1
      ## dst register of the frame `restoreFrame` just popped (-1 = none:
      ## imports and callback dispatches write no result register).
    activationDst = -1
      ## dst register of the resumer activation `restoreCoroActivation`
      ## just popped.
    recPendingTop = -1
    recPendingBack = -1
    recPendingChunk = -1
    recPendingDepth = -1
      ## Fragment candidate armed by the back-edge counter: the
      ## next arrival at recPendingTop in the armed chunk/depth
      ## validates the static pc range top..back and samples slot
      ## kinds there (see `LoopFragment`).

  proc ensureRegs(n: int) =
    if regs.len < n:
      let oldLen = regs.len
      regs.setLen(n)
      for i in oldLen..<n:
        regs[i] = Value(typeId: tyNil)

  for a in args:
    regs.add(a)
  if stepping == nil:
    vm.lastTrace = @[]

  # If stepping a coroutine, override state from the coroutine
  if stepping != nil:
    case stepping.state
    of csSuspended:
      regs = stepping.savedStack
      callStack = stepping.savedCallStack
      pcIdx = stepping.savedPcIdx
      currentChunk = stepping.savedChunk
      co = stepping.savedCachedOps
      cached = co
      frameBase = stepping.savedStackBottom
      script = stepping.script
    of csCreated:
      let p = stepping.callee
      if stepping.savedStack.len > 0:
        regs = stepping.savedStack
        callStack = stepping.savedCallStack
        frameBase = stepping.savedStackBottom
      currentChunk = p.chunk
      co = vm.getCachedOps(currentChunk)
      cached = co
      pcIdx = 0
      script = stepping.script
    else:
      raise newException(ValueError,
        "interpret: cannot step a coroutine in state " & $stepping.state)
    stepping.state = csRunning
  ensureRegs(frameBase + co.frameSize)

  when defined(vancodeJitNim):
    # Main-chunk JIT, mirroring the stack VM: run natively instead of
    # interpreting when the host enabled it (compileMainHook +
    # getOutput) and this entry ran hot. Nil = interpret normally.
    if stepping == nil and vm.preferences.enableHotCodeDetection:
      vm.markHot(startChunk)
      markHotChunkGlobal(startChunk)
    if stepping == nil and script.mainProc != nil and
       script.mainProc.jitForeign != nil:
      # Cached main compile from hot-loop promotion (see JumpBack).
      return script.mainProc.jitForeign(nil, 0)
    if stepping == nil and vm.jit.compileMainHook != nil and
        vm.preferences.enableHotCodeDetection and
        getGlobalHotChunkCount(startChunk) >=
          vm.preferences.hotChunkThreshold:
      let mainFn = vm.jit.compileMainHook(cast[pointer](vm),
        cast[pointer](script), cast[pointer](startChunk))
      if mainFn != nil:
        return mainFn(nil, 0)

  template storeFrame(dstR: int) =
    callStack.add(
      (
        currentChunk: currentChunk,
        cachedOps: co,
        pcIdx: pcIdx,
        stackBottom: frameBase,
        script: script,
        dstReg: dstR
      )
    )

  template restoreFrame() =
    let frame = callStack.pop()
    currentChunk = frame.currentChunk
    script = frame.script
    co = frame.cachedOps
    cached = co
    pcIdx = frame.pcIdx
    frameBase = frame.stackBottom
    restoredDst = frame.dstReg

  template pushCoroActivation(savedRegs: seq[Value], dstR: int) =
    ## Suspend the current activation so a coroutine can run in its place.
    vm.coroFrames.add(
      CoroFrame(
        resumer: vm.activeCoroutine,
        stack: savedRegs,
        callStack: callStack,
        pcIdx: pcIdx,
        chunk: currentChunk,
        co: co,
        stackBottom: frameBase,
        script: script,
        dstReg: dstR
      )
    )

  template restoreCoroActivation() =
    ## Return control to the innermost suspended activation, popping its
    ## frame and remembering its resume `dstReg` in `activationDst`.
    activationDst = -1
    if vm.coroFrames.len == 0:
      vm.activeCoroutine = nil
    else:
      let frame = vm.coroFrames[^1]
      vm.coroFrames.setLen(vm.coroFrames.len - 1)
      regs = frame.stack
      callStack = frame.callStack
      pcIdx = frame.pcIdx
      currentChunk = frame.chunk
      co = frame.co
      cached = co
      frameBase = frame.stackBottom
      script = frame.script
      vm.activeCoroutine = frame.resumer
      activationDst = frame.dstReg

    # Defensive: ensure pcIdx is valid
    if pcIdx < 0 or pcIdx >= co.opcodes.len:
      pcIdx = co.opcodes.len - 1
    # The saved activation is a prefix slice (below the resume args);
    # regrow the resumer frame so the delivery write lands in bounds.
    ensureRegs(frameBase + co.frameSize)

  template reloadChunk(newChunk: Chunk, newScript: Script) =
    # switch to a new chunk and script
    currentChunk = newChunk
    script = newScript
    cached = vm.getCachedOps(currentChunk)
    co = cached
    pcIdx = 0

  template captureVmTrace() =
    ## Snapshot the call stack into `vm.lastTrace` (error paths only).
    if vm.preferences.captureStackTraces:
      var frames: seq[VmTraceFrame] = @[]
      var nm0 = ""
      for pr in script.procs:
        if pr.kind == pkNative and pr.chunk == currentChunk:
          nm0 = pr.name
          break
      if nm0.len == 0:
        nm0 = "main"
      let curOff =
        if pcIdx >= 0 and pcIdx < co.byteOffsets.len: co.byteOffsets[pcIdx]
        else: 0
      let pos0 = currentChunk.lineAt(curOff)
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
        let foff =
          if f.pcIdx >= 0 and f.pcIdx < f.cachedOps.byteOffsets.len:
            f.cachedOps.byteOffsets[f.pcIdx]
          else: 0
        let pos = f.currentChunk.lineAt(foff)
        frames.add((nm, pos.file, pos.ln, pos.col))
      vm.lastTrace = frames

  template defectValue(excName, msg: string): Value =
    ## Handler value for a converted engine defect: the language hook
    ## when set, else the message as a plain string.
    if vm.onDefectValue != nil:
      vm.onDefectValue(excName, msg)
    else:
      initValue(msg)

  template unwindToHandler(v: Value): bool =
    ## Pop the top handler, unwind frames to it, route `v` to the catch
    ## entry (`opcRCatchValue` reads it back), and jump there. The
    ## register file needs no truncation: catch code overwrites temps.
    if tryHandlers.len == 0:
      false
    else:
      let h = tryHandlers.pop()
      captureVmTrace()
      while callStack.len > h.callDepth:
        discard callStack.pop()
      frameBase = h.stackBottom
      if h.chunk != currentChunk:
        reloadChunk(h.chunk, h.script)
      else:
        script = h.script
      let routed = v
      routedValue = routed
      if vm.onRoutedError != nil:
        vm.onRoutedError(routed)
      pcIdx = h.catchOp - 1
      true

  template vmTraceSuffix(): string =
    ## "  at name (file:ln:col)" lines for the last captured trace.
    formatVmTrace(vm.lastTrace)

  template execCall(p: Proc, targetScript: Script, dst, argBase, argc: int) =
    ## Shared direct/indirect call sequence. `continue`s the main loop on
    ## native dispatch (the callee frame becomes current); foreign calls
    ## fall through with the result written to `dst`.
    vm.markHotProc(p)
    when defined(vancodeJitNim):
      # JIT dispatch (whole-proc register compiler, `jit/jit.nim`):
      # compile once at the hot threshold, then run natively through
      # the same `ForeignProc` contract as a foreign call. Checked
      # before the tail-call shape so a compiled self-recursive proc
      # runs its whole tail loop natively.
      if p.kind == pkNative and p.jitForeign == nil and
         vm.jit.compileProcHook != nil and
         vm.preferences.enableHotCodeDetection and
         p.jitCallCount == vm.preferences.hotProcThreshold:
        let hookFn = vm.jit.compileProcHook(cast[pointer](vm),
          cast[pointer](p))
        if hookFn != nil:
          p.jitForeign = hookFn
      if p.kind == pkNative and p.jitForeign != nil:
        let jitResult =
          if argc > 0:
            p.jitForeign(cast[StackView](addr regs[frameBase + argBase]),
              argc)
          else:
            p.jitForeign(nil, 0)
        if p.hasResult:
          regs[frameBase + dst] = jitResult
        # Step over the call (the loop-bottom increment would land on
        # the result-consuming instruction): `continue` at the next
        # opcode, which for tail position is the `opcRReturnVal`
        # reading `dst` — same discipline as the stack VM's JIT path.
        inc(pcIdx)
        continue
    # Tail-call optimization: reuse the current frame when the call is
    # immediately returned (self-recursive shape, as in the stack VM).
    if p.kind == pkNative and p.chunk == currentChunk and
       pcIdx + 1 < co.opcodes.len and co.opcodes[pcIdx + 1] == opcRReturnVal and
       co.regDst(pcIdx + 1) == dst:
      var tailArgs = newSeq[Value](argc)
      for i in 0..<argc:
        tailArgs[i] = regs[frameBase + argBase + i]
      for i in 0..<argc:
        regs[frameBase + i] = tailArgs[i]
      ensureRegs(frameBase + max(co.frameSize, p.paramCount))
      pcIdx = 0
      continue
    case p.kind
    of pkNative:
      storeFrame(dst)
      let calleeBase = frameBase + argBase
      script = targetScript
      currentChunk = p.chunk
      cached = vm.getCachedOps(currentChunk)
      co = cached
      ensureRegs(calleeBase + max(co.frameSize, p.paramCount))
      frameBase = calleeBase
      pcIdx = 0
      continue
    of pkForeign:
      let callResult =
        if argc > 0:
          p.foreign(cast[StackView](addr regs[frameBase + argBase]), argc)
        else:
          p.foreign(nil, 0)
      if vm.pendingCallback != nil:
        let cb = vm.pendingCallback
        vm.pendingCallback = nil
        if p.hasResult:
          regs[frameBase + dst] = callResult
        let cbId = cb.procVal.procId
        let cbScriptStr = cb.procVal.procScript
        var cbScript: Script = nil
        if cbScriptStr == currentChunk.file: cbScript = script
        elif cbScriptStr in script.scripts: cbScript = script.scripts[cbScriptStr]
        elif cbScriptStr in vm.importedModules: cbScript = vm.importedModules[cbScriptStr]
        if cbScript != nil and cbId >= 0 and cbId < cbScript.procs.len:
          let cbProc = cbScript.procs[cbId]
          if cbProc.kind == pkNative:
            storeFrame(dst)
            let cbBase = frameBase + argBase
            script = cbScript
            currentChunk = cbProc.chunk
            cached = vm.getCachedOps(currentChunk)
            co = cached
            ensureRegs(cbBase + max(co.frameSize, cbProc.paramCount))
            frameBase = cbBase
            pcIdx = 0
            continue
      if p.hasResult:
        regs[frameBase + dst] = callResult

  template interpretStep() {.dirty.} =
    # Dirty (verbatim injection): the body keeps the exact name bindings
    # it had inline (`result` still binds to the enclosing proc).
    if pcIdx < 0 or pcIdx >= co.opcodes.len: break

    # Fragment execution: a validated hot loop with a compiled
    # native fragment runs here until its exit conditional fires.
    # Guard failures (-2) fall through to interpreting this lap.
    # Skipped inside try regions (fragment bodies have no calls
    # or throws by construction, and a defect inside would lose
    # its pc) and while stepping coroutines.
    if stepping == nil and tryHandlers.len == 0 and
       vm.jit.compileFragmentHook != nil and co.fragTops.len > 0 and
       pcIdx in co.fragTops:
      let fragKey = (cast[int](currentChunk), pcIdx)
      if vm.loopFragments.hasKey(fragKey):
        let fragPtr = addr vm.loopFragments[fragKey]
        if fragPtr.fn == nil and not fragPtr.failed:
          fragPtr.fn = vm.jit.compileFragmentHook(
            cast[pointer](vm), cast[pointer](script),
            cast[pointer](currentChunk), cast[pointer](fragPtr))
          if fragPtr.fn == nil:
            fragPtr.failed = true
        if fragPtr.fn != nil and
           regs.len >= frameBase + fragPtr.frameSize:
          let fres = fragPtr.fn(
            cast[StackView](addr regs[frameBase]), fragPtr.frameSize)
          if fres != nil and fres.intVal >= 0:
            pcIdx = fres.intVal

    let oc = co.opcodes[pcIdx]

    # Fragment recording: at an armed loop top, validate the
    # static pc range and sample slot kinds. Valid shapes:
    # internal forward jumps and inner back-edges (nested loops,
    # diamonds), one or more exit targets past the back-edge
    # (conditionals or unconditional breaks), no conditional
    # back-edges, no calls-indirect/returns/try/coroutines.
    if recPendingTop >= 0 and pcIdx == recPendingTop and
       currentChunk != nil and
       cast[int](currentChunk) == recPendingChunk and
       callStack.len == recPendingDepth:
      let recTop = recPendingTop
      let recBack = recPendingBack
      let recKey = (recPendingChunk, recTop)
      var fit = recBack > recTop and recBack < co.opcodes.len
      var exitPcs: seq[int] = @[]
      if fit:
        for q in recTop .. recBack:
          let qoc = co.opcodes[q]
          case qoc
          of opcRJumpIfTrue, opcRJumpIfFalse:
            let t = co.jumpTargets[q]
            if t > recBack:
              if t notin exitPcs:
                exitPcs.add(t)
            elif t <= q or t < recTop:
              fit = false
              break
          of opcRJump:
            let t = co.jumpTargets[q]
            if t > recBack:
              if t notin exitPcs:
                exitPcs.add(t)
            elif t == q or t < recTop:
              fit = false
              break
          of opcRJumpBack:
            let t = co.jumpTargets[q]
            if q == recBack:
              if t != recTop:
                fit = false
                break
            elif t < recTop or t >= q:
              fit = false
              break
          of opcRCallI, opcRReturnVal, opcRReturnVoid, opcRHalt,
             opcRTryBegin, opcRThrow, opcRCoroYield, opcRCoroResume,
             opcRCreateCoro, opcRImportModule:
            fit = false
            break
          else:
            discard
      recPendingTop = -1
      if fit and exitPcs.len > 0:
        var kinds = newSeq[int32](co.frameSize)
        for ri in 0 ..< co.frameSize:
          let rv = regs[frameBase + ri]
          kinds[ri] = if rv == nil: tyNil.int32 else: rv.typeId.int32
        vm.loopFragments[recKey] =
          LoopFragment(topPc: recTop, backPc: recBack, exitPcs: exitPcs,
            frameSize: co.frameSize, kinds: kinds)
        if recTop notin co.fragTops:
          co.fragTops.add(recTop)
      else:
        vm.loopFragmentBad[recKey] = true

    # Main opcode dispatch. The `vmInterpretCase` anchor mirrors the
    # stack backend: host branches see `oc`, `co`, `regs`,
    # `frameBase` and the register packing templates.
    extendableCase "vmInterpretCase":
      case oc
      #
      # Loads
      #
      of opcRNoop:
        discard
      of opcRLoadTrue:
        regs[frameBase + co.regDst(pcIdx)] = initValue(true)
      of opcRLoadFalse:
        regs[frameBase + co.regDst(pcIdx)] = initValue(false)
      of opcRLoadNil:
        regs[frameBase + co.regDst(pcIdx)] =
          initObject(co.arg2[pcIdx].uint16, nilObject)
      of opcRLoadJNil:
        regs[frameBase + co.regDst(pcIdx)] = initValue(newJNull())
      of opcRLoadI:
        regs[frameBase + co.regDst(pcIdx)] = initValue(co.arg2[pcIdx])
      of opcRLoadF:
        regs[frameBase + co.regDst(pcIdx)] =
          initValue(cast[float64](co.arg2[pcIdx]))
      of opcRLoadS:
        regs[frameBase + co.regDst(pcIdx)] =
          initValue(co.getArg2Str(pcIdx, currentChunk))
      of opcRLoadPointer:
        regs[frameBase + co.regDst(pcIdx)] =
          initValue(cast[pointer](0), "")
      of opcRLoadG:
        regs[frameBase + co.regDst(pcIdx)] =
          vm.globals[co.getArg2Str(pcIdx, currentChunk)]
      of opcRStoreG:
        vm.globals[co.getArg2Str(pcIdx, currentChunk)] =
          regs[frameBase + co.regDst(pcIdx)]
      of opcRLoadProc:
        regs[frameBase + co.regDst(pcIdx)] =
          initValue(co.arg3[pcIdx].int, co.getArg2Str(pcIdx, currentChunk))
      of opcRMove:
        regs[frameBase + co.regDst(pcIdx)] =
          regs[frameBase + co.regA(pcIdx)]
      #
      # Arithmetic (int lanes read `.intVal` directly, like the stack VM;
      # float lanes promote ints, like the stack VM)
      #
      of opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI:
        let aAI = regs[frameBase + co.regA(pcIdx)].intVal
        let bAI = regs[frameBase + co.regB(pcIdx)].intVal
        let rAI = case oc
          of opcRAddI: aAI + bAI
          of opcRSubI: aAI - bAI
          of opcRMultI: aAI * bAI
          of opcRDivI: aAI div bAI
          of opcRModI: aAI mod bAI
          else: 0
        regs[frameBase + co.regDst(pcIdx)] = initValue(rAI)
      of opcRAddF, opcRSubF, opcRMultF, opcRDivF:
        let aAF = regs[frameBase + co.regA(pcIdx)]
        let bAF = regs[frameBase + co.regB(pcIdx)]
        let av = if aAF.typeId == tyInt: aAF.intVal.float else: aAF.floatVal
        let bv = if bAF.typeId == tyInt: bAF.intVal.float else: bAF.floatVal
        let rAF = case oc
          of opcRAddF: av + bv
          of opcRSubF: av - bv
          of opcRMultF: av * bv
          of opcRDivF: av / bv
          else: 0.0
        regs[frameBase + co.regDst(pcIdx)] = initValue(rAF)
      of opcRNegI:
        regs[frameBase + co.regDst(pcIdx)] =
          initValue(-regs[frameBase + co.regA(pcIdx)].intVal)
      of opcRNegF:
        regs[frameBase + co.regDst(pcIdx)] =
          initValue(-regs[frameBase + co.regA(pcIdx)].floatVal)
      of opcRInvB:
        regs[frameBase + co.regDst(pcIdx)] =
          initValue(not regs[frameBase + co.regA(pcIdx)].boolVal)
      of opcRInc:
        let r = frameBase + co.regDst(pcIdx)
        regs[r] = initValue(regs[r].intVal + 1)
      of opcRDec:
        let r = frameBase + co.regDst(pcIdx)
        regs[r] = initValue(regs[r].intVal - 1)
      #
      # Comparisons / strings
      #
      of opcREqB:
        regs[frameBase + co.regDst(pcIdx)] = initValue(
          regs[frameBase + co.regA(pcIdx)].boolVal ==
          regs[frameBase + co.regB(pcIdx)].boolVal)
      of opcREqI:
        regs[frameBase + co.regDst(pcIdx)] = initValue(
          regs[frameBase + co.regA(pcIdx)].intVal ==
          regs[frameBase + co.regB(pcIdx)].intVal)
      of opcRLessI:
        regs[frameBase + co.regDst(pcIdx)] = initValue(
          regs[frameBase + co.regA(pcIdx)].intVal <
          regs[frameBase + co.regB(pcIdx)].intVal)
      of opcRGreaterI:
        regs[frameBase + co.regDst(pcIdx)] = initValue(
          regs[frameBase + co.regA(pcIdx)].intVal >
          regs[frameBase + co.regB(pcIdx)].intVal)
      of opcREqF, opcRLessF, opcRGreaterF:
        let aCF = regs[frameBase + co.regA(pcIdx)]
        let bCF = regs[frameBase + co.regB(pcIdx)]
        let av = if aCF.typeId == tyInt: aCF.intVal.float else: aCF.floatVal
        let bv = if bCF.typeId == tyInt: bCF.intVal.float else: bCF.floatVal
        let rCF = case oc
          of opcREqF: av == bv
          of opcRLessF: av < bv
          else: av > bv
        regs[frameBase + co.regDst(pcIdx)] = initValue(rCF)
      of opcREqS:
        regs[frameBase + co.regDst(pcIdx)] = initValue(
          strFlat(regs[frameBase + co.regA(pcIdx)]) ==
          strFlat(regs[frameBase + co.regB(pcIdx)]))
      of opcRConcatStr:
        let aCS = regs[frameBase + co.regA(pcIdx)]
        let bCS = regs[frameBase + co.regB(pcIdx)]
        var resultCS = strConcatValues(aCS, bCS)
        if aCS != nil and bCS != nil and aCS.typeId == tyString and
           bCS.typeId == tyString:
          strCombineMeta(resultCS, aCS, bCS)
        regs[frameBase + co.regDst(pcIdx)] = resultCS
      #
      # Arrays / objects / JSON / dynamic shapes
      #
      of opcRConstrArray:
        let count = co.arg2[pcIdx].int
        var arr = initArray(count)
        if count > 0:
          let first = frameBase + co.regA(pcIdx)
          for i in 0..<count:
            arr.objectVal.fields[i] = regs[first + i].toStorage
          arrKindRecompute(arr.objectVal)
        regs[frameBase + co.regDst(pcIdx)] = arr
      of opcRConstrObj:
        let count = co.arg2[pcIdx].int
        var obj = initObject(tyObjectStorage, count)
        if count > 0:
          let first = frameBase + co.regA(pcIdx)
          let keys = co.strKeys[pcIdx]
          for i in 0 ..< count:
            if i < keys.len:
              obj.objectVal.keys.add(currentChunk.strings[keys[i]])
            obj.objectVal.fields[i] = regs[first + i].toStorage
          arrKindRecompute(obj.objectVal)
        regs[frameBase + co.regDst(pcIdx)] = obj
      of opcRGetF:
        let recvGF = regs[frameBase + co.regA(pcIdx)]
        regs[frameBase + co.regDst(pcIdx)] =
          recvGF.objectVal.fields[co.arg2[pcIdx].int].toValue
      of opcRSetF:
        storeFieldValue(regs[frameBase + co.regDst(pcIdx)], co.arg2[pcIdx].int,
                        regs[frameBase + co.regA(pcIdx)])
      of opcRGetI:
        let idxGI = regs[frameBase + co.arg2[pcIdx].int].intVal
        let recvGI = regs[frameBase + co.regA(pcIdx)]
        regs[frameBase + co.regDst(pcIdx)] =
          recvGI.objectVal.fields[idxGI].toValue
      of opcRSetI:
        let idxSI = regs[frameBase + co.regA(pcIdx)].intVal
        storeFieldValue(regs[frameBase + co.regDst(pcIdx)], idxSI.int,
                        regs[frameBase + co.arg2[pcIdx].int])
      of opcRGetJ:
        let keyGJ = regs[frameBase + co.arg2[pcIdx].int]
        let objGJ = regs[frameBase + co.regA(pcIdx)]
        var jsonValue: JsonNode
        case keyGJ.typeId
        of tyInt:
          jsonValue = objGJ.jsonVal[keyGJ.intVal.int]
        of tyString:
          jsonValue = objGJ.jsonVal[strFlat(keyGJ)]
        else: discard
        regs[frameBase + co.regDst(pcIdx)] = initValue(jsonValue)
      of opcRSetJ:
        let valSJ = regs[frameBase + co.arg2[pcIdx].int]
        let keySJ = regs[frameBase + co.regA(pcIdx)]
        let recvSJ = regs[frameBase + co.regDst(pcIdx)]
        if recvSJ == nil or recvSJ.typeId != tyJsonStorage or
           recvSJ.jsonVal == nil:
          raise newException(FieldDefect, "opcRSetJ on non-JSON value")
        let jv = recvSJ.jsonVal
        if jv.kind == JObject:
          let (ok, k) = dynObjectKey(keySJ)
          if not ok:
            raise newException(FieldDefect, "opcRSetJ: invalid object key")
          jv[k] = jsonOfValue(valSJ)
        elif jv.kind == JArray:
          let (ok, n) = dynArrayPos(keySJ)
          if not ok or n < 0 or n >= jv.len:
            raise newException(IndexDefect,
              "opcRSetJ: array index out of range")
          jv.elems[n.int] = jsonOfValue(valSJ)
        else:
          raise newException(FieldDefect, "opcRSetJ on non-container JSON")
      of opcRGetDyn:
        regs[frameBase + co.regDst(pcIdx)] = dynGetProp(
          regs[frameBase + co.regA(pcIdx)],
          regs[frameBase + co.arg2[pcIdx].int])
      of opcRSetDyn:
        regs[frameBase + co.regDst(pcIdx)] = dynSetProp(
          regs[frameBase + co.regA(pcIdx)],
          regs[frameBase + co.regB(pcIdx)],
          regs[frameBase + co.arg2[pcIdx].int])
      of opcRDynOp:
        let opId = DynOpId(co.arg2[pcIdx].int)
        if opId.int < dopNeg.int:
          regs[frameBase + co.regDst(pcIdx)] = dynBinaryOp(opId,
            regs[frameBase + co.regA(pcIdx)],
            regs[frameBase + co.regB(pcIdx)])
        else:
          regs[frameBase + co.regDst(pcIdx)] = dynUnaryOp(opId,
            regs[frameBase + co.regA(pcIdx)])
      of opcRPatOp:
        let opId = PatOpId(co.arg2[pcIdx].int)
        if opId.int < popArrTail.int:
          regs[frameBase + co.regDst(pcIdx)] = dynPatOp(opId,
            regs[frameBase + co.regA(pcIdx)], nil)
        else:
          regs[frameBase + co.regDst(pcIdx)] = dynPatOp(opId,
            regs[frameBase + co.regA(pcIdx)],
            regs[frameBase + co.regB(pcIdx)])
      #
      # Modules
      #
      of opcRImportModule:
        let chunkPath = co.getArg2Str(pcIdx, currentChunk)
        let other = script.scripts[chunkPath]
        storeFrame(-1)
        let importedBase = frameBase + co.frameSize
        inc(vm.lvl) # increase module import level
        reloadChunk(other.mainChunk, other)
        ensureRegs(importedBase + co.frameSize)
        frameBase = importedBase
        continue # jump to new chunk
      #
      # Control flow
      #
      of opcRJump:
        let tgt = co.jumpTargets[pcIdx]
        if tgt >= 0: pcIdx = tgt - 1
      of opcRJumpIfTrue:
        let val = regs[frameBase + co.regDst(pcIdx)]
        let cond =
          if val == nil: false
          else:
            case val.typeId
            of tyBool: val.boolVal
            of tyJsonStorage:
              val.jsonVal != nil and val.jsonVal.kind == JBool and val.jsonVal.bVal
            else: false
        if cond:
          let tgt = co.jumpTargets[pcIdx]
          if tgt >= 0:
            pcIdx = tgt - 1
      of opcRJumpIfFalse:
        let val = regs[frameBase + co.regDst(pcIdx)]
        let cond =
          if val == nil: false
          else:
            case val.typeId
            of tyBool: val.boolVal
            of tyJsonStorage:
              val.jsonVal != nil and val.jsonVal.kind == JBool and val.jsonVal.bVal
            else: false
        if not cond:
          let tgt = co.jumpTargets[pcIdx]
          if tgt >= 0:
            pcIdx = tgt - 1
      of opcRJumpBack:
        let tgt = co.jumpTargets[pcIdx]
        let backPcInstr = pcIdx
        if tgt >= 0:
          pcIdx = tgt - 1
          when defined(vancodeJitNim):
            # Hot-loop promotion: count back-edges; at the threshold,
            # compile the enclosing proc natively (dispatch happens
            # at the next call). The current frame keeps interpreting,
            # so results are exact by construction.
            if vm.preferences.enableHotCodeDetection and
               vm.jit.compileProcHook != nil:
              let key = (cast[int](currentChunk), tgt)
              vm.loopHotCounts[key] =
                vm.loopHotCounts.getOrDefault(key) + 1
              if vm.loopHotCounts[key] ==
                  vm.preferences.hotLoopThreshold:
                var promoted = false
                for p in script.procs:
                  if p.kind == pkNative and
                     p.chunk == currentChunk and p.jitForeign == nil:
                    let fn = vm.jit.compileProcHook(
                      cast[pointer](vm), cast[pointer](p))
                    if fn != nil:
                      p.jitForeign = fn
                    promoted = true
                    break
                if not promoted and currentChunk == script.mainChunk and
                   vm.jit.compileMainHook != nil and
                   (script.mainProc == nil or
                    script.mainProc.jitForeign == nil):
                  # Main-chunk loop: compile the whole main chunk and
                  # cache it on `script.mainProc`; the interpret()
                  # entry dispatch runs it natively from the next run.
                  let mainFn = vm.jit.compileMainHook(
                    cast[pointer](vm), cast[pointer](script),
                    cast[pointer](currentChunk))
                  if mainFn != nil and script.mainProc != nil:
                    script.mainProc.jitForeign = mainFn
                # Arm fragment recording for the next lap at this top
                # (validated straight-line laps only; see LoopFragment).
                let fragKey = (cast[int](currentChunk), tgt)
                if not vm.loopFragments.hasKey(fragKey) and
                   not vm.loopFragmentBad.getOrDefault(fragKey):
                  recPendingTop = tgt
                recPendingBack = backPcInstr
                recPendingChunk = cast[int](currentChunk)
                recPendingDepth = callStack.len
      of opcRTryBegin:
        # Push a handler: resolve the u16 catch distance to an op index
        # (binary search over ascending byte offsets).
        let dist = co.arg2[pcIdx].int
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
          raise newException(ValueError, "opcRTryBegin: bad catch target")
        tryHandlers.add((catchOp: targetOp, stackLen: 0,
          callDepth: callStack.len, stackBottom: frameBase,
          chunk: currentChunk, script: script))
      of opcRTryEnd:
        # Codegen balances every begin; tolerate strays.
        if tryHandlers.len > 0:
          discard tryHandlers.pop()
      of opcRThrow:
        let thrownVal = regs[frameBase + co.regDst(pcIdx)]
        if not unwindToHandler(thrownVal):
          captureVmTrace()
          raise newException(CatchableError,
            throwDisplay(thrownVal) & vmTraceSuffix())
      of opcRCatchValue:
        regs[frameBase + co.regDst(pcIdx)] = routedValue
      #
      # Calls
      #
      of opcRCallD:
        let dst = co.regDst(pcIdx)
        let argBase = co.regA(pcIdx)
        let argc = (co.arg3[pcIdx] and 0xFF).int
        let procId = co.arg2[pcIdx].int
        var targetScript: Script
        var p: Proc
        if co.callSites[pcIdx].resolved:
          targetScript = co.callSites[pcIdx].target
          p = co.callSites[pcIdx].targetProc
        else:
          let chunkPath = currentChunk.strings[(co.arg3[pcIdx] shr 16).uint16]
          targetScript =
            if chunkPath == currentChunk.file: script
            else:
              if chunkPath in script.scripts:
                script.scripts[chunkPath]
              else:
                if chunkPath in vm.importedModules:
                  vm.importedModules[chunkPath]
                elif procId >= 0 and procId < script.procs.len:
                  script
                else:
                  raise newException(ValueError,
                    "opcRCallD: target module not found: " & chunkPath)
          if procId < 0 or procId >= targetScript.procs.len:
            raise newException(ValueError,
              "opcRCallD: proc " & $procId & " not found in '" & chunkPath &
              "' (" & $targetScript.procs.len & " procs)")
          p = targetScript.procs[procId]
          co.callSites[pcIdx].target = targetScript
          co.callSites[pcIdx].targetProc = p
          if p.kind == pkNative and p.chunk != nil:
            co.callSites[pcIdx].calleeOps = vm.getCachedOps(p.chunk)
          co.callSites[pcIdx].resolved = true
        execCall(p, targetScript, dst, argBase, argc)
      of opcRCallI:
        let dst = co.regDst(pcIdx)
        let calleeReg = co.regA(pcIdx)
        let argBase = co.arg2[pcIdx].int
        let argc = co.arg3[pcIdx].int
        let procVal = regs[frameBase + calleeReg]
        if procVal.typeId != tyProc:
          raise newException(ValueError, "opcRCallI: expected a proc value")
        let pId = procVal.procVal.procId
        let pScript = procVal.procVal.procScript
        var targetScript: Script = nil
        if pScript == currentChunk.file: targetScript = script
        elif pScript in script.scripts: targetScript = script.scripts[pScript]
        elif pScript in vm.importedModules: targetScript = vm.importedModules[pScript]
        elif pId >= 0 and pId < script.procs.len:
          targetScript = script
        if targetScript == nil or pId < 0 or pId >= targetScript.procs.len:
          raise newException(ValueError, "opcRCallI: target proc not found")
        let p = targetScript.procs[pId]
        execCall(p, targetScript, dst, argBase, argc)
      of opcRReturnVal:
        let rv = regs[frameBase + co.regDst(pcIdx)]
        if stepping != nil:
          stepping.state = csCompleted
          stepping.result = rv
          return rv
        if callStack.len == 0:
          if vm.activeCoroutine != nil:
            let coro = vm.activeCoroutine
            coro.state = csCompleted
            coro.result = rv
            restoreCoroActivation()
            if activationDst >= 0:
              regs[frameBase + activationDst] = rv
          else:
            return rv
        else:
          restoreFrame()
          if restoredDst >= 0:
            regs[frameBase + restoredDst] = rv
      of opcRReturnVoid:
        if stepping != nil:
          stepping.state = csCompleted
          stepping.result = Value(typeId: tyNil)
          return Value(typeId: tyNil)
        if callStack.len == 0 and vm.activeCoroutine != nil:
          let coro = vm.activeCoroutine
          coro.state = csCompleted
          coro.result = Value(typeId: tyNil)
          restoreCoroActivation()
          if activationDst >= 0:
            regs[frameBase + activationDst] = Value(typeId: tyNil)
        elif callStack.len == 0:
          return Value(typeId: tyNil)
        else:
          restoreFrame()
      #
      # Coroutines
      #
      of opcRCreateCoro:
        let pid = co.arg2[pcIdx].int
        if pid < 0 or pid >= script.procs.len:
          raise newException(ValueError,
            "opcRCreateCoro: invalid proc id " & $pid)
        let p = script.procs[pid]
        if p.kind != pkNative:
          raise newException(ValueError,
            "opcRCreateCoro: only native procs can be used as coroutines")
        let coro = Coroutine(state: csCreated, callee: p, script: script)
        regs[frameBase + co.regDst(pcIdx)] =
          initValue[Coroutine](tyCoroutine, coro)
      of opcRCoroResume:
        let dst = co.regDst(pcIdx)
        let coroR = co.regA(pcIdx)
        let argBase = co.arg2[pcIdx].int
        let argc = co.arg3[pcIdx].int
        let coroVal = regs[frameBase + coroR]
        if coroVal.typeId != tyCoroutine:
          raise newException(ValueError,
            "opcRCoroResume: expected a coroutine value, got typeId " & $coroVal.typeId)
        if coroVal.objectVal == nil or coroVal.objectVal.foreign.data == nil:
          raise newException(ValueError,
            "opcRCoroResume: invalid coroutine value")
        let coro = cast[Coroutine](coroVal.objectVal.foreign.data)
        case coro.state
        of csCreated:
          let paramCount = coro.callee.paramCount
          if argc < paramCount:
            raise newException(ValueError,
              "opcRCoroResume: not enough arguments for coroutine" &
              " (need " & $paramCount & ", have " & $argc & ")")
          pushCoroActivation(regs[0..<frameBase + argBase], dst)
          vm.activeCoroutine = coro
          var coroRegs = newSeqOfCap[Value](VMInitialPreallocatedStackSize)
          for i in 0..<paramCount:
            coroRegs.add(regs[frameBase + argBase + i])
          regs = coroRegs
          frameBase = 0
          callStack = newSeqOfCap[CallFrame](256)
          let p = coro.callee
          script = coro.script
          currentChunk = p.chunk
          cached = vm.getCachedOps(currentChunk)
          co = cached
          ensureRegs(co.frameSize)
          pcIdx = 0
          coro.state = csRunning
          continue
        of csSuspended:
          pushCoroActivation(regs, dst)
          regs = coro.savedStack
          callStack = coro.savedCallStack
          pcIdx = coro.savedPcIdx
          currentChunk = coro.savedChunk
          co = coro.savedCachedOps
          cached = co
          frameBase = coro.savedStackBottom
          script = coro.script
          vm.activeCoroutine = coro
          coro.state = csRunning
          continue
        of csRunning:
          raise newException(ValueError,
            "opcRCoroResume: coroutine is already running")
        of csCompleted, csErrored:
          raise newException(ValueError,
            "opcRCoroResume: coroutine is already completed")
      of opcRCoroYield:
        let val = regs[frameBase + co.regDst(pcIdx)]
        if stepping != nil:
          stepping.savedStack = regs
          stepping.savedCallStack = callStack
          stepping.savedPcIdx = pcIdx + 1
          stepping.savedChunk = currentChunk
          stepping.savedCachedOps = co
          stepping.savedStackBottom = frameBase
          stepping.state = csSuspended
          stepping.result = val
          return val
        if vm.activeCoroutine == nil:
          raise newException(ValueError,
            "opcRCoroYield: yield outside of a coroutine")
        let coro = vm.activeCoroutine
        coro.savedStack = regs
        coro.savedCallStack = callStack
        coro.savedPcIdx = pcIdx + 1
        coro.savedChunk = currentChunk
        coro.savedCachedOps = co
        coro.savedStackBottom = frameBase
        coro.state = csSuspended
        restoreCoroActivation()
        if activationDst >= 0:
          regs[frameBase + activationDst] = val
      of opcRHalt:
        let src = co.regDst(pcIdx)
        let hv =
          if src == 0xFFFF: Value(typeId: tyNil)
          else: regs[frameBase + src]
        if stepping != nil:
          stepping.state = csCompleted
          stepping.result = hv
          return hv
        if vm.lvl == 0:
          haltResult = hv
          hasHalt = true
          break # top-level halt
        else:
          restoreFrame()
          dec(vm.lvl)
      else: discard # unhandled opcode (should not happen if parser is correct)
    inc(pcIdx)

  # Main execution loop. Dispatch lives in `interpretStep` so the guarded
  # path can wrap one iteration: with an active `try` region, Nim errors
  # convert to handler jumps; otherwise the bare step runs.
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
    stepping.result = if hasHalt: haltResult else: Value(typeId: tyNil)
    return stepping.result

  if hasHalt:
    return haltResult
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