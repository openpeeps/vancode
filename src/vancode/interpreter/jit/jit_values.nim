# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Native-stack value convention shared by the VM and the JIT compilers.
##
## The JIT native stack is a plain int64 stack, invisible to the GC:
## - ints/bools travel raw (int64 / 0-or-1),
## - every other `Value` travels as a tagged ring index (high 32 bits =
##   epoch, low 12 = ring slot) into a GC-rooted global ring.
## Epoch tagging lets consumers tell raw ints apart from indices
## (`jitTryUnroot`) instead of guessing. This module is a leaf (imports
## only `value`) so both `vm` and `jit/compiler_bridge` can use it
## without import cycles.
import ../value

const jitValueRingSize* = 16384
  ## Rooting ring for tagged values in native transit. Sized for a full
  ## trace lap of host-call results: traces refresh their tagged locals
  ## at every back-edge, so a tag only has to survive one lap of churn.
const jitRingMask* = 0x3FFF
  ## Low bits selecting the ring slot inside a tagged index. Emitters bake
  ## this into `and` guards; it must match `jitRootValue`/`jitUnrootValue`.
var jitValueRing: array[jitValueRingSize, Value]
var jitRingEpoch: array[jitValueRingSize, uint32]
var jitValueRingPos = 0
const jitEpochStart* = 1'u32 shl 24
  ## First issued epoch. Epochs must never be small: a raw int64 slot
  ## whose high32 equals a live slot epoch (and whose low bits index
  ## that slot) is indistinguishable from a genuine tag. Starting at
  ## 16M keeps every sane raw value (all ints below 2^56, denormals)
  ## permanently uncollidable — notably small-high32 constants like
  ## 2^32 (high32 1, slot 0), which otherwise deterministically
  ## resolved to slot 0's first root (e.g. `x / 4294967296` in a
  ## method-compiled proc read a stale quotient as its divisor).
  ## Genuine tags still match by equality; only the magnitude floor
  ## moved. The 0 epoch stays reserved for untagged raw ints.
var jitEpoch: uint32 = jitEpochStart - 1
  ## Predecremented so the first issued epoch is exactly jitEpochStart
  ## (`jitRootValue` increments before use).

proc jitRootValue*(v: Value): int64 {.cdecl, exportc.} =
  ## Root a `Value` for native-stack transit and return its tagged index.
  ## Epoch 0 is never issued (it means "untagged raw int").
  ## `nil` roots as a tagged nil (never raw 0, which reads as int 0).
  inc jitEpoch
  if jitEpoch == 0: inc jitEpoch
  result = ((jitEpoch.uint64 shl 32) or jitValueRingPos.uint64).int64
  jitValueRing[jitValueRingPos] = v
  jitRingEpoch[jitValueRingPos] = jitEpoch
  jitValueRingPos = (jitValueRingPos + 1) mod jitValueRingSize

proc jitUnrootValue*(idx: int64): Value {.cdecl, exportc.} =
  ## Trusted resolve (the producer guaranteed a tagged index).
  result = jitValueRing[(idx.uint64 and jitRingMask).int]

proc jitNilTag*(): int64 {.cdecl, exportc.} =
  ## Nilary fresh-tagged-nil source for native `pushNil` (the emitter
  ## calls it with no live slot to convert, so the root helper's Value
  ## argument cannot be passed through).
  result = jitRootValue(nil)

proc jitTryUnroot*(slot: int64): tuple[v: Value, ok: bool] =
  ## Validated resolve: ok is true iff `slot` is a live tagged index.
  ## Untagged raw ints/bools (and stale slots) report ok == false, in
  ## which case the caller must treat the slot as a raw int64.
  let epoch = (slot.uint64 shr 32).uint32
  let pos = (slot.uint64 and jitRingMask).int
  if epoch != 0 and epoch == jitRingEpoch[pos]:
    result = (jitValueRing[pos], true)
  else:
    result = (nil, false)

proc jitClearRing*() =
  ## Release every rooted Value. Call at generation boundaries, when no
  ## native code from this generation can still run: afterwards any stale
  ## tagged index resolves as invalid (slot epochs are zeroed too).
  ## The epoch counter stays monotonic across clears.
  ## NOTE: plain assignment, never `zeroMem`, here: zeroing traced refs
  ## orphans them without running destructors, leaking every rooted Value.
  for i in 0 ..< jitValueRingSize:
    jitValueRing[i] = nil
  zeroMem(addr jitRingEpoch[0], sizeof(jitRingEpoch))
  jitValueRingPos = 0

