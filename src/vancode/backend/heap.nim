# Owned dynamic heap, cells, roots, frames, and mark-sweep GC.
#
# Everything in this module is allocated from memory owned by one Runtime.
# There are no process-global roots and no Nim managed fields in visible
# data. The public types are raw pointers and fixed-layout objects so the
# same core can be compiled standalone with --mm:none.

import ../abi/value
import ../abi/types

const
  pageSize* = 65536
  pageHeaderSize* = 32
  minBlockSize* = 32
  maxSmallSize* = 4096
  sizeClassCount* = 8
  initialGcThreshold* = 1024 * 1024
  stringAsciiFlag* = 1'u8
  stringRopeFlag* = 2'u8
    ## String cell is a concatenation node (payload holds two child Values)
    ## until flattened.
  stringFlatFlag* = 4'u8
    ## Rope cell that has been flattened; payload[0] is the flat string.
  stringHashFlag* = 8'u8
    ## `hash` holds a computed FNV-1a hash of the code units.
  stringLatin1Encoding* = 1'u8
  stringUtf16Encoding* = 2'u8
  ropeCellSize* = 64
  ropeCellClass* = 1
  flatConcatMaxBytes* = 24

type
  PageHeader = object
    next*: ptr PageHeader
    blockSize*: uint32
    capacity*: int32
    used*: int32
    sizeClass*: uint8
    reserved*: array[3, uint8]

  StringCell* = object
    cell*: CellHeader
    length*: uint32
    hash*: uint32
    flags*: uint8
    encoding*: uint8
    reserved*: uint16

  BuilderCell* = object
    ## Mutable string accumulator used only by the optimizing tier. The
    ## backing buffer is native memory owned by this cell and released when
    ## the cell is swept or the runtime is destroyed.
    cell*: CellHeader
    length*: uint32
    capacity*: uint32
    data*: pointer
    encoding*: uint8
    flags*: uint8
    reserved*: uint16

  ArrayCell* = object
    cell*: CellHeader
    elems*: ptr UncheckedArray[Value]
    length*: uint32
    capacity*: uint32

  ArrayBufferCell* = object
    ## Inline byte storage (like StringCell): the bytes follow the
    ## header in the same allocation.
    cell*: CellHeader
    length*: uint32
    reserved*: uint32

  TypedArrayCell* = object
    ## View over an ArrayBufferCell: `length` elements starting at
    ## `byteOffset` in the buffer. `flags` bit 0 marks clamped
    ## (Uint8ClampedArray) assignment semantics.
    cell*: CellHeader
    buffer*: Value
    byteOffset*: uint32
    length*: uint32
    flags*: uint8
    reserved*: array[3, uint8]

  DataViewCell* = object
    cell*: CellHeader
    buffer*: Value
    byteOffset*: uint32
    byteLength*: uint32

  RegExpCell* = object
    ## `flags` bits: 1 global, 2 ignoreCase, 4 multiline, 8 dotAll,
    ## 16 sticky, 32 unicode, 64 hasIndices.
    cell*: CellHeader
    pattern*: Value
    lastIndex*: int64
    flags*: uint8
    reserved*: array[7, uint8]

  ObjectCell* = object
    cell*: CellHeader
    slots*: ptr UncheckedArray[Value]
    slotCount*: uint32
    capacity*: uint32

  KeyEntry = object
    bytes*: ptr UncheckedArray[char]
    length*: uint32
    hash*: uint32

  Shape* = object
    ## Dense property shape. Slot offsets are the index of each key in
    ## `keyIds`. Dictionary mode is reserved for a later large-shape path.
    keyIds*: ptr UncheckedArray[KeyId]
    count*: uint32
    capacity*: uint32
    parent*: uint32
    transitionKey*: KeyId
    prototype*: Value
    version*: uint32
    dictionary*: bool
    reserved*: array[3, uint8]

  FrameObj* = object
    next*: ptr FrameObj
    slots*: ptr UncheckedArray[Value]
    count*: int

  Frame* = ptr FrameObj

  RootRangeObj = object
    next*: ptr RootRangeObj
    values*: ptr UncheckedArray[Value]
    count*: int

  RootRange* = ptr RootRangeObj

  RuntimeModuleObj* = object
    ## One module's isolated runtime namespace. Globals and the optional
    ## namespace value are traced by the runtime collector.
    id*: uint32
    globalCount*: int32
    initState*: uint8
    reserved*: array[3, uint8]
    globals*: ptr UncheckedArray[Value]
    namespace*: Value

  RuntimeModule* = ptr RuntimeModuleObj

  FunctionCell* = object
    cell*: CellHeader
    code*: pointer
    codeId*: uint32
    reserved*: uint32
    env*: Value
    hostFn*: pointer
      ## Non-nil for host-function cells (no code block): a C-callable
      ## `HostFunctionProc` (see vm.nim) invoked by `opCall`.
    hostCtx*: pointer

  GcStats* = object
    markedCells*: int
    sweptCells*: int
    liveBytes*: int
    heapBytes*: int
    collections*: int

  HeapStats* = object
    heapBytes*: int
    liveBytes*: int
    collections*: int
    sweptCells*: int
    rootCount*: int
    frameCount*: int
    rootRangeCount*: int
    codeBlockCount*: int
    keyCount*: int
    shapeCount*: int

  RuntimeObj* = object
    pages*: ptr PageHeader
    currentPages*: array[sizeClassCount, ptr PageHeader]
    freeLists*: array[sizeClassCount, ptr CellHeader]
    allocated*: ptr CellHeader
    heapBytes*: int
    liveBytes*: int
    nextGcBytes*: int
    collections*: int
    sweptCells*: int
    rootStack*: ptr UncheckedArray[Value]
    rootLen*: int
    rootCap*: int
    worklist*: ptr UncheckedArray[ptr CellHeader]
    worklistLen*: int
    worklistCap*: int
    frames*: Frame
    globals*: ptr UncheckedArray[Value]
      ## Legacy alias to module 0's globals for single-module callers.
    modules*: ptr UncheckedArray[RuntimeModule]
    moduleLen*: int32
    moduleCap*: int32
    charStrings*: array[256, Value]
    rootRanges*: RootRange
    rootRangeCount*: int
    codeBlocks*: ptr UncheckedArray[pointer]
    codeLen*: int
    codeCap*: int
    keys*: ptr UncheckedArray[KeyEntry]
    keyLen*: int
    keyCap*: int
    keyTable*: ptr UncheckedArray[int32]
    keyTableCap*: int
    keyTableUsed*: int
    shapes*: ptr UncheckedArray[ptr Shape]
    shapeLen*: int
    shapeCap*: int
    emptyShapeId*: uint32

    # Internal accounting kept explicit because this module intentionally
    # contains no managed containers.
    frameCount*: int

  Runtime* = ptr RuntimeObj

