## Owned dynamic heap, cells, roots, frames, and mark-sweep GC.
##
## Everything in this module is allocated from memory owned by one Runtime.
## There are no process-global roots and no Nim managed fields in visible
## data. The public types are raw pointers and fixed-layout objects so the
## same core can be compiled standalone with --mm:none.

import std/math

import ../abi/value
import ../abi/types
import ../abi/instr

const
  pageSize* = 65536 ## Bytes per heap page.
  pageHeaderSize* = 32 ## Reserved bytes at the head of each page.
  minBlockSize* = 32 ## Smallest allocation block (size-class 0).
  maxSmallSize* = 4096 ## Largest size-class block; larger allocations round up to 16 bytes.
  sizeClassCount* = 8 ## Number of size classes (powers of two from `minBlockSize`).
  initialGcThreshold* = 1024 * 1024 ## Heap bytes that trigger the first collection.
  stringAsciiFlag* = 1'u8 ## String cell flag: payload is pure ASCII.
  stringRopeFlag* = 2'u8
    ## String cell is a concatenation node (payload holds two child Values)
    ## until flattened.
  stringFlatFlag* = 4'u8
    ## Rope cell that has been flattened; payload[0] is the flat string.
  stringHashFlag* = 8'u8
    ## `hash` holds a computed FNV-1a hash of the code units.
  stringLatin1Encoding* = 1'u8 ## String encoding id: Latin-1 bytes.
  stringUtf16Encoding* = 2'u8 ## String encoding id: UTF-16 code units.
  ropeCellSize* = 64 ## Allocation size of a rope concatenation cell.
  ropeCellClass* = 1 ## Size class of rope cells.
  flatConcatMaxBytes* = 24 ## Byte length under which concatenation flattens eagerly instead of roping.

type
  PageHeader = object
    next*: ptr PageHeader
    blockSize*: uint32
    capacity*: int32
    used*: int32
    sizeClass*: uint8
    reserved*: array[3, uint8]

  StringCell* = object
    ## String cell. Flat payloads follow the header in the same
    ## allocation; rope cells instead hold two child `Value`s in the
    ## payload words (see the `string*Flag` constants).
    cell*: CellHeader
      ## Common cell header.
    length*: uint32
      ## Length in bytes (Latin-1) or code units (UTF-16); rope depth count for ropes.
    hash*: uint32
      ## Cached FNV-1a hash (valid with `stringHashFlag`).
    flags*: uint8
      ## `stringAsciiFlag`/`stringRopeFlag`/`stringFlatFlag`/`stringHashFlag` bits.
    encoding*: uint8
      ## `stringLatin1Encoding` or `stringUtf16Encoding`.
    reserved*: uint16
      ## Padding (zero).

  BuilderCell* = object
    ## Mutable string accumulator used only by the optimizing tier. The
    ## backing buffer is native memory owned by this cell and released when
    ## the cell is swept or the runtime is destroyed.
    cell*: CellHeader
      ## Common cell header.
    length*: uint32
      ## Current byte/unit length in `data`.
    capacity*: uint32
      ## Allocated capacity of `data`.
    data*: pointer
      ## Owned native backing buffer (not a GC cell).
    encoding*: uint8
      ## `stringLatin1Encoding` or `stringUtf16Encoding`.
    flags*: uint8
      ## Encoding/builder flags (see the optimizing tier).
    reserved*: uint16
      ## Padding (zero).

  ArrayCell* = object
    ## Array cell: separately allocated element block.
    cell*: CellHeader
      ## Common cell header.
    elems*: ptr UncheckedArray[Value]
      ## Element block (`capacity` values; holes are `emptyValue()`).
    length*: uint32
      ## Logical element count.
    capacity*: uint32
      ## Allocated element capacity.

  ArrayBufferCell* = object
    ## Inline byte storage (like StringCell): the bytes follow the
    ## header in the same allocation.
    cell*: CellHeader
      ## Common cell header.
    length*: uint32
      ## Byte length; bytes start right after this object.
    reserved*: uint32
      ## Padding (zero).

  TypedArrayCell* = object
    ## View over an ArrayBufferCell: `length` elements starting at
    ## `byteOffset` in the buffer. `flags` bit 0 marks clamped
    ## (Uint8ClampedArray) assignment semantics.
    cell*: CellHeader
      ## Common cell header.
    buffer*: Value
      ## Backing ArrayBuffer cell value.
    byteOffset*: uint32
      ## View start offset in bytes.
    length*: uint32
      ## View length in bytes (Uint8Array element = byte).
    flags*: uint8
      ## Bit 0: clamped-indexing semantics.
    reserved*: array[3, uint8]
      ## Padding (zero).

  DataViewCell* = object
    ## Byte window over an ArrayBufferCell for arbitrary-width access.
    cell*: CellHeader
      ## Common cell header.
    buffer*: Value
      ## Backing ArrayBuffer cell value.
    byteOffset*: uint32
      ## Window start offset in bytes.
    byteLength*: uint32
      ## Window length in bytes.

  RegExpCell* = object
    ## `flags` bits: 1 global, 2 ignoreCase, 4 multiline, 8 dotAll,
    ## 16 sticky, 32 unicode, 64 hasIndices.
    cell*: CellHeader
      ## Common cell header.
    pattern*: Value
      ## Pattern string cell value.
    lastIndex*: int64
      ## Mutable match cursor (`lastIndex` semantics).
    flags*: uint8
      ## Flag bitmask (see type doc).
    reserved*: array[7, uint8]
      ## Padding (zero).

  ObjectCell* = object
    ## Shaped object: property values in shape-slot order.
    cell*: CellHeader
      ## Common cell header (`shapeId` selects the shape).
    slots*: ptr UncheckedArray[Value]
      ## Property value block (shape order).
    slotCount*: uint32
      ## Live slot count (mirrors the shape at allocation growth).
    capacity*: uint32
      ## Allocated slot capacity.

  AccessorCell* = object
    ## Accessor descriptor stored in an object slot whose shape
    ## slot-kind byte marks it as an accessor (bit 0). Reads/writes
    ## through the slot invoke `get`/`set` instead of returning or
    ## replacing the cell (VM + JIT slow paths). Either side may be
    ## the undefined immediate (absent).
    cell*: CellHeader
      ## Common cell header.
    get*: Value
      ## Getter callable value (or undefined).
    set*: Value
      ## Setter callable value (or undefined).

  KeyEntry = object
    bytes*: ptr UncheckedArray[char]
    length*: uint32
    hash*: uint32

  CustomOpEntry = object
    ## One identifier binding for `opCustom` (key 0 = empty slot;
    ## interned keys start at 1).
    key: uint32
    kind: uint8

  Shape* = object
    ## Dense property shape. Slot offsets are the index of each key in
    ## `keyIds`. Dictionary mode is reserved for a later large-shape path.
    keyIds*: ptr UncheckedArray[KeyId]
      ## Property keys in slot order.
    count*: uint32
      ## Number of keys/slots.
    capacity*: uint32
      ## Allocated key capacity.
    parent*: uint32
      ## Parent shape id this shape transitioned from (0 = root/empty).
    transitionKey*: KeyId
      ## Key added to reach this shape from `parent`.
    prototype*: Value
      ## Prototype value for objects of this shape.
    version*: uint32
      ## Shape version (bumped when the prototype link changes).
    dictionary*: bool
      ## Reserved: dictionary-mode layout flag.
    reserved*: array[3, uint8]
      ## Padding (zero).
    sealed*: bool
      ## Sealed shape: no new properties may be added (existing
      ## slots keep their kind bytes). Guest frontends map this to
      ## their preventExtensions/seal/freeze state.
    layoutId*: uint32
      ## Interned layout identity: key sequence + slot kinds +
      ## sealed flag, ignoring the prototype cell. Shapes minted
      ## per distinct prototype cell (capture envs, per-request
      ## wrappers) share a layout id, so compiled guards can key on
      ## layout instead of exact shape id (see `internLayout`).
    slotKinds*: ptr UncheckedArray[uint8]
      ## Per-slot kind byte parallel to `keyIds`, or nil when every
      ## slot is a plain enumerable writable configurable data slot.
      ## Bit 0: the slot is an accessor (its value is an
      ## `AccessorCell`). Bit 1: hidden from host enumeration
      ## helpers (guest non-enumerable attribute). Bit 2: data slot
      ## is not writable through property assignment (guest
      ## writable:false). Bit 3: slot is not configurable/deletable
      ## (guest configurable:false). Shapes are immutable once
      ## published, so inline caches keyed by shape id stay sound
      ## when a slot flips kind: flips transition to a cached
      ## sibling shape instead of mutating this one.

  LayoutEntry* = object
    ## One interned shape layout: the recursive signature shared by
    ## every shape with the same key sequence, slot kinds, and
    ## sealed flag, regardless of prototype cell.
    parentLayout*: uint32
      ## Layout id of the parent shape (0 for the empty root).
    transitionKey*: uint32
      ## Key added from the parent (0 for root/sibling layouts).
    sealed*: bool
      ## Sealed flag of shapes with this layout.
    reserved*: array[3, uint8]
      ## Padding (zero).
    kindsHash*: uint64
      ## Hash of the full slot-kind sequence (bucket key only;
      ## verification compares kinds against `repShape` directly).
    repShape*: uint32
      ## Representative shape id whose key/kind arrays define this
      ## layout (verification reads them; shapes are immortal).

  FrameObj* = object
    ## One activation frame: GC-scanned slot array linked into the
    ## runtime's frame list for the duration of the call.
    next*: ptr FrameObj
      ## Next live frame (runtime list head).
    slots*: ptr UncheckedArray[Value]
      ## Slot block (arguments first, then locals/temps).
    count*: int
      ## Slot count.

  Frame* = ptr FrameObj
    ## Handle to a frame object (raw pointer; freed via the runtime).

  RootRangeObj = object
    next*: ptr RootRangeObj
    values*: ptr UncheckedArray[Value]
    count*: int

  RootRange* = ptr RootRangeObj
    ## Handle to a registered GC root range (Value block + count).

  RuntimeModuleObj* = object
    ## One module's isolated runtime namespace. Globals and the optional
    ## namespace value are traced by the runtime collector.
    id*: uint32
      ## Frontend module id.
    globalCount*: int32
      ## Allocated global slots.
    initState*: uint8
      ## Loader-managed init lifecycle byte (0 fresh, 1 running, 2 done, 3 failed by convention).
    reserved*: array[3, uint8]
      ## Padding (zero).
    globals*: ptr UncheckedArray[Value]
      ## Global slot block.
    namespace*: Value
      ## Optional GC-traced namespace object for the module.

  RuntimeModule* = ptr RuntimeModuleObj
    ## Handle to a runtime module object.

  FunctionCell* = object
    ## Callable cell: either compiled code (`code`/`codeId`) or a native
    ## host function (`hostFn`/`hostCtx`), plus the captured environment.
    cell*: CellHeader
      ## Common cell header.
    code*: pointer
      ## Code-block pointer (compiled functions; nil for host cells).
    codeId*: uint32
      ## Code id (registry fallback lookup).
    reserved*: uint32
      ## Padding (zero).
    env*: Value
      ## Captured closure environment (empty = none).
    hostFn*: pointer
      ## Non-nil for host-function cells (no code block): a C-callable
      ## `HostFunctionProc` (see vm.nim) invoked by `opCall`.
    hostCtx*: pointer

  GcStats* = object
    ## Outcome of one `collectGarbage` run.
    markedCells*: int
      ## Cells marked live.
    sweptCells*: int
      ## Cells freed back to free lists.
    liveBytes*: int
      ## Live heap bytes after collection.
    heapBytes*: int
      ## Total allocated heap bytes after collection.
    collections*: int
      ## Lifetime collection count including this run.

  HeapStats* = object
    ## Point-in-time runtime counters (`heapStats`).
    heapBytes*: int
      ## Currently allocated heap bytes.
    committedBytes*: int
      ## Bytes obtained from the allocator: retained pages plus live
      ## large cells. Includes page headers and unused page tails;
      ## pages are never released mid-session, so this is monotonic
      ## apart from large-cell churn.
    peakHeapBytes*: int
      ## High-water mark of `heapBytes`.
    peakCommittedBytes*: int
      ## High-water mark of `committedBytes`.
    gcKind*: GcKind
      ## Current lifetime policy; `gcArena` flips one-way to
      ## `gcMarkSweep` at the arena threshold.
    liveBytes*: int
      ## Bytes in live blocks (approx. tracked at allocation).
    collections*: int
      ## Lifetime collections.
    sweptCells*: int
      ## Lifetime swept cells.
    rootCount*: int
      ## Explicit roots currently pushed.
    frameCount*: int
      ## Live frames.
    rootRangeCount*: int
      ## Registered root ranges.
    codeBlockCount*: int
      ## Registered code blocks.
    keyCount*: int
      ## Interned keys.
    shapeCount*: int
      ## Shapes (excluding the reserved id 0).

  RuntimeObj* = object
    ## The owned heap and all registries of one runtime. All fields are
    ## raw storage managed by this module (no Nim containers), so the
    ## object itself is safe under `--mm:none`.
    pages*: ptr PageHeader
      ## All mapped pages (newest first).
    currentPages*: array[sizeClassCount, ptr PageHeader]
      ## Bump page per size class.
    freeLists*: array[sizeClassCount, ptr CellHeader]
      ## Swept-block free lists per size class.
    allocated*: ptr CellHeader
      ## Head of the allocation list (all live-size blocks).
    heapBytes*: int
      ## Bytes handed out by the allocator.
    liveBytes*: int
      ## Bytes in allocated (non-free) blocks.
    nextGcBytes*: int
      ## Heap-bytes threshold for the next automatic collection. In
      ## arena mode this is aligned with `arenaThresholdBytes` so the
      ## generated-code rope fast path diverts to the slow allocator
      ## exactly at the arena cutoff.
    gcKind*: GcKind
      ## Lifetime policy selected at creation (see `setGcMode`).
      ## Transitions one-way `gcArena -> gcMarkSweep` at the threshold.
    arenaThresholdBytes*: int
      ## Soft cutoff bounding arena mode (resolved at `setGcMode`;
      ## 0 in mark-sweep mode). Not a memory limit.
    committedBytes*: int
      ## Bytes obtained from the allocator: `pageSize` per page opened
      ## in `newPage`, plus each live large allocation. Decremented
      ## only when a large allocation is swept; pages are retained
      ## until teardown.
    peakHeapBytes*: int
      ## High-water mark of `heapBytes`. Updated on the Nim allocation
      ## paths and caught up in `heapStats` (generated-code rope pops
      ## raise `heapBytes` without a Nim-path update).
    peakCommittedBytes*: int
      ## High-water mark of `committedBytes` (Nim paths only, exact).
    collections*: int
      ## Lifetime collections.
    sweptCells*: int
      ## Lifetime swept cells.
    rootStack*: ptr UncheckedArray[Value]
      ## Explicit GC root stack block.
    rootLen*: int
      ## Roots pushed.
    rootCap*: int
      ## Root-stack capacity.
    worklist*: ptr UncheckedArray[ptr CellHeader]
      ## Mark-phase traversal stack.
    worklistLen*: int
      ## Worklist depth.
    worklistCap*: int
      ## Worklist capacity.
    frames*: Frame
      ## Live activation frames (GC-scanned).
    globals*: ptr UncheckedArray[Value]
      ## Legacy alias to module 0's globals for single-module callers.
    modules*: ptr UncheckedArray[RuntimeModule]
      ## Runtime modules by id (index = module id).
    moduleLen*: int32
      ## Modules created (high-water id + 1).
    moduleCap*: int32
      ## Module array capacity.
    charStrings*: array[256, Value]
      ## Cached single-char string cells (Latin-1).
    rootRanges*: RootRange
      ## Registered root ranges (GC scan list).
    rootRangeCount*: int
      ## Registered ranges.
    codeBlocks*: ptr UncheckedArray[pointer]
      ## Code-block registry (handles by registration order).
    codeLen*: int
      ## Registered code blocks.
    codeCap*: int
      ## Registry capacity.
    codeById*: ptr UncheckedArray[pointer]
      ## Open-addressing index from code id to registered block
      ## pointer (first registration wins per id, matching the
      ## linear registry scan this replaces).
    codeByIdCap*: int
      ## Code-id hash table capacity (power of two).
    codeByIdUsed*: int
      ## Occupied code-id hash slots.
    keys*: ptr UncheckedArray[KeyEntry]
      ## Interned key entries (index = KeyId - 1).
    keyLen*: int
      ## Interned keys.
    keyCap*: int
      ## Key array capacity.
    keyTable*: ptr UncheckedArray[int32]
      ## Open-addressing hash index into `keys`.
    keyTableCap*: int
      ## Hash table capacity (power of two).
    keyTableUsed*: int
      ## Occupied hash slots.
    customOps*: ptr UncheckedArray[CustomOpEntry]
      ## `opCustom` identifier bindings (linear scan; hosts
      ## register a handful before execution).
    customOpLen*: int
      ## Bindings registered.
    customOpCap*: int
      ## Binding array capacity.
    shapes*: ptr UncheckedArray[ptr Shape]
      ## Shapes by id (index = shape id; 0 reserved).
    shapeLen*: int
      ## Shapes created (high-water id + 1).
    shapeCap*: int
      ## Shape array capacity.
    emptyShapeId*: uint32
      ## Id of the empty (no-properties) shape.
    shapeTable*: ptr UncheckedArray[int32]
      ## Open-addressing hash index into `shapes` for transition
      ## lookups (shape id 0 = empty slot). Replaces linear scans:
      ## shape counts grow with distinct prototype cells (capture
      ## envs, per-request objects), so scans were quadratic.
    shapeTableCap*: int
      ## Hash table capacity (power of two).
    shapeTableUsed*: int
      ## Occupied hash slots.
    layouts*: ptr UncheckedArray[LayoutEntry]
      ## Interned shape layouts by layout id (index 0 reserved).
    layoutLen*: int
      ## Layouts created (high-water id + 1).
    layoutCap*: int
      ## Layout array capacity.
    layoutTable*: ptr UncheckedArray[int32]
      ## Open-addressing hash index into `layouts`.
    layoutTableCap*: int
      ## Layout hash table capacity (power of two).
    layoutTableUsed*: int
      ## Occupied layout hash slots.

    # Internal accounting kept explicit because this module intentionally
    # contains no managed containers.
    frameCount*: int
    stackBase*: uint64
      ## Shallowest observed `runInterpreter` stack address (0 =
      ## unset); `stackLimit` is the compiled-entry guard floor
      ## derived from it (see vm.runInterpreter / jit invokeCompiled).
    stackLimit*: uint64

  Runtime* = ptr RuntimeObj
    ## Handle to a runtime object (raw pointer; owned by the creator).