proc jitRingBase*(): int64 =
  ## Base address of the root ring (baked into JIT guards as an immediate).
  result = cast[int64](addr jitValueRing[0])

var jitRingSaveStack {.global.}: seq[uint32]
  ## Checkpoints for native-to-native calls (see `jitRingCheckpoint`).
  ## Each compiled-native call pushes the ring watermark on entry; on
  ## return the callee's temporaries are discarded and only the result is
  ## re-rooted. Without this, a deep call tree (e.g. fib) wraps the ring
  ## and invalidates tags still held by ancestor frames (stale tags read
  ## as raw ints, recursing forever into a stack overflow).

proc jitRingSavePos*(): uint32 {.inline.} =
  jitValueRingPos.uint32

proc jitRingRestoreTo*(entryPos: uint32, slot: int64): int64 =
  ## Discard ring temporaries rooted after `entryPos` and re-root `slot`
  ## if it is a live tag. Parent tags below the watermark are untouched.
  let (v, ok) = jitTryUnroot(slot)
  jitValueRingPos = (entryPos mod jitValueRingSize.uint32).int
  if ok:
    result = jitRootValue(v)
  else:
    result = slot

proc jitRingCheckpoint*(): uint32 {.cdecl, exportc.} =
  ## Push the current ring watermark for a native-to-native call.
  result = jitValueRingPos.uint32
  jitRingSaveStack.add(result)

proc jitRingCommit*(slot: int64): int64 {.cdecl, exportc.} =
  ## Pop the watermark pushed by `jitRingCheckpoint`, discard the
  ## callee's temporaries, and re-root a tagged result.
  let entryPos =
    if jitRingSaveStack.len > 0: jitRingSaveStack.pop()
    else: jitValueRingPos.uint32
  result = jitRingRestoreTo(entryPos, slot)

proc jitRingDropCheckpoint*() {.cdecl, exportc.} =
  ## Pop a checkpoint without restoring (tail-call loops: the converted
  ## arg tags stay live as the next lap's params, so there is nothing
  ## to discard — just balance the save stack).
  if jitRingSaveStack.len > 0: discard jitRingSaveStack.pop()

# Per-lap ring compaction (loop back-edges in traces and method
# procs): rooted temporaries otherwise accumulate in the ring until
# overwritten 16k roots later, so a string-building loop retains the
# last window of full intermediate copies (a 100k-append loop peaked
# at gigabytes). Each compactable loop header stores the ring
# position in a per-site lap mark; the back-edge collects the live
# tagged values from the frame slots, releases the segment from the
# previous lap's live region through the current position, and
# re-roots the live values at the segment start. The previous live
# region is only reused when this lap's mark continues exactly where
# the last compaction stopped (same invocation); a fresh or
# recursive invocation whose mark differs clears only its own lap,
# leaving the older live region for its owner (or ring wrap).
# Marks (not a save-stack push/pop) keep early returns/breaks
# balanced by construction: a stale mark is overwritten at the next
# header pass. Compaction is skipped when the segment spans nearly
# a full ring turn, where circular age is ambiguous.
var jitLapMarks: seq[uint32]
var jitLapMarkValid: seq[bool]
var jitLapLiveStart: seq[uint32]
var jitLapLiveEnd: seq[uint32]
var jitLapLiveValid: seq[bool]
var jitLapScratchVals: seq[Value]
var jitLapScratchSlots: seq[int]
var jitLapSiteCounter = 0

proc jitAllocLapSite*(): int32 =
  ## Allocate a lap-compaction site id (compile-time counter; ids are
  ## baked into emitted code as immediates and never reused within a
  ## process, so compiled attempts may allocate freely).
  result = jitLapSiteCounter.int32
  inc jitLapSiteCounter
  if jitLapSiteCounter > jitLapMarks.len:
    jitLapMarks.setLen(jitLapSiteCounter)
    jitLapMarkValid.setLen(jitLapSiteCounter)
    jitLapLiveStart.setLen(jitLapSiteCounter)
    jitLapLiveEnd.setLen(jitLapSiteCounter)
    jitLapLiveValid.setLen(jitLapSiteCounter)

