## Per-site feedback profiles and tier counters.
##
## Profiles store only primitive facts: type masks, shape ids, offsets,
## counts, and flags. They never store the sampled Value itself, so profile
## memory is not a GC root and never needs write barriers. The interpreter
## and Baseline tiers write these records cheaply; optimizing tiers fold
## them into predictions at safe points.
##
## This module contains no Nim managed types and is safe under --mm:none.

import ../abi/value
import ./heap

const
  tierInterpreter* = 0'u8 ## Interpreter tier id.
  tierBaseline* = 1'u8 ## Baseline JIT tier id.
  tierOptimizing* = 2'u8 ## Optimizing SSA tier id.
  tierTop* = 3'u8 ## Maximum tier id (sentinel).

  thresholdForBaseline* = 500'i32 ## Execution charge at which Baseline compilation is attempted.
  thresholdForOptimizing* = 1000'i32 ## Execution charge at which optimizing compilation is attempted.
  thresholdForTop* = 64000'i32 ## Charge reserved for the topmost tier policy.

  tmEmpty* = 1'u32 shl 0 ## Type-mask bit: empty sentinel observed.
  tmInt32* = 1'u32 shl 1 ## Type-mask bit: int32 observed.
  tmDouble* = 1'u32 shl 2 ## Type-mask bit: double observed.
  tmBool* = 1'u32 shl 3 ## Type-mask bit: bool observed.
  tmNull* = 1'u32 shl 4 ## Type-mask bit: null observed.
  tmUndefined* = 1'u32 shl 5 ## Type-mask bit: undefined observed.
  tmString* = 1'u32 shl 6 ## Type-mask bit: string cell observed.
  tmArray* = 1'u32 shl 7 ## Type-mask bit: array cell observed.
  tmObject* = 1'u32 shl 8 ## Type-mask bit: object cell observed.
  tmFunction* = 1'u32 shl 9 ## Type-mask bit: function cell observed.
  tmCodeBlock* = 1'u32 shl 10 ## Type-mask bit: code-block cell observed.
  tmCell* = 1'u32 shl 11 ## Type-mask bit: any other cell observed.

  arrayModeInt32* = 1'u32 shl 0 ## Array mode: all-int32 contiguous elements.
  arrayModeDouble* = 1'u32 shl 1 ## Array mode: numeric (double) contiguous elements.
  arrayModeContiguous* = 1'u32 shl 2 ## Array mode: dense, hole-free storage.
  arrayModeGeneric* = 1'u32 shl 3 ## Array mode: generic/mixed storage.
  arrayModeString* = 1'u32 shl 4 ## Mode bit for string indexing (not an array).

  arrayFlagOutOfBounds* = 1'u32 shl 0 ## Array access went out of bounds.
  arrayFlagHole* = 1'u32 shl 1 ## Array access hit a hole (empty slot).
  arrayFlagMayIntercept* = 1'u32 shl 2 ## Base was not a plain array (may intercept via prototype/host).
  arrayFlagSlowPut* = 1'u32 shl 3 ## Array write took the slow path.

  arithFlagOverflow* = 1'u16 shl 0 ## Arithmetic overflowed int32.
  arithFlagNegativeZero* = 1'u16 shl 1 ## Arithmetic produced -0.0.
  arithFlagNonNumeric* = 1'u16 shl 2 ## Arithmetic saw a non-numeric operand.
  arithFlagInt32Overflow* = 1'u16 shl 3 ## Int32 arithmetic overflowed into double.
  arithFlagNonIntegral* = 1'u16 shl 4
    ## A numeric result/operand was a double outside int32 range or
    ## non-integral (poisons int32 specialization at the site).

  exitBadType* = 0'u8 ## Exit kind: operand types violated a compiled guard.
  exitBadCache* = 1'u8 ## Exit kind: an inline cache/guard missed.
  exitBadIndexing* = 2'u8 ## Exit kind: indexing shape violated a compiled assumption.
  exitOverflow* = 3'u8 ## Exit kind: integer overflow in compiled code.
  exitOutOfBounds* = 4'u8 ## Exit kind: bounds guard failed.
  exitNegativeZero* = 5'u8 ## Exit kind: -0.0 guard failed.
  exitInvalidation* = 6'u8 ## Exit kind: code was invalidated underfoot.
  exitOther* = 7'u8 ## Exit kind: anything else (default lastKind).
  exitBarrier* = 8'u8 ## Exit kind: planned barrier deopt (call at handler depth).
  exitThrowToHandler* = 9'u8 ## Exit kind: throw delivered to a catch block.
  exitKindCount* = 10 ## Number of exit kinds (array bound).

  maxCallVariants* = 4'u32 ## Call-site variants tracked before going megamorphic.

  optExitThreshold* = 4'u32 ## Optimizing exits at a site before backoff engages.
  optBackoffBase* = 4000'i32 ## Base optimizing backoff budget (execution charge).
  optBackoffMaxShift* = 5'u32 ## Maximum exponential backoff shift.