static:
  assert sizeof(PageHeader) <= pageHeaderSize
  assert minBlockSize == 32
  assert (32 shl (sizeClassCount - 1)) == maxSmallSize

static:
  # abi/value.nim mirrors the StringCell prefix for runtime-free
  # readers (empty-string truthiness); keep the layouts identical.
  doAssert sizeof(StringCell) == sizeof(StringCellPrefix)
  doAssert offsetof(StringCell, length) == offsetof(StringCellPrefix, length)
  doAssert offsetof(StringCell, flags) == offsetof(StringCellPrefix, flags)
  doAssert stringRopeFlag == stringRopeFlagAbi
  doAssert sizeof(FunctionCell) == sizeof(FunctionCellPrefix)
  doAssert offsetof(FunctionCell, hostFn) ==
    offsetof(FunctionCellPrefix, hostFn)
  doAssert offsetof(FunctionCell, hostCtx) ==
    offsetof(FunctionCellPrefix, hostCtx)

proc fatalOutOfMemory(): void {.noreturn.} =
  assert false
  quit(1)

proc checkAlloc(p: pointer) {.inline.} =
  if p == nil:
    fatalOutOfMemory()

proc bytePtr(p: pointer, offset: int): pointer {.inline.} =
  cast[pointer](cast[int](p) + offset)

proc alignUpInt(v, alignment: int): int {.inline.} =
  (v + alignment - 1) and not (alignment - 1)

proc sizeClassFor(size: int): int =
  var blockSize = minBlockSize
  result = 0
  while blockSize < size:
    blockSize = blockSize * 2
    inc result
  assert result < sizeClassCount

proc blockSizeForClass(idx: int): int {.inline.} =
  minBlockSize shl idx

proc roundedAllocSize(size: int): int =
  if size <= maxSmallSize:
    blockSizeForClass(sizeClassFor(max(size, minBlockSize)))
  else:
    alignUpInt(size, 16)

proc bumpPeaks(rt: Runtime) {.inline.} =
  ## Raise the peak watermarks to the current counter values.
  if rt.heapBytes > rt.peakHeapBytes:
    rt.peakHeapBytes = rt.heapBytes
  if rt.committedBytes > rt.peakCommittedBytes:
    rt.peakCommittedBytes = rt.committedBytes

## Shape record for `shapeId`, or nil for id 0/out-of-range.
proc shapeOf*(rt: Runtime, shapeId: uint32): ptr Shape {.inline.} =
  if rt == nil or shapeId == 0 or rt.shapes == nil:
    return nil
  if int(shapeId) >= rt.shapeLen:
    return nil
  rt.shapes[int(shapeId)]

proc hashBytes(data: ptr UncheckedArray[char], len: int): tuple[hash: uint32, ascii: bool] =
  var h = 2166136261'u32
  var ascii = true
  for i in 0 ..< len:
    let b = uint8(data[i])
    if b >= 128'u8:
      ascii = false
    h = (h xor uint32(b)) * 16777619'u32
  result = (h, ascii)

proc newPage(rt: Runtime, idx: int): ptr PageHeader =
  let mem = alloc0(pageSize)
  checkAlloc(mem)
  result = cast[ptr PageHeader](mem)
  result.next = rt.pages
  rt.pages = result
  result.blockSize = uint32(blockSizeForClass(idx))
  result.capacity = int32((pageSize - pageHeaderSize) div int(result.blockSize))
  result.used = 0
  result.sizeClass = uint8(idx)
  rt.committedBytes += pageSize
  bumpPeaks(rt)

proc carveBlock(rt: Runtime, idx: int): ptr CellHeader =
  var page = rt.currentPages[idx]
  if page == nil or page.used >= page.capacity:
    page = newPage(rt, idx)
    rt.currentPages[idx] = page
  let offset = pageHeaderSize + int(page.used) * int(page.blockSize)
  result = cast[ptr CellHeader](bytePtr(cast[pointer](page), offset))
  inc page.used

var gcAllocTotal* {.global.}: int64
  ## Lifetime cell allocations through the Nim allocator paths
  ## (`allocCell`/`allocRopeCell`); generated-code rope pops bypass
  ## this counter, so `gcSweptTotal` is the authoritative measure
  ## over a measurement window.
var gcSweptTotal* {.global.}: int64
  ## Lifetime swept cells across all collections (all paths).
var gcCollectTotal* {.global.}: int64
  ## Lifetime collections across all runtimes.
var gcAllocByKind* {.global.}: array[12, int64]
  ## Lifetime allocations by cell kind (index = CellKind byte) through
  ## the Nim allocator paths; generated-code rope pops are not counted
  ## here (they are string-builder cells, swept-counted only).

proc allocRawBlock(rt: Runtime, size: int): ptr CellHeader =
  inc gcAllocTotal
  let rounded = roundedAllocSize(size)
  if rounded <= maxSmallSize:
    let idx = sizeClassFor(rounded)
    let freeBlock = rt.freeLists[idx]
    if freeBlock != nil:
      rt.freeLists[idx] = freeBlock.next
      zeroMem(cast[pointer](freeBlock), rounded)
      result = freeBlock
    else:
      result = carveBlock(rt, idx)
  else:
    let mem = alloc0(rounded)
    checkAlloc(mem)
    result = cast[ptr CellHeader](mem)
    rt.committedBytes += rounded
  rt.heapBytes += rounded
  bumpPeaks(rt)
  result.size = uint32(rounded)
  result.next = rt.allocated
  rt.allocated = result

proc worklistPush(rt: Runtime, cell: ptr CellHeader) =
  if rt.worklistLen >= rt.worklistCap:
    let newCap = if rt.worklistCap == 0: 128 else: rt.worklistCap * 2
    let mem = if rt.worklist == nil:
      alloc0(newCap * sizeof(ptr CellHeader))
    else:
      realloc(cast[pointer](rt.worklist), newCap * sizeof(ptr CellHeader))
    checkAlloc(mem)
    rt.worklist = cast[ptr UncheckedArray[ptr CellHeader]](mem)
    rt.worklistCap = newCap
  rt.worklist[rt.worklistLen] = cell
  inc rt.worklistLen

proc markCell(rt: Runtime, cell: ptr CellHeader) =
  if cell == nil or cell.marked:
    return
  cell.marked = true
  worklistPush(rt, cell)

proc markValue(rt: Runtime, v: Value) =
  if isCell(v):
    markCell(rt, cellHeader(v))

proc stringDataPtr(cell: ptr StringCell): ptr UncheckedArray[char] {.inline.} =
  cast[ptr UncheckedArray[char]](bytePtr(cast[pointer](cell), sizeof(StringCell)))

proc stringPayload(cell: ptr StringCell): ptr UncheckedArray[Value] {.inline.} =
  cast[ptr UncheckedArray[Value]](bytePtr(cast[pointer](cell), sizeof(StringCell)))

proc arrayElements(cell: ptr ArrayCell): ptr UncheckedArray[Value] {.inline.} =
  cell.elems

proc releaseArrayElems(cell: ptr CellHeader) =
  if cell == nil or cell.kind != cellArray:
    return
  let arr = cast[ptr ArrayCell](cell)
  if arr.elems != nil:
    dealloc(cast[pointer](arr.elems))
    arr.elems = nil
  arr.length = 0
  arr.capacity = 0

proc objectSlots(cell: ptr ObjectCell): ptr UncheckedArray[Value] {.inline.} =
  cell.slots

proc releaseObjectSlots(cell: ptr CellHeader) =
  if cell == nil or cell.kind != cellObject:
    return
  let obj = cast[ptr ObjectCell](cell)
  if obj.slots != nil:
    dealloc(cast[pointer](obj.slots))
    obj.slots = nil
  obj.slotCount = 0
  obj.capacity = 0

proc releaseBuilder(cell: ptr CellHeader) =
  if cell == nil or cell.kind != cellBuilder:
    return
  let b = cast[ptr BuilderCell](cell)
  if b.data != nil:
    dealloc(b.data)
    b.data = nil
  b.length = 0
  b.capacity = 0

proc traceCell(rt: Runtime, cell: ptr CellHeader) =
  case cell.kind
  of cellArray:
    let arr = cast[ptr ArrayCell](cell)
    let elems = arrayElements(arr)
    for i in 0 ..< int(arr.length):
      markValue(rt, elems[i])
  of cellFunction:
    let functor = cast[ptr FunctionCell](cell)
    markValue(rt, functor.env)
  of cellString:
    let sc = cast[ptr StringCell](cell)
    if (sc.flags and stringRopeFlag) != 0:
      let payload = stringPayload(sc)
      if (sc.flags and stringFlatFlag) != 0:
        markValue(rt, payload[0])
      else:
        markValue(rt, payload[0])
        markValue(rt, payload[1])
  of cellUint8Array:
    let view = cast[ptr TypedArrayCell](cell)
    markValue(rt, view.buffer)
  of cellRegExp:
    let rx = cast[ptr RegExpCell](cell)
    markValue(rt, rx.pattern)
  of cellDataView:
    let dv = cast[ptr DataViewCell](cell)
    markValue(rt, dv.buffer)
  of cellAccessor:
    let acc = cast[ptr AccessorCell](cell)
    markValue(rt, acc.get)
    markValue(rt, acc.set)
  of cellBuilder, cellArrayBuffer:
    discard
  of cellObject:
    let obj = cast[ptr ObjectCell](cell)
    let shape = shapeOf(rt, cell.shapeId)
    if shape != nil:
      markValue(rt, shape.prototype)
    let slots = objectSlots(obj)
    for i in 0 ..< int(obj.slotCount):
      markValue(rt, slots[i])
  else:
    discard

proc collectGarbage*(rt: Runtime): GcStats =
  ## Run one stop-the-world mark-sweep collection.
  ##
  ## Roots are the explicit root stack, global slots, every registered
  ## frame, registered root ranges, and prototypes referenced by the shape
  ## registry. The collector is non-moving: live cells keep their addresses.
  assert rt != nil
  rt.worklistLen = 0

  for i in 0 ..< rt.rootLen:
    markValue(rt, rt.rootStack[i])
  for i in 0 ..< int(rt.moduleLen):
    let module = rt.modules[i]
    if module == nil:
      continue
    for g in 0 ..< int(module.globalCount):
      markValue(rt, module.globals[g])
    markValue(rt, module.namespace)
  for i in 0 ..< 256:
    if rt.charStrings[i] != emptyValue():
      markValue(rt, rt.charStrings[i])
  var frame = rt.frames
  while frame != nil:
    for i in 0 ..< frame.count:
      markValue(rt, frame.slots[i])
    frame = frame.next
  var range = rt.rootRanges
  while range != nil:
    for i in 0 ..< range.count:
      markValue(rt, range.values[i])
    range = range.next
  for i in 1 ..< rt.shapeLen:
    let shape = rt.shapes[i]
    if shape != nil:
      markValue(rt, shape.prototype)

  while rt.worklistLen > 0:
    dec rt.worklistLen
    traceCell(rt, rt.worklist[rt.worklistLen])

  var prev: ptr CellHeader = nil
  var cur = rt.allocated
  while cur != nil:
    let next = cur.next
    let size = int(cur.size)
    if cur.marked:
      cur.marked = false
      inc result.markedCells
      result.liveBytes += size
      prev = cur
    else:
      if prev == nil:
        rt.allocated = next
      else:
        prev.next = next
      inc result.sweptCells
      rt.heapBytes -= size
      releaseObjectSlots(cur)
      releaseArrayElems(cur)
      releaseBuilder(cur)
      if size <= maxSmallSize:
        let idx = sizeClassFor(size)
        cur.kind = cellInvalid
        cur.marked = false
        cur.next = rt.freeLists[idx]
        rt.freeLists[idx] = cur
      else:
        dealloc(cast[pointer](cur))
        rt.committedBytes -= size
    cur = next

  rt.liveBytes = result.liveBytes
  rt.sweptCells += result.sweptCells
  gcSweptTotal += result.sweptCells
  inc gcCollectTotal
  inc rt.collections
  result.heapBytes = rt.heapBytes
  result.collections = rt.collections
  rt.nextGcBytes = max(initialGcThreshold, rt.heapBytes * 2)
  result

proc setGcMode*(rt: Runtime, kind: GcKind,
    arenaThresholdBytes: int = 0): bool =
  ## Select the runtime lifetime policy. Must be called before the
  ## first heap cell is allocated (fresh runtime); returns false for
  ## a nil runtime or when called too late. `gcArena` defers
  ## reclamation (bump allocation, no collections for size reasons)
  ## until an allocation's threshold projection crosses
  ## `arenaThresholdBytes` (0 = `defaultArenaThresholdBytes`), then
  ## flips one-way to `gcMarkSweep` and collects once. The threshold
  ## is a soft cutoff for arena mode, not a memory limit: pages are
  ## retained and the heap may keep growing past it afterwards.
  if rt == nil:
    return false
  if rt.pages != nil or rt.collections > 0:
    return false
  rt.gcKind = kind
  if kind == gcArena:
    rt.arenaThresholdBytes =
      if arenaThresholdBytes > 0: arenaThresholdBytes
      else: defaultArenaThresholdBytes
    # Align the generated-code rope fast path (which compares
    # heapBytes against nextGcBytes) with the arena cutoff: it
    # diverts to the slow allocator exactly where the transition
    # runs. `collectGarbage` resets nextGcBytes at the flip.
    rt.nextGcBytes = rt.arenaThresholdBytes
  else:
    rt.arenaThresholdBytes = 0
  true

proc cellCommittedProj(rt: Runtime, rounded: int): int =
  ## `committedBytes` after handing out a `rounded` block on the path
  ## `allocRawBlock` would actually take: free stock and a non-full
  ## current page commit nothing new; a new page commits `pageSize`;
  ## a large block commits its rounded size. Arena pre-check only.
  ## (In arena mode free lists hold only rope-refill stock, never
  ## swept blocks, so the ordinary pop path needs no arena branch.)
  if rounded > maxSmallSize:
    return rt.committedBytes + rounded
  let idx = sizeClassFor(rounded)
  if rt.freeLists[idx] != nil:
    return rt.committedBytes
  let page = rt.currentPages[idx]
  if page == nil or page.used >= page.capacity:
    rt.committedBytes + pageSize
  else:
    rt.committedBytes

proc ropeCommittedProj(rt: Runtime): int =
  ## `committedBytes` after the next `allocRopeCell`. The 64-block
  ## refill opens at most one page (the rope class holds 1023 blocks
  ## per page), and only when the free list is empty and the current
  ## rope page cannot hold the whole batch. Generated-code pops
  ## never open pages, so they need no committed check.
  if rt.freeLists[ropeCellClass] != nil:
    return rt.committedBytes
  let page = rt.currentPages[ropeCellClass]
  if page == nil or int(page.capacity) - int(page.used) < 64:
    rt.committedBytes + pageSize
  else:
    rt.committedBytes

proc arenaTransition(rt: Runtime, heapProj, committedProj: int): bool =
  ## One-way arena exhaustion: when either projection crosses the
  ## soft threshold, flip permanently to mark-sweep and collect once
  ## (which also resets `nextGcBytes`); the pending allocation then
  ## proceeds under mark-sweep rules. Returns true when it ran.
  if rt.gcKind != gcArena:
    return false
  if heapProj <= rt.arenaThresholdBytes and
      committedProj <= rt.arenaThresholdBytes:
    return false
  rt.gcKind = gcMarkSweep
  discard collectGarbage(rt)
  true

## Allocate a cell of `kind` with at least `size` bytes (auto-collects past the GC threshold when needed; in arena mode a crossing projection flips one-way to mark-sweep instead, see `setGcMode`).
proc allocCell*(rt: Runtime, kind: CellKind, size: int,
    shapeId: uint32 = 0): ptr CellHeader =
  if int(uint8(kind)) < gcAllocByKind.len:
    inc gcAllocByKind[int(uint8(kind))]
  assert rt != nil
  assert size >= sizeof(CellHeader)
  let rounded = roundedAllocSize(size)
  if rt.gcKind == gcArena:
    discard arenaTransition(rt, rt.heapBytes + rounded,
      cellCommittedProj(rt, rounded))
  elif rt.heapBytes + rounded > rt.nextGcBytes:
    discard collectGarbage(rt)
  result = allocRawBlock(rt, size)
  assert pointerEncodable(cast[pointer](result))
  result.kind = kind
  result.marked = false
  result.reserved = 0
  result.shapeId = shapeId