proc jitRingMarkLap*(site: int32) {.cdecl, exportc.} =
  ## Record the current ring position as a loop-lap start.
  if site >= 0 and site.int < jitLapMarks.len:
    jitLapMarks[site.int] = jitValueRingPos.uint32
    jitLapMarkValid[site.int] = true

proc lapCompactCore(slotsPtr: pointer, idxPtr: pointer, n: int32,
    site: int32, indexed: bool) =
  ## Shared body for `jitRingCompactLap` (collect slots [0, n)) and
  ## `jitRingCompactLapIndexed` (collect the slot indices listed at
  ## `idxPtr`): release ring temporaries rooted since the previous
  ## lap's live region, keeping the collected values live: collect
  ## them first (refs keep payloads alive across the clear), clear
  ## the segment, reset the ring position to the segment start, and
  ## re-root the live values into slots. No-op re-mark when the site
  ## never marked or the segment spans nearly a full ring turn.
  ## The indexed form exists because scanning the whole frame every
  ## lap dominates tight loops in large frames; callers list only
  ## slots that may hold tagged roots, which is exactly the set the
  ## full scan could ever re-root.
  if site < 0 or site.int >= jitLapMarks.len:
    return
  if not jitLapMarkValid[site.int]:
    jitRingMarkLap(site)
    return
  let lapStart = jitLapMarks[site.int].int
  let startPos =
    if jitLapLiveValid[site.int] and
        lapStart == jitLapLiveEnd[site.int].int:
      jitLapLiveStart[site.int].int
    else:
      lapStart
  let segLen = (jitValueRingPos - startPos) mod jitValueRingSize
  if segLen > jitValueRingSize - min(4096, jitValueRingSize div 4):
    jitLapMarks[site.int] = jitValueRingPos.uint32
    jitLapLiveValid[site.int] = false
    return
  let slots = cast[ptr UncheckedArray[int64]](slotsPtr)
  let idxs = cast[ptr UncheckedArray[int32]](idxPtr)
  # Reused scratch (the bridge never callbacks, so nesting cannot
  # interleave): avoids two heap allocations per compacted lap.
  jitLapScratchVals.setLen(0)
  jitLapScratchSlots.setLen(0)
  for j in 0 ..< n.int:
    let i = if indexed: idxs[j].int else: j
    let (v, ok) = jitTryUnroot(slots[i])
    if ok:
      jitLapScratchVals.add(v)
      jitLapScratchSlots.add(i)
  var p = startPos
  for k in 0 ..< segLen:
    jitValueRing[p] = nil
    jitRingEpoch[p] = 0
    p = (p + 1) mod jitValueRingSize
  jitValueRingPos = startPos
  for j, v in jitLapScratchVals:
    slots[jitLapScratchSlots[j]] = jitRootValue(v)
  jitLapScratchVals.setLen(0)
  jitLapScratchSlots.setLen(0)
  jitLapLiveStart[site.int] = startPos.uint32
  jitLapLiveEnd[site.int] = jitValueRingPos.uint32
  jitLapLiveValid[site.int] = true
  jitLapMarks[site.int] = jitValueRingPos.uint32

proc jitRingCompactLap*(slotsPtr: pointer, count: int32,
    site: int32) {.cdecl, exportc.} =
  lapCompactCore(slotsPtr, nil, count, site, false)

proc jitRingCompactLapIndexed*(slotsPtr: pointer, idxPtr: pointer,
    nIdx: int32, site: int32) {.cdecl, exportc.} =
  ## As `jitRingCompactLap`, but the collect scan visits only the
  ## tagged-capable frame slots listed (immortal int32 array) at
  ## `idxPtr`. Segment clearing and re-marking are identical.
  lapCompactCore(slotsPtr, idxPtr, nIdx, site, true)

proc jitClearRingSaves*() =
  jitRingSaveStack.setLen(0)

var jitByteCharTags*: array[256, int64]
  ## Cached ring tags for jitBoxByteStr's interned 1-char strings.
  ## Entries validate by epoch at every use: lap compaction may
  ## clear a tag's ring slot, after which the entry is re-rooted
  ## on next box. Baked into inline GetDyn string lanes by
  ## address (jitByteCharTagsBase).

proc jitByteCharTagsBase*(): int64 =
  cast[int64](addr jitByteCharTags[0])

proc jitRingEpochBase*(): int64 =
  ## Base address of the ring epoch table (baked into JIT guards).
  result = cast[int64](addr jitRingEpoch[0])