static:
  assert sizeof(PageHeader) <= pageHeaderSize
  assert minBlockSize == 32
  assert (32 shl (sizeClassCount - 1)) == maxSmallSize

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

proc carveBlock(rt: Runtime, idx: int): ptr CellHeader =
  var page = rt.currentPages[idx]
  if page == nil or page.used >= page.capacity:
    page = newPage(rt, idx)
    rt.currentPages[idx] = page
  let offset = pageHeaderSize + int(page.used) * int(page.blockSize)
  result = cast[ptr CellHeader](bytePtr(cast[pointer](page), offset))
  inc page.used

proc allocRawBlock(rt: Runtime, size: int): ptr CellHeader =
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
  rt.heapBytes += rounded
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
    cur = next

  rt.liveBytes = result.liveBytes
  rt.sweptCells += result.sweptCells
  inc rt.collections
  result.heapBytes = rt.heapBytes
  result.collections = rt.collections
  rt.nextGcBytes = max(initialGcThreshold, rt.heapBytes * 2)
  result

proc allocCell*(rt: Runtime, kind: CellKind, size: int,
    shapeId: uint32 = 0): ptr CellHeader =
  assert rt != nil
  assert size >= sizeof(CellHeader)
  if rt.heapBytes + roundedAllocSize(size) > rt.nextGcBytes:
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
  assert rt != nil
  static:
    assert sizeof(StringCell) + 2 * sizeof(Value) <= ropeCellSize
  if rt.heapBytes + ropeCellSize > rt.nextGcBytes:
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