proc allocRopeCell*(rt: Runtime): ptr CellHeader =
  ## Fast path for fixed-size rope cells. Pops a 64-byte block from the
  ## size-class free list without zeroing; callers initialize every field.
  inc gcAllocTotal
  inc gcAllocByKind[int(uint8(cellString))]
  assert rt != nil
  static:
    assert sizeof(StringCell) + 2 * sizeof(Value) <= ropeCellSize
  if rt.gcKind == gcArena:
    discard arenaTransition(rt, rt.heapBytes + ropeCellSize,
      ropeCommittedProj(rt))
  elif rt.heapBytes + ropeCellSize > rt.nextGcBytes:
    discard collectGarbage(rt)
  if rt.freeLists[ropeCellClass] == nil:
    # Refill in a batch so JIT fast paths can pop the free list directly
    # instead of re-entering the slow allocator on every append.
    for i in 0 ..< 64:
      let blk = carveBlock(rt, ropeCellClass)
      blk.next = rt.freeLists[ropeCellClass]
      rt.freeLists[ropeCellClass] = blk
  let freeBlock = rt.freeLists[ropeCellClass]
  rt.freeLists[ropeCellClass] = freeBlock.next
  result = freeBlock
  rt.heapBytes += ropeCellSize
  bumpPeaks(rt)
  result.size = uint32(ropeCellSize)
  result.next = rt.allocated
  rt.allocated = result
  result.kind = cellString
  result.marked = false
  result.reserved = 0
  result.shapeId = 0

proc growRootStack(rt: Runtime) =
  let newCap = if rt.rootCap == 0: 64 else: rt.rootCap * 2
  let mem = if rt.rootStack == nil:
    alloc0(newCap * sizeof(Value))
  else:
    realloc(cast[pointer](rt.rootStack), newCap * sizeof(Value))
  checkAlloc(mem)
  rt.rootStack = cast[ptr UncheckedArray[Value]](mem)
  rt.rootCap = newCap

proc registerRootRange*(rt: Runtime, values: ptr UncheckedArray[Value],
    count: int): RootRange =
  ## Register an external/clients-owned Value array as a GC root range.
  ## The range struct is owned by the runtime; the values array remains
  ## owned by the caller and must outlive the registration.
  assert rt != nil
  assert count >= 0
  if count == 0 or values == nil:
    return nil
  let mem = alloc0(sizeof(RootRangeObj))
  checkAlloc(mem)
  result = cast[RootRange](mem)
  result.values = values
  result.count = count
  result.next = rt.rootRanges
  rt.rootRanges = result
  inc rt.rootRangeCount

proc unregisterRootRange*(rt: Runtime, range: RootRange) =
  ## Remove a root range previously returned by `registerRootRange`.
  if rt == nil or range == nil:
    return
  var prev: RootRange = nil
  var cur = rt.rootRanges
  while cur != nil and cur != range:
    prev = cur
    cur = cur.next
  assert cur == range
  if prev == nil:
    rt.rootRanges = range.next
  else:
    prev.next = range.next
  dec rt.rootRangeCount
  dealloc(cast[pointer](range))

proc registerCodeBlock*(rt: Runtime, blk: pointer): int =
  ## Append an opaque code-block pointer to the runtime registry and
  ## return its registry index. Code modules own the pointed-to object.
  assert rt != nil
  assert blk != nil
  if rt.codeLen >= rt.codeCap:
    let newCap = if rt.codeCap == 0: 16 else: rt.codeCap * 2
    let mem = if rt.codeBlocks == nil:
      alloc0(newCap * sizeof(pointer))
    else:
      realloc(cast[pointer](rt.codeBlocks), newCap * sizeof(pointer))
    checkAlloc(mem)
    rt.codeBlocks = cast[ptr UncheckedArray[pointer]](mem)
    rt.codeCap = newCap
  result = rt.codeLen
  rt.codeBlocks[result] = blk
  inc rt.codeLen

proc unregisterCodeBlock*(rt: Runtime, blk: pointer) =
  ## Remove a code-block pointer from the registry when present.
  if rt == nil or blk == nil:
    return
  for i in 0 ..< rt.codeLen:
    if rt.codeBlocks[i] == blk:
      dec rt.codeLen
      rt.codeBlocks[i] = rt.codeBlocks[rt.codeLen]
      rt.codeBlocks[rt.codeLen] = nil
      return

## Registered code block at registry index `idx` (asserts bounds).
proc codeBlockAt*(rt: Runtime, idx: int): pointer {.inline.} =
  assert rt != nil
  assert idx >= 0 and idx < rt.codeLen
  rt.codeBlocks[idx]

## Number of registered code blocks (0 for nil runtime).
proc codeBlockCount*(rt: Runtime): int {.inline.} =
  if rt == nil: 0 else: rt.codeLen

proc keyBytesEqual(a: ptr UncheckedArray[char], aLen: int,
    b: ptr UncheckedArray[char], bLen: int): bool =
  if aLen != bLen:
    return false
  for i in 0 ..< aLen:
    if a[i] != b[i]:
      return false
  true

proc growKeyTable(rt: Runtime) =
  let newCap = if rt.keyTableCap == 0: 128 else: rt.keyTableCap * 2
  let mem = alloc0(newCap * sizeof(int32))
  checkAlloc(mem)
  let newTable = cast[ptr UncheckedArray[int32]](mem)
  let mask = newCap - 1
  for i in 0 ..< rt.keyLen:
    var idx = int(rt.keys[i].hash and uint32(mask))
    while newTable[idx] != 0:
      idx = (idx + 1) and mask
    newTable[idx] = int32(i + 1)
  if rt.keyTable != nil:
    dealloc(cast[pointer](rt.keyTable))
  rt.keyTable = newTable
  rt.keyTableCap = newCap

proc growKeys(rt: Runtime) =
  if rt.keyLen < rt.keyCap:
    return
  let newCap = if rt.keyCap == 0: 128 else: rt.keyCap * 2
  let mem = if rt.keys == nil:
    alloc0(newCap * sizeof(KeyEntry))
  else:
    realloc(cast[pointer](rt.keys), newCap * sizeof(KeyEntry))
  checkAlloc(mem)
  let newKeys = cast[ptr UncheckedArray[KeyEntry]](mem)
  for i in rt.keyCap ..< newCap:
    newKeys[i].bytes = nil
    newKeys[i].length = 0
    newKeys[i].hash = 0
  rt.keys = newKeys
  rt.keyCap = newCap

proc findKey*(rt: Runtime, data: ptr UncheckedArray[char], len: int): KeyId =
  ## Find an interned key by bytes. Returns zero when absent.
  assert rt != nil
  assert len >= 0
  if rt.keyTableCap == 0 or rt.keyTable == nil:
    return KeyId(0)
  let hash = hashBytes(data, len).hash
  let mask = rt.keyTableCap - 1
  var idx = int(hash and uint32(mask))
  while true:
    let stored = rt.keyTable[idx]
    if stored == 0:
      return KeyId(0)
    let entry = rt.keys[int(stored) - 1]
    if entry.hash == hash and int(entry.length) == len and
        keyBytesEqual(entry.bytes, len, data, len):
      return KeyId(uint32(stored))
    idx = (idx + 1) and mask

proc internKey*(rt: Runtime, data: ptr UncheckedArray[char], len: int): KeyId =
  ## Intern a byte key and return its stable identity.
  assert rt != nil
  assert len >= 0
  assert len == 0 or data != nil
  let found = findKey(rt, data, len)
  if found != KeyId(0):
    return found
  if (rt.keyTableUsed + 1) * 10 > rt.keyTableCap * 7:
    growKeyTable(rt)
  growKeys(rt)
  let hash = hashBytes(data, len).hash
  let bytesMem = alloc0(max(len, 1))
  checkAlloc(bytesMem)
  let bytes = cast[ptr UncheckedArray[char]](bytesMem)
  if len > 0:
    copyMem(cast[pointer](bytes), cast[pointer](data), len)
  let entryIdx = rt.keyLen
  rt.keys[entryIdx].bytes = bytes
  rt.keys[entryIdx].length = uint32(len)
  rt.keys[entryIdx].hash = hash
  inc rt.keyLen
  let mask = rt.keyTableCap - 1
  var idx = int(hash and uint32(mask))
  while rt.keyTable[idx] != 0:
    idx = (idx + 1) and mask
  rt.keyTable[idx] = int32(entryIdx + 1)
  inc rt.keyTableUsed
  KeyId(uint32(entryIdx + 1))

proc internKeyZ*(rt: Runtime, s: cstring): KeyId =
  ## Intern a NUL-terminated external key buffer.
  assert rt != nil
  var len = 0
  if s != nil:
    while cast[ptr UncheckedArray[char]](s)[len] != '\0':
      inc len
  internKey(rt, cast[ptr UncheckedArray[char]](s), len)

proc registerCustomOp*(rt: Runtime, key: KeyId,
    kind: CustomOpKind): bool =
  ## Bind an `opCustom` identifier to a generic behavior.
  ## Register-once: returns true when the binding newly applies
  ## or already matches; false for the zero key or a conflicting
  ## rebind. Compiled tiers bake the kind at compile time, so
  ## bindings must never change after registration.
  if rt == nil or key == KeyId(0):
    return false
  let k = uint32(key)
  for i in 0 ..< rt.customOpLen:
    if rt.customOps[i].key == k:
      return rt.customOps[i].kind == uint8(kind)
  if rt.customOpLen >= rt.customOpCap:
    let newCap = if rt.customOpCap == 0: 16 else: rt.customOpCap * 2
    let mem = alloc0(newCap * sizeof(CustomOpEntry))
    if mem == nil:
      return false
    let fresh = cast[ptr UncheckedArray[CustomOpEntry]](mem)
    for i in 0 ..< rt.customOpLen:
      fresh[i] = rt.customOps[i]
    if rt.customOps != nil:
      dealloc(cast[pointer](rt.customOps))
    rt.customOps = fresh
    rt.customOpCap = newCap
  rt.customOps[rt.customOpLen].key = k
  rt.customOps[rt.customOpLen].kind = uint8(kind)
  inc rt.customOpLen
  true

proc findCustomOp*(rt: Runtime, key: KeyId): tuple[found: bool,
    kind: CustomOpKind] =
  ## Binding for an `opCustom` identifier, if registered.
  if rt != nil and key != KeyId(0):
    let k = uint32(key)
    for i in 0 ..< rt.customOpLen:
      if rt.customOps[i].key == k:
        return (true, CustomOpKind(rt.customOps[i].kind))
  (false, ckEntryThis)

proc keyEntryOf(rt: Runtime, key: KeyId): ptr KeyEntry {.inline.} =
  assert rt != nil
  assert key != KeyId(0)
  assert int(uint32(key)) >= 1 and int(uint32(key)) <= rt.keyLen
  addr rt.keys[int(uint32(key)) - 1]

## Byte length of a key's name.
proc keyLength*(rt: Runtime, key: KeyId): int {.inline.} =
  int(keyEntryOf(rt, key).length)

## Cached FNV-1a hash of a key's name.
proc keyHash*(rt: Runtime, key: KeyId): uint32 {.inline.} =
  keyEntryOf(rt, key).hash

## Byte of a key's name at `idx` (asserts bounds).
proc keyByteAt*(rt: Runtime, key: KeyId, idx: int): char {.inline.} =
  let entry = keyEntryOf(rt, key)
  assert idx >= 0 and idx < int(entry.length)
  entry.bytes[idx]

## Bulk copy of a key's name bytes (bounded by `cap`); returns the
## full name length.
proc keyCopyBytes*(rt: Runtime, key: KeyId,
    outData: ptr UncheckedArray[char], cap: int): int =
  let entry = keyEntryOf(rt, key)
  let len = int(entry.length)
  if outData != nil and cap >= len and len > 0:
    copyMem(outData, entry.bytes, len)
  len

## Key identity equality (ids are canonical per runtime).
proc keyEquals*(rt: Runtime, a, b: KeyId): bool {.inline.} =
  a == b

proc growShapes(rt: Runtime) =
  if rt.shapeLen < rt.shapeCap:
    return
  let newCap = if rt.shapeCap == 0: 16 else: rt.shapeCap * 2
  let mem = if rt.shapes == nil:
    alloc0(newCap * sizeof(ptr Shape))
  else:
    realloc(cast[pointer](rt.shapes), newCap * sizeof(ptr Shape))
  checkAlloc(mem)
  let newShapes = cast[ptr UncheckedArray[ptr Shape]](mem)
  for i in rt.shapeCap ..< newCap:
    newShapes[i] = nil
  rt.shapes = newShapes
  rt.shapeCap = newCap

