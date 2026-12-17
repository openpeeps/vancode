# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Cache for compiled trace entries. Maps `(anchorPc, chunk)` pairs to their
## native code buffer, enabling fast lookup and reuse of previously compiled
## hot loop traces.
import std/tables

import ../chunk
import ./trace_types

type
  TraceEntry* = object
    code*: pointer
    codeSize*: int
    anchorPc*: int
    numLocals*: int
    chunk*: pointer
    entryKinds*: seq[int32]
      ## Sampled local kinds at recording time (tyInt/tyBool/tyFloat/
      ## tyAny). The interpreter only enters this trace while the live
      ## locals still sample to the same kinds.
    spillKinds*: seq[int32]
      ## Walk kinds at the loop back-edge (flow-sensitive end-of-body
      ## state). The side-exit spill decodes raw native slots with
      ## these — not the entry kinds, which no longer apply after the
      ## mid-run flip that triggered the exit.
    hoisted*: seq[string]
      ## Loop-carried int/float globals mapped to hidden frame slots
      ## [numLocals .. numLocals+hoisted.len). Synced from the live
      ## globals table on entry (kind-guarded) and written back on exit.
    hoistedKinds*: seq[int32]
      ## Entry TypeId per hoisted global, parallel to `hoisted`
      ## (int or float only). Decodes the raw frame slots on exit
      ## and side-exit spill.
    inlineSlots*: int = 0
      ## Scratch native-frame slots past the hoisted region for inlined
      ## leaf calls: [numLocals+hoisted.len .. +inlineSlots). Zeroed on
      ## entry (deterministic like a fresh method frame); dead after each
      ## inline completes, so the exit write-back ignores them.

const maxTraceWork* = 100_000
  ## Bounds total recorded-but-uncompilable operations per anchor. A loop
  ## whose windows never compile (one-sided branches, nesting) stops being
  ## re-recorded after this much futile work — while phased loops (rare
  ## paths every N laps) accumulate far less and still compile on their
  ## diamond window. Attempt counts alone cannot tell these apart.

const maxConsecutiveTraceExits* = 64
  ## Bounds consecutive mid-run side exits per anchor. A trace whose
  ## recorded path diverges every lap (per-iteration branch flips)
  ## pays enter+spill+resume overhead per lap and loses to the plain
  ## interpreter; after this many exits with no full lap in between
  ## the anchor is marked failed. Any full lap resets the count, so
  ## traces that exit only on rare type flips are unaffected.

type
  TraceCache* = ref object
    entries*: Table[(int, pointer), TraceEntry]
    traceWork*: Table[(int, pointer), int]
    sideExits*: Table[(int, pointer), int]

proc newTraceCache*(): TraceCache =
  TraceCache(entries: initTable[(int, pointer), TraceEntry](),
    traceWork: initTable[(int, pointer), int](),
    sideExits: initTable[(int, pointer), int]())

proc have*(cache: TraceCache, pc: int, chunk: pointer): bool =
  ## Runnable entry only: failed-loop markers (`code == nil`, see
  ## `addFailed`) are invisible here so the execute path never sees them.
  cache.entries.hasKey((pc, chunk)) and
    cache.entries[(pc, chunk)].code != nil

proc haveFailed*(cache: TraceCache, pc: int, chunk: pointer): bool =
  cache.entries.hasKey((pc, chunk)) and
    cache.entries[(pc, chunk)].code == nil

proc probe*(cache: TraceCache, pc: int, chunk: pointer): int =
  ## Single-lookup gate probe for the hot back-edge path: 1 = runnable
  ## entry, 2 = marked failed, 0 = unknown. Missing keys and failed
  ## markers both read `code == nil`; they are told apart by the stored
  ## anchor (failed markers echo the queried anchor back).
  let e = cache.entries.getOrDefault((pc, chunk),
    TraceEntry(code: nil, codeSize: 0, anchorPc: -1, numLocals: 0,
      chunk: nil))
  if e.code != nil: 1
  elif e.anchorPc == pc and e.chunk == chunk: 2
  else: 0

proc get*(cache: TraceCache, pc: int, chunk: pointer): TraceEntry =
  cache.entries[(pc, chunk)]

proc add*(cache: TraceCache, entry: TraceEntry) =
  cache.entries[(entry.anchorPc, entry.chunk)] = entry

proc addFailed*(cache: TraceCache, anchorPc: int, chunk: pointer) =
  ## Negative marker for a loop whose compile failure is stable across
  ## recordings (unsupported opcode, resource exhaustion). Stored in the
  ## same table so the hot-loop gate skips re-recording it; `code == nil`
  ## marks failure. Shape failures are never marked (see TraceFailKind).
  cache.entries[(anchorPc, chunk)] = TraceEntry(code: nil, codeSize: 0,
    anchorPc: anchorPc, numLocals: 0, chunk: chunk)

proc noteTraceWork*(cache: TraceCache, anchorPc: int, chunk: pointer,
    pcs: int): bool =
  ## Add one failed window's operation count; returns true when the anchor
  ## just exceeded the futile-work budget and should be marked failed.
  let k = (anchorPc, chunk)
  let n = cache.traceWork.getOrDefault(k, 0) + pcs
  cache.traceWork[k] = n
  result = n >= maxTraceWork

proc noteTraceExit*(cache: TraceCache, anchorPc: int, chunk: pointer): bool =
  ## Count one consecutive mid-run side exit; returns true when the
  ## consecutive-exit budget is exhausted and the anchor should be
  ## marked failed (see `maxConsecutiveTraceExits`).
  let k = (anchorPc, chunk)
  let n = cache.sideExits.getOrDefault(k, 0) + 1
  cache.sideExits[k] = n
  result = n >= maxConsecutiveTraceExits

proc noteTraceSuccess*(cache: TraceCache, anchorPc: int, chunk: pointer) =
  ## A trace run completed a full lap without exiting: reset the
  ## consecutive-exit count for the anchor.
  cache.sideExits.del((anchorPc, chunk))