proc jitDecodeFloatBits*(slot: int64): float64 {.inline.} =
  ## Decode a raw slot under a float kind. Zero-high32 slots (small
  ## non-negative ints, or +0.0 whose bits convert identically) and
  ## 0xFFFFFFFF-high32 slots (negative int32-range ints) convert instead
  ## of bit-casting: the static kind may be stale (walk-ahead int under
  ## a float walk, or an int arm of a mixed int/float merge), and
  ## bit-casting a small int yields denormal garbage instead of its
  ## value. Anything else is genuine float bits. Resolve-first stays
  ## with callers: only raw slots reach here (a live tag resolves
  ## before this, so even epoch 0xFFFFFFFF cannot misroute).
  ## Denormal float bits with zero high32 convert as huge ints instead,
  ## and exotic NaN payloads with 0xFFFFFFFF high32 convert as negative
  ## ints — both accepted: denormal loop-carried values are essentially
  ## nonexistent, and arithmetic never emits such NaN payloads, while
  ## walk-ahead and merged ints are common.
  let hu = (cast[uint64](slot) shr 32).uint32
  if hu == 0 or hu == 0xFFFFFFFF'u32: float(slot)
  else: cast[float64](slot)

proc jitSlotToValue*(slot: int64, kind: int32): Value =
  ## Resolve one native-stack slot to a `Value` using the compiler-baked
  ## kind tag (a `TypeId`: `tyInt` = raw int, `tyBool` = raw 0/1,
  ## `tyFloat` = raw float bits, anything else = tagged ring index with a
  ## raw-int fallback). Used by the JIT slow bridges so guard failures
  ## reproduce interpreter semantics exactly, including raised defects.
  ## NOTE: an `unknown` slot holding a bool boxes as `tyInt` (raw 0/1 is
  ## ambiguous) — same convention as the `CallD` bridge (`jitUnpackArg`).
  case kind
  of tyBool:
    result = Value(typeId: tyBool, boolVal: slot != 0)
  of tyFloat:
    # Raw ints under a float kind (walk-ahead or merged-join ints)
    # convert; genuine float bits pass through (see jitDecodeFloatBits).
    result = Value(typeId: tyFloat, floatVal: jitDecodeFloatBits(slot))
  of tyInt:
    result = initValue(slot)
  else:
    let (v, ok) = jitTryUnroot(slot)
    if ok: result = v
    else: result = initValue(slot)

proc jitUnpackArg*(slot: int64): Value =
  ## Bridge argument convention: tagged slots resolve to their `Value`,
  ## untagged raw int64s box as `tyInt`. Total (never raises, never nil).
  let (v, ok) = jitTryUnroot(slot)
  if ok: result = v
  else: result = initValue(slot)

proc jitPackSlotValue*(v: Value): int64 =
  ## Container-read convention (GetI/GetF/global pushes): ints stay raw;
  ## nil travels as a tagged nil (raw 0 would read as int 0); bools,
  ## floats and everything else travel as tagged ring indices, so a
  ## consumer with an `unknown` stack kind resolves them by tag. A raw
  ## 0/1 bool is indistinguishable from a raw int to such consumers
  ## (int-falsy branches, int re-boxing), so it must not travel raw.
  if v == nil: return jitRootValue(nil)
  case v.typeId
  of tyInt: result = v.intVal
  else: result = jitRootValue(v)

proc jitPackResult*(callResult: Value, tagAll = false): int64 =
  ## Native-stack result convention: raw int64 for ints/bools, raw
  ## float bits for explicit float returns, tagged ring index for
  ## everything else. `tagAll` is set for `string`/`ref`/`any` returns:
  ## those callers resolve the result with the *trusted* unroot, so even
  ## an int result must arrive tagged (otherwise the int itself would be
  ## read as a ring index).
  ## Nil (JS null/undefined) travels as a tagged nil, never raw 0: raw 0
  ## is indistinguishable from int 0 to `unknown`-kind consumers, which
  ## miscompiles nil (e.g. `nil < 1` read as `0 < 1`). A tagged nil
  ## resolves back to nil through both validated and trusted unroots.
  if callResult == nil: return jitRootValue(nil)
  if tagAll: return jitRootValue(callResult)
  case callResult.typeId
  of tyInt: result = callResult.intVal
  of tyBool: result = callResult.boolVal.ord.int64
  of tyFloat: result = cast[int64](callResult.floatVal)
  else: result = jitRootValue(callResult)