proc shapeHashOf(parent: uint32, key: uint32, protoBits: uint64,
    sealed: bool, count: uint32): uint64 {.inline.} =
  ## Uniform shape-cache hash from the fields every transition
  ## lookup can derive before verification. Slot kinds are excluded
  ## (shapeWithSlotKind mutates them after allocation); verification
  ## predicates distinguish entries sharing a bucket.
  var h = protoBits + 0x9E3779B97F4A7C15'u64
  h = h xor (uint64(parent) * 0xBF58476D1CE4E5B9'u64)
  h = h xor (uint64(key) + 0x94D049BB133111EB'u64)
  h = h xor (uint64(count) * 0x2545F4914F6CDD1D'u64)
  if sealed:
    h = h xor 0xA0761D6478BD642F'u64
  h = (h xor (h shr 30)) * 0xBF58476D1CE4E5B9'u64
  h = (h xor (h shr 27)) * 0x94D049BB133111EB'u64
  h xor (h shr 31)

proc shapeOwnHash(shape: ptr Shape): uint64 {.inline.} =
  shapeHashOf(shape.parent, uint32(shape.transitionKey),
    bitsOf(shape.prototype), shape.sealed, shape.count)

proc shapeTableInsertRaw(rt: Runtime, table: ptr UncheckedArray[int32],
    cap: int, id: uint32, hash: uint64) =
  let mask = uint32(cap - 1)
  var idx = int(uint32(hash) and mask)
  while table[idx] != 0:
    idx = int((uint32(idx) + 1) and mask)
  table[idx] = int32(id)

proc growShapeTable(rt: Runtime) =
  let newCap = if rt.shapeTableCap == 0: 256 else: rt.shapeTableCap * 2
  let mem = alloc0(newCap * sizeof(int32))
  checkAlloc(mem)
  let table = cast[ptr UncheckedArray[int32]](mem)
  for id in 1 ..< rt.shapeLen:
    let shape = rt.shapes[id]
    if shape != nil:
      shapeTableInsertRaw(rt, table, newCap, uint32(id), shapeOwnHash(shape))
  if rt.shapeTable != nil:
    dealloc(cast[pointer](rt.shapeTable))
  rt.shapeTable = table
  rt.shapeTableCap = newCap

proc shapeTableInsert(rt: Runtime, id: uint32, shape: ptr Shape) =
  if rt.shapeTable == nil or
      (rt.shapeTableUsed + 1) * 10 > rt.shapeTableCap * 7:
    growShapeTable(rt)
  shapeTableInsertRaw(rt, rt.shapeTable, rt.shapeTableCap, id,
    shapeOwnHash(shape))
  inc rt.shapeTableUsed

template shapeTableFind(rt: Runtime, hash: uint64, accept: untyped): uint32 =
  ## Probe the shape hash table for an entry whose shape satisfies
  ## `accept(shape)`; 0 when absent. `accept` is inlined per call site.
  block:
    var foundId: uint32 = 0
    if rt.shapeTable != nil and rt.shapeTableCap > 0:
      let mask = uint32(rt.shapeTableCap - 1)
      var idx = int(uint32(hash) and mask)
      while true:
        let entryId = rt.shapeTable[idx]
        if entryId == 0:
          break
        let shape {.inject.} = rt.shapes[int(entryId)]
        if shape != nil and accept:
          foundId = uint32(entryId)
          break
        idx = int((uint32(idx) + 1) and mask)
    foundId

proc shapeFind*(shape: ptr Shape, key: KeyId): int =
  ## Return the dense slot offset for `key`, or -1 when absent.
  if shape == nil:
    return -1
  for i in 0 ..< int(shape.count):
    if shape.keyIds[i] == key:
      return i
  -1

proc slotKindOf(shape: ptr Shape, idx: int): uint8 {.inline.} =
  ## Kind byte of slot `idx` (0 = plain data when no kinds array).
  if shape == nil or shape.slotKinds == nil or idx < 0 or
      idx >= int(shape.count):
    0
  else:
    shape.slotKinds[idx]

proc kindsEqual(a: ptr Shape, b: ptr Shape): bool =
  ## Whether two shapes carry identical per-slot kind bytes
  ## (nil arrays read as all-zero).
  if a == nil or b == nil:
    return a == b
  if int(a.count) != int(b.count):
    return false
  for i in 0 ..< int(a.count):
    if slotKindOf(a, i) != slotKindOf(b, i):
      return false
  true

proc kindsHashOf(shape: ptr Shape): uint64 =
  ## Bucket hash over the full slot-kind sequence (verification at
  ## intern time compares kinds directly against the representative).
  var h = 0xCBF29CE484222325'u64 xor
    (uint64(shape.count) * 0x100000001B3'u64)
  for i in 0 ..< int(shape.count):
    h = (h xor uint64(slotKindOf(shape, i))) * 0x100000001B3'u64
  h

proc layoutHashOf(parentLayout: uint32, key: uint32, sealed: bool,
    kindsHash: uint64): uint64 {.inline.} =
  var h = kindsHash + 0x9E3779B97F4A7C15'u64
  h = h xor (uint64(parentLayout) * 0xBF58476D1CE4E5B9'u64)
  h = h xor (uint64(key) + 0x94D049BB133111EB'u64)
  if sealed:
    h = h xor 0xA0761D6478BD642F'u64
  h = (h xor (h shr 30)) * 0xBF58476D1CE4E5B9'u64
  h = (h xor (h shr 27)) * 0x94D049BB133111EB'u64
  h xor (h shr 31)

proc growLayoutTable(rt: Runtime) =
  let newCap = if rt.layoutTableCap == 0: 256 else: rt.layoutTableCap * 2
  let mem = alloc0(newCap * sizeof(int32))
  checkAlloc(mem)
  let table = cast[ptr UncheckedArray[int32]](mem)
  let mask = uint32(newCap - 1)
  for id in 1 ..< rt.layoutLen:
    let e = rt.layouts[id]
    var idx = int(uint32(layoutHashOf(e.parentLayout, e.transitionKey,
      e.sealed, e.kindsHash)) and mask)
    while table[idx] != 0:
      idx = int((uint32(idx) + 1) and mask)
    table[idx] = int32(id)
  if rt.layoutTable != nil:
    dealloc(cast[pointer](rt.layoutTable))
  rt.layoutTable = table
  rt.layoutTableCap = newCap

proc internLayout(rt: Runtime, parentLayout: uint32, key: uint32,
    sealed: bool, cand: ptr Shape, candId: uint32): uint32 =
  ## Return the interned layout id for a shape with the given parent
  ## layout / transition key / sealed flag / slot kinds, allocating a
  ## new layout when absent. Verification compares the full kind
  ## sequence against the representative shape (the hash only picks
  ## the bucket), so same-layout shapes share key offsets and slot
  ## kinds by construction.
  let kh = kindsHashOf(cand)
  if rt.layoutTable == nil or
      (rt.layoutTableUsed + 1) * 10 > rt.layoutTableCap * 7:
    growLayoutTable(rt)
  let mask = uint32(rt.layoutTableCap - 1)
  var idx = int(uint32(layoutHashOf(parentLayout, key, sealed, kh)) and mask)
  while true:
    let entryId = rt.layoutTable[idx]
    if entryId == 0:
      break
    let e = rt.layouts[int(entryId)]
    if e.parentLayout == parentLayout and e.transitionKey == key and
        e.sealed == sealed and e.kindsHash == kh:
      let rep = shapeOf(rt, e.repShape)
      if rep != nil and int(rep.count) == int(cand.count) and
          kindsEqual(rep, cand):
        return uint32(entryId)
    idx = int((uint32(idx) + 1) and mask)
  if rt.layoutLen >= rt.layoutCap:
    let newCap = if rt.layoutCap == 0: 64 else: rt.layoutCap * 2
    let mem = if rt.layouts == nil:
      alloc0(newCap * sizeof(LayoutEntry))
    else:
      realloc(cast[pointer](rt.layouts), newCap * sizeof(LayoutEntry))
    checkAlloc(mem)
    rt.layouts = cast[ptr UncheckedArray[LayoutEntry]](mem)
    rt.layoutCap = newCap
  result = uint32(rt.layoutLen)
  rt.layouts[int(result)] = LayoutEntry(parentLayout: parentLayout,
    transitionKey: key, sealed: sealed, kindsHash: kh, repShape: candId)
  inc rt.layoutLen
  let insMask = uint32(rt.layoutTableCap - 1)
  var insIdx = int(uint32(layoutHashOf(parentLayout, key, sealed, kh)) and
    insMask)
  while rt.layoutTable[insIdx] != 0:
    insIdx = int((uint32(insIdx) + 1) and insMask)
  rt.layoutTable[insIdx] = int32(result)
  inc rt.layoutTableUsed

proc shapeLayoutId*(rt: Runtime, shapeId: uint32): uint32 =
  ## Interned layout id of a shape (0 when the shape is absent).
  let shape = shapeOf(rt, shapeId)
  if shape == nil: 0 else: shape.layoutId

proc allocShape(rt: Runtime, parent: uint32, key: KeyId, prototype: Value,
    appendKind: uint8 = 0, forceKinds: bool = false,
    sealed: bool = false): uint32 =
  let parentShape = shapeOf(rt, parent)
  assert parent == 0 or parentShape != nil
  let parentCount = if parentShape == nil: 0 else: int(parentShape.count)
  let count = parentCount + (if key != KeyId(0): 1 else: 0)
  let mem = alloc0(sizeof(Shape))
  checkAlloc(mem)
  let shape = cast[ptr Shape](mem)
  shape.parent = parent
  shape.transitionKey = key
  shape.prototype = prototype
  shape.version = 1
  shape.dictionary = false
  shape.sealed = sealed
  shape.count = uint32(count)
  shape.capacity = uint32(count)
  if count > 0:
    let keysMem = alloc0(count * sizeof(KeyId))
    checkAlloc(keysMem)
    shape.keyIds = cast[ptr UncheckedArray[KeyId]](keysMem)
    if parentShape != nil:
      for i in 0 ..< parentCount:
        shape.keyIds[i] = parentShape.keyIds[i]
    if key != KeyId(0):
      shape.keyIds[parentCount] = key
    if forceKinds or appendKind != 0 or
        (parentShape != nil and parentShape.slotKinds != nil):
      let kindsMem = alloc0(count * sizeof(uint8))
      checkAlloc(kindsMem)
      shape.slotKinds = cast[ptr UncheckedArray[uint8]](kindsMem)
      if parentShape != nil:
        for i in 0 ..< parentCount:
          shape.slotKinds[i] = slotKindOf(parentShape, i)
      if key != KeyId(0):
        shape.slotKinds[parentCount] = appendKind
  growShapes(rt)
  result = uint32(rt.shapeLen)
  rt.shapes[int(result)] = shape
  inc rt.shapeLen
  shapeTableInsert(rt, result, shape)
  shape.layoutId = internLayout(rt,
    if parentShape != nil: parentShape.layoutId else: 0'u32,
    uint32(key), sealed, shape, result)

proc initMetadata(rt: Runtime) =
  rt.keyCap = 128
  let keysMem = alloc0(rt.keyCap * sizeof(KeyEntry))
  checkAlloc(keysMem)
  rt.keys = cast[ptr UncheckedArray[KeyEntry]](keysMem)
  rt.keyTableCap = 128
  let tableMem = alloc0(rt.keyTableCap * sizeof(int32))
  checkAlloc(tableMem)
  rt.keyTable = cast[ptr UncheckedArray[int32]](tableMem)
  rt.shapeCap = 16
  let shapesMem = alloc0(rt.shapeCap * sizeof(ptr Shape))
  checkAlloc(shapesMem)
  rt.shapes = cast[ptr UncheckedArray[ptr Shape]](shapesMem)
  rt.shapeLen = 1
  rt.shapeTableCap = 256
  let shapeTableMem = alloc0(rt.shapeTableCap * sizeof(int32))
  checkAlloc(shapeTableMem)
  rt.shapeTable = cast[ptr UncheckedArray[int32]](shapeTableMem)
  rt.emptyShapeId = allocShape(rt, 0, KeyId(0), emptyValue())

proc destroyMetadata(rt: Runtime) =
  if rt.keys != nil:
    for i in 0 ..< rt.keyLen:
      if rt.keys[i].bytes != nil:
        dealloc(cast[pointer](rt.keys[i].bytes))
  if rt.keyTable != nil:
    dealloc(cast[pointer](rt.keyTable))
  if rt.keys != nil:
    dealloc(cast[pointer](rt.keys))
  if rt.shapes != nil:
    for i in 1 ..< rt.shapeLen:
      let shape = rt.shapes[i]
      if shape != nil:
        if shape.keyIds != nil:
          dealloc(cast[pointer](shape.keyIds))
        if shape.slotKinds != nil:
          dealloc(cast[pointer](shape.slotKinds))
        dealloc(cast[pointer](shape))
    dealloc(cast[pointer](rt.shapes))
  if rt.shapeTable != nil:
    dealloc(cast[pointer](rt.shapeTable))
  if rt.layouts != nil:
    dealloc(cast[pointer](rt.layouts))
  if rt.layoutTable != nil:
    dealloc(cast[pointer](rt.layoutTable))

## Id of the runtime's empty (no-properties) shape.
proc emptyShape*(rt: Runtime): uint32 {.inline.} =
  assert rt != nil
  rt.emptyShapeId

proc transitionShapeKind(rt: Runtime, parent: uint32, key: KeyId,
    accessor: bool): uint32 =
  ## Return the cached dense shape for adding `key` to `parent` as a
  ## data slot (`accessor=false`) or accessor slot, creating it when
  ## absent. Adding an existing key returns the parent unchanged
  ## (kind flips go through `shapeWithSlotKind`).
  assert rt != nil
  assert key != KeyId(0)
  let parentShape = shapeOf(rt, parent)
  assert parentShape != nil
  if shapeFind(parentShape, key) >= 0:
    return parent
  let parentCount = int(parentShape.count)
  let appendKind = if accessor: 1'u8 else: 0'u8
  let found = shapeTableFind(rt,
    shapeHashOf(parent, uint32(key), bitsOf(parentShape.prototype),
      parentShape.sealed, uint32(parentCount + 1)),
    shape.parent == parent and shape.transitionKey == key and
      shape.prototype == parentShape.prototype and
      shape.sealed == parentShape.sealed and
      slotKindOf(shape, parentCount) == appendKind)
  if found != 0:
    return found
  allocShape(rt, parent, key, parentShape.prototype, appendKind)

proc transitionShape*(rt: Runtime, parent: uint32, key: KeyId): uint32 =
  ## Return the cached dense shape for adding `key` to `parent` as a
  ## data slot, creating it when absent. Adding an existing key
  ## returns the parent unchanged.
  transitionShapeKind(rt, parent, key, false)

proc shapeWithPrototype*(rt: Runtime, parent: uint32, prototype: Value): uint32 =
  ## Return the cached shape with `parent` keys and the given prototype.
  assert rt != nil
  let parentShape = shapeOf(rt, parent)
  assert parentShape != nil
  let found = shapeTableFind(rt,
    shapeHashOf(parent, 0, bitsOf(prototype), parentShape.sealed,
      parentShape.count),
    shape.parent == parent and shape.transitionKey == KeyId(0) and
      shape.prototype == prototype and
      shape.sealed == parentShape.sealed and
      shape.count == parentShape.count and kindsEqual(shape, parentShape))
  if found != 0:
    return found
  allocShape(rt, parent, KeyId(0), prototype, 0, false,
    parentShape.sealed)

proc slotKindSiblingMatches(shape: ptr Shape, shapeId: uint32,
    parentShape: ptr Shape, offset: int, kind: uint8): bool =
  ## Whether `shape` is the `shapeId` sibling with slot `offset`
  ## carrying `kind` (and every other slot kind/key unchanged).
  if shape.parent != shapeId or shape.transitionKey != KeyId(0) or
      shape.prototype != parentShape.prototype or
      shape.sealed != parentShape.sealed or
      shape.count != parentShape.count:
    return false
  for i in 0 ..< int(parentShape.count):
    let want = if i == offset: kind else: slotKindOf(parentShape, i)
    if slotKindOf(shape, i) != want or
        shape.keyIds[i] != parentShape.keyIds[i]:
      return false
  true

proc shapeWithSlotKind*(rt: Runtime, shapeId: uint32, offset: int,
    kind: uint8): uint32 =
  ## Return the cached sibling shape of `shapeId` with the kind byte
  ## at `offset` replaced by `kind` (same keys, same prototype).
  ## Returns `shapeId` itself when the byte already matches.
  assert rt != nil
  let parentShape = shapeOf(rt, shapeId)
  assert parentShape != nil
  assert offset >= 0 and offset < int(parentShape.count)
  if slotKindOf(parentShape, offset) == kind:
    return shapeId
  let found = shapeTableFind(rt,
    shapeHashOf(shapeId, 0, bitsOf(parentShape.prototype),
      parentShape.sealed, parentShape.count),
    slotKindSiblingMatches(shape, shapeId, parentShape, offset, kind))
  if found != 0:
    return found
  let made = allocShape(rt, shapeId, KeyId(0), parentShape.prototype,
    0, forceKinds = true, sealed = parentShape.sealed)
  let madeShape = shapeOf(rt, made)
  assert madeShape != nil and madeShape.slotKinds != nil
  madeShape.slotKinds[offset] = kind
  # Kinds changed after allocation: re-intern under the final kinds.
  let madeParent = shapeOf(rt, madeShape.parent)
  madeShape.layoutId = internLayout(rt,
    if madeParent != nil: madeParent.layoutId else: 0'u32,
    0, madeShape.sealed, madeShape, made)
  made

proc shapeWithSealed*(rt: Runtime, shapeId: uint32, sealed: bool): uint32 =
  ## Return the cached sibling shape of `shapeId` with the sealed
  ## flag replaced (same keys, kinds, prototype). Returns `shapeId`
  ## itself when the flag already matches.
  assert rt != nil
  let parentShape = shapeOf(rt, shapeId)
  assert parentShape != nil
  if parentShape.sealed == sealed:
    return shapeId
  let found = shapeTableFind(rt,
    shapeHashOf(shapeId, 0, bitsOf(parentShape.prototype), sealed,
      parentShape.count),
    shape.parent == shapeId and shape.transitionKey == KeyId(0) and
      shape.prototype == parentShape.prototype and
      shape.sealed == sealed and
      shape.count == parentShape.count and
      kindsEqual(shape, parentShape))
  if found != 0:
    return found
  allocShape(rt, shapeId, KeyId(0), parentShape.prototype, 0, false, sealed)

proc shapeSlotKind*(rt: Runtime, shapeId: uint32, offset: int): uint8 =
  ## Kind byte of slot `offset` in `shapeId` (0 = plain data;
  ## bit 0 accessor, bit 1 hidden, bit 2 non-writable, bit 3
  ## non-configurable).
  let shape = shapeOf(rt, shapeId)
  if shape == nil:
    0
  else:
    slotKindOf(shape, offset)

proc shapeSlotIsAccessor*(rt: Runtime, shapeId: uint32, offset: int): bool {.inline.} =
  ## Whether slot `offset` of `shapeId` is an accessor slot.
  (shapeSlotKind(rt, shapeId, offset) and 1'u8) != 0

## Slot count of a shape (0 for nil).
proc shapeSlotCount*(shape: ptr Shape): int {.inline.} =
  if shape == nil: 0 else: int(shape.count)

## Key id at slot `offset` of a shape (asserts bounds).
proc shapeKeyAt*(shape: ptr Shape, offset: int): KeyId {.inline.} =
  assert shape != nil
  assert offset >= 0 and offset < int(shape.count)
  shape.keyIds[offset]

## Prototype value linked from a shape (asserts the shape exists).
proc shapePrototype*(rt: Runtime, shapeId: uint32): Value {.inline.} =
  let shape = shapeOf(rt, shapeId)
  assert shape != nil
  shape.prototype

## Parent shape id (0 for nil/root).
proc shapeParent*(shape: ptr Shape): uint32 {.inline.} =
  if shape == nil: 0 else: shape.parent

## Key added to reach this shape from its parent.
proc shapeTransitionKey*(shape: ptr Shape): KeyId {.inline.} =
  if shape == nil: KeyId(0) else: shape.transitionKey

## Shape version counter (0 for nil).
proc shapeVersion*(shape: ptr Shape): uint32 {.inline.} =
  if shape == nil: 0 else: shape.version

proc newRuntimeModule(id: uint32, globalCount: int): RuntimeModule =
  assert globalCount >= 0
  let mem = alloc0(sizeof(RuntimeModuleObj))
  checkAlloc(mem)
  result = cast[RuntimeModule](mem)
  result.id = id
  result.globalCount = int32(globalCount)
  result.initState = 0
  result.namespace = emptyValue()
  if globalCount > 0:
    let globalsMem = alloc0(globalCount * sizeof(Value))
    checkAlloc(globalsMem)
    result.globals = cast[ptr UncheckedArray[Value]](globalsMem)
    for i in 0 ..< globalCount:
      result.globals[i] = emptyValue()

proc ensureRuntimeModule*(rt: Runtime, id: uint32,
    globalCount: int): RuntimeModule =
  ## Create or resize one module namespace in the runtime module table.
  assert rt != nil
  assert globalCount >= 0
  let need = int(id) + 1
  if need > int(rt.moduleCap):
    var newCap = if rt.moduleCap > 0: int(rt.moduleCap) else: 4
    while newCap < need:
      newCap *= 2
    let bytes = newCap * sizeof(RuntimeModule)
    let mem = if rt.modules == nil:
      alloc0(bytes)
    else:
      realloc(cast[pointer](rt.modules), bytes)
    checkAlloc(mem)
    if rt.moduleCap == 0:
      zeroMem(mem, bytes)
    else:
      zeroMem(cast[pointer](cast[int](mem) + int(rt.moduleCap) * sizeof(RuntimeModule)),
        (newCap - int(rt.moduleCap)) * sizeof(RuntimeModule))
    rt.modules = cast[ptr UncheckedArray[RuntimeModule]](mem)
    rt.moduleCap = int32(newCap)
  if need > int(rt.moduleLen):
    rt.moduleLen = int32(need)
  result = rt.modules[int(id)]
  if result == nil:
    result = newRuntimeModule(id, globalCount)
    rt.modules[int(id)] = result
  elif globalCount > int(result.globalCount):
    let oldCount = int(result.globalCount)
    let mem = if result.globals == nil:
      alloc0(globalCount * sizeof(Value))
    else:
      realloc(cast[pointer](result.globals), globalCount * sizeof(Value))
    checkAlloc(mem)
    result.globals = cast[ptr UncheckedArray[Value]](mem)
    for i in oldCount ..< globalCount:
      result.globals[i] = emptyValue()
    result.globalCount = int32(globalCount)
  if id == 0'u32:
    rt.globals = result.globals

## Runtime module by id, or nil when unknown.
proc findRuntimeModule*(rt: Runtime, id: uint32): RuntimeModule {.inline.} =
  if rt == nil or int(id) >= int(rt.moduleLen) or rt.modules == nil:
    return nil
  rt.modules[int(id)]

## Read a module global slot (asserts bounds).
proc moduleGlobal*(module: RuntimeModule, idx: int): Value {.inline.} =
  assert module != nil
  assert idx >= 0 and idx < int(module.globalCount)
  module.globals[idx]

## Write a module global slot (asserts bounds).
proc setModuleGlobal*(module: RuntimeModule, idx: int, v: Value) {.inline.} =
  assert module != nil
  assert idx >= 0 and idx < int(module.globalCount)
  module.globals[idx] = v

## Module namespace value (empty for nil module).
proc moduleNamespace*(module: RuntimeModule): Value {.inline.} =
  if module == nil: emptyValue() else: module.namespace

## Set the module namespace value (no-op for nil module).
proc setModuleNamespace*(module: RuntimeModule, v: Value) {.inline.} =
  if module != nil:
    module.namespace = v

## Module init-state byte (0 for nil module).
proc moduleInitState*(module: RuntimeModule): uint8 {.inline.} =
  if module == nil: 0'u8 else: module.initState

## Set a module's init-state byte (no-op for nil module).
proc setModuleInitState*(module: RuntimeModule, state: uint8) {.inline.} =
  if module != nil:
    module.initState = state

proc newRuntime*(): Runtime =
  ## Create an empty owned runtime. The caller must eventually call
  ## `destroyRuntime` exactly once.
  let mem = alloc0(sizeof(RuntimeObj))
  checkAlloc(mem)
  result = cast[Runtime](mem)
  result.nextGcBytes = initialGcThreshold
  discard ensureRuntimeModule(result, 0'u32, globalSlotCount)
  initMetadata(result)

proc destroyRuntime*(rt: Runtime) =
  ## Release every page, large cell, frame, root array, and the runtime.
  if rt == nil:
    return

  var frame = rt.frames
  while frame != nil:
    let next = frame.next
    if frame.slots != nil:
      dealloc(cast[pointer](frame.slots))
    dealloc(cast[pointer](frame))
    frame = next

  if rt.rootStack != nil:
    dealloc(cast[pointer](rt.rootStack))
  if rt.worklist != nil:
    dealloc(cast[pointer](rt.worklist))
  if rt.modules != nil:
    for i in 0 ..< int(rt.moduleLen):
      let module = rt.modules[i]
      if module != nil:
        if module.globals != nil:
          dealloc(cast[pointer](module.globals))
        dealloc(cast[pointer](module))
    dealloc(cast[pointer](rt.modules))
    rt.modules = nil
    rt.moduleLen = 0
    rt.moduleCap = 0
    rt.globals = nil

  var range = rt.rootRanges
  while range != nil:
    let nextRange = range.next
    dealloc(cast[pointer](range))
    range = nextRange
  if rt.codeBlocks != nil:
    dealloc(cast[pointer](rt.codeBlocks))
  if rt.codeById != nil:
    dealloc(cast[pointer](rt.codeById))
  if rt.customOps != nil:
    dealloc(cast[pointer](rt.customOps))

  var cell = rt.allocated
  while cell != nil:
    let next = cell.next
    releaseObjectSlots(cell)
    releaseArrayElems(cell)
    releaseBuilder(cell)
    if int(cell.size) > maxSmallSize:
      dealloc(cast[pointer](cell))
    cell = next

  var page = rt.pages
  while page != nil:
    let next = page.next
    dealloc(cast[pointer](page))
    page = next

  destroyMetadata(rt)
  dealloc(cast[pointer](rt))

## Snapshot of runtime counters (asserts non-nil runtime).
proc heapStats*(rt: Runtime): HeapStats =
  assert rt != nil
  result.heapBytes = rt.heapBytes
  result.liveBytes = rt.liveBytes
  # Generated-code rope pops raise heapBytes without a Nim-path peak
  # update; catch the watermark up so peaks never lag the snapshot.
  if rt.heapBytes > rt.peakHeapBytes:
    rt.peakHeapBytes = rt.heapBytes
  result.committedBytes = rt.committedBytes
  result.peakHeapBytes = rt.peakHeapBytes
  result.peakCommittedBytes = rt.peakCommittedBytes
  result.gcKind = rt.gcKind
  result.collections = rt.collections
  result.sweptCells = rt.sweptCells
  result.rootCount = rt.rootLen
  result.frameCount = rt.frameCount
  result.rootRangeCount = rt.rootRangeCount
  result.codeBlockCount = rt.codeLen
  result.keyCount = rt.keyLen
  result.shapeCount = max(0, rt.shapeLen - 1)

proc pushRoot*(rt: Runtime, v: Value): int =
  ## Push one explicit GC root and return its index.
  assert rt != nil
  if rt.rootLen >= rt.rootCap:
    growRootStack(rt)
  result = rt.rootLen
  rt.rootStack[result] = v
  inc rt.rootLen

## Pop one explicit root (asserts the stack is non-empty).
proc popRoot*(rt: Runtime): Value =
  assert rt != nil
  assert rt.rootLen > 0
  dec rt.rootLen
  result = rt.rootStack[rt.rootLen]
  rt.rootStack[rt.rootLen] = emptyValue()

## Explicit root at stack index `idx` (asserts bounds).
proc rootAt*(rt: Runtime, idx: int): Value {.inline.} =
  assert rt != nil
  assert idx >= 0 and idx < rt.rootLen
  rt.rootStack[idx]

## Replace the explicit root at stack index `idx` (asserts bounds).
proc setRoot*(rt: Runtime, idx: int, v: Value) {.inline.} =
  assert rt != nil
  assert idx >= 0 and idx < rt.rootLen
  rt.rootStack[idx] = v

## Legacy module-0 global read (asserts bounds).
proc globalSlot*(rt: Runtime, idx: int): Value {.inline.} =
  assert rt != nil
  let module = findRuntimeModule(rt, 0'u32)
  assert module != nil
  assert idx >= 0 and idx < int(module.globalCount)
  module.globals[idx]

## Legacy module-0 global write (asserts bounds).
proc setGlobalSlot*(rt: Runtime, idx: int, v: Value) {.inline.} =
  assert rt != nil
  let module = findRuntimeModule(rt, 0'u32)
  assert module != nil
  assert idx >= 0 and idx < int(module.globalCount)
  module.globals[idx] = v

proc callFrameAllocSize*(frameSize: int32, paramCount: int32,
    argc: int32): int {.inline.} =
  ## Slot count for a callee frame: the canonical `frameSize` slots
  ## plus room for argument extras beyond `paramCount`, stashed
  ## after the canonical slots (see `fillCallArgs`).
  int(frameSize) + max(0, int(argc) - int(paramCount))

proc fillCallArgs*(frame: Frame, frameSize: int32, paramCount: int32,
    args: ptr UncheckedArray[Value], argc: int32) =
  ## Fill a fresh callee frame from call arguments: declared params
  ## into slots `[0, min(argc, paramCount))`, missing params as
  ## undefined, and extras beyond `paramCount` into slots
  ## `[frameSize, frameSize + (argc - paramCount))`. Extras cannot
  ## live at `[paramCount, argc)` because codegen places locals and
  ## temps from `paramCount` upward; past the canonical frame they
  ## stay untouched by ordinary execution, so `arguments`
  ## materialization reads them verbatim in every tier. The frame
  ## must have `callFrameAllocSize` slots.
  let fs = int(frameSize)
  let pc = int(paramCount)
  let ac = int(argc)
  if args != nil:
    for i in 0 ..< min(ac, pc):
      frame.slots[i] = args[i]
    for i in pc ..< ac:
      frame.slots[fs + (i - pc)] = args[i]
  for i in ac ..< pc:
    frame.slots[i] = undefinedValue()

proc allocFrame*(rt: Runtime, slotCount: int): Frame =
  ## Allocate and register one GC-scanned frame slot array.
  ##
  ## The returned frame stays registered until `freeFrame`. Its slots are
  ## initialized to empty and are scanned as roots by every collection.
  assert rt != nil
  assert slotCount >= 0
  let mem = alloc0(sizeof(FrameObj))
  checkAlloc(mem)
  result = cast[Frame](mem)
  result.count = slotCount
  if slotCount > 0:
    let slotsMem = alloc0(slotCount * sizeof(Value))
    checkAlloc(slotsMem)
    result.slots = cast[ptr UncheckedArray[Value]](slotsMem)
    for i in 0 ..< slotCount:
      result.slots[i] = emptyValue()
  result.next = rt.frames
  rt.frames = result
  inc rt.frameCount

proc linkFrame*(rt: Runtime, frame: Frame) =
  ## Register an already-initialized frame, including stack-resident JIT
  ## frames. The frame stays registered until `unlinkFrame`.
  assert rt != nil
  assert frame != nil
  frame.next = rt.frames
  rt.frames = frame
  inc rt.frameCount

proc unlinkFrame*(rt: Runtime, frame: Frame) =
  ## Unregister a frame without freeing its storage. Used for stack-resident
  ## frames owned by a native JIT call.
  assert rt != nil
  assert frame != nil
  var prev: Frame = nil
  var cur = rt.frames
  while cur != nil and cur != frame:
    prev = cur
    cur = cur.next
  assert cur == frame
  if prev == nil:
    rt.frames = frame.next
  else:
    prev.next = frame.next
  frame.next = nil
  dec rt.frameCount

proc freeFrame*(rt: Runtime, frame: Frame) =
  ## Unregister and release a frame created by `allocFrame`.
  assert rt != nil
  assert frame != nil
  unlinkFrame(rt, frame)
  if frame.slots != nil:
    dealloc(cast[pointer](frame.slots))
  dealloc(cast[pointer](frame))

## Frame slot read by index (asserts bounds).
proc frameSlot*(frame: Frame, idx: int): Value {.inline.} =
  assert frame != nil
  assert idx >= 0 and idx < frame.count
  frame.slots[idx]

## Write a frame slot by index (asserts bounds).
proc setFrameSlot*(frame: Frame, idx: int, v: Value) {.inline.} =
  assert frame != nil
  assert idx >= 0 and idx < frame.count
  frame.slots[idx] = v

proc newStringValue*(rt: Runtime, data: ptr UncheckedArray[char],
    len: int): Value =
  ## Create a flat byte string cell from external bytes.
  ##
  ## The source bytes are copied. If the source is owned by a heap cell, the
  ## source cell must be rooted by the caller before this call. This slice
  ## stores Latin-1 bytes. Full UTF-16 string semantics arrive with the string
  ## model migration.
  assert rt != nil
  assert len >= 0
  assert len == 0 or data != nil
  let cell = cast[ptr StringCell](allocCell(rt, cellString, sizeof(StringCell) + len))
  cell.length = uint32(len)
  let bytes = stringDataPtr(cell)
  if len > 0:
    copyMem(cast[pointer](bytes), cast[pointer](data), len)
  let meta = hashBytes(bytes, len)
  cell.hash = meta.hash
  cell.flags = (if meta.ascii: stringAsciiFlag else: 0'u8) or stringHashFlag
  cell.encoding = stringLatin1Encoding
  cell.reserved = 0
  cellValue(cast[pointer](cell))

proc newStringValueZ*(rt: Runtime, s: cstring): Value =
  ## Create a flat byte string from a NUL-terminated external buffer.
  assert rt != nil
  var len = 0
  if s != nil:
    while cast[ptr UncheckedArray[char]](s)[len] != '\0':
      inc len
  newStringValue(rt, cast[ptr UncheckedArray[char]](s), len)

proc typeofStringValue*(rt: Runtime, v: Value): Value =
  ## JS `typeof` result cell for `opTypeof` (shared by the VM case
  ## and the optimizing-tier helper): core-defined for every value
  ## kind this engine has.
  if isUndefined(v) or isEmpty(v):
    return newStringValueZ(rt, "undefined".cstring)
  if isNull(v):
    return newStringValueZ(rt, "object".cstring)
  if isBool(v):
    return newStringValueZ(rt, "boolean".cstring)
  if isNumber(v):
    return newStringValueZ(rt, "number".cstring)
  if isCell(v):
    case kindOfCell(v)
    of cellString:
      return newStringValueZ(rt, "string".cstring)
    of cellFunction:
      return newStringValueZ(rt, "function".cstring)
    else:
      return newStringValueZ(rt, "object".cstring)
  newStringValueZ(rt, "object".cstring)

## String cell header behind a string value (unchecked cast).
proc stringCell*(v: Value): ptr StringCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellString
  cast[ptr StringCell](asCell(v))

## String length in bytes/code units without flattening (asserts string kind).
proc stringLength*(v: Value): int {.inline.} =
  int(stringCell(v).length)

proc stringData16Ptr(cell: ptr StringCell): ptr UncheckedArray[uint16] {.inline.} =
  cast[ptr UncheckedArray[uint16]](bytePtr(cast[pointer](cell), sizeof(StringCell)))

proc resolveFlatStringCell(cell: ptr StringCell): ptr StringCell {.inline.} =
  ## Follow flattened rope wrappers to the flat string cell holding data.
  result = cell
  while (result.flags and stringRopeFlag) != 0 and
      (result.flags and stringFlatFlag) != 0:
    result = cast[ptr StringCell](asCell(stringPayload(result)[0]))

## True when the string cell carries the ASCII flag.
proc stringIsAscii*(v: Value): bool {.inline.} =
  (stringCell(v).flags and stringAsciiFlag) != 0

## Encoding id of a string cell (asserts string kind).
proc stringEncoding*(v: Value): uint8 {.inline.} =
  stringCell(v).encoding

proc stringUnitAt*(v: Value, idx: int): int32 {.inline.} =
  ## Code unit at `idx`: the byte itself for Latin-1 cells, the uint16
  ## unit for UTF-16 cells. Ropes are traversed by subtree lengths.
  let cell = stringCell(v)
  assert idx >= 0 and idx < int(cell.length)
  var c = cell
  var i = idx
  while true:
    if (c.flags and stringRopeFlag) == 0:
      break
    if (c.flags and stringFlatFlag) != 0:
      c = cast[ptr StringCell](asCell(stringPayload(c)[0]))
      continue
    let payload = stringPayload(c)
    let left = cast[ptr StringCell](asCell(payload[0]))
    let leftLen = int(left.length)
    if i < leftLen:
      c = left
    else:
      i -= leftLen
      c = cast[ptr StringCell](asCell(payload[1]))
  if c.encoding == stringUtf16Encoding:
    int32(stringData16Ptr(c)[i])
  else:
    int32(uint8(stringDataPtr(c)[i]))

proc newStringUtf16*(rt: Runtime, units: ptr UncheckedArray[uint16],
    len: int): Value =
  ## Create a flat UTF-16 code-unit string cell.
  assert rt != nil
  assert len >= 0
  assert len == 0 or units != nil
  let cell = cast[ptr StringCell](allocCell(rt, cellString, sizeof(StringCell) + len * int(sizeof(uint16))))
  cell.length = uint32(len)
  cell.encoding = stringUtf16Encoding
  let data = stringData16Ptr(cell)
  var h = 2166136261'u32
  var ascii = true
  for i in 0 ..< len:
    let u = units[i]
    data[i] = u
    if u > 127'u16:
      ascii = false
    h = (h xor uint32(u)) * 16777619'u32
  cell.hash = h
  cell.flags = (if ascii: stringAsciiFlag else: 0'u8) or stringHashFlag
  cell.reserved = 0
  cellValue(cast[pointer](cell))

proc singleCharString*(rt: Runtime, unit: int32): Value =
  ## Return a shared one-code-unit string cell. Latin-1 units are cached in
  ## the runtime so character indexing does not allocate per access.
  assert rt != nil
  if unit >= 0 and unit <= 255:
    let idx = int(unit)
    if rt.charStrings[idx] != emptyValue():
      return rt.charStrings[idx]
    var ch = char(uint8(unit))
    result = newStringValue(rt, cast[ptr UncheckedArray[char]](addr ch), 1)
    rt.charStrings[idx] = result
    return
  var u = uint16(unit and 0xffff)
  newStringUtf16(rt, cast[ptr UncheckedArray[uint16]](addr u), 1)

type
  RopeStack = object
    buf: array[64, ptr StringCell]
    heap: ptr UncheckedArray[ptr StringCell]
    len: int
    cap: int

proc initRopeStack(): RopeStack =
  result.buf = default(array[64, ptr StringCell])
  result.heap = nil
  result.len = 0
  result.cap = 64

proc ropeStackPush(stack: var RopeStack, cell: ptr StringCell) =
  if stack.len >= stack.cap:
    let newCap = stack.cap * 2
    let mem = alloc0(newCap * sizeof(ptr StringCell))
    checkAlloc(mem)
    let newHeap = cast[ptr UncheckedArray[ptr StringCell]](mem)
    if stack.heap != nil:
      for i in 0 ..< stack.len:
        newHeap[i] = stack.heap[i]
      dealloc(cast[pointer](stack.heap))
    else:
      for i in 0 ..< stack.len:
        newHeap[i] = stack.buf[i]
    stack.heap = newHeap
    stack.cap = newCap
  if stack.heap != nil:
    stack.heap[stack.len] = cell
  else:
    stack.buf[stack.len] = cell
  inc stack.len

proc ropeStackPop(stack: var RopeStack): ptr StringCell =
  dec stack.len
  if stack.heap != nil:
    stack.heap[stack.len]
  else:
    stack.buf[stack.len]

proc ropeStackFree(stack: var RopeStack) =
  if stack.heap != nil:
    dealloc(cast[pointer](stack.heap))
    stack.heap = nil

proc ropePushLeft(stack: var RopeStack, start: ptr StringCell): ptr StringCell =
  ## Push the left spine of `start` and return its leftmost leaf.
  var c = resolveFlatStringCell(start)
  while (c.flags and stringRopeFlag) != 0:
    ropeStackPush(stack, c)
    c = resolveFlatStringCell(
      cast[ptr StringCell](asCell(stringPayload(c)[0])))
  c

proc ropeAdvance(stack: var RopeStack): ptr StringCell =
  ## Advance to the next leaf in an in-order traversal.
  if stack.len == 0:
    return nil
  let parent = ropeStackPop(stack)
  let right = cast[ptr StringCell](asCell(stringPayload(parent)[1]))
  ropePushLeft(stack, right)

proc hashLeaf(cell: ptr StringCell, h: var uint32) =
  if cell.encoding == stringUtf16Encoding:
    let data = stringData16Ptr(cell)
    for i in 0 ..< int(cell.length):
      h = (h xor uint32(data[i])) * 16777619'u32
  else:
    let data = stringDataPtr(cell)
    for i in 0 ..< int(cell.length):
      h = (h xor uint32(uint8(data[i]))) * 16777619'u32

## Cached hash of a string cell's code units (computing when absent).
proc stringHash*(v: Value): uint32 =
  let cell = stringCell(v)
  if (cell.flags and stringHashFlag) != 0:
    return cell.hash
  var h = 2166136261'u32
  if (cell.flags and stringRopeFlag) != 0 and
      (cell.flags and stringFlatFlag) == 0:
    var stack = initRopeStack()
    var leaf = ropePushLeft(stack, cell)
    while leaf != nil:
      hashLeaf(leaf, h)
      leaf = ropeAdvance(stack)
    ropeStackFree(stack)
  else:
    hashLeaf(resolveFlatStringCell(cell), h)
  cell.hash = h
  cell.flags = cell.flags or stringHashFlag
  h

## Raw payload pointer of a flat string cell (bytes or UTF-16 units).
proc stringData*(v: Value): ptr UncheckedArray[char] {.inline.} =
  let cell = resolveFlatStringCell(stringCell(v))
  assert (cell.flags and stringRopeFlag) == 0
  stringDataPtr(cell)

## Raw byte/code unit at `idx` of a flat cell (asserts bounds).
proc stringByteAt*(v: Value, idx: int): char {.inline.} =
  assert idx >= 0 and idx < stringLength(v)
  let cell = stringCell(v)
  if (cell.flags and stringRopeFlag) != 0 and
      (cell.flags and stringFlatFlag) == 0:
    return char(uint8(stringUnitAt(v, idx) and 0xff))
  let flat = resolveFlatStringCell(cell)
  stringDataPtr(flat)[idx]

proc leafUnitAt(cell: ptr StringCell, idx: int): int32 {.inline.} =
  if cell.encoding == stringUtf16Encoding:
    int32(stringData16Ptr(cell)[idx])
  else:
    int32(uint8(stringDataPtr(cell)[idx]))

## Content equality of two string cells through ropes.
proc stringEquals*(a, b: Value): bool =
  if not isCell(a) or not isCell(b):
    return false
  if kindOfCell(a) != cellString or kindOfCell(b) != cellString:
    return false
  if a == b:
    return true
  let ac = stringCell(a)
  let bc = stringCell(b)
  if ac.length != bc.length:
    return false
  let n = int(ac.length)
  if n == 0:
    return true
  let af = resolveFlatStringCell(ac)
  let bf = resolveFlatStringCell(bc)
  if (af.flags and stringRopeFlag) == 0 and (bf.flags and stringRopeFlag) == 0 and
      af.encoding == bf.encoding:
    if af.encoding == stringUtf16Encoding:
      let ad = stringData16Ptr(af)
      let bd = stringData16Ptr(bf)
      for i in 0 ..< n:
        if ad[i] != bd[i]:
          return false
    else:
      let ad = stringDataPtr(af)
      let bd = stringDataPtr(bf)
      for i in 0 ..< n:
        if ad[i] != bd[i]:
          return false
    return true
  var stackA = initRopeStack()
  var stackB = initRopeStack()
  var leafA = ropePushLeft(stackA, ac)
  var leafB = ropePushLeft(stackB, bc)
  var ia = 0
  var ib = 0
  result = true
  while leafA != nil and leafB != nil:
    let ua = leafUnitAt(leafA, ia)
    let ub = leafUnitAt(leafB, ib)
    if ua != ub:
      result = false
      break
    inc ia
    inc ib
    if ia >= int(leafA.length):
      ia = 0
      leafA = ropeAdvance(stackA)
    if ib >= int(leafB.length):
      ib = 0
      leafB = ropeAdvance(stackB)
  if result:
    result = leafA == nil and leafB == nil
  ropeStackFree(stackA)
  ropeStackFree(stackB)

proc newRopeNode(rt: Runtime, left, right: Value): Value =
  ## Allocate a rope node. Callers must keep `left` and `right` reachable
  ## across this call because allocation may trigger a collection.
  let lc = stringCell(left)
  let rc = stringCell(right)
  let cell = cast[ptr StringCell](allocRopeCell(rt))
  cell.length = lc.length + rc.length
  cell.hash = 0
  var flags = stringRopeFlag
  if (lc.flags and stringAsciiFlag) != 0 and
      (rc.flags and stringAsciiFlag) != 0:
    flags = flags or stringAsciiFlag
  cell.flags = flags
  cell.encoding = if lc.encoding == stringUtf16Encoding or
      rc.encoding == stringUtf16Encoding:
    stringUtf16Encoding
  else:
    stringLatin1Encoding
  cell.reserved = 0
  let payload = stringPayload(cell)
  payload[0] = left
  payload[1] = right
  cellValue(cast[pointer](cell))

proc emitFlatLeaf(src, dst: ptr StringCell, encoding: uint8,
    h: var uint32, ascii: var bool, pos: var int) =
  if encoding == stringUtf16Encoding:
    let outData = stringData16Ptr(dst)
    if src.encoding == stringUtf16Encoding:
      let data = stringData16Ptr(src)
      for i in 0 ..< int(src.length):
        let u = data[i]
        outData[pos] = u
        inc pos
        if u > 127'u16:
          ascii = false
        h = (h xor uint32(u)) * 16777619'u32
    else:
      let data = stringDataPtr(src)
      for i in 0 ..< int(src.length):
        let u = uint16(uint8(data[i]))
        outData[pos] = u
        inc pos
        if u > 127'u16:
          ascii = false
        h = (h xor uint32(u)) * 16777619'u32
  else:
    let outData = stringDataPtr(dst)
    assert src.encoding != stringUtf16Encoding
    let data = stringDataPtr(src)
    for i in 0 ..< int(src.length):
      let b = data[i]
      outData[pos] = b
      inc pos
      if uint8(b) > 127'u8:
        ascii = false
      h = (h xor uint32(uint8(b))) * 16777619'u32

proc newFlatConcat(rt: Runtime, a, b: Value, totalLen: int,
    encoding: uint8): Value =
  ## Copy two flat strings into one flat cell for small results where a
  ## rope node would cost more than copying. Callers root `a` and `b`.
  let dataBytes = if encoding == stringUtf16Encoding:
    totalLen * int(sizeof(uint16))
  else:
    totalLen
  let cell = cast[ptr StringCell](allocCell(rt, cellString,
    sizeof(StringCell) + dataBytes))
  cell.length = uint32(totalLen)
  cell.encoding = encoding
  cell.reserved = 0
  var h = 2166136261'u32
  var ascii = true
  var pos = 0
  let la = resolveFlatStringCell(stringCell(a))
  let lb = resolveFlatStringCell(stringCell(b))
  emitFlatLeaf(la, cell, encoding, h, ascii, pos)
  emitFlatLeaf(lb, cell, encoding, h, ascii, pos)
  cell.hash = h
  cell.flags = (if ascii: stringAsciiFlag else: 0'u8) or stringHashFlag
  cellValue(cast[pointer](cell))

proc stringConcat*(rt: Runtime, a, b: Value): Value =
  ## Concatenate two string cells. Small flat concatenations copy directly;
  ## larger results allocate a rope node in O(1) without copying data.
  assert rt != nil
  assert isCell(a) and kindOfCell(a) == cellString
  assert isCell(b) and kindOfCell(b) == cellString
  let lc = stringCell(a)
  let rc = stringCell(b)
  if lc.length == 0:
    return b
  if rc.length == 0:
    return a
  let total = uint64(lc.length) + uint64(rc.length)
  if total > uint64(high(int32)):
    return emptyValue()
  discard pushRoot(rt, a)
  discard pushRoot(rt, b)
  let af = resolveFlatStringCell(lc)
  let bf = resolveFlatStringCell(rc)
  let aFlat = (af.flags and stringRopeFlag) == 0
  let bFlat = (bf.flags and stringRopeFlag) == 0
  let enc = if lc.encoding == stringUtf16Encoding or
      rc.encoding == stringUtf16Encoding:
    stringUtf16Encoding
  else:
    stringLatin1Encoding
  let bytes = if enc == stringUtf16Encoding: int(total) * 2 else: int(total)
  if aFlat and bFlat and bytes <= flatConcatMaxBytes:
    result = newFlatConcat(rt, a, b, int(total), enc)
  else:
    result = newRopeNode(rt, a, b)
  discard popRoot(rt)
  discard popRoot(rt)

proc flattenString*(rt: Runtime, v: Value): Value =
  ## Materialize a rope into a flat string cell and cache the result in the
  ## rope wrapper. Returns the flat value (or `v` for already-flat strings).
  assert rt != nil
  if not isCell(v) or kindOfCell(v) != cellString:
    return v
  let cell = stringCell(v)
  if (cell.flags and stringRopeFlag) == 0:
    return v
  if (cell.flags and stringFlatFlag) != 0:
    return stringPayload(cell)[0]
  discard pushRoot(rt, v)
  let len = int(cell.length)
  let encoding = cell.encoding
  let dataBytes = if encoding == stringUtf16Encoding:
    len * int(sizeof(uint16))
  else:
    len
  let dst = cast[ptr StringCell](allocCell(rt, cellString,
    sizeof(StringCell) + dataBytes))
  dst.length = uint32(len)
  dst.encoding = encoding
  var h = 2166136261'u32
  var ascii = true
  var pos = 0
  var stack = initRopeStack()
  var leaf = ropePushLeft(stack, cell)
  while leaf != nil:
    emitFlatLeaf(leaf, dst, encoding, h, ascii, pos)
    leaf = ropeAdvance(stack)
  ropeStackFree(stack)
  assert pos == len
  dst.hash = h
  dst.flags = (if ascii: stringAsciiFlag else: 0'u8) or stringHashFlag
  dst.reserved = 0
  let flatValue = cellValue(cast[pointer](dst))
  let payload = stringPayload(cell)
  payload[0] = flatValue
  payload[1] = emptyValue()
  cell.hash = h
  cell.flags = cell.flags or stringFlatFlag or stringHashFlag
  if ascii:
    cell.flags = cell.flags or stringAsciiFlag
  discard popRoot(rt)
  flatValue

proc copyStringUtf8*(rt: Runtime, v: Value,
    outData: ptr UncheckedArray[char], cap: int): int =
  ## Decoded UTF-8 byte length of string `v` (ropes flattened,
  ## lone surrogates become U+FFFD). When `outData` is non-nil the
  ## bytes are written (bounded by `cap`); callers size the buffer
  ## from a first call with nil `outData`.
  let flat = flattenString(rt, v)
  let cell = stringCell(flat)
  let len = int(cell.length)
  if cell.encoding != stringUtf16Encoding and
      (cell.flags and stringAsciiFlag) != 0:
    if outData != nil and cap >= len and len > 0:
      copyMem(outData, stringDataPtr(cell), len)
    return len
  var pos = 0
  var i = 0
  while i < len:
    var cp = leafUnitAt(cell, i)
    inc i
    if cp >= 0xD800 and cp <= 0xDBFF and i < len:
      let lo = leafUnitAt(cell, i)
      if lo >= 0xDC00 and lo <= 0xDFFF:
        cp = 0x10000 + ((cp - 0xD800) shl 10) + (lo - 0xDC00)
        inc i
      else:
        cp = 0xFFFD
    elif cp >= 0xD800 and cp <= 0xDFFF:
      cp = 0xFFFD
    let size = if cp < 0x80: 1 elif cp < 0x800: 2
      elif cp < 0x10000: 3 else: 4
    if outData != nil and pos + size <= cap:
      if size == 1:
        outData[pos] = char(cp)
      elif size == 2:
        outData[pos] = char(0xC0 or (cp shr 6))
        outData[pos + 1] = char(0x80 or (cp and 0x3F))
      elif size == 3:
        outData[pos] = char(0xE0 or (cp shr 12))
        outData[pos + 1] = char(0x80 or ((cp shr 6) and 0x3F))
        outData[pos + 2] = char(0x80 or (cp and 0x3F))
      else:
        outData[pos] = char(0xF0 or (cp shr 18))
        outData[pos + 1] = char(0x80 or ((cp shr 12) and 0x3F))
        outData[pos + 2] = char(0x80 or ((cp shr 6) and 0x3F))
        outData[pos + 3] = char(0x80 or (cp and 0x3F))
    pos += size
  pos

proc builderEnsureCapacity(cell: ptr BuilderCell, need: int,
    targetEnc: uint8) =
  if targetEnc == stringUtf16Encoding and cell.encoding != stringUtf16Encoding:
    var newCap = max(16, int(cell.capacity) * 2)
    while newCap < need:
      newCap *= 2
    let mem = alloc0(newCap * int(sizeof(uint16)))
    checkAlloc(mem)
    let dst = cast[ptr UncheckedArray[uint16]](mem)
    if cell.data != nil:
      let src = cast[ptr UncheckedArray[char]](cell.data)
      for i in 0 ..< int(cell.length):
        dst[i] = uint16(uint8(src[i]))
      dealloc(cell.data)
    cell.data = mem
    cell.capacity = uint32(newCap)
    cell.encoding = stringUtf16Encoding
  elif int(cell.capacity) < need:
    var newCap = max(16, int(cell.capacity) * 2)
    while newCap < need:
      newCap *= 2
    let bytesPer = if targetEnc == stringUtf16Encoding: int(sizeof(uint16)) else: 1
    let mem = if cell.data == nil:
      alloc0(newCap * bytesPer)
    else:
      realloc(cell.data, newCap * bytesPer)
    checkAlloc(mem)
    cell.data = mem
    cell.capacity = uint32(newCap)
    cell.encoding = targetEnc

proc newBuilder*(rt: Runtime, initial: Value): Value =
  ## Create a mutable string builder initialized with a copy of `initial`.
  ## Returns emptyValue when `initial` is not a string cell.
  assert rt != nil
  if not isCell(initial) or kindOfCell(initial) != cellString:
    return emptyValue()
  discard pushRoot(rt, initial)
  let flat = flattenString(rt, initial)
  discard pushRoot(rt, flat)
  let fc = stringCell(flat)
  let len = int(fc.length)
  let enc = fc.encoding
  let cell = cast[ptr BuilderCell](allocCell(rt, cellBuilder,
    sizeof(BuilderCell)))
  cell.length = uint32(len)
  cell.capacity = 0
  cell.data = nil
  cell.encoding = enc
  cell.flags = 0
  cell.reserved = 0
  if len > 0:
    let bytesPer = if enc == stringUtf16Encoding: int(sizeof(uint16)) else: 1
    let mem = alloc0(len * bytesPer)
    checkAlloc(mem)
    cell.data = mem
    cell.capacity = uint32(len)
    if enc == stringUtf16Encoding:
      copyMem(mem, cast[pointer](stringData16Ptr(fc)),
        len * int(sizeof(uint16)))
    else:
      copyMem(mem, cast[pointer](stringDataPtr(fc)), len)
  discard popRoot(rt)
  discard popRoot(rt)
  cellValue(cast[pointer](cell))

proc builderAppend*(rt: Runtime, builder: Value, piece: Value): bool =
  ## Append `piece` to the builder. Returns false when `piece` is not a
  ## string cell (the caller deoptimizes to Baseline for coercion).
  assert rt != nil
  if not isCell(builder) or kindOfCell(builder) != cellBuilder or
      not isCell(piece) or kindOfCell(piece) != cellString:
    return false
  let cell = cast[ptr BuilderCell](asCell(builder))
  discard pushRoot(rt, builder)
  discard pushRoot(rt, piece)
  let flat = flattenString(rt, piece)
  discard pushRoot(rt, flat)
  let pc = stringCell(flat)
  let plen = int(pc.length)
  var targetEnc = cell.encoding
  if plen > 0 and pc.encoding == stringUtf16Encoding:
    targetEnc = stringUtf16Encoding
  let need = int(cell.length) + plen
  if need > int(high(int32)):
    discard popRoot(rt)
    discard popRoot(rt)
    discard popRoot(rt)
    return false
  if plen > 0 or targetEnc != cell.encoding:
    builderEnsureCapacity(cell, need, targetEnc)
  if plen > 0:
    if targetEnc == stringUtf16Encoding:
      let dst = cast[ptr UncheckedArray[uint16]](cell.data)
      let off = int(cell.length)
      if pc.encoding == stringUtf16Encoding:
        let src = stringData16Ptr(pc)
        for i in 0 ..< plen:
          dst[off + i] = src[i]
      else:
        let src = stringDataPtr(pc)
        for i in 0 ..< plen:
          dst[off + i] = uint16(uint8(src[i]))
    else:
      let dst = cast[ptr UncheckedArray[char]](cell.data)
      let src = stringDataPtr(pc)
      copyMem(cast[pointer](addr dst[int(cell.length)]),
        cast[pointer](src), plen)
  cell.length = uint32(need)
  discard popRoot(rt)
  discard popRoot(rt)
  discard popRoot(rt)
  true

## Current length of a string-builder cell (asserts builder kind).
proc builderLength*(builder: Value): int {.inline.} =
  assert isCell(builder) and kindOfCell(builder) == cellBuilder
  int(cast[ptr BuilderCell](asCell(builder)).length)

proc builderFreeze*(rt: Runtime, builder: Value): Value =
  ## Materialize a builder into an immutable flat string cell. The builder
  ## remains valid; callers may continue appending after a freeze copy.
  assert rt != nil
  if not isCell(builder) or kindOfCell(builder) != cellBuilder:
    return builder
  let b = cast[ptr BuilderCell](asCell(builder))
  let len = int(b.length)
  let enc = b.encoding
  discard pushRoot(rt, builder)
  let dataBytes = if enc == stringUtf16Encoding:
    len * int(sizeof(uint16))
  else:
    len
  let dst = cast[ptr StringCell](allocCell(rt, cellString,
    sizeof(StringCell) + dataBytes))
  dst.length = uint32(len)
  dst.encoding = enc
  dst.reserved = 0
  var h = 2166136261'u32
  var ascii = true
  if enc == stringUtf16Encoding:
    let outData = stringData16Ptr(dst)
    let src = cast[ptr UncheckedArray[uint16]](b.data)
    for i in 0 ..< len:
      let u = src[i]
      outData[i] = u
      if u > 127'u16:
        ascii = false
      h = (h xor uint32(u)) * 16777619'u32
  else:
    let outData = stringDataPtr(dst)
    let src = cast[ptr UncheckedArray[char]](b.data)
    for i in 0 ..< len:
      let c = src[i]
      outData[i] = c
      if uint8(c) > 127'u8:
        ascii = false
      h = (h xor uint32(uint8(c))) * 16777619'u32
  dst.hash = h
  dst.flags = (if ascii: stringAsciiFlag else: 0'u8) or stringHashFlag
  let result = cellValue(cast[pointer](dst))
  discard popRoot(rt)
  result

proc newArrayValue*(rt: Runtime, capacity: int): Value =
  ## Create an array cell with `capacity` initialized empty slots.
  assert rt != nil
  assert capacity >= 0
  let cell = cast[ptr ArrayCell](
    allocCell(rt, cellArray, sizeof(ArrayCell)))
  cell.length = 0
  cell.capacity = uint32(capacity)
  cell.elems = nil
  if capacity > 0:
    let mem = alloc0(capacity * sizeof(Value))
    checkAlloc(mem)
    cell.elems = cast[ptr UncheckedArray[Value]](mem)
    for i in 0 ..< capacity:
      cell.elems[i] = emptyValue()
  cellValue(cast[pointer](cell))

## Array cell header behind an array value (unchecked cast).
proc arrayCell*(v: Value): ptr ArrayCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellArray
  cast[ptr ArrayCell](asCell(v))

## Element count of an array cell.
proc arrayLength*(v: Value): int {.inline.} =
  int(arrayCell(v).length)

## Allocated element capacity of an array cell.
proc arrayCapacity*(v: Value): int {.inline.} =
  int(arrayCell(v).capacity)

## Element at `idx`; empty value when out of range or a hole.
proc arrayGet*(v: Value, idx: int): Value {.inline.} =
  let cell = arrayCell(v)
  assert idx >= 0 and idx < int(cell.length)
  arrayElements(cell)[idx]

## Write element `idx`, growing the block when needed.
proc arraySet*(v: Value, idx: int, value: Value) {.inline.} =
  let cell = arrayCell(v)
  assert idx >= 0 and idx < int(cell.length)
  arrayElements(cell)[idx] = value

proc arrayReserve(cell: ptr ArrayCell, needed: int) =
  if needed <= int(cell.capacity):
    return
  var newCap = if cell.capacity == 0: 4 else: int(cell.capacity) * 2
  while newCap < needed:
    newCap = newCap * 2
  let mem = if cell.elems == nil:
    alloc0(newCap * sizeof(Value))
  else:
    realloc(cast[pointer](cell.elems), newCap * sizeof(Value))
  checkAlloc(mem)
  cell.elems = cast[ptr UncheckedArray[Value]](mem)
  for i in int(cell.capacity) ..< newCap:
    cell.elems[i] = emptyValue()
  cell.capacity = uint32(newCap)

proc arrayPush*(v: Value, value: Value) =
  ## Append a value, growing the separate element storage when needed.
  let cell = arrayCell(v)
  arrayReserve(cell, int(cell.length) + 1)
  cell.elems[int(cell.length)] = value
  inc cell.length

## Remove and return the last element (empty value when empty).
proc arrayPop*(v: Value): Value =
  let cell = arrayCell(v)
  if cell.length == 0:
    return undefinedValue()
  dec cell.length
  result = cell.elems[int(cell.length)]
  cell.elems[int(cell.length)] = emptyValue()

proc arraySetLength*(v: Value, newLen: int) =
  ## Set array length, growing capacity and initializing new slots to
  ## empty (holes) or truncating when shrinking.
  assert newLen >= 0
  let cell = arrayCell(v)
  if newLen > int(cell.length):
    arrayReserve(cell, newLen)
    for i in int(cell.length) ..< newLen:
      cell.elems[i] = emptyValue()
  elif newLen < int(cell.length):
    for i in newLen ..< int(cell.length):
      cell.elems[i] = emptyValue()
  cell.length = uint32(newLen)

proc arrayBufferDataPtr(cell: ptr ArrayBufferCell): ptr UncheckedArray[byte] {.inline.} =
  cast[ptr UncheckedArray[byte]](bytePtr(cast[pointer](cell),
    sizeof(ArrayBufferCell)))

proc newArrayBufferValue*(rt: Runtime, byteLen: int): Value =
  ## Create a zero-filled ArrayBuffer cell with inline byte storage.
  assert rt != nil
  assert byteLen >= 0
  let cell = cast[ptr ArrayBufferCell](
    allocCell(rt, cellArrayBuffer, sizeof(ArrayBufferCell) + byteLen))
  cell.length = uint32(byteLen)
  cell.reserved = 0
  if byteLen > 0:
    zeroMem(cast[pointer](arrayBufferDataPtr(cell)), byteLen)
  cellValue(cast[pointer](cell))

## ArrayBuffer cell header behind a buffer value (unchecked cast).
proc arrayBufferCell*(v: Value): ptr ArrayBufferCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellArrayBuffer
  cast[ptr ArrayBufferCell](asCell(v))

## Byte length of an ArrayBuffer cell.
proc arrayBufferLength*(v: Value): int {.inline.} =
  int(arrayBufferCell(v).length)

## Pointer to an ArrayBuffer's inline bytes.
proc arrayBufferData*(v: Value): ptr UncheckedArray[byte] {.inline.} =
  arrayBufferDataPtr(arrayBufferCell(v))

## Typed-array cell header behind a view value (unchecked cast).
proc typedArrayCell*(v: Value): ptr TypedArrayCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellUint8Array
  cast[ptr TypedArrayCell](asCell(v))

proc newUint8ArrayValue*(rt: Runtime, buffer: Value, byteOffset: int,
    length: int, clamped: bool): Value =
  ## Create a uint8 typed array view over `buffer` (an ArrayBuffer
  ## cell). Bounds are the caller's responsibility.
  assert rt != nil
  assert isCell(buffer) and kindOfCell(buffer) == cellArrayBuffer
  assert byteOffset >= 0 and length >= 0 and
    byteOffset + length <= arrayBufferLength(buffer)
  let cell = cast[ptr TypedArrayCell](
    allocCell(rt, cellUint8Array, sizeof(TypedArrayCell)))
  cell.buffer = buffer
  cell.byteOffset = uint32(byteOffset)
  cell.length = uint32(length)
  cell.flags = if clamped: 1'u8 else: 0'u8
  cell.reserved = default(array[3, uint8])
  cellValue(cast[pointer](cell))

proc newUint8ArrayFromBytes*(rt: Runtime,
    data: ptr UncheckedArray[byte], len: int, clamped: bool = false): Value =
  ## Create a uint8 typed array owning a copy of `len` bytes.
  assert rt != nil
  assert len >= 0
  let buf = newArrayBufferValue(rt, len)
  discard pushRoot(rt, buf)
  if len > 0:
    copyMem(cast[pointer](arrayBufferData(buf)),
      cast[pointer](data), len)
  result = newUint8ArrayValue(rt, buf, 0, len, clamped)
  discard popRoot(rt)

## Byte length of a typed-array view or ArrayBuffer.
proc bytesLength*(v: Value): int {.inline.} =
  int(typedArrayCell(v).length)

## Backing ArrayBuffer value of a view (the value itself for buffers).
proc bytesBuffer*(v: Value): Value {.inline.} =
  typedArrayCell(v).buffer

## Byte offset of a typed-array view.
proc bytesByteOffset*(v: Value): int {.inline.} =
  int(typedArrayCell(v).byteOffset)

## Clamped-indexing flag of a typed-array view.
proc bytesClamped*(v: Value): bool {.inline.} =
  (typedArrayCell(v).flags and 1'u8) != 0

proc bytesDataPtr*(v: Value): ptr UncheckedArray[byte] {.inline.} =
  ## First element of the view (buffer data + byte offset).
  let view = typedArrayCell(v)
  cast[ptr UncheckedArray[byte]](bytePtr(
    cast[pointer](arrayBufferData(view.buffer)), int(view.byteOffset)))

## Byte at `idx` of a view/buffer (asserts bounds).
proc bytesGet*(v: Value, idx: int): int {.inline.} =
  assert idx >= 0 and idx < bytesLength(v)
  int(bytesDataPtr(v)[idx])

## Write one byte of a view/buffer (asserts string/buffer kinds; no-op out of range).
proc bytesSet*(v: Value, idx: int, byteVal: uint8) {.inline.} =
  assert idx >= 0 and idx < bytesLength(v)
  bytesDataPtr(v)[idx] = byteVal

## DataView cell header behind a view value (unchecked cast).
proc dataViewCell*(v: Value): ptr DataViewCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellDataView
  cast[ptr DataViewCell](asCell(v))

proc newDataViewValue*(rt: Runtime, buffer: Value, byteOffset: int,
    byteLength: int): Value =
  ## Create a DataView over an ArrayBuffer cell (bounds checked by
  ## the caller).
  assert rt != nil
  assert isCell(buffer) and kindOfCell(buffer) == cellArrayBuffer
  assert byteOffset >= 0 and byteLength >= 0 and
    byteOffset + byteLength <= arrayBufferLength(buffer)
  let cell = cast[ptr DataViewCell](
    allocCell(rt, cellDataView, sizeof(DataViewCell)))
  cell.buffer = buffer
  cell.byteOffset = uint32(byteOffset)
  cell.byteLength = uint32(byteLength)
  cellValue(cast[pointer](cell))

## Backing buffer value of a DataView cell.
proc dataviewBuffer*(v: Value): Value {.inline.} =
  dataViewCell(v).buffer

## Window offset of a DataView cell.
proc dataviewByteOffset*(v: Value): int {.inline.} =
  int(dataViewCell(v).byteOffset)

## Window length of a DataView cell.
proc dataviewByteLength*(v: Value): int {.inline.} =
  int(dataViewCell(v).byteLength)

## RegExp cell header behind a regexp value (unchecked cast).
proc regExpCell*(v: Value): ptr RegExpCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellRegExp
  cast[ptr RegExpCell](asCell(v))

proc newRegExpValue*(rt: Runtime, pattern: Value, flags: uint8): Value =
  ## Create a RegExp cell. `pattern` must be a string cell and stays
  ## owned by the caller (root it across allocations if needed);
  ## tracing marks it through this cell.
  assert rt != nil
  assert isCell(pattern) and kindOfCell(pattern) == cellString
  let cell = cast[ptr RegExpCell](
    allocCell(rt, cellRegExp, sizeof(RegExpCell)))
  cell.pattern = pattern
  cell.lastIndex = 0
  cell.flags = flags
  cell.reserved = default(array[7, uint8])
  cellValue(cast[pointer](cell))

## Pattern string value of a RegExp cell.
proc regexPattern*(v: Value): Value {.inline.} =
  regExpCell(v).pattern

## Flag bitmask of a RegExp cell.
proc regexFlags*(v: Value): uint8 {.inline.} =
  regExpCell(v).flags

## `lastIndex` cursor of a RegExp cell.
proc regexLastIndex*(v: Value): int64 {.inline.} =
  regExpCell(v).lastIndex

## Set a RegExp cell's `lastIndex` cursor.
proc setRegexLastIndex*(v: Value, n: int64) {.inline.} =
  regExpCell(v).lastIndex = n

proc internKeyFromValue*(rt: Runtime, v: Value): KeyId =
  ## Interned key for a computed property-name value: string cells
  ## (UTF-8 encoded), int32 immediates, and integral doubles in the
  ## exact-integer range (decimal form, so `[0]` and `["0"]` agree).
  ## `KeyId(0)` for anything else.
  assert rt != nil
  if isCell(v) and kindOfCell(v) == cellString:
    let flat = flattenString(rt, v)
    let n = stringLength(flat)
    if n == 0:
      return internKeyZ(rt, "".cstring)
    let buf = cast[ptr UncheckedArray[char]](alloc0(max(1, n * 3)))
    checkAlloc(buf)
    var bi = 0
    var i = 0
    while i < n:
      var u = uint32(stringUnitAt(flat, i))
      inc i
      if u >= 0xD800 and u <= 0xDBFF and i < n:
        let u2 = uint32(stringUnitAt(flat, i))
        if u2 >= 0xDC00 and u2 <= 0xDFFF:
          u = 0x10000'u32 + (((u - 0xD800'u32) shl 10) + (u2 - 0xDC00'u32))
          inc i
      if u < 0x80'u32:
        buf[bi] = char(u)
        inc bi
      elif u < 0x800'u32:
        buf[bi] = char(0xC0'u32 or (u shr 6))
        buf[bi + 1] = char(0x80'u32 or (u and 0x3F'u32))
        bi += 2
      elif u < 0x10000'u32:
        buf[bi] = char(0xE0'u32 or (u shr 12))
        buf[bi + 1] = char(0x80'u32 or ((u shr 6) and 0x3F'u32))
        buf[bi + 2] = char(0x80'u32 or (u and 0x3F'u32))
        bi += 3
      else:
        buf[bi] = char(0xF0'u32 or (u shr 18))
        buf[bi + 1] = char(0x80'u32 or ((u shr 12) and 0x3F'u32))
        buf[bi + 2] = char(0x80'u32 or ((u shr 6) and 0x3F'u32))
        buf[bi + 3] = char(0x80'u32 or (u and 0x3F'u32))
        bi += 4
    result = internKey(rt, buf, bi)
    dealloc(cast[pointer](buf))
    return
  # Primitive immediates key by their JS ToString form (computed
  # names like `[undefined]` are common in test262 drivers);
  # anything else stays KeyId(0) for callers to reject/deopt.
  if isUndefined(v):
    return internKeyZ(rt, "undefined".cstring)
  if isNull(v):
    return internKeyZ(rt, "null".cstring)
  if isBool(v):
    return internKeyZ(rt, (if asBool(v): "true" else: "false").cstring)
  var num = 0'i64
  var isNum = false
  if isInt32(v):
    num = int64(asInt32(v))
    isNum = true
  elif isDouble(v):
    let d = asDouble(v)
    if d == d and d == trunc(d) and d >= -9007199254740992.0 and
        d <= 9007199254740992.0:
      num = int64(d)
      isNum = true
  if not isNum:
    return KeyId(0)
  var tmp: array[24, char]
  var tp = tmp.len
  var mag = if num < 0: uint64(-(num + 1)) + 1'u64 else: uint64(num)
  if mag == 0:
    dec tp
    tmp[tp] = '0'
  while mag > 0:
    dec tp
    tmp[tp] = char(int('0') + int(mag mod 10'u64))
    mag = mag div 10'u64
  if num < 0:
    dec tp
    tmp[tp] = '-'
  internKey(rt, cast[ptr UncheckedArray[char]](addr tmp[tp]),
    tmp.len - tp)

proc newObjectValue*(rt: Runtime, shapeId: uint32 = 0): Value =
  ## Create an object cell with the dense slots implied by `shapeId`.
  ## Zero selects the runtime empty shape.
  assert rt != nil
  let sid = if shapeId == 0: rt.emptyShapeId else: shapeId
  let shape = shapeOf(rt, sid)
  assert shape != nil
  let slotCount = int(shape.count)
  let cell = cast[ptr ObjectCell](
    allocCell(rt, cellObject, sizeof(ObjectCell), sid))
  cell.slotCount = uint32(slotCount)
  # Floor capacity at 8: shape-transition appends then usually
  # have headroom (the JIT set-property transition guard requires
  # slotCount < capacity), instead of reallocating at every count.
  let cap = max(slotCount, 8)
  cell.capacity = uint32(cap)
  block:
    let slotsMem = alloc0(cap * sizeof(Value))
    checkAlloc(slotsMem)
    cell.slots = cast[ptr UncheckedArray[Value]](slotsMem)
    for i in 0 ..< slotCount:
      cell.slots[i] = emptyValue()
  cellValue(cast[pointer](cell))

## Object cell header behind an object value (unchecked cast).
proc objectCell*(v: Value): ptr ObjectCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellObject
  cast[ptr ObjectCell](asCell(v))

## Shape id of an object cell.
proc objectShapeId*(v: Value): uint32 {.inline.} =
  cellHeader(v).shapeId

## Slot count recorded on an object cell.
proc objectSlotCount*(v: Value): int {.inline.} =
  int(objectCell(v).slotCount)

## Raw object slot by offset (empty value when out of range).
proc objectGet*(v: Value, idx: int): Value {.inline.} =
  let cell = objectCell(v)
  assert idx >= 0 and idx < int(cell.slotCount)
  objectSlots(cell)[idx]

## Write a raw object slot by offset (asserts bounds).
proc objectSet*(v: Value, idx: int, value: Value) {.inline.} =
  let cell = objectCell(v)
  assert idx >= 0 and idx < int(cell.slotCount)
  objectSlots(cell)[idx] = value

proc objectOffsetOfKey*(rt: Runtime, obj: Value, key: KeyId): int =
  ## Return the own dense offset for `key`, or -1 when absent.
  assert rt != nil
  assert isCell(obj) and kindOfCell(obj) == cellObject
  let shape = shapeOf(rt, objectShapeId(obj))
  assert shape != nil
  shapeFind(shape, key)

proc objectLookupOwn*(rt: Runtime, obj: Value,
    key: KeyId): tuple[value: Value, found: bool] =
  ## Look up an own property without walking the prototype chain.
  let offset = objectOffsetOfKey(rt, obj, key)
  if offset < 0:
    return (emptyValue(), false)
  (objectGet(obj, offset), true)

proc objectLookup*(rt: Runtime, obj: Value,
    key: KeyId): tuple[value: Value, found: bool] =
  ## Look up a property through shape prototypes. The walk is capped so a
  ## malformed cyclic prototype chain terminates instead of looping.
  var current = obj
  for step in 0 ..< 10000:
    if not isCell(current) or kindOfCell(current) != cellObject:
      return (emptyValue(), false)
    let own = objectLookupOwn(rt, current, key)
    if own.found:
      return own
    current = shapePrototype(rt, objectShapeId(current))
  (emptyValue(), false)

## Accessor cells (stored in slots whose shape kind byte has bit 0).

proc isAccessorValue*(v: Value): bool {.inline.} =
  ## Whether `v` is an accessor descriptor cell.
  isCell(v) and kindOfCell(v) == cellAccessor

proc newAccessorValue*(rt: Runtime, getter: Value, setter: Value): Value =
  ## Create an accessor descriptor cell holding the getter/setter pair
  ## (either side may be the undefined immediate).
  assert rt != nil
  let cell = cast[ptr AccessorCell](
    allocCell(rt, cellAccessor, sizeof(AccessorCell)))
  cell.get = getter
  cell.set = setter
  cellValue(cast[pointer](cell))

proc accessorGet*(v: Value): Value {.inline.} =
  ## Getter side of an accessor cell.
  assert isAccessorValue(v)
  cast[ptr AccessorCell](asCell(v)).get

proc accessorSet*(v: Value): Value {.inline.} =
  ## Setter side of an accessor cell.
  assert isAccessorValue(v)
  cast[ptr AccessorCell](asCell(v)).set

proc growObjectSlots(cell: ptr ObjectCell, newCount: int) =
  ## Grow slot storage geometrically (capacity may exceed the
  ## logical slot count; readers bound by slotCount). Exact-fit
  ## growth made every shape transition realloc; doubling keeps
  ## amortized appends allocation-free.
  if newCount <= int(cell.capacity):
    return
  var grown = if cell.capacity == 0: max(newCount, 8)
    else: int(cell.capacity) * 2
  if grown < newCount:
    grown = newCount
  let mem = if cell.slots == nil:
    alloc0(grown * sizeof(Value))
  else:
    realloc(cast[pointer](cell.slots), grown * sizeof(Value))
  checkAlloc(mem)
  cell.slots = cast[ptr UncheckedArray[Value]](mem)
  for i in int(cell.capacity) ..< grown:
    cell.slots[i] = emptyValue()
  cell.capacity = uint32(grown)

proc objectDefineAccessor*(rt: Runtime, obj: Value, key: KeyId,
    getter: Value, setter: Value): Value =
  ## Define (or replace) the accessor descriptor for `key` on `obj`,
  ## transitioning the shape so the slot's kind byte marks it as an
  ## accessor (shape-keyed inline caches therefore miss and fall back
  ## to the invoking slow paths). A missing key is added through an
  ## accessor transition. Returns `obj`.
  assert rt != nil
  assert isCell(obj) and kindOfCell(obj) == cellObject
  let existing = objectOffsetOfKey(rt, obj, key)
  if existing < 0:
    # Sealed objects reject new properties (raw-store semantics:
    # silently ignored here; hosts implementing descriptor rules
    # check sealedness first and throw).
    let curShape = shapeOf(rt, objectShapeId(obj))
    if curShape != nil and curShape.sealed:
      return obj
  let accVal = newAccessorValue(rt, getter, setter)
  let cell = objectCell(obj)
  if existing >= 0:
    let shapeId = objectShapeId(obj)
    let kind = shapeSlotKind(rt, shapeId, existing)
    if (kind and 1'u8) == 0:
      cell.cell.shapeId = shapeWithSlotKind(rt, shapeId, existing,
        kind or 1'u8)
    objectSet(obj, existing, accVal)
    return obj
  let newShapeId = transitionShapeKind(rt, objectShapeId(obj), key, true)
  let newShape = shapeOf(rt, newShapeId)
  assert newShape != nil
  let newCount = int(newShape.count)
  let oldCount = int(cell.slotCount)
  growObjectSlots(cell, newCount)
  cell.cell.shapeId = newShapeId
  cell.slotCount = uint32(newCount)
  assert oldCount < newCount
  cell.slots[oldCount] = accVal
  obj

proc objectClearAccessor*(rt: Runtime, obj: Value, key: KeyId): bool =
  ## Convert an own accessor property back to a data property holding
  ## undefined (the hidden bit is preserved). False when the key is
  ## absent or is a data property already.
  assert rt != nil
  assert isCell(obj) and kindOfCell(obj) == cellObject
  let existing = objectOffsetOfKey(rt, obj, key)
  if existing < 0:
    return false
  let shapeId = objectShapeId(obj)
  let kind = shapeSlotKind(rt, shapeId, existing)
  if (kind and 1'u8) == 0:
    return false
  objectCell(obj).cell.shapeId =
    shapeWithSlotKind(rt, shapeId, existing, kind and not 1'u8)
  objectSet(obj, existing, undefinedValue())
  true

proc objectOwnAccessor*(rt: Runtime, obj: Value, key: KeyId):
    tuple[get: Value, set: Value, found: bool, isAccessor: bool] =
  ## Own-property accessor descriptor for `key`: `found` reports key
  ## presence, `isAccessor` whether the own slot is an accessor
  ## (get/set valid then; a corrupted non-cell slot reads undefined).
  assert rt != nil
  assert isCell(obj) and kindOfCell(obj) == cellObject
  let offset = objectOffsetOfKey(rt, obj, key)
  if offset < 0:
    return (emptyValue(), emptyValue(), false, false)
  if not shapeSlotIsAccessor(rt, objectShapeId(obj), offset):
    return (emptyValue(), emptyValue(), true, false)
  let v = objectGet(obj, offset)
  if isAccessorValue(v):
    (accessorGet(v), accessorSet(v), true, true)
  else:
    (undefinedValue(), undefinedValue(), true, true)

proc objectLookupAccessor*(rt: Runtime, obj: Value, key: KeyId):
    tuple[get: Value, set: Value, found: bool, isAccessor: bool] =
  ## Prototype-walking accessor lookup: the first found property
  ## decides (an own data property shadows a prototype accessor).
  ## Non-object starts report not-found.
  assert rt != nil
  if not isCell(obj) or kindOfCell(obj) != cellObject:
    return (emptyValue(), emptyValue(), false, false)
  var current = obj
  for step in 0 ..< 10000:
    if not isCell(current) or kindOfCell(current) != cellObject:
      break
    let own = objectOwnAccessor(rt, current, key)
    if own.found:
      return own
    current = shapePrototype(rt, objectShapeId(current))
  (emptyValue(), emptyValue(), false, false)

proc objectSetSlotHidden*(rt: Runtime, obj: Value, key: KeyId,
    hidden: bool): bool =
  ## Set or clear the hidden-from-host-enumeration bit (bit 1) of an
  ## own property's slot kind via a sibling-shape transition. False
  ## when the key is absent.
  assert rt != nil
  assert isCell(obj) and kindOfCell(obj) == cellObject
  let existing = objectOffsetOfKey(rt, obj, key)
  if existing < 0:
    return false
  let shapeId = objectShapeId(obj)
  let kind = shapeSlotKind(rt, shapeId, existing)
  let want = if hidden: kind or 2'u8 else: kind and not 2'u8
  if want != kind:
    objectCell(obj).cell.shapeId =
      shapeWithSlotKind(rt, shapeId, existing, want)
  true

proc objectLookupSlotKind*(rt: Runtime, obj: Value, key: KeyId):
    tuple[found: bool, kind: uint8] =
  ## Prototype-walking slot-kind lookup: the kind byte of the first
  ## found property decides (own shadows prototype). Non-object
  ## starts report not-found.
  assert rt != nil
  if not isCell(obj) or kindOfCell(obj) != cellObject:
    return (false, 0'u8)
  var current = obj
  for step in 0 ..< 10000:
    if not isCell(current) or kindOfCell(current) != cellObject:
      break
    let offset = objectOffsetOfKey(rt, current, key)
    if offset >= 0:
      return (true, shapeSlotKind(rt, objectShapeId(current), offset))
    current = shapePrototype(rt, objectShapeId(current))
  (false, 0'u8)

proc objectSetSlotKind*(rt: Runtime, obj: Value, key: KeyId,
    kind: uint8): bool =
  ## Replace the kind byte of an own property via a sibling-shape
  ## transition. False when the key is absent.
  assert rt != nil
  assert isCell(obj) and kindOfCell(obj) == cellObject
  let existing = objectOffsetOfKey(rt, obj, key)
  if existing < 0:
    return false
  let shapeId = objectShapeId(obj)
  if shapeSlotKind(rt, shapeId, existing) != kind:
    objectCell(obj).cell.shapeId =
      shapeWithSlotKind(rt, shapeId, existing, kind)
  true

proc objectIsSealed*(rt: Runtime, obj: Value): bool =
  ## Whether `obj`'s shape is sealed (no new properties).
  if not isCell(obj) or kindOfCell(obj) != cellObject:
    return false
  let shape = shapeOf(rt, objectShapeId(obj))
  shape != nil and shape.sealed

proc objectSetSealed*(rt: Runtime, obj: Value, sealed: bool): bool =
  ## Set or clear the sealed flag on `obj`'s shape via a sibling
  ## transition. False for non-objects.
  assert rt != nil
  if not isCell(obj) or kindOfCell(obj) != cellObject:
    return false
  let shapeId = objectShapeId(obj)
  objectCell(obj).cell.shapeId = shapeWithSealed(rt, shapeId, sealed)
  true

proc objectIsFrozen*(rt: Runtime, obj: Value): bool =
  ## Whether every own slot is non-configurable and every data slot
  ## is non-writable, on a sealed shape (guest freeze state).
  if not objectIsSealed(rt, obj):
    return false
  let shapeId = objectShapeId(obj)
  for i in 0 ..< objectSlotCount(obj):
    let kind = shapeSlotKind(rt, shapeId, i)
    if (kind and 8'u8) == 0 or
        ((kind and 1'u8) == 0 and (kind and 4'u8) == 0):
      return false
  true

proc objectAddProperty*(rt: Runtime, obj: Value, key: KeyId, value: Value): Value =
  ## Add or replace an own property, transitioning the object's shape and
  ## growing its separate slot storage when needed. The object cell address
  ## is stable, so existing references observe the transition.
  ## Replacing an accessor slot converts it back to a data slot (raw
  ## store semantics; invoking setters is the caller's layer, see the
  ## VM/JIT property paths).
  assert rt != nil
  assert isCell(obj) and kindOfCell(obj) == cellObject
  let existing = objectOffsetOfKey(rt, obj, key)
  if existing >= 0:
    let shapeId = objectShapeId(obj)
    let kind = shapeSlotKind(rt, shapeId, existing)
    if (kind and 1'u8) != 0:
      objectCell(obj).cell.shapeId =
        shapeWithSlotKind(rt, shapeId, existing, kind and not 1'u8)
    objectSet(obj, existing, value)
    return obj

  let oldShapeId = objectShapeId(obj)
  let curShape = shapeOf(rt, oldShapeId)
  if curShape != nil and curShape.sealed:
    # Sealed objects reject new properties (raw-store semantics:
    # silently ignored; assignment paths in the VM check first).
    return obj
  let newShapeId = transitionShape(rt, oldShapeId, key)
  let newShape = shapeOf(rt, newShapeId)
  assert newShape != nil
  let newCount = int(newShape.count)
  let cell = objectCell(obj)
  let oldCount = int(cell.slotCount)

  growObjectSlots(cell, newCount)

  cell.cell.shapeId = newShapeId
  cell.slotCount = uint32(newCount)
  assert oldCount < newCount
  cell.slots[oldCount] = value
  obj

proc objectTransitionAppend*(rt: Runtime, obj: Value,
    childShapeId: uint32, value: Value): bool =
  ## Append `value` by transitioning `obj` to a known child
  ## shape (the single-key transition the caller verified:
  ## child count == current count + 1). Used by the JIT
  ## set-property fast paths to skip the transition lookup;
  ## false when the precondition does not hold.
  if rt == nil or not isCell(obj) or kindOfCell(obj) != cellObject:
    return false
  let child = shapeOf(rt, childShapeId)
  if child == nil or child.sealed:
    return false
  let cell = objectCell(obj)
  let oldCount = int(cell.slotCount)
  if int(child.count) != oldCount + 1:
    return false
  growObjectSlots(cell, oldCount + 1)
  cell.cell.shapeId = childShapeId
  cell.slotCount = uint32(oldCount + 1)
  cell.slots[oldCount] = value
  true

proc objectSetByKey*(rt: Runtime, obj: Value, key: KeyId, value: Value): Value =
  ## Set an own property by key, adding it through a shape transition when
  ## absent. Prototype setters and exotic receiver versions belong in the
  ## language adapter layer.
  objectAddProperty(rt, obj, key, value)

proc setObjectPrototype*(rt: Runtime, obj: Value, proto: Value) =
  ## Replace `obj`'s shape prototype, preserving its own slots. The new
  ## shape carries the same keys with `proto` as its prototype, so
  ## property lookup and `instanceof`-style prototype walks observe it.
  assert rt != nil
  assert isCell(obj) and kindOfCell(obj) == cellObject
  let cell = objectCell(obj)
  cell.cell.shapeId = shapeWithPrototype(rt, objectShapeId(obj), proto)

proc newFunctionValue*(rt: Runtime, code: pointer, codeId: uint32,
    env: Value = emptyValue()): Value =
  ## Create a function cell referencing opaque code-module state. The code
  ## pointer is owned by the embedding code module, normally a CodeBlock.
  assert rt != nil
  let cell = cast[ptr FunctionCell](
    allocCell(rt, cellFunction, sizeof(FunctionCell), 0))
  cell.code = code
  cell.codeId = codeId
  cell.reserved = 0
  cell.env = env
  cellValue(cast[pointer](cell))

proc newHostFunctionValue*(rt: Runtime, hostCtx: pointer,
    hostFn: pointer): Value =
  ## Create a host-function cell: calling it from JS invokes the
  ## C-callable host proc directly (no code block). `hostFn` must
  ## stay valid for the cell's lifetime (addons are never unloaded).
  assert rt != nil
  assert hostFn != nil
  let cell = cast[ptr FunctionCell](
    allocCell(rt, cellFunction, sizeof(FunctionCell), 0))
  cell.code = nil
  cell.codeId = 0
  cell.reserved = 0
  cell.env = emptyValue()
  cell.hostFn = hostFn
  cell.hostCtx = hostCtx
  cellValue(cast[pointer](cell))

## Function cell header behind a function value (unchecked cast).
proc functionCell*(v: Value): ptr FunctionCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellFunction
  cast[ptr FunctionCell](asCell(v))

## Code-block pointer of a function cell (nil for host cells).
proc functionCode*(v: Value): pointer {.inline.} =
  functionCell(v).code

## Code id of a function cell (registry fallback).
proc functionCodeId*(v: Value): uint32 {.inline.} =
  functionCell(v).codeId

## Captured environment value of a function cell.
proc functionEnv*(v: Value): Value {.inline.} =
  functionCell(v).env

## Replace a function cell's captured environment.
proc setFunctionEnv*(v: Value, env: Value) {.inline.} =
  functionCell(v).env = env