proc codeBlockAt*(rt: Runtime, idx: int): pointer {.inline.} =
  assert rt != nil
  assert idx >= 0 and idx < rt.codeLen
  rt.codeBlocks[idx]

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
    var idx = int(rt.keys[i].hash) and mask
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
  var idx = int(hash) and mask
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
  var idx = int(hash) and mask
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

proc keyEntryOf(rt: Runtime, key: KeyId): ptr KeyEntry {.inline.} =
  assert rt != nil
  assert key != KeyId(0)
  assert int(uint32(key)) >= 1 and int(uint32(key)) <= rt.keyLen
  addr rt.keys[int(uint32(key)) - 1]

proc keyLength*(rt: Runtime, key: KeyId): int {.inline.} =
  int(keyEntryOf(rt, key).length)

proc keyHash*(rt: Runtime, key: KeyId): uint32 {.inline.} =
  keyEntryOf(rt, key).hash

proc keyByteAt*(rt: Runtime, key: KeyId, idx: int): char {.inline.} =
  let entry = keyEntryOf(rt, key)
  assert idx >= 0 and idx < int(entry.length)
  entry.bytes[idx]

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

proc shapeFind*(shape: ptr Shape, key: KeyId): int =
  ## Return the dense slot offset for `key`, or -1 when absent.
  if shape == nil:
    return -1
  for i in 0 ..< int(shape.count):
    if shape.keyIds[i] == key:
      return i
  -1

proc allocShape(rt: Runtime, parent: uint32, key: KeyId, prototype: Value): uint32 =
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
  growShapes(rt)
  result = uint32(rt.shapeLen)
  rt.shapes[int(result)] = shape
  inc rt.shapeLen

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
        dealloc(cast[pointer](shape))
    dealloc(cast[pointer](rt.shapes))

proc emptyShape*(rt: Runtime): uint32 {.inline.} =
  assert rt != nil
  rt.emptyShapeId

proc transitionShape*(rt: Runtime, parent: uint32, key: KeyId): uint32 =
  ## Return the cached dense shape for adding `key` to `parent`, creating
  ## it when absent. Adding an existing key returns the parent unchanged.
  assert rt != nil
  assert key != KeyId(0)
  let parentShape = shapeOf(rt, parent)
  assert parentShape != nil
  if shapeFind(parentShape, key) >= 0:
    return parent
  for id in 1 ..< rt.shapeLen:
    let shape = rt.shapes[id]
    if shape != nil and shape.parent == parent and
        shape.transitionKey == key and shape.prototype == parentShape.prototype:
      return uint32(id)
  allocShape(rt, parent, key, parentShape.prototype)

proc shapeWithPrototype*(rt: Runtime, parent: uint32, prototype: Value): uint32 =
  ## Return the cached shape with `parent` keys and the given prototype.
  assert rt != nil
  let parentShape = shapeOf(rt, parent)
  assert parentShape != nil
  for id in 1 ..< rt.shapeLen:
    let shape = rt.shapes[id]
    if shape != nil and shape.parent == parent and
        shape.transitionKey == KeyId(0) and shape.prototype == prototype and
        shape.count == parentShape.count:
      return uint32(id)
  allocShape(rt, parent, KeyId(0), prototype)

proc shapeSlotCount*(shape: ptr Shape): int {.inline.} =
  if shape == nil: 0 else: int(shape.count)

proc shapeKeyAt*(shape: ptr Shape, offset: int): KeyId {.inline.} =
  assert shape != nil
  assert offset >= 0 and offset < int(shape.count)
  shape.keyIds[offset]

proc shapePrototype*(rt: Runtime, shapeId: uint32): Value {.inline.} =
  let shape = shapeOf(rt, shapeId)
  assert shape != nil
  shape.prototype

proc shapeParent*(shape: ptr Shape): uint32 {.inline.} =
  if shape == nil: 0 else: shape.parent

proc shapeTransitionKey*(shape: ptr Shape): KeyId {.inline.} =
  if shape == nil: KeyId(0) else: shape.transitionKey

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

proc findRuntimeModule*(rt: Runtime, id: uint32): RuntimeModule {.inline.} =
  if rt == nil or int(id) >= int(rt.moduleLen) or rt.modules == nil:
    return nil
  rt.modules[int(id)]

proc moduleGlobal*(module: RuntimeModule, idx: int): Value {.inline.} =
  assert module != nil
  assert idx >= 0 and idx < int(module.globalCount)
  module.globals[idx]