type
  TypeMask* = distinct uint32
    ## Bitmask of value kinds observed at a site (`tm*` bits).

  ValueProfile* = object
    ## Kinds/shapes observed for values flowing through one site.
    samples*: uint32
      ## Values recorded.
    types*: TypeMask
      ## Union of observed kinds.
    lastShapeId*: uint32
      ## Shape id of the most recent cell value.
    specFails*: uint32
      ## Failed specialization attempts against this profile.

  ArrayProfile* = object
    ## Array-access observations for one site.
    samples*: uint32
      ## Accesses recorded.
    lastShapeId*: uint32
      ## Shape id of the most recent array base.
    observedModes*: uint32
      ## Union of `arrayMode*` bits observed.
    flags*: uint32
      ## Union of `arrayFlag*` bits observed.

  BinaryArithProfile* = object
    ## Operand/result kinds for binary arithmetic at one site.
    samples*: uint32
      ## Operations recorded.
    lhsTypes*: TypeMask
      ## Left-operand kinds observed.
    rhsTypes*: TypeMask
      ## Right-operand kinds observed.
    resultTypes*: TypeMask
      ## Result kinds observed.
    flags*: uint16
      ## `arithFlag*` bits observed.
    reserved*: uint16
      ## Padding (zero).

  UnaryArithProfile* = object
    ## Operand/result kinds for unary arithmetic at one site.
    samples*: uint32
      ## Operations recorded.
    argTypes*: TypeMask
      ## Operand kinds observed.
    resultTypes*: TypeMask
      ## Result kinds observed.
    flags*: uint16
      ## `arithFlag*` bits observed.
    reserved*: uint16
      ## Padding (zero).

  CallProfile* = object
    ## Call-target polymorphism at one call site.
    samples*: uint32
      ## Calls recorded.
    monomorphicTarget*: uint32
      ## Target id while monomorphic (0 = none seen).
    monomorphicCount*: uint32
      ## Calls to the monomorphic target.
    variantCount*: uint32
      ## Distinct targets seen.
    megamorphic*: bool
      ## Too many variants for inline caching.

  PropertyProfile* = object
    ## Property shape/offset polymorphism at one site.
    samples*: uint32
      ## Accesses recorded.
    lastShapeId*: uint32
      ## Most recent shape id.
    lastOffset*: int32
      ## Most recent slot offset (-1 = none).
    variantCount*: uint32
      ## Distinct shapes seen.
    megamorphic*: bool
      ## Too many shapes for inline caching.

  ExitProfile* = object
    ## Aggregate tier-exit accounting for a code block.
    total*: uint32
      ## Total exits.
    counts*: array[exitKindCount, uint32]
      ## Exits per `exit*` kind.

  OptExitSite* = object
    ## Per-pc optimizing-tier exit accounting.
    count*: uint32
      ## Exits recorded at this pc.
    lastKind*: uint8
      ## Most recent exit kind.
    reserved*: array[3, uint8]
      ## Padding (zero).

  TierState* = object
    ## Tier-up counter + optimizing-backoff state for one code block.
    ## Counters charge upward toward zero (`addExecution`); reaching
    ## zero means a tier check is due.
    tier*: uint8
      ## Current tier (`tier*` constants).
    counter*: int32
      ## Charge remaining until the next tier check (<= 0 = due).
    threshold*: int32
      ## Charge budget for the current tier attempt.
    total*: int64
      ## Lifetime execution charge.
    retries*: uint32
      ## Failed/invalidated tier attempts (drives deferral shift).
    compileFailures*: uint32
      ## Lifetime failed compilations.
    quickTierUp*: bool
      ## Last attempt recompiled quickly (fast-path hint).
    failed*: bool
      ## Tier machinery declared this block uncompilable.
    optDisabled*: bool
      ## Optimizing tier is cooling down (backoff budget running).
    optExits*: uint32
      ## Optimizing exits since the last backoff decision.
    optBackoffCount*: uint32
      ## Consecutive backoff entries (exponential budget shift).
    optFeedbackVersion*: uint32
      ## Feedback version at the last optimizing decision.

