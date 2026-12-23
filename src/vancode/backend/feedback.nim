# Per-site feedback profiles and tier counters.
#
# Profiles store only primitive facts: type masks, shape ids, offsets,
# counts, and flags. They never store the sampled Value itself, so profile
# memory is not a GC root and never needs write barriers. The interpreter
# and Baseline tiers write these records cheaply; optimizing tiers fold
# them into predictions at safe points.
#
# This module contains no Nim managed types and is safe under --mm:none.

import ../abi/value
import ./heap

const
  tierInterpreter* = 0'u8
  tierBaseline* = 1'u8
  tierOptimizing* = 2'u8
  tierTop* = 3'u8

  thresholdForBaseline* = 500'i32
  thresholdForOptimizing* = 1000'i32
  thresholdForTop* = 64000'i32

  tmEmpty* = 1'u32 shl 0
  tmInt32* = 1'u32 shl 1
  tmDouble* = 1'u32 shl 2
  tmBool* = 1'u32 shl 3
  tmNull* = 1'u32 shl 4
  tmUndefined* = 1'u32 shl 5
  tmString* = 1'u32 shl 6
  tmArray* = 1'u32 shl 7
  tmObject* = 1'u32 shl 8
  tmFunction* = 1'u32 shl 9
  tmCodeBlock* = 1'u32 shl 10
  tmCell* = 1'u32 shl 11

  arrayModeInt32* = 1'u32 shl 0
  arrayModeDouble* = 1'u32 shl 1
  arrayModeContiguous* = 1'u32 shl 2
  arrayModeGeneric* = 1'u32 shl 3
  arrayModeString* = 1'u32 shl 4

  arrayFlagOutOfBounds* = 1'u32 shl 0
  arrayFlagHole* = 1'u32 shl 1
  arrayFlagMayIntercept* = 1'u32 shl 2
  arrayFlagSlowPut* = 1'u32 shl 3

  arithFlagOverflow* = 1'u16 shl 0
  arithFlagNegativeZero* = 1'u16 shl 1
  arithFlagNonNumeric* = 1'u16 shl 2
  arithFlagInt32Overflow* = 1'u16 shl 3

  exitBadType* = 0'u8
  exitBadCache* = 1'u8
  exitBadIndexing* = 2'u8
  exitOverflow* = 3'u8
  exitOutOfBounds* = 4'u8
  exitNegativeZero* = 5'u8
  exitInvalidation* = 6'u8
  exitOther* = 7'u8
  exitKindCount* = 8

  maxCallVariants* = 4'u32

  optExitThreshold* = 4'u32
  optBackoffBase* = 4000'i32
  optBackoffMaxShift* = 5'u32

type
  TypeMask* = distinct uint32

  ValueProfile* = object
    samples*: uint32
    types*: TypeMask
    lastShapeId*: uint32
    specFails*: uint32

  ArrayProfile* = object
    samples*: uint32
    lastShapeId*: uint32
    observedModes*: uint32
    flags*: uint32

  BinaryArithProfile* = object
    samples*: uint32
    lhsTypes*: TypeMask
    rhsTypes*: TypeMask
    resultTypes*: TypeMask
    flags*: uint16
    reserved*: uint16

  UnaryArithProfile* = object
    samples*: uint32
    argTypes*: TypeMask
    resultTypes*: TypeMask
    flags*: uint16
    reserved*: uint16

  CallProfile* = object
    samples*: uint32
    monomorphicTarget*: uint32
    monomorphicCount*: uint32
    variantCount*: uint32
    megamorphic*: bool

  PropertyProfile* = object
    samples*: uint32
    lastShapeId*: uint32
    lastOffset*: int32
    variantCount*: uint32
    megamorphic*: bool

  ExitProfile* = object
    total*: uint32
    counts*: array[exitKindCount, uint32]

  OptExitSite* = object
    count*: uint32
    lastKind*: uint8
    reserved*: array[3, uint8]

  TierState* = object
    tier*: uint8
    counter*: int32
    threshold*: int32
    total*: int64
    retries*: uint32
    compileFailures*: uint32
    quickTierUp*: bool
    failed*: bool
    optDisabled*: bool
    optExits*: uint32
    optBackoffCount*: uint32
    optFeedbackVersion*: uint32