proc jitConvertSlot*(slot: int64, want: int32, have: int32): int64 {.cdecl, exportc.} =
  ## Re-encode one operand from the caller's convention (`have`) to the
  ## callee parameter's declared convention (`want`). Direct self-calls
  ## bypass the proc bridge and its argument normalization, so they use
  ## this instead (e.g. raw float bits from `n - 1` feeding an `any`
  ## parameter must become a tagged Value).
  if want == have: return slot
  let (rv, rok) = jitTryUnroot(slot)
  let v = if rok: rv else: jitSlotToValue(slot, have)
  case want
  of tyFloat.int32:
    let f = if v == nil: 0.0
            elif v.typeId == tyInt: v.intVal.float
            elif v.typeId == tyFloat: v.floatVal
            else: 0.0
    result = cast[int64](f)
  of tyInt.int32:
    result = if v == nil: 0
             elif v.typeId == tyFloat: v.floatVal.int64
             else: v.intVal
  of tyBool.int32:
    result = if v == nil: 0 else: v.boolVal.ord.int64
  else:
    # `any`/ref/string params: resolve non-primitives by tag, so a raw
    # float coming from a trace or compiled caller must be tagged. Raw
    # bools need the same treatment: a raw 0/1 under an `unknown` walk
    # kind is indistinguishable from a raw int (int-falsy branches, int
    # re-boxing), so root it; raw ints stay raw.
    if v == nil: result = jitRootValue(nil)
    else:
      case v.typeId
      of tyInt: result = v.intVal
      else: result = jitRootValue(v)

proc jitConvertSlotIntPrefer*(slot: int64, want: int32,
    have: int32): int64 {.cdecl, exportc.} =
  ## jitConvertSlot with an integral-float preference for `any`
  ## params: integral floats fitting int64 exactly pack as raw
  ## ints (the tyAny convention keeps ints raw), so numeric
  ## self-call arguments stop arriving as tagged floats and the
  ## callee's int lanes stay on their fast paths. Untagged float
  ## bits under an `any` have-kind are shape-checked directly
  ## (jitSlotToValue would misread them as huge ints); every
  ## other case delegates to jitConvertSlot unchanged.
  if want != tyAny.int32:
    return jitConvertSlot(slot, want, have)
  let (rv, rok) = jitTryUnroot(slot)
  if rok:
    if rv != nil and rv.typeId == tyFloat:
      let f = rv.floatVal
      if f >= -9223372036854775808.0 and f < 9223372036854775808.0:
        let i = f.int64
        if i.float == f:
          return i
    return jitConvertSlot(slot, want, have)
  let hi = (cast[uint64](slot) shr 32).uint32
  let exp = (hi shr 20) and 0x7FF'u32
  if exp != 0 and hi != 0xFFFFFFFF'u32:
    let f = cast[float64](slot)
    if f >= -9223372036854775808.0 and f < 9223372036854775808.0:
      let i = f.int64
      if i.float == f:
        return i
    return jitRootValue(initValue(f))
  jitConvertSlot(slot, want, have)

## Abstract native-slot kinds shared by the stack and register JIT
## frontends (moved here from compiler_nim so both compilers can
## track them; the stack compiler sees them via compiler_bridge's
## re-export of this module).
type SlotKind* = enum
  ## Abstract type of one native-stack slot, tracked by both JIT compilers
  ## over the linear op stream. Decides inline-vs-bridge lowering (SetI
  ## value stores, `CallD` arg boxes) so guards stay sound: ints/bools are
  ## exact, everything else takes the slow bridge with full semantics.
  ## NOTE: a raw slot is ambiguous (int and bool share the encoding), so
  ## `skUnknown` holding a bool boxes as `tyInt` on slow paths — the same
  ## convention as the untyped `CallD` bridge (`jitUnpackArg`).
  skInt
  skBool
  skFloat
  skRef
  skUnknown

proc kindToTypeId*(k: SlotKind): int32 =
  ## Box tag baked per `CallD` arg / slow-bridge slot (`tyAny` = unpack).
  case k
  of skInt: tyInt.int32
  of skBool: tyBool.int32
  of skFloat: tyFloat.int32
  else: tyAny.int32