## `==` for type masks (raw comparison).
proc `==`*(a, b: TypeMask): bool {.inline.} =
  uint32(a) == uint32(b)

## Type-mask bit(s) for a value (cell kinds include the generic `tmCell` bit).
proc typeMaskOf*(v: Value): TypeMask {.inline.} =
  if isEmpty(v):
    result = TypeMask(tmEmpty)
  elif isInt32(v):
    result = TypeMask(tmInt32)
  elif isDouble(v):
    result = TypeMask(tmDouble)
  elif isBool(v):
    result = TypeMask(tmBool)
  elif isNull(v):
    result = TypeMask(tmNull)
  elif isUndefined(v):
    result = TypeMask(tmUndefined)
  elif isCell(v):
    result = TypeMask(tmCell)
    case kindOfCell(v)
    of cellString:
      result = TypeMask(uint32(result) or tmString)
    of cellArray:
      result = TypeMask(uint32(result) or tmArray)
    of cellObject:
      result = TypeMask(uint32(result) or tmObject)
    of cellFunction:
      result = TypeMask(uint32(result) or tmFunction)
    of cellCodeBlock:
      result = TypeMask(uint32(result) or tmCodeBlock)
    else:
      discard
  else:
    result = TypeMask(tmCell)

## True when `mask` contains `bit`.
proc hasType*(mask: TypeMask, bit: uint32): bool {.inline.} =
  (uint32(mask) and bit) != 0

## True when exactly one concrete kind bit is set in `mask`.
proc isMonomorphicType*(mask: TypeMask): bool {.inline.} =
  let bits = uint32(mask) and (tmInt32 or tmDouble or tmBool or tmNull or
    tmUndefined or tmString or tmArray or tmObject or tmFunction or
    tmCodeBlock or tmEmpty)
  bits != 0 and (bits and (bits - 1)) == 0

## Saturating sample cap: specialization gates only test `samples < 8`
## and `samples > 0` (see jit/opt/ir.nim), so counts above the cap carry
## no information and stop costing a write per record.
const profileSampleCap* = 1024'u32

## Fold a sampled value into a value profile (kinds union + last shape).
proc recordValue*(profile: var ValueProfile, v: Value) {.inline.} =
  if profile.samples < profileSampleCap:
    inc profile.samples
  profile.types = TypeMask(uint32(profile.types) or uint32(typeMaskOf(v)))
  if isCell(v):
    profile.lastShapeId = cellHeader(v).shapeId

## Count a failed specialization attempt against a value profile.
proc recordSpecFail*(profile: var ValueProfile) {.inline.} =
  inc profile.specFails

proc modeOfArray*(v: Value): uint32 =
  ## Classify the current element storage of an array cell.
  if not isCell(v) or kindOfCell(v) != cellArray:
    return arrayModeGeneric
  let len = arrayLength(v)
  if len == 0:
    return arrayModeContiguous
  var allInt = true
  var allNumber = true
  var hasHole = false
  for i in 0 ..< len:
    let elem = arrayGet(v, i)
    if isEmpty(elem):
      hasHole = true
      allInt = false
      allNumber = false
    elif isInt32(elem):
      discard
    elif isDouble(elem):
      allInt = false
    else:
      allInt = false
      allNumber = false
  if hasHole:
    return arrayModeGeneric
  if allInt:
    result = arrayModeInt32 or arrayModeContiguous
  elif allNumber:
    result = arrayModeDouble or arrayModeContiguous
  else:
    result = arrayModeGeneric

## Fold one array/string access (base, index, found) into an array profile.
proc recordArrayAccess*(profile: var ArrayProfile, base: Value, idx: int, found: bool) =
  inc profile.samples
  if isCell(base) and kindOfCell(base) == cellString:
    profile.observedModes = profile.observedModes or arrayModeString
    if idx < 0 or idx >= stringLength(base):
      profile.flags = profile.flags or arrayFlagOutOfBounds
    return
  if not isCell(base) or kindOfCell(base) != cellArray:
    profile.flags = profile.flags or arrayFlagMayIntercept
    return
  profile.lastShapeId = cellHeader(base).shapeId
  profile.observedModes = profile.observedModes or modeOfArray(base)
  if idx < 0 or idx >= arrayLength(base):
    profile.flags = profile.flags or arrayFlagOutOfBounds
  if not found:
    profile.flags = profile.flags or arrayFlagHole

