# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Type definitions for the trace-based JIT subsystem. Defines the trace
## lifecycle states (`tsIdle`, `tsPending`, `tsRecording`, `tsPaused`,
## `tsCompiled`), the `TraceBuffer` for recording instruction sequences, and
## `Snapshot` for capturing local variable state at guard points.

type
  TraceState* = enum
    tsIdle
    tsPending
    tsRecording
    tsPaused
    tsCompiled

  Snapshot* = object
    pc*: int
    localsOff*: int
    numLocals*: int

  TraceBuffer* = ref object
    pcs*: seq[int]
    anchorPc*: int
    numLocals*: int
    snapshots*: seq[Snapshot]
    cached*: pointer    # raw CachedOps pointer
    chunk*: pointer     # raw Chunk pointer (for string table access)
    selfProcId*: int    # procId for self-recursive call detection (-1 = none)
    selfParamCount*: int  # param count for self-recursive calls
    selfHasResult*: bool  # whether a self-call leaves a result behind
    initLocalKinds*: seq[int32]  # steady-state local types sampled at
      ## recording completion (loop-top): seeds the compilers' type
      ## analysis so loop-carried locals (e.g. floats holding raw bits
      ## from the previous lap) compile with precise kinds instead of
      ## `unknown`, which cannot resolve bit-cast slots. Stored as
      ## `TypeId`s (`tyAny` = unknown).
    entryTypes*: seq[int32]      # actual TypeId per local at loop top
      ## (unlike initLocalKinds, no int/bool/float/any collapse). Used
      ## by the entry guard and to pick which locals need tag refresh.
    failKind*: TraceFailKind  # set by compileTrace on failure (tfNone = ok)
    hoistedGlobals*: seq[string]  # loop-carried int/float globals kept
      ## in hidden native-frame slots (past numLocals) instead of
      ## bridging the live table per lap. Filled by compileTraceNim;
      ## empty unless every write site provably stores the recorded
      ## kind and every call in the trace is foreign (user calls read
      ## the live table and would observe stale hoisted copies, so
      ## they fail the trace back to exact bridged globals). The VM
      ## guards the entry type per recorded kind and syncs in/out per
      ## trace run.
    hoistedKinds*: seq[int32]  # entry TypeId per hoisted global,
      ## parallel to hoistedGlobals (int or float only). Sampled at
      ## compile start (steady state); verified against every pop at
      ## emission (a mixed-kind recorded path retries unhoisted) and
      ## re-validated at every trace entry.
    inlineFrameMax*: int  # scratch native-frame slots past the hoisted
      ## region for inlined leaf calls, shared by all inline sites in the
      ## trace (each site reuses [base .. base+inlineFrameMax) sequentially;
      ## values never carry across sites). Filled by compileTraceNim as the
      ## max frame need over inlined sites (0 when nothing inlined).
    spillKinds*: seq[int32]  # walk kinds at the loop back-edge, filled
      ## by compileTraceNim (flow-sensitive end-of-body state). The side
      ## exit spills the native frame with these — NOT the entry kinds:
      ## a mid-run flip (the reason for exiting) means the entry kinds
      ## no longer decode the live slots (e.g. raw float bits under an
      ## int-recorded slot read back as garbage int).

  TraceExitReason* = enum
    terNormal
    terGuardFail

  TraceFailKind* = enum
    ## Why a trace compile failed. Opcode/resource failures are stable
    ## across recordings of the same loop (same body), so the VM may
    ## permanently stop retrying them. Shape failures depend on which
    ## branch paths a recording window happened to capture, so a later
    ## window may still compile: never mark those.
    tfNone
    tfOpcode
    tfShape
    tfResource
