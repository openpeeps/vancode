# Dynamic value encoding and GC cell header layout.
#
# Value is one machine word. Doubles are offset by 2^49, int32 values use
# the 0xfffe top tag, booleans/null/undefined use small invalid-pointer
# immediates with OtherTag set, and cells are aligned pointers with the top
# 16 bits clear. The heap that allocates cells is owned by vancode, so cell
# addresses are stable and never move during collection.
#
# This module contains no Nim managed types. It is safe to build standalone
# with --mm:none.

type
  Value* = distinct uint64
    ## One-word dynamic value. Primitives are never heap allocated.

  CellKind* = distinct uint8
    ## Runtime-owned cell kind stored in the first word region of a cell.

  CellHeader* = object
    ## Common header at the start of every heap cell.
    ##
    ## `next` serves two roles: while allocated it links the block into the
    ## runtime allocation list, and after sweep it links the block into a
    ## size-class free list.
    next*: ptr CellHeader
    size*: uint32
      ## Rounded allocation size in bytes, including this header.
    kind*: CellKind
    marked*: bool
      ## GC mark bit. Cleared for every live cell after each collection.
    reserved*: uint16
    shapeId*: uint32
      ## Shape identity for objects. Zero is reserved for non-objects and
      ## for the initial shape-free slice.

