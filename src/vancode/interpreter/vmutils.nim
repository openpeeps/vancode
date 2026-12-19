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

import std/[tables, hashes]
import ./chunk, ./value
import ./jit/trace_cache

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