proc kindFromTypeId*(t: int32): SlotKind =
  ## Inverse for inlined call args (conservative: anything exotic is
  ## unknown; slow paths stay sound through resolve-first).
  case t
  of tyInt.int32: skInt
  of tyBool.int32: skBool
  of tyFloat.int32: skFloat
  else: skUnknown

proc dynOpResultKind*(op: DynOpId): SlotKind =
  ## Walk kind of an `opcDynOp` result: the declared result type,
  ## exactly like a `CallD` to a typed host proc. The bridge packs to
  ## match (raw float bits / raw 0-1 bools / raw ints; strings tagged
  ## refs). `dopAdd` stays unknown (int, float, or string by runtime
  ## types) so its consumers keep the resolve-first slow paths.
  case op
  of dopSub, dopMul, dopDiv, dopMod, dopPow, dopNeg, dopPos: skFloat
  of dopEq, dopNe, dopLt, dopLe, dopGt, dopGe, dopNot: skBool
  of dopBitAnd, dopBitOr, dopBitXor, dopShl, dopShr, dopUshr,
      dopBitNot: skInt
  of dopTypeof: skRef
  of dopAdd: skUnknown

proc patOpResultKind*(op: PatOpId, operandKind: SlotKind): SlotKind =
  ## Walk kind of an `opcPatOp` result: roots pass the operand kind
  ## through, `isArray` is bool, shape copies are refs.
  case op
  of popRootObj, popRootArr: operandKind
  of popIsArray, popDeleteProp: skBool
  else: skRef

type
  EncodedForm* = enum
    ## One concrete native-slot encoding a value may travel in. This is
    ## deliberately separate from `SlotKind`: a slot's abstract value
    ## kind does not by itself prove its bits are raw or tagged, because
    ## slow-path packing can change the encoding without changing the
    ## value type (for example a tagged float in a slot the kind walk
    ## calls int).
    efRawInt
    efRawBool
    efRawFloat
    efTaggedInt
    efTaggedFloat
    efTaggedBool
    efTaggedRef

  EncodedMask* = set[EncodedForm]
    ## Possible encodings for one slot. Joins union masks; the empty
    ## set is dataflow bottom (no predecessor has reached the slot).

const encAll* = {efRawInt, efRawBool, efRawFloat, efTaggedInt,
  efTaggedFloat, efTaggedBool, efTaggedRef}
  ## Conservative mask for an unknown or unconstrained slot.

proc encodedHasTagged*(m: EncodedMask): bool {.inline.} =
  efTaggedInt in m or efTaggedFloat in m or efTaggedBool in m or
    efTaggedRef in m

proc encodedHasRawFloat*(m: EncodedMask): bool {.inline.} =
  efRawFloat in m

proc encodedRawOnly*(m: EncodedMask): bool {.inline.} =
  m.len > 0 and not encodedHasTagged(m)

proc nativeParamSlot*(v: Value, pk: int32, hasDeclared: bool): int64 =
  ## Encode one call argument for the native frame. With registered
  ## (codegen-built) param kinds: raw int64 for ints/bools, raw float
  ## bits for float params (int args convert), tagged ring index for
  ## everything else. Without registration (hand-built test procs):
  ## legacy runtime-type convention (ints/bools raw, rest tagged).
  if hasDeclared:
    if v == nil: return jitRootValue(nil)
    if v.typeId == tyInt: return v.intVal
    if v.typeId == tyBool:
      # Raw bools travel raw only for bool/int-declared params. Under
      # `any`/ref/string params a raw 0/1 is indistinguishable from a
      # raw int to `unknown`-kind consumers (int-falsy branches, int
      # re-boxing), so root it; raw ints stay raw.
      if pk == tyBool.int32 or pk == tyInt.int32:
        return v.boolVal.ord.int64
      return jitRootValue(v)
    if pk == tyFloat.int32:
      if v.typeId == tyFloat: return cast[int64](v.floatVal)
      if v.typeId == tyInt: return cast[int64](float(v.intVal))
      return jitRootValue(v)
    return jitRootValue(v)
  else:
    if v == nil: return jitRootValue(nil)
    case v.typeId
    of tyInt: result = v.intVal
    of tyBool: result = v.boolVal.ord.int64
    else: result = jitRootValue(v)