## True when `v` is the double -0.0.
proc isNegativeZeroValue*(v: Value): bool {.inline.} =
  isDouble(v) and cast[uint64](asDouble(v)) == 0x8000000000000000'u64

## True when `v` is a number not exactly representable as int32
## (non-integral double, NaN, or out of int32 range). -0.0 counts as
## integral here (its sign is tracked by arithFlagNegativeZero).
proc isNonIntegralNumber*(v: Value): bool {.inline.} =
  if isInt32(v):
    return false
  if not isDouble(v):
    return true
  let d = asDouble(v)
  d != d or d < -2147483648.0 or d > 2147483647.0 or
    d != float64(int32(d))

## Fold binary-arithmetic operand/result kinds and overflow into a profile.
proc recordBinaryArith*(profile: var BinaryArithProfile, a, b, result: Value,
    overflow: bool = false) =
  if profile.samples < profileSampleCap:
    inc profile.samples
  profile.lhsTypes = TypeMask(uint32(profile.lhsTypes) or uint32(typeMaskOf(a)))
  profile.rhsTypes = TypeMask(uint32(profile.rhsTypes) or uint32(typeMaskOf(b)))
  profile.resultTypes = TypeMask(uint32(profile.resultTypes) or uint32(typeMaskOf(result)))
  if overflow:
    profile.flags = uint16(uint32(profile.flags) or uint32(arithFlagOverflow) or
      uint32(arithFlagInt32Overflow))
  if isNegativeZeroValue(result):
    profile.flags = uint16(uint32(profile.flags) or uint32(arithFlagNegativeZero))
  if not isNumber(result):
    profile.flags = uint16(uint32(profile.flags) or uint32(arithFlagNonNumeric))
  if isNumber(result) and (profile.flags and arithFlagNonIntegral) == 0 and
      isNonIntegralNumber(result):
    profile.flags = uint16(uint32(profile.flags) or uint32(arithFlagNonIntegral))

## Fold unary-arithmetic operand/result kinds into a profile.
proc recordUnaryArith*(profile: var UnaryArithProfile, a, result: Value,
    overflow: bool = false) =
  inc profile.samples
  profile.argTypes = TypeMask(uint32(profile.argTypes) or uint32(typeMaskOf(a)))
  profile.resultTypes = TypeMask(uint32(profile.resultTypes) or uint32(typeMaskOf(result)))
  if overflow:
    profile.flags = uint16(uint32(profile.flags) or uint32(arithFlagOverflow) or
      uint32(arithFlagInt32Overflow))
  if isNegativeZeroValue(result):
    profile.flags = uint16(uint32(profile.flags) or uint32(arithFlagNegativeZero))
  if not isNumber(result):
    profile.flags = uint16(uint32(profile.flags) or uint32(arithFlagNonNumeric))
  if isNumber(result) and isNonIntegralNumber(result):
    profile.flags = uint16(uint32(profile.flags) or uint32(arithFlagNonIntegral))

## Fold a call target id into a call profile (monomorphic/variant/megamorphic transitions).
proc recordCall*(profile: var CallProfile, targetId: uint32) =
  inc profile.samples
  if profile.samples == 1:
    profile.monomorphicTarget = targetId
    profile.monomorphicCount = 1
    profile.variantCount = 1
    return
  if targetId == profile.monomorphicTarget and profile.variantCount == 1:
    inc profile.monomorphicCount
    return
  if targetId != profile.monomorphicTarget and
      not profile.megamorphic:
    # Saturate once megamorphic: variantCount is only meaningful
    # before the megamorphic threshold, and freezing it stops
    # recordCallAt from bumping feedbackVersion on every
    # polymorphic call (which would retire/recompile optimizing
    # code per call).
    inc profile.variantCount
    if profile.variantCount > maxCallVariants:
      profile.megamorphic = true

## Fold a property hit (shape + offset) into a property profile.
proc recordPropertyHit*(profile: var PropertyProfile, shapeId: uint32, offset: int) =
  inc profile.samples
  if profile.samples == 1:
    profile.lastShapeId = shapeId
    profile.lastOffset = int32(offset)
    profile.variantCount = 1
  elif shapeId != profile.lastShapeId:
    profile.lastShapeId = shapeId
    profile.lastOffset = int32(offset)
    if not profile.megamorphic:
      inc profile.variantCount
      if profile.variantCount > maxCallVariants:
        profile.megamorphic = true
  else:
    profile.lastOffset = int32(offset)

