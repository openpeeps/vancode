# Raw growable array for --mm:none compiler passes.
#
# Elements must be plain value types with no Nim-managed fields.

type
  RawVec*[T] = object
    data*: ptr UncheckedArray[T]
    len*: int
    cap*: int

proc initRawVec*[T](): RawVec[T] =
  result = RawVec[T](data: nil, len: 0, cap: 0)

proc ensureCap*[T](v: var RawVec[T], need: int) =
  if need <= v.cap:
    return
  var newCap = if v.cap == 0: 8 else: v.cap
  while newCap < need:
    newCap *= 2
  let mem = if v.data == nil:
    alloc0(newCap * sizeof(T))
  else:
    realloc(cast[pointer](v.data), newCap * sizeof(T))
  if mem == nil:
    quit(1)
  if v.cap == 0:
    zeroMem(mem, newCap * sizeof(T))
  else:
    zeroMem(cast[pointer](cast[int](mem) + v.cap * sizeof(T)),
      (newCap - v.cap) * sizeof(T))
  v.data = cast[ptr UncheckedArray[T]](mem)
  v.cap = newCap

proc add*[T](v: var RawVec[T], x: T) {.inline.} =
  ensureCap(v, v.len + 1)
  v.data[v.len] = x
  inc v.len

proc `[]`*[T](v: RawVec[T], i: int): T {.inline.} =
  v.data[i]

proc `[]=`*[T](v: var RawVec[T], i: int, x: T) {.inline.} =
  v.data[i] = x

proc freeRawVec*[T](v: var RawVec[T]) =
  if v.data != nil:
    dealloc(cast[pointer](v.data))
    v.data = nil
  v.len = 0
  v.cap = 0

proc containsInt*(v: RawVec[int32], x: int32): bool =
  for i in 0 ..< v.len:
    if v.data[i] == x:
      return true
  false