const
  cellInvalid*: CellKind = CellKind(0'u8)
  cellString*: CellKind = CellKind(1'u8)
  cellArray*: CellKind = CellKind(2'u8)
  cellObject*: CellKind = CellKind(3'u8)
  cellFunction*: CellKind = CellKind(4'u8)
  cellCodeBlock*: CellKind = CellKind(5'u8)
  cellBuilder*: CellKind = CellKind(6'u8)
  cellArrayBuffer*: CellKind = CellKind(7'u8)
    ## Inline byte storage backing typed array views.
  cellUint8Array*: CellKind = CellKind(8'u8)
    ## Typed array view (buffer + byte offset + length); the view
    ## cell `flags` field carries the clamped flag (1 = clamped).
  cellRegExp*: CellKind = CellKind(9'u8)
    ## Regular expression (pattern string cell, flag bits, and a
    ## mutable lastIndex stored in the cell).
  cellDataView*: CellKind = CellKind(10'u8)
    ## DataView over an ArrayBuffer cell (buffer + offset + length).

  numberTag*: uint64 = 0xfffe000000000000'u64
    ## If all mask bits are set the value is int32. If any high bit is set
    ## but not all, the value is a double.
  doubleEncodeOffset*: uint64 = 1'u64 shl 49
  otherTag*: uint64 = 0x2'u64
  boolTag*: uint64 = 0x4'u64
  undefinedTag*: uint64 = 0x8'u64
  notCellMask*: uint64 = numberTag or otherTag

  emptyBits*: uint64 = 0x0'u64
    ## Array hole and uninitialized slot marker. Never visible as a value.
  deletedBits*: uint64 = 0x4'u64
    ## Hash table deleted marker. Never visible as a value.
  nullBits*: uint64 = otherTag
  undefinedBits*: uint64 = otherTag or undefinedTag
  falseBits*: uint64 = otherTag or boolTag
  trueBits*: uint64 = otherTag or boolTag or 0x1'u64

  pureNaNBits*: uint64 = 0x7ff8000000000000'u64

static:
  assert sizeof(Value) == 8
  assert sizeof(pointer) == 8
  assert ((pureNaNBits + doubleEncodeOffset) and numberTag) != 0
  assert ((pureNaNBits + doubleEncodeOffset) and numberTag) != numberTag
  assert sizeof(CellHeader) <= 32

proc `==`*(a, b: CellKind): bool {.inline.} =
  uint8(a) == uint8(b)

proc `==`*(a, b: Value): bool {.inline.} =
  uint64(a) == uint64(b)

proc bitsOf*(v: Value): uint64 {.inline.} =
  uint64(v)

proc fromBits*(bits: uint64): Value {.inline.} =
  Value(bits)

proc emptyValue*(): Value {.inline.} =
  Value(emptyBits)

proc deletedValue*(): Value {.inline.} =
  Value(deletedBits)

proc nullValue*(): Value {.inline.} =
  Value(nullBits)

proc undefinedValue*(): Value {.inline.} =
  Value(undefinedBits)

proc boolValue*(b: bool): Value {.inline.} =
  if b: Value(trueBits) else: Value(falseBits)

proc trueValue*(): Value {.inline.} =
  Value(trueBits)

proc falseValue*(): Value {.inline.} =
  Value(falseBits)

proc int32Value*(v: int32): Value {.inline.} =
  Value(numberTag or uint64(uint32(v)))

proc purifyNaN*(v: float64): float64 {.inline.} =
  ## Return the canonical pure NaN for any NaN input.
  if v != v:
    result = cast[float64](pureNaNBits)
  else:
    result = v

proc isImpureNaN*(v: float64): bool {.inline.} =
  ## True when offset encoding would not read back as a double.
  let masked = (cast[uint64](v) + doubleEncodeOffset) and numberTag
  masked == 0 or masked == numberTag

proc doubleValue*(v: float64): Value {.inline.} =
  ## Encode a double. NaNs are purified to the canonical pure NaN.
  let d = purifyNaN(v)
  Value(cast[uint64](d) + doubleEncodeOffset)

proc pointerEncodable*(p: pointer): bool {.inline.} =
  ## True when `p` can be stored directly as a cell value.
  if p == nil:
    return false
  let u = cast[uint64](p)
  (u and notCellMask) == 0 and (u and 0xffff000000000000'u64) == 0

proc cellValue*(p: pointer): Value {.inline.} =
  assert pointerEncodable(p)
  Value(cast[uint64](p))

proc asCell*(v: Value): pointer {.inline.} =
  cast[pointer](uint64(v))

proc cellHeader*(v: Value): ptr CellHeader {.inline.} =
  cast[ptr CellHeader](asCell(v))

proc isCell*(v: Value): bool {.inline.} =
  (uint64(v) and notCellMask) == 0 and uint64(v) != 0

proc isInt32*(v: Value): bool {.inline.} =
  (uint64(v) and numberTag) == numberTag

proc isNumber*(v: Value): bool {.inline.} =
  (uint64(v) and numberTag) != 0

proc isDouble*(v: Value): bool {.inline.} =
  isNumber(v) and not isInt32(v)

proc isBool*(v: Value): bool {.inline.} =
  (uint64(v) and not 1'u64) == falseBits

proc asBool*(v: Value): bool {.inline.} =
  assert isBool(v)
  uint64(v) == trueBits

proc isNull*(v: Value): bool {.inline.} =
  uint64(v) == nullBits

proc isUndefined*(v: Value): bool {.inline.} =
  uint64(v) == undefinedBits

proc isNullOrUndefined*(v: Value): bool {.inline.} =
  (uint64(v) and not undefinedTag) == nullBits

proc isEmpty*(v: Value): bool {.inline.} =
  uint64(v) == emptyBits

proc isDeleted*(v: Value): bool {.inline.} =
  uint64(v) == deletedBits

proc kindOfCell*(v: Value): CellKind {.inline.} =
  if isCell(v):
    cellHeader(v).kind
  else:
    cellInvalid

proc asInt32*(v: Value): int32 {.inline.} =
  assert isInt32(v)
  cast[int32](uint32(uint64(v)))

proc asDouble*(v: Value): float64 {.inline.} =
  assert isDouble(v)
  cast[float64](uint64(v) - doubleEncodeOffset)

proc asNumber*(v: Value): float64 {.inline.} =
  ## Numeric projection for int32 and double values only. No coercion.
  if isInt32(v):
    float64(asInt32(v))
  else:
    asDouble(v)

proc valueEquals*(a, b: Value): bool {.inline.} =
  uint64(a) == uint64(b)

# Friendly host-side constructors/accessors (legacy vancode shape).
# Pure projections only: no coercion beyond number widening, and no
# managed types, so the `--mm:none` embed build stays safe. String
# construction/access needs a runtime and lives in `ffi/client`.

proc initValue*(v: bool): Value {.inline.} =
  ## Friendly constructor (legacy `initValue` shape).
  boolValue(v)

proc initValue*(v: int64): Value {.inline.} =
  ## Friendly constructor: int32 when in range, double otherwise.
  if v >= int64(low(int32)) and v <= int64(high(int32)):
    int32Value(int32(v))
  else:
    doubleValue(float64(v))

proc initValue*(v: int): Value {.inline.} =
  initValue(int64(v))

proc initValue*(v: float64): Value {.inline.} =
  doubleValue(v)

proc intVal*(v: Value): int64 {.inline.} =
  ## Friendly int projection (truncates doubles, 0 when not numeric).
  if isInt32(v):
    int64(asInt32(v))
  elif isDouble(v):
    int64(asDouble(v))
  else:
    0

proc floatVal*(v: Value): float64 {.inline.} =
  ## Friendly float projection (0 when not numeric).
  if isInt32(v) or isDouble(v):
    asNumber(v)
  else:
    0.0

proc boolVal*(v: Value): bool {.inline.} =
  ## Friendly bool projection (false when not a bool).
  isBool(v) and asBool(v)

proc isTruthyValue*(v: Value): bool {.inline.} =
  if isEmpty(v) or isNull(v) or isUndefined(v):
    return false
  if isBool(v):
    return asBool(v)
  if isInt32(v):
    return asInt32(v) != 0
  if isDouble(v):
    let d = asDouble(v)
    return d != 0.0 and d == d
  true