## Fold a property miss (shape) into a property profile.
proc recordPropertyMiss*(profile: var PropertyProfile, shapeId: uint32) =
  inc profile.samples
  profile.lastShapeId = shapeId
  profile.lastOffset = -1
  if not profile.megamorphic:
    inc profile.variantCount
    if profile.variantCount > maxCallVariants:
      profile.megamorphic = true

## Count one tier exit of `kind` in an exit profile.
proc recordExit*(profile: var ExitProfile, kind: uint8) =
  assert int(kind) < exitKindCount
  inc profile.total
  inc profile.counts[int(kind)]

## Exits of `kind` in a profile (asserts kind in range).
proc exitCount*(profile: ExitProfile, kind: uint8): uint32 {.inline.} =
  assert int(kind) < exitKindCount
  profile.counts[int(kind)]

## True when exits of `kind` reached `threshold`.
proc hasFrequentExit*(profile: ExitProfile, kind: uint8, threshold: uint32): bool {.inline.} =
  exitCount(profile, kind) >= threshold

## Fresh tier state at `tier` with the counter armed at `-threshold`.
proc initTierState*(tier: uint8, threshold: int32): TierState =
  result.tier = tier
  result.threshold = threshold
  result.counter = -threshold
  result.total = 0
  result.retries = 0
  result.compileFailures = 0
  result.quickTierUp = false
  result.failed = false
  result.optDisabled = false
  result.optExits = 0
  result.optBackoffCount = 0
  result.optFeedbackVersion = 0

## Re-arm the tier counter at `-threshold`.
proc resetTierCounter*(state: var TierState, threshold: int32) =
  state.threshold = threshold
  state.counter = -threshold

proc addExecution*(state: var TierState, amount: int32): bool =
  ## Advance a negative-to-zero tier counter. Returns true when a slow-path
  ## tier check is due.
  state.counter += amount
  state.total += int64(amount)
  state.counter >= 0

proc deferTier*(state: var TierState) =
  ## Back off after a failed or invalidated compilation attempt.
  let shift = min(state.retries, 10'u32)
  let scaled = state.threshold * int32(1 shl int(shift))
  state.counter = -scaled
  inc state.retries

## Record a successful compilation (quick tier-up hint set, retries cleared).
proc markTierSuccess*(state: var TierState) =
  state.quickTierUp = true
  state.failed = false
  state.retries = 0

## Record a failed compilation (failure marked, tier deferred with backoff).
proc markTierFailure*(state: var TierState) =
  state.quickTierUp = false
  state.failed = true
  inc state.compileFailures
  deferTier(state)

## Current optimizing-backoff budget in execution charge (exponential in `optBackoffCount`).
proc optBackoffBudget*(state: TierState): int32 {.inline.} =
  let shift = min(
    if state.optBackoffCount > 0'u32: state.optBackoffCount - 1'u32
    else: 0'u32,
    optBackoffMaxShift)
  optBackoffBase shl int(shift)

## Count one optimizing-tier exit toward backoff.
proc noteOptExit*(state: var TierState) {.inline.} =
  inc state.optExits

## True when recorded optimizing exits reached `optExitThreshold`.
proc optBackoffDue*(state: TierState): bool {.inline.} =
  state.optExits >= optExitThreshold

## Enter optimizing backoff: disable the tier and arm its cooling budget.
proc enterOptBackoff*(state: var TierState) =
  inc state.optBackoffCount
  state.optDisabled = true
  state.optExits = 0
  state.counter = -optBackoffBudget(state)

## Leave optimizing backoff (tier re-enabled, budget cleared).
proc clearOptBackoff*(state: var TierState) =
  state.optDisabled = false
  state.optExits = 0
  state.counter = 0

## Clear optimizing backoff and its consecutive-entry count.
proc resetOptBackoff*(state: var TierState) =
  state.optDisabled = false
  state.optExits = 0
  state.optBackoffCount = 0
  state.counter = 0

## Charge one unit against the cooling budget; true when it expires and the tier re-enables.
proc advanceOptBackoff*(state: var TierState): bool =
  if not state.optDisabled:
    return false
  if state.counter < 0:
    inc state.counter
    if state.counter < 0:
      return false
  clearOptBackoff(state)
  true