proc setModuleGlobal*(module: RuntimeModule, idx: int, v: Value) {.inline.} =
  assert module != nil
  assert idx >= 0 and idx < int(module.globalCount)
  module.globals[idx] = v

proc moduleNamespace*(module: RuntimeModule): Value {.inline.} =
  if module == nil: emptyValue() else: module.namespace

proc setModuleNamespace*(module: RuntimeModule, v: Value) {.inline.} =
  if module != nil:
    module.namespace = v

proc moduleInitState*(module: RuntimeModule): uint8 {.inline.} =
  if module == nil: 0'u8 else: module.initState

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

proc heapStats*(rt: Runtime): HeapStats =
  assert rt != nil
  result.heapBytes = rt.heapBytes
  result.liveBytes = rt.liveBytes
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

proc popRoot*(rt: Runtime): Value =
  assert rt != nil
  assert rt.rootLen > 0
  dec rt.rootLen
  result = rt.rootStack[rt.rootLen]
  rt.rootStack[rt.rootLen] = emptyValue()

proc rootAt*(rt: Runtime, idx: int): Value {.inline.} =
  assert rt != nil
  assert idx >= 0 and idx < rt.rootLen
  rt.rootStack[idx]

proc setRoot*(rt: Runtime, idx: int, v: Value) {.inline.} =
  assert rt != nil
  assert idx >= 0 and idx < rt.rootLen
  rt.rootStack[idx] = v