proc jitToFloatBits*(slot: int64, kind: int32): int64 {.cdecl, exportc.} =
  ## Resolve one operand to raw float bits for a float-declared proc
  ## return. Integer/bool slots convert (matching the interpreter's
  ## numeric tolerance); tagged slots resolve; anything else is 0.0.
  let (v, ok) = jitTryUnroot(slot)
  let vv = if ok: v else: jitSlotToValue(slot, kind)
  if vv == nil: return cast[int64](0.0)
  case vv.typeId
  of tyFloat: result = cast[int64](vv.floatVal)
  of tyInt: result = cast[int64](vv.intVal.float)
  of tyBool: result = cast[int64]((if vv.boolVal: 1.0 else: 0.0))
  else: result = cast[int64](0.0)

proc jitDynToFloatBits*(slot: int64, kind: int32): int64 {.cdecl, exportc.} =
  ## Resolve one slot with `dynToNumber` semantics (strings parse,
  ## nil and exotics become NaN) and return raw float bits. Used for
  ## loop-entry conversion of numeric-carried slots: converting once
  ## with the same coercion the DynOp lanes would apply per op is
  ## exact because `dynToNumber` is pure in this VM.
  let (v, ok) = jitTryUnroot(slot)
  let vv = if ok: v else: jitSlotToValue(slot, kind)
  cast[int64](dynToNumber(vv))

