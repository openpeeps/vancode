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
      ## While allocated: next block in the runtime allocation list.
      ## After sweep: next free block in the size-class free list.
    size*: uint32
      ## Rounded allocation size in bytes, including this header.
    kind*: CellKind
      ## Cell kind tag (`cellString`, `cellArray`, ...).
    marked*: bool
      ## GC mark bit. Cleared for every live cell after each collection.
    reserved*: uint16
      ## Reserved (zero); keeps the header at its asserted size.
    shapeId*: uint32
      ## Shape identity for objects. Zero is reserved for non-objects and
      ## for the initial shape-free slice.

const
  cellInvalid*: CellKind = CellKind(0'u8) ## Invalid/absent cell kind.
  cellString*: CellKind = CellKind(1'u8) ## Rope/flat byte string cell.
  cellArray*: CellKind = CellKind(2'u8) ## Array cell.
  cellObject*: CellKind = CellKind(3'u8) ## Shaped object cell.
  cellFunction*: CellKind = CellKind(4'u8) ## Function value (code block or host-function cell).
  cellCodeBlock*: CellKind = CellKind(5'u8) ## Linked code block cell.
  cellBuilder*: CellKind = CellKind(6'u8) ## Rope string-builder cell (optimizing-tier concat accumulator).
  cellArrayBuffer*: CellKind = CellKind(7'u8) ## ArrayBuffer cell (inline byte storage).
    ## Inline byte storage backing typed array views.
  cellUint8Array*: CellKind = CellKind(8'u8)
    ## Typed array view (buffer + byte offset + length); the view
    ## cell `flags` field carries the clamped flag (1 = clamped).
  cellRegExp*: CellKind = CellKind(9'u8)
    ## Regular expression (pattern string cell, flag bits, and a
    ## mutable lastIndex stored in the cell).
  cellDataView*: CellKind = CellKind(10'u8)
    ## DataView over an ArrayBuffer cell (buffer + offset + length).
  cellAccessor*: CellKind = CellKind(11'u8)
    ## Accessor descriptor stored in an object slot (getter/setter
    ## pair); never a plain JS-visible value: property reads/writes
    ## through the slot invoke the accessor instead.

  numberTag*: uint64 = 0xfffe000000000000'u64
    ## If all mask bits are set the value is int32. If any high bit is set
    ## but not all, the value is a double.
  doubleEncodeOffset*: uint64 = 1'u64 shl 49 ## Offset added to a double's raw bits to encode it as a value word.
  otherTag*: uint64 = 0x2'u64 ## Tag bit marking the small immediates (null/bool/undefined).
  boolTag*: uint64 = 0x4'u64 ## Tag sub-bit for bool immediates under `otherTag`.
  undefinedTag*: uint64 = 0x8'u64 ## Tag sub-bit distinguishing `undefined` from `null`.
  notCellMask*: uint64 = numberTag or otherTag ## Mask of bits that rule out a heap-cell pointer (number tag + other tag).

  emptyBits*: uint64 = 0x0'u64
    ## Array hole and uninitialized slot marker. Never visible as a value.
  deletedBits*: uint64 = 0x4'u64
    ## Hash table deleted marker. Never visible as a value.
  nullBits*: uint64 = otherTag ## Bits of the `null` immediate.
  undefinedBits*: uint64 = otherTag or undefinedTag ## Bits of the `undefined` immediate.
  falseBits*: uint64 = otherTag or boolTag ## Bits of the `false` immediate.
  trueBits*: uint64 = otherTag or boolTag or 0x1'u64 ## Bits of the `true` immediate.

  pureNaNBits*: uint64 = 0x7ff8000000000000'u64 ## Canonical quiet-NaN bit pattern every NaN is purified to on encode.

static:
  assert sizeof(Value) == 8
  # 8-byte pointers on native targets; wasm32 pointers are 32-bit
  # linear-memory offsets that zero-extend into the value word (the
  # heap never allocates at or above 2^32 there), so the same
  # encoding works with the assert relaxed to admit 4-byte pointers.
  assert sizeof(pointer) == 8 or sizeof(pointer) == 4
  assert ((pureNaNBits + doubleEncodeOffset) and numberTag) != 0
  assert ((pureNaNBits + doubleEncodeOffset) and numberTag) != numberTag
  assert sizeof(CellHeader) <= 32

## `==` for cell kinds (raw byte comparison).
proc `==`*(a, b: CellKind): bool {.inline.} =
  uint8(a) == uint8(b)

## `==` for values (bit-wise identity; NaNs are purified on encode, so this is value equality for all representable doubles).
proc `==`*(a, b: Value): bool {.inline.} =
  uint64(a) == uint64(b)

## Raw word bits of a value.
proc bitsOf*(v: Value): uint64 {.inline.} =
  uint64(v)

## Reinterpret raw bits as a value (unchecked inverse of `bitsOf`).
proc fromBits*(bits: uint64): Value {.inline.} =
  Value(bits)

## The empty sentinel (array holes, uninitialized slots). Never a usable program value.
proc emptyValue*(): Value {.inline.} =
  Value(emptyBits)

## The deleted sentinel (hash-table tombstones). Never a usable program value.
proc deletedValue*(): Value {.inline.} =
  Value(deletedBits)

## The `null` immediate.
proc nullValue*(): Value {.inline.} =
  Value(nullBits)

## The `undefined` immediate (missing arguments, missing properties).
proc undefinedValue*(): Value {.inline.} =
  Value(undefinedBits)

## Box a Nim bool as a bool immediate.
proc boolValue*(b: bool): Value {.inline.} =
  if b: Value(trueBits) else: Value(falseBits)

## The `true` immediate.
proc trueValue*(): Value {.inline.} =
  Value(trueBits)

## The `false` immediate.
proc falseValue*(): Value {.inline.} =
  Value(falseBits)

## Box an int32 immediate.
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

## Box a heap cell pointer as a value. The pointer must satisfy `pointerEncodable` (aligned, top bits clear) and point at a runtime-owned cell.
proc cellValue*(p: pointer): Value {.inline.} =
  assert pointerEncodable(p)
  Value(cast[uint64](p))

## Raw cell pointer of a heap value (unchecked; callers must know `v` is a cell).
proc asCell*(v: Value): pointer {.inline.} =
  cast[pointer](uint64(v))

## Header pointer of a cell value (unchecked).
proc cellHeader*(v: Value): ptr CellHeader {.inline.} =
  cast[ptr CellHeader](asCell(v))

## True when `v` is a heap cell pointer (not an immediate, not empty).
proc isCell*(v: Value): bool {.inline.} =
  (uint64(v) and notCellMask) == 0 and uint64(v) != 0

## True when `v` is an int32 immediate.
proc isInt32*(v: Value): bool {.inline.} =
  (uint64(v) and numberTag) == numberTag

## True when `v` is numeric (int32 or double immediate).
proc isNumber*(v: Value): bool {.inline.} =
  (uint64(v) and numberTag) != 0

## True when `v` is a double immediate.
proc isDouble*(v: Value): bool {.inline.} =
  isNumber(v) and not isInt32(v)

## True when `v` is a bool immediate.
proc isBool*(v: Value): bool {.inline.} =
  (uint64(v) and not 1'u64) == falseBits

## Read a bool immediate (asserts `isBool(v)`).
proc asBool*(v: Value): bool {.inline.} =
  assert isBool(v)
  uint64(v) == trueBits

## True when `v` is the `null` immediate.
proc isNull*(v: Value): bool {.inline.} =
  uint64(v) == nullBits

## True when `v` is the `undefined` immediate.
proc isUndefined*(v: Value): bool {.inline.} =
  uint64(v) == undefinedBits

## True when `v` is `null` or `undefined` (both count as absent in host projections).
proc isNullOrUndefined*(v: Value): bool {.inline.} =
  (uint64(v) and not undefinedTag) == nullBits

## True when `v` is the empty sentinel.
proc isEmpty*(v: Value): bool {.inline.} =
  uint64(v) == emptyBits

## True when `v` is the deleted sentinel.
proc isDeleted*(v: Value): bool {.inline.} =
  uint64(v) == deletedBits

## Kind tag of a cell value, or `cellInvalid` for immediates.
proc kindOfCell*(v: Value): CellKind {.inline.} =
  if isCell(v):
    cellHeader(v).kind
  else:
    cellInvalid

## Read an int32 immediate (asserts `isInt32(v)`).
proc asInt32*(v: Value): int32 {.inline.} =
  assert isInt32(v)
  cast[int32](uint32(uint64(v)))

## Read a double immediate (asserts `isDouble(v)`).
proc asDouble*(v: Value): float64 {.inline.} =
  assert isDouble(v)
  cast[float64](uint64(v) - doubleEncodeOffset)

proc asNumber*(v: Value): float64 {.inline.} =
  ## Numeric projection for int32 and double values only. No coercion.
  if isInt32(v):
    float64(asInt32(v))
  else:
    asDouble(v)

## Bit-wise value equality (alias of `==` for tables/sets).
proc valueEquals*(a, b: Value): bool {.inline.} =
  ## Bit equality, with the empty sentinel normalized to undefined:
  ## bare `return;` (and other no-value completions) leak emptyBits as
  ## program values, and guest projections already read them as
  ## undefined, so equality must agree.
  uint64(if isEmpty(a): undefinedValue() else: a) ==
    uint64(if isEmpty(b): undefinedValue() else: b)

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

## Friendly constructor for `int`: int32 when in int32 range, double otherwise.
proc initValue*(v: int): Value {.inline.} =
  initValue(int64(v))

## Friendly constructor for `float64`: a double immediate.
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

proc tryIntVal*(v: Value): tuple[ok: bool, i: int64] {.inline.} =
  ## Checked int projection: `ok` false when not numeric (`intVal`
  ## yields 0 in that case, indistinguishable from a real 0).
  if isInt32(v):
    (true, int64(asInt32(v)))
  elif isDouble(v):
    (true, int64(asDouble(v)))
  else:
    (false, 0'i64)

proc tryFloatVal*(v: Value): tuple[ok: bool, f: float64] {.inline.} =
  ## Checked float projection: `ok` false when not numeric.
  if isInt32(v) or isDouble(v):
    (true, asNumber(v))
  else:
    (false, 0.0)

proc tryBoolVal*(v: Value): tuple[ok: bool, b: bool] {.inline.} =
  ## Checked bool projection: `ok` false when not a bool.
  if isBool(v):
    (true, asBool(v))
  else:
    (false, false)

type
  StringCellPrefix* = object
    ## Mirror of the backend string-cell prefix (backend/heap.nim
    ## `StringCell`): common header, payload length, flags. The
    ## backend static-asserts layout equality, so abi-level readers
    ## (truthiness) can inspect string cells without a runtime.
    cell*: CellHeader
    length*: uint32
      ## Byte/code-unit length (flat), or rope depth count (ropes).
    hash*: uint32
    flags*: uint8
    encoding*: uint8
    reserved*: uint16

const
  stringRopeFlagAbi*: uint8 = 2'u8
    ## Mirror of backend `stringRopeFlag`.

type
  FunctionCellPrefix* = object
    ## Mirror of the backend function-cell prefix (backend/heap.nim
    ## `FunctionCell`) for validation by hosts that cannot import
    ## the backend. The backend static-asserts layout equality.
    cell*: CellHeader
    code*: pointer
    codeId*: uint32
    reserved*: uint32
    env*: Value
    hostFn*: pointer
    hostCtx*: pointer

proc isEmptyStringValue*(v: Value): bool {.inline.} =
  ## True when `v` is a string cell holding zero code units.
  ## Flat cells read the header length; ropes (length = depth)
  ## walk payload children (bounded stack; gigantic all-empty
  ## ropes fall back to `false`/truthy rather than overflowing).
  var stack: array[64, Value]
  var sp = 0
  stack[0] = v
  sp = 1
  while sp > 0:
    dec sp
    let cur = stack[sp]
    let prec = cast[ptr StringCellPrefix](asCell(cur))
    if (prec.flags and stringRopeFlagAbi) == 0:
      if prec.length != 0:
        return false
    else:
      if sp + 2 > stack.len:
        return false
      let payload = cast[ptr UncheckedArray[Value]](
        cast[pointer](cast[int](asCell(cur)) + sizeof(StringCellPrefix)))
      stack[sp] = payload[0]
      stack[sp + 1] = payload[1]
      sp += 2
  true

## Host truthiness projection: false for empty/null/undefined/`false`/numeric zero/NaN/`""`, true otherwise. No coercion of cells.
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
  if isCell(v) and kindOfCell(v) == cellString:
    return not isEmptyStringValue(v)
  true