proc globalSlot*(rt: Runtime, idx: int): Value {.inline.} =
  assert rt != nil
  let module = findRuntimeModule(rt, 0'u32)
  assert module != nil
  assert idx >= 0 and idx < int(module.globalCount)
  module.globals[idx]

proc setGlobalSlot*(rt: Runtime, idx: int, v: Value) {.inline.} =
  assert rt != nil
  let module = findRuntimeModule(rt, 0'u32)
  assert module != nil
  assert idx >= 0 and idx < int(module.globalCount)
  module.globals[idx] = v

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

proc frameSlot*(frame: Frame, idx: int): Value {.inline.} =
  assert frame != nil
  assert idx >= 0 and idx < frame.count
  frame.slots[idx]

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

proc stringCell*(v: Value): ptr StringCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellString
  cast[ptr StringCell](asCell(v))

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

proc stringIsAscii*(v: Value): bool {.inline.} =
  (stringCell(v).flags and stringAsciiFlag) != 0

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

proc stringData*(v: Value): ptr UncheckedArray[char] {.inline.} =
  let cell = resolveFlatStringCell(stringCell(v))
  assert (cell.flags and stringRopeFlag) == 0
  stringDataPtr(cell)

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

proc arrayCell*(v: Value): ptr ArrayCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellArray
  cast[ptr ArrayCell](asCell(v))

proc arrayLength*(v: Value): int {.inline.} =
  int(arrayCell(v).length)

proc arrayCapacity*(v: Value): int {.inline.} =
  int(arrayCell(v).capacity)

proc arrayGet*(v: Value, idx: int): Value {.inline.} =
  let cell = arrayCell(v)
  assert idx >= 0 and idx < int(cell.length)
  arrayElements(cell)[idx]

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

proc arrayBufferCell*(v: Value): ptr ArrayBufferCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellArrayBuffer
  cast[ptr ArrayBufferCell](asCell(v))

proc arrayBufferLength*(v: Value): int {.inline.} =
  int(arrayBufferCell(v).length)

proc arrayBufferData*(v: Value): ptr UncheckedArray[byte] {.inline.} =
  arrayBufferDataPtr(arrayBufferCell(v))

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

proc bytesLength*(v: Value): int {.inline.} =
  int(typedArrayCell(v).length)

proc bytesBuffer*(v: Value): Value {.inline.} =
  typedArrayCell(v).buffer

proc bytesByteOffset*(v: Value): int {.inline.} =
  int(typedArrayCell(v).byteOffset)

proc bytesClamped*(v: Value): bool {.inline.} =
  (typedArrayCell(v).flags and 1'u8) != 0

proc bytesDataPtr*(v: Value): ptr UncheckedArray[byte] {.inline.} =
  ## First element of the view (buffer data + byte offset).
  let view = typedArrayCell(v)
  cast[ptr UncheckedArray[byte]](bytePtr(
    cast[pointer](arrayBufferData(view.buffer)), int(view.byteOffset)))

proc bytesGet*(v: Value, idx: int): int {.inline.} =
  assert idx >= 0 and idx < bytesLength(v)
  int(bytesDataPtr(v)[idx])

proc bytesSet*(v: Value, idx: int, byteVal: uint8) {.inline.} =
  assert idx >= 0 and idx < bytesLength(v)
  bytesDataPtr(v)[idx] = byteVal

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

proc dataviewBuffer*(v: Value): Value {.inline.} =
  dataViewCell(v).buffer

proc dataviewByteOffset*(v: Value): int {.inline.} =
  int(dataViewCell(v).byteOffset)

proc dataviewByteLength*(v: Value): int {.inline.} =
  int(dataViewCell(v).byteLength)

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

proc regexPattern*(v: Value): Value {.inline.} =
  regExpCell(v).pattern

proc regexFlags*(v: Value): uint8 {.inline.} =
  regExpCell(v).flags

proc regexLastIndex*(v: Value): int64 {.inline.} =
  regExpCell(v).lastIndex

proc setRegexLastIndex*(v: Value, n: int64) {.inline.} =
  regExpCell(v).lastIndex = n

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
  cell.capacity = uint32(slotCount)
  if slotCount > 0:
    let slotsMem = alloc0(slotCount * sizeof(Value))
    checkAlloc(slotsMem)
    cell.slots = cast[ptr UncheckedArray[Value]](slotsMem)
    for i in 0 ..< slotCount:
      cell.slots[i] = emptyValue()
  else:
    cell.slots = nil
  cellValue(cast[pointer](cell))

proc objectCell*(v: Value): ptr ObjectCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellObject
  cast[ptr ObjectCell](asCell(v))

proc objectShapeId*(v: Value): uint32 {.inline.} =
  cellHeader(v).shapeId

proc objectSlotCount*(v: Value): int {.inline.} =
  int(objectCell(v).slotCount)

proc objectGet*(v: Value, idx: int): Value {.inline.} =
  let cell = objectCell(v)
  assert idx >= 0 and idx < int(cell.slotCount)
  objectSlots(cell)[idx]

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

proc objectAddProperty*(rt: Runtime, obj: Value, key: KeyId, value: Value): Value =
  ## Add or replace an own property, transitioning the object's shape and
  ## growing its separate slot storage when needed. The object cell address
  ## is stable, so existing references observe the transition.
  assert rt != nil
  assert isCell(obj) and kindOfCell(obj) == cellObject
  let existing = objectOffsetOfKey(rt, obj, key)
  if existing >= 0:
    objectSet(obj, existing, value)
    return obj

  let oldShapeId = objectShapeId(obj)
  let newShapeId = transitionShape(rt, oldShapeId, key)
  let newShape = shapeOf(rt, newShapeId)
  assert newShape != nil
  let newCount = int(newShape.count)
  let cell = objectCell(obj)
  let oldCount = int(cell.slotCount)

  if newCount > int(cell.capacity):
    let mem = if cell.slots == nil:
      alloc0(newCount * sizeof(Value))
    else:
      realloc(cast[pointer](cell.slots), newCount * sizeof(Value))
    checkAlloc(mem)
    cell.slots = cast[ptr UncheckedArray[Value]](mem)
    for i in int(cell.capacity) ..< newCount:
      cell.slots[i] = emptyValue()
    cell.capacity = uint32(newCount)

  cell.cell.shapeId = newShapeId
  cell.slotCount = uint32(newCount)
  assert oldCount < newCount
  cell.slots[oldCount] = value
  obj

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

proc functionCell*(v: Value): ptr FunctionCell {.inline.} =
  assert isCell(v) and kindOfCell(v) == cellFunction
  cast[ptr FunctionCell](asCell(v))

proc functionCode*(v: Value): pointer {.inline.} =
  functionCell(v).code

proc functionCodeId*(v: Value): uint32 {.inline.} =
  functionCell(v).codeId

proc functionEnv*(v: Value): Value {.inline.} =
  functionCell(v).env

proc setFunctionEnv*(v: Value, env: Value) {.inline.} =
  functionCell(v).env = env