proc jitSlotToFloatBitsNorm*(slot: int64, mask: int32): int64 {.cdecl, exportc.} =
  ## Normalize a kind/mask-disagreeing float operand to raw float
  ## bits: tagged values resolve by number semantics, untagged
  ## zero-exponent slots (raw ints below 2^52 in magnitude,
  ## negative int32-range) convert as ints, genuine float bits
  ## pass through. Extends jitDecodeFloatBits' heuristic from
  ## zero-high32 to zero-exponent for the int-lane-produced
  ## operands this normalization targets (denormal bits in such
  ## slots sacrifice identically to the existing hi==0 case).
  discard mask
  let (v, ok) = jitTryUnroot(slot)
  if ok:
    return cast[int64](dynToNumber(v))
  let hu = (cast[uint64](slot) shr 32).uint32
  if hu == 0 or hu == 0xFFFFFFFF'u32 or
      ((hu shr 20) and 0x7FF'u32) == 0:
    return cast[int64](float(slot))
  slot

proc jitBoxReturnSlot*(slot: int64, mask: int32): int64 {.cdecl, exportc.} =
  ## Return-slot encoding for unknown-kind returns whose encoded
  ## mask may include raw float bits: tagged slots pass through,
  ## genuine float bits (nonzero, non-0xFFFFFFFF exponent) root as
  ## floats, everything else (raw ints) passes through for the
  ## publisher's raw-int return path. `mask` bits are EncodedForm
  ## ordinals.
  let (v, ok) = jitTryUnroot(slot)
  if ok: return slot
  if (mask and (1 shl efRawFloat.ord)) != 0:
    let hi = (cast[uint64](slot) shr 32).uint32
    if hi != 0 and hi != 0xFFFFFFFF'u32:
      return jitRootValue(initValue(cast[float64](slot)))
  slot

proc jitBoxReturnSlotRef*(slot: int64, mask: int32): int64 {.cdecl, exportc.} =
  ## Ref/string-declared return variant: the publisher trusted-
  ## unroots the result, so every untagged encoding must become
  ## tagged: genuine float bits root as floats, raw ints root as
  ## ints, tagged slots pass through.
  let (v, ok) = jitTryUnroot(slot)
  if ok: return slot
  if (mask and (1 shl efRawFloat.ord)) != 0:
    let hi = (cast[uint64](slot) shr 32).uint32
    if hi != 0 and hi != 0xFFFFFFFF'u32:
      return jitRootValue(initValue(cast[float64](slot)))
  jitRootValue(initValue(slot))

proc jitSlotFloatToInt*(slot: int64, mask: int32): int64 {.cdecl, exportc.} =
  ## Back-edge int-canonical conversion for a loop-carried slot
  ## whose encoded mask may include raw float bits: tagged slots
  ## pass through; genuine float bits (nonzero exponent, high word
  ## not all-ones, mirroring the guarded float lanes) convert to a
  ## raw int when the value is integral and exactly representable
  ## in int64, and root as a tagged float otherwise so downstream
  ## bridges decode them exactly. Exponent-ambiguous bits (small
  ## raw ints, 0.0) pass through unchanged. `mask` bits are
  ## EncodedForm ordinals.
  let (v, ok) = jitTryUnroot(slot)
  if ok: return slot
  if (mask and (1 shl efRawFloat.ord)) != 0:
    let hi = (cast[uint64](slot) shr 32).uint32
    let exp = (hi shr 20) and 0x7FF'u32
    if exp != 0 and hi != 0xFFFFFFFF'u32:
      let f = cast[float64](slot)
      if f >= -9223372036854775808.0 and f < 9223372036854775808.0:
        let i = f.int64
        if i.float == f:
          return i
      return jitRootValue(initValue(f))
  slot

proc jitJumpCond*(slot: int64, kind: int32): int64 {.cdecl, exportc.} =
  ## Interpreter-exact jump truthiness for a slot whose static kind is
  ## not a raw int/bool. Tagged bools from `any`-returning calls are
  ## ring indices, so a raw nonzero test would always take the branch;
  ## resolve the Value and mirror `opcJumpFwdF/T` (only tyBool is true).
  let (v, ok) = jitTryUnroot(slot)
  if ok:
    if v == nil: return 0
    if v.typeId == tyBool: result = (if v.boolVal: 1 else: 0)
    else: result = 0
    return
  # Raw slot: only ints and bools travel raw, and the static kind says
  # which. Raw under `unknown` is always an int by the producer
  # invariant (params, container reads and `any` returns root bools),
  # so it is falsy exactly like the interpreter.
  if kind == tyBool.int32: result = (if slot != 0: 1 else: 0)
  else: result = 0

proc jitRefreshTag*(slot: int64): int64 {.cdecl, exportc.} =
  ## Re-root a live tagged slot so its ring entry survives another lap
  ## of host-call churn. Stale slots pass through unchanged.
  let (v, ok) = jitTryUnroot(slot)
  if ok: result = jitRootValue(v)
  else: result = slot

var traceSideExitFlag* {.global.}: bool = false
  ## Set by natively compiled traces when a back-edge kind guard fails
  ## mid-run (see ntraceKindGuard). The interpreter checks and clears it
  ## immediately after each trace call, so nested trace executions nest
  ## correctly: the innermost resume consumes its own flag first.

proc jitTraceSideExitFlag*(): int64 {.cdecl, exportc.} =
  ## Niladic bridge for the trace side-exit stub: records the bailout.
  ## Never raises, allocates nothing; the interpreter spills the native
  ## frame (which doubles as the spill area) and resumes interpreting
  ## at the loop header.
  traceSideExitFlag = true
  result = 0

var methodBailFlag* {.global.}: bool = false
  ## D2d P1: set by versioned method loops when the dispatch probe sees a
  ## tag-capable encoding (neither raw int nor genuine float bits). The
  ## host entry points check and clear it after the native call and run
  ## the whole proc via the interpreter instead — exact, whole-proc
  ## fallback (no mid-frame resume).

proc jitMethodBailFlag*(): int64 {.cdecl, exportc.} =
  ## Niladic bridge for the method-loop bail stub. Never raises.
  methodBailFlag = true
  result = 0

proc jitBoxSlot*(slot: int64, kind: int32): int64 {.cdecl, exportc.} =
  ## Force a slot to the tagged convention. Used by compiled procs whose
  ## declared return is `string`/`ref`/`any`: the interpreted caller and
  ## the call bridges resolve those results with a trusted unroot, so a
  ## raw int/bool/float left on the native stack would be read as a ring
  ## index. Already-tagged slots pass through unchanged.
  let (rv, rok) = jitTryUnroot(slot)
  if rok: return slot
  case kind
  of tyInt: result = jitRootValue(initValue(slot))
  of tyBool: result = jitRootValue(Value(typeId: tyBool, boolVal: slot != 0))
  of tyFloat: result = jitRootValue(initValue(cast[float64](slot)))
  else: result = jitRootValue(initValue(slot))

proc hexBytes*(bytes: openArray[byte], maxLen: int): string =
  ## Lowercase hex dump of the first `maxLen` bytes (diagnostics).
  const hexDigits: array[16, char] =
    ['0', '1', '2', '3', '4', '5', '6', '7',
     '8', '9', 'a', 'b', 'c', 'd', 'e', 'f']
  let n = min(maxLen, bytes.len)
  result = newStringOfCap(n * 2)
  for i in 0 ..< n:
    result.add(hexDigits[bytes[i] shr 4])
    result.add(hexDigits[bytes[i] and 0xF])