proc `==`*(a, b: TypeMask): bool {.inline.} =
  uint32(a) == uint32(b)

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

proc hasType*(mask: TypeMask, bit: uint32): bool {.inline.} =
  (uint32(mask) and bit) != 0

proc isMonomorphicType*(mask: TypeMask): bool {.inline.} =
  let bits = uint32(mask) and (tmInt32 or tmDouble or tmBool or tmNull or
    tmUndefined or tmString or tmArray or tmObject or tmFunction or
    tmCodeBlock or tmEmpty)
  bits != 0 and (bits and (bits - 1)) == 0

proc recordValue*(profile: var ValueProfile, v: Value) {.inline.} =
  inc profile.samples
  profile.types = TypeMask(uint32(profile.types) or uint32(typeMaskOf(v)))
  if isCell(v):
    profile.lastShapeId = cellHeader(v).shapeId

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

proc isNegativeZeroValue*(v: Value): bool {.inline.} =
  isDouble(v) and cast[uint64](asDouble(v)) == 0x8000000000000000'u64

proc recordBinaryArith*(profile: var BinaryArithProfile, a, b, result: Value,
    overflow: bool = false) =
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
  if targetId != profile.monomorphicTarget:
    inc profile.variantCount
    if profile.variantCount > maxCallVariants:
      profile.megamorphic = true

proc recordPropertyHit*(profile: var PropertyProfile, shapeId: uint32, offset: int) =
  inc profile.samples
  if profile.samples == 1:
    profile.lastShapeId = shapeId
    profile.lastOffset = int32(offset)
    profile.variantCount = 1
  elif shapeId != profile.lastShapeId:
    profile.lastShapeId = shapeId
    profile.lastOffset = int32(offset)
    inc profile.variantCount
    if profile.variantCount > maxCallVariants:
      profile.megamorphic = true
  else:
    profile.lastOffset = int32(offset)

proc recordPropertyMiss*(profile: var PropertyProfile, shapeId: uint32) =
  inc profile.samples
  profile.lastShapeId = shapeId
  profile.lastOffset = -1
  inc profile.variantCount
  if profile.variantCount > maxCallVariants:
    profile.megamorphic = true

proc recordExit*(profile: var ExitProfile, kind: uint8) =
  assert int(kind) < exitKindCount
  inc profile.total
  inc profile.counts[int(kind)]

proc exitCount*(profile: ExitProfile, kind: uint8): uint32 {.inline.} =
  assert int(kind) < exitKindCount
  profile.counts[int(kind)]

proc hasFrequentExit*(profile: ExitProfile, kind: uint8, threshold: uint32): bool {.inline.} =
  exitCount(profile, kind) >= threshold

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

proc markTierSuccess*(state: var TierState) =
  state.quickTierUp = true
  state.failed = false
  state.retries = 0

proc markTierFailure*(state: var TierState) =
  state.quickTierUp = false
  state.failed = true
  inc state.compileFailures
  deferTier(state)

proc optBackoffBudget*(state: TierState): int32 {.inline.} =
  let shift = min(
    if state.optBackoffCount > 0'u32: state.optBackoffCount - 1'u32
    else: 0'u32,
    optBackoffMaxShift)
  optBackoffBase shl int(shift)

proc noteOptExit*(state: var TierState) {.inline.} =
  inc state.optExits

proc optBackoffDue*(state: TierState): bool {.inline.} =
  state.optExits >= optExitThreshold

proc enterOptBackoff*(state: var TierState) =
  inc state.optBackoffCount
  state.optDisabled = true
  state.optExits = 0
  state.counter = -optBackoffBudget(state)

proc clearOptBackoff*(state: var TierState) =
  state.optDisabled = false
  state.optExits = 0
  state.counter = 0

proc resetOptBackoff*(state: var TierState) =
  state.optDisabled = false
  state.optExits = 0
  state.optBackoffCount = 0
  state.counter = 0

proc advanceOptBackoff*(state: var TierState): bool =
  if not state.optDisabled:
    return false
  if state.counter < 0:
    inc state.counter
    if state.counter < 0:
      return false
  clearOptBackoff(state)
  true
