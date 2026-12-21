# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) iLiquid, 2019-2020
#     https://github.com/liquidev/
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

import std/[strutils, unicode, math]
import pkg/openparser/json

## This module defines the Value type, which represents a value in the
## interpreter. This represents all the possible values that can be
## manipulated by the interpreter, including primitive types like bools and
## ints, as well as complex types like objects and arrays.
## 
## It also includes utilities for initializing and converting values, as well as a
## foreign proc system for handling native code in the standard library and
## user-defined foreign procs in general.

const
  ValueSize* = max([
    sizeof(bool),
    sizeof(float),
    sizeof(string)
  ])

const
  tyNil* = 0
  tyBool* = 1
  tyInt* = 2
  tyFloat* = 3
  tyString* = 4
  tyFirstObject* = 10
  tyJsonStorage* = 11
  tyArrayObject* = 12
  tyObjectStorage* = 13
    ## A native object built from a field list, the runtime tag shared by
    ## object literals and any foreign proc returning a declared object type.
    ## `opcConstrObj` used to hardcode the literal `15` here, which is
    ## `tyPointer`, so every object literal was mistagged as a foreign pointer.
  tyPointer* = 15
  tyAny* = 16
  tyCoroutine* = 17
  tyProc* = 18

type
  TypeId* = range[0..32766]  # max amount of case object branches

  ForeignData* {.acyclic.} = object
    data*: pointer
    tag*: string
    destructor*: proc (data: pointer) {.nimcall.}

proc `=destroy`*(fd: var ForeignData) =
  ## Lifespan hook for foreign payloads. NOTE: this must stay textually
  ## before the `Object`/`Value` definitions below: the generated
  ## `=destroy` for the containing `Object` case branch binds field
  ## destruction at the type definition, so a hook declared later is
  ## silently ignored and every payload leaks once per constructed value.
  ## A custom hook replaces field-wise destruction entirely, so it must
  ## release every field itself: the payload via its destructor and the
  ## tag string by clearing it (otherwise the tag leaks instead).
  if fd.destructor != nil and fd.data != nil:
    fd.destructor(fd.data)
    fd.data = nil
  fd.tag = ""

type
  RopeKind = enum
    rkLeaf, rkConcat

  RopeStr* {.acyclic.} = ref object
    ## Rope payload of a string Value: a leaf holds flat bytes, a
    ## concat node references two older ropes. Contents are immutable
    ## (`cache` only materializes the same bytes), so ropes can be
    ## shared freely between Values. `byteLen` answers byte-length
    ## queries without materializing, and `depth` caps tree height;
    ## concat flattens into a leaf past `ropeMaxDepth`.
    case kind*: RopeKind
    of rkLeaf:
      flat: string
    of rkConcat:
      left, right: RopeStr
    byteLen*: int
    depth*: int
    cache*: string
    cacheReady*: bool
    ascii*: bool
      ## Every byte < 128 (computed at leaf creation, conjoined at
      ## concat). The JIT inline string-read stage keys off this:
      ## byte indexing equals rune indexing only for ASCII ropes.

  ProcRef* = object
    procId*: int
    procScript*: string

  Object* {.acyclic.} = ref object
    ## Represents an object value, which can be either a native
    ## object with fields or a foreign object with a data pointer and library path
    case isForeign*: bool
    of true:
      foreign*: ForeignData
    of false:
      keys*: seq[string]
        ## the field names of this object
        ## stored in the same order as `fields`
      fields*: seq[ValueStorage]
        ## the fields of this object, stored
        ## in the same order as `keys`
      arrKind*: uint8
        ## Array indexing kind (JSC `IndexingType`-lite) for `tyArrayObject`
        ## only; ignored for plain objects. Monotonic lattice:
        ## `Empty -> IntOnly -> Numeric -> Generic`, widened on every store
        ## (`arrNoteStore`) and reset to `Generic` by exotic bulk writes.
        ## The JIT trusts `IntOnly`/`Numeric` to skip per-element tag checks,
        ## so every array store path must maintain it (see `arrNoteStore`;
        ## unmaintained paths stay `Generic` and are merely slower, never
        ## wrong). `0` (default) is `Generic`, so hand-built objects without
        ## an explicit kind are safe by construction.

  Value* {.acyclic.} = ref object
    case typeId*: TypeId  ## the type ID, used for dynamic dispatch
    of tyBool:
      boolVal*: bool
    of tyInt:
      intVal*: int64
    of tyFloat:
      floatVal*: float64
    of tyString:
      stringVal*: RopeStr
      strRunes*: int
        ## Cached rune count (JS `.length` uses rune semantics here, not
        ## UTF-16 units — pre-existing gap, unchanged). Valid only when
        ## `strHasMeta` is set.
      strAscii*: bool
        ## Cached ASCII-only flag (valid only when `strHasMeta` is set).
        ## ASCII strings index by byte, so `charCodeAt`/`s[i]` skip the
        ## rune walk entirely.
      strHasMeta*: bool
        ## Whether the two fields above are populated. String ropes
        ## are immutable (concat builds a new node; materialization
        ## only caches the same bytes), so a lazily filled cache
        ## never goes stale; constructors leave it false (= unknown)
        ## by default.
    of tyJsonStorage:
      jsonVal*: JsonNode
    of tyProc:
      procVal*: ref ProcRef
    else:
      objectVal*: Object

  ValueStorage* = object
    case typeId*: TypeId
    of tyInt: intVal*: int64
    of tyBool: boolVal*: bool
    of tyFloat: floatVal*: float64
    of tyNil: discard
    else:
      refVal*: Value

  # ValuePtr* = Value
  #  ## A pointer to a value.

  Stack* = seq[Value]
    ## A runtime stack of values, used in the VM.

  StackView* = ptr UncheckedArray[Value]
    ## An unsafe view into a Stack.

  ForeignProc* = proc (args: StackView, argc: int): Value
    ## A foreign proc implementation, used for native code in
    ## the standard library and user-defined foreign procs in general

const ropeMaxDepth = 256
  ## Concat depth past which `ropeConcatNodes` flattens into a leaf.
  ## Repeated appends then cost one O(n) copy per 256 appends instead
  ## of O(n) per append, and flatten recursion stays shallow.

proc ropeLeaf(s: string): RopeStr =
  var asc = true
  for ch in s:
    if ch.ord > 127:
      asc = false
      break
  RopeStr(kind: rkLeaf, flat: s, byteLen: s.len, depth: 1, ascii: asc)

proc ropeMaterialize(r: RopeStr) =
  ## Ensure the root node's flat cache is populated, in one O(n) pass
  ## (iterative leaf walk into a single buffer; a recursive
  ## `left & right` fold would copy each segment at every tree level),
  ## then release the root's children. Void on purpose: returning the
  ## cache string copies it, which hot per-character readers must not
  ## pay (they index the field in place after materializing).
  if r == nil or r.cacheReady:
    return
  if r.kind == rkLeaf:
    r.cache = r.flat
    r.flat = ""
    r.cacheReady = true
    return
  var buf = ""
  var stack: seq[RopeStr] = @[r]
  while stack.len > 0:
    let n = stack.pop()
    if n == nil:
      continue
    if n.cacheReady:
      buf.add(n.cache)
    elif n.kind == rkLeaf:
      buf.add(n.flat)
      n.cache = n.flat
      n.flat = ""
      n.cacheReady = true
    else:
      stack.add(n.right)
      stack.add(n.left)
  r.cache = buf
  r.cacheReady = true
  r.left = nil
  r.right = nil

proc ropeFlat(r: RopeStr): string =
  ## Materialized flat contents (see `ropeMaterialize`); the result
  ## must not be mutated by callers.
  ropeMaterialize(r)
  if r == nil: "" else: r.cache

proc ropeConcatNodes(a, b: RopeStr): RopeStr =
  ## Concatenate two ropes without copying bytes, unless the result
  ## would exceed `ropeMaxDepth`, in which case it flattens into one
  ## leaf (one O(n) copy now instead of quadratic copying later).
  ## Nil and empty sides read as "" and return the other side.
  if a == nil or a.byteLen == 0:
    return if b == nil: ropeLeaf("") else: b
  if b == nil or b.byteLen == 0:
    return a
  let d = 1 + max(a.depth, b.depth)
  if d > ropeMaxDepth:
    ropeLeaf(ropeFlat(a) & ropeFlat(b))
  else:
    RopeStr(kind: rkConcat, left: a, right: b,
      byteLen: a.byteLen + b.byteLen, depth: d,
      ascii: a.ascii and b.ascii)

proc strFlat*(v: Value): string =
  ## Flat contents of a string Value; nil Values and nil buffers
  ## read as "". The result must not be mutated by callers.
  if v == nil or v.stringVal == nil:
    ""
  else:
    ropeFlat(v.stringVal)

proc strByteAt*(v: Value, i: int): char =
  ## Byte at position `i` of a string Value, read in place from the
  ## materialized cache (never copies the flat contents out; callers
  ## on the ASCII fast path index through this per character). Nil
  ## buffers and out-of-range positions read `'\0'`.
  if v == nil or v.stringVal == nil or i < 0 or i >= v.stringVal.byteLen:
    return '\0'
  ropeMaterialize(v.stringVal)
  v.stringVal.cache[i]

proc strEqLit*(v: Value, lit: string): bool =
  ## String Value equals a literal without materializing or copying:
  ## leaves and cached ropes compare in place; only an uncached
  ## concat rope falls back to flattening. Nil Values and nil
  ## buffers read as not-equal (mirrors the guarded deref checks
  ## this replaces in the `length` dispatch below).
  if v == nil or v.typeId != tyString or v.stringVal == nil:
    return false
  let r = v.stringVal
  if r.cacheReady:
    return r.cache == lit
  if r.kind == rkLeaf:
    return r.flat == lit
  r.byteLen == lit.len and ropeFlat(r) == lit

proc strByteLen*(v: Value): int =
  ## Byte length of a string Value without materializing its rope.
  if v == nil or v.stringVal == nil:
    0
  else:
    v.stringVal.byteLen

proc strConcatValues*(a, b: Value): Value =
  ## Rope concatenation of two string Values (nil reads as empty).
  result = Value(typeId: tyString)
  result.stringVal = ropeConcatNodes(
    if a == nil: nil else: a.stringVal,
    if b == nil: nil else: b.stringVal)

proc toValue*(vs: ValueStorage): Value {.inline.} =
  case vs.typeId
  of tyInt: Value(typeId: tyInt, intVal: vs.intVal)
  of tyBool: Value(typeId: tyBool, boolVal: vs.boolVal)
  of tyFloat: Value(typeId: tyFloat, floatVal: vs.floatVal)
  of tyNil: nil
  else: vs.refVal

proc toStorage*(v: Value): ValueStorage {.inline.} =
  if v == nil: return ValueStorage(typeId: tyNil)
  case v.typeId
  of tyInt: ValueStorage(typeId: tyInt, intVal: v.intVal)
  of tyBool: ValueStorage(typeId: tyBool, boolVal: v.boolVal)
  of tyFloat: ValueStorage(typeId: tyFloat, floatVal: v.floatVal)
  else: ValueStorage(typeId: v.typeId, refVal: v)

proc dumpHook*(s: var string, val: Value) =
  ## OpenParser JSON dumping hook for Values
  case val.typeId
  of tyNil: s.add("nil")
  of tyBool: s.add($val.boolVal)
  of tyInt: s.add($val.intVal)
  of tyFloat: s.add($val.floatVal)
  of tyString:
    s.add("\"" & strFlat(val) & "\"")
  of tyJsonStorage: 
    dumpHook(s, val.jsonVal)
  of tyArrayObject:
    for i in 0..<val.objectVal.fields.len:
      if i > 0: s.add(", ")
      let f = val.objectVal.fields[i]
      case f.typeId
      of tyString:
        s.add("\"" & strFlat(f.refVal) & "\"")
      of tyInt, tyBool, tyFloat:
        dumpHook(s, f.toValue)
      else:
        dumpHook(s, f.refVal)
  of tyObjectStorage:
    s.add("{")
    for i, f in val.objectVal.fields:
      if i > 0: s.add(", ")
      if i < val.objectVal.keys.len:
        s.add(val.objectVal.keys[i])
      s.add(": ")
      case f.typeId
      of tyInt: s.add($f.intVal)
      of tyBool: s.add($f.boolVal)
      of tyFloat: s.add($f.floatVal)
      of tyNil: s.add("null")
      else: s.dumpHook(f.refVal)
    s.add("}")
  of tyPointer:
    case val.objectVal.isForeign:
    of true:
      if val.objectVal == nil or val.objectVal.foreign.data == nil:
        s.add("pointer<nil>")
      else:
        s.add("pointer<0x" & $cast[uint](val.objectVal.foreign.data) & " at " & val.objectVal.foreign.tag & ">")
    else:
      s.add("{")
      for i, f in val.objectVal.fields:
        if i > 0: s.add(", ")
        s.add(val.objectVal.keys[i])
        s.add(": ")
        case f.typeId
        of tyInt: s.add($f.intVal)
        of tyBool: s.add($f.boolVal)
        of tyFloat: s.add($f.floatVal)
        of tyNil: s.add("null")
        else: s.dumpHook(f.refVal)
      s.add("}")
  else: s.add("<object>")

proc toJsonStr*(v: Value): string =
  toJson(v)

proc `$`*(value: Value): string =
  ## Returns a value's string representation.
  if value == nil: return ""
  if value.typeId == tyString and value.stringVal == nil: return ""
  result =
    case value.typeId
    of tyNil: "nil"
    of tyBool: $value.boolVal
    of tyInt: $value.intVal
    of tyFloat: $value.floatVal
    of tyString: strFlat(value)
    of tyJsonStorage: toJson(value.jsonVal)
    of tyArrayObject:
      var vs = newSeq[Value](value.objectVal.fields.len)
      for i, f in value.objectVal.fields: vs[i] = f.toValue
      toJson(vs)
    of tyObjectStorage:
      # An array of values would render as `[...]`, which is the wrong shape
      # for an object; `dumpHook` already renders `{key: value, ...}`.
      var s = ""
      dumpHook(s, value)
      s
    of tyPointer:
      case value.objectVal.isForeign:
      of true:
        if value.objectVal == nil or value.objectVal.foreign.data == nil:
          "pointer<nil>"
        else:
          "pointer<0x" & $cast[uint](value.objectVal.foreign.data) & ">"
      else: ""
    of tyProc:
      "proc<" & $value.procVal.procId & ":" & $value.procVal.procScript & ">"
    else: "<object>"

proc toString*(value: JsonNode): string =
  ## Converts a JSON node to a string.
  case value.kind
  of JNull: "null"
  of JBool: $value.bVal
  of JInt: $value.num
  of JFloat: $value.fnum
  of JString: value.str
  of JArray: toJson(value)
  of JObject: toJson(value)

proc initValue*(v: bool): Value =
  ## Initializes a bool value.
  result = Value(typeId: tyBool, boolVal: v)

proc initValue*(v: int64): Value =
  ## Initializes a float value.
  result = Value(typeId: tyInt, intVal: v)

proc initValue*(v: float64): Value =
  ## Initializes a float value.
  result = Value(typeId: tyFloat, floatVal: v)

proc initValue*(v: string): Value =
  ## Initializes a string value.
  result = Value(typeId: tyString, stringVal: ropeLeaf(v))

proc strMeta*(v: Value): tuple[runes: int, ascii: bool] =
  ## Rune count + ASCII-only flag for a string Value (callers guarantee
  ## `v != nil` and `typeId == tyString`). Computed once with a single
  ## byte walk, then O(1); nil buffers read as "". Never invalidated:
  ## string buffers are never mutated in place.
  if v.strHasMeta:
    return (v.strRunes, v.strAscii)
  var runes = 0
  var ascii = true
  if v.stringVal != nil:
    ropeMaterialize(v.stringVal)
    for r in v.stringVal.cache.runes:
      inc runes
      if r.ord > 127:
        ascii = false
  v.strRunes = runes
  v.strAscii = ascii
  v.strHasMeta = true
  (runes, ascii)

proc strRuneLen*(v: Value): int64 {.inline.} =
  ## Cached rune length (see `strMeta`).
  strMeta(v).runes.int64

proc strCombineMeta*(dst, a, b: Value) =
  ## Propagate cached metadata through concatenation (`dst = a & b`):
  ## rune counts add, ASCII-ness conjoins. Callers guarantee non-nil
  ## string Values; anything unknown stays lazy. Never touches buffers,
  ## so nil buffers are safe (a nil buffer reads as "").
  if a.strHasMeta and b.strHasMeta:
    dst.strRunes = a.strRunes + b.strRunes
    dst.strAscii = a.strAscii and b.strAscii
    dst.strHasMeta = true

proc initValue*(v: JsonNode): Value =
  ## Initializes a JSON value.
  result = Value(typeId: tyJsonStorage)
  result.jsonVal = v

proc jsonOfValue*(v: Value): JsonNode =
  ## Converts a runtime value to a JSON node (for `opcSetJ` stores):
  ## nil/unknown shapes become null; containers convert recursively;
  ## a stored JSON node is shared, not copied.
  if v == nil:
    return newJNull()
  case v.typeId
  of tyNil:
    result = newJNull()
  of tyBool:
    result = newJBool(v.boolVal)
  of tyInt:
    result = newJInt(v.intVal)
  of tyFloat:
    result = newJFloat(v.floatVal)
  of tyString:
    result = newJString(strFlat(v))
  of tyJsonStorage:
    result = if v.jsonVal == nil: newJNull() else: v.jsonVal
  of tyArrayObject:
    result = newJArray()
    if v.objectVal != nil:
      for i in 0 ..< v.objectVal.fields.len:
        result.add(jsonOfValue(v.objectVal.fields[i].toValue()))
  of tyObjectStorage:
    result = newJObject()
    if v.objectVal != nil:
      for i, k in v.objectVal.keys.pairs:
        if i < v.objectVal.fields.len:
          result[k] = jsonOfValue(v.objectVal.fields[i].toValue())
  else:
    result = newJNull()

proc initValue*(nptr: pointer, tag: string): Value =
  ## Initializes a pointer value.
  result = Value(typeId: tyPointer)
  result.objectVal = Object(isForeign: true,
    foreign: ForeignData(data: nptr, tag: tag))

proc initValue*(procId: int, procScript: string): Value =
  ## Initializes a proc reference value.
  result = Value(typeId: tyProc)
  new(result.procVal)
  result.procVal[] = ProcRef(procId: procId, procScript: procScript)

proc initValue*[T: tuple | object | ref](id: TypeId, value: T): Value =
  ## Safely initializes a foreign object value.
  ## This copies the value onto the heap for ordinary objects and tuples,
  ## and GC_refs the value for refs.
  result = Value(typeId: id)
  when T is tuple | object:
    let data = cast[ptr T](alloc(sizeof(T)))
    data[] = value
    result.objectVal = Object(isForeign: true,
      foreign: ForeignData(
        data: data,
        destructor: proc (data: pointer) {.nimcall.} = dealloc(data)
      ))
  elif T is ref:
    GC_ref(value)
    result.objectVal = Object(isForeign: true,
      foreign: ForeignData(
        data: cast[pointer](value),
        destructor: proc (data: pointer) {.nimcall.} = GC_unref(cast[T](data))
      ))

proc foreign*(value: Value, T: typedesc): T =
  ## Get an object value. This is a *mostly* safe operation, but attempting to
  ## get a foreign type different from the value's is undefined behavior.
  result = cast[ptr T](value.objectVal.foreign.data)[]

const nilObject* = -1 ## The field count used for initializing a nil object.

const
  arrGeneric* = 0'u8
    ## Mixed/exotic array: per-element tags decide (slow paths).
  arrEmpty* = 1'u8
    ## No elements yet (fresh `initArray(0)`); reads fail bounds, writes grow.
  arrIntOnly* = 2'u8
    ## Every element is `tyInt`: the JIT loads payloads with no tag check.
  arrNumeric* = 3'u8
    ## Every element is int/float/nil: the numeric bridges stay allocation-light.

proc arrKindTransition*(cur: uint8, t: TypeId): uint8 {.inline.} =
  ## Monotonic widening for one stored element type. Never narrows (a
  ## `Generic` array that later holds only ints stays `Generic`: safe, just
  ## slower). `Bool`/string/ref and anything exotic widen to `Generic`.
  case cur
  of arrEmpty:
    case t
    of tyInt: arrIntOnly
    of tyFloat, tyNil: arrNumeric
    else: arrGeneric
  of arrIntOnly:
    case t
    of tyInt: arrIntOnly
    of tyFloat, tyNil: arrNumeric
    else: arrGeneric
  of arrNumeric:
    case t
    of tyInt, tyFloat, tyNil: arrNumeric
    else: arrGeneric
  else: arrGeneric

proc arrNoteStore*(obj: Object, t: TypeId) {.inline.} =
  ## Record one array element store. Call after every `tyArrayObject`
  ## `fields[n] = ...` / `fields.add(...)`; harmless for plain objects
  ## (their kind is never read). Nil-object and foreign guards included
  ## so bulk helpers can call it unconditionally.
  if obj == nil or obj.isForeign: return
  obj.arrKind = arrKindTransition(obj.arrKind, t)

proc arrKindRecompute*(obj: Object) {.inline.} =
  ## Exact kind from current contents (bulk construction: literals, slice,
  ## map). O(n) once at build time; hot incremental paths use `arrNoteStore`.
  if obj == nil or obj.isForeign: return
  var k = arrEmpty
  for f in obj.fields:
    k = arrKindTransition(k, f.typeId)
    if k == arrGeneric: break
  obj.arrKind = k

proc initObject*(id: TypeId, fieldCount: int): Value =
  ## Initializes a native object value, with ``fieldCount`` fields.
  result = Value(typeId: id)
  if fieldCount == nilObject:
    result.objectVal = nil
  else:
    result.objectVal =
      Object(isForeign: false, fields: newSeq[ValueStorage](fieldCount))

proc initArray*(length: int): Value =
  ## Initializes an array value.
  result = initObject(tyArrayObject, 0)
  result.objectVal =
    Object(isForeign: false, fields: newSeq[ValueStorage](length),
      arrKind: arrEmpty)
  # Non-zero lengths arrive nil-filled but are bulk-filled by the caller
  # without per-element notes (slice, keys, argv, ...); default those to
  # `Generic` (safe, merely slow) and let hot incremental paths (`push`,
  # `SetI`, `optSet`) and exact builders (`opcConstrArray` + recompute)
  # narrow from `Empty`. Only `Empty` (len 0, no readable elements) is
  # safe to claim without scanning.
  if length > 0:
    result.objectVal.arrKind = arrGeneric

type
  JitHooks* = object
    ## JIT hooks installed into the VM.
    ## Uses raw pointer to avoid circular deps between vm and jit modules.
    getForeign*: proc (procPtr: pointer): ForeignProc
      ## Given a Proc pointer, returns its JIT-compiled ForeignProc if available.
    queueCompile*: proc (theProc: pointer)
      ## Queue a proc for async JIT compilation.
      ## Called from markHotProc. theProc is cast(pointer, Proc).
    setGlobalsPtr*: proc (p: pointer)
      ## Set the pointer to the VM's globals CritBitTree for JIT bridge access.
    compileTrace*: proc (trace: pointer): pointer
      ## Compile a TraceBuffer into machine code. Returns code pointer or nil.
    compileProcHook*: proc (vmPtr: pointer, procPtr: pointer): ForeignProc {.nimcall.}
      ## Eagerly JIT-compile a Proc. Returns a ForeignProc closure or nil
      ## (fall back to the interpreter). Proc/VM cross as pointers to
      ## avoid a vm import; the closure itself travels by value (closures
      ## are fat and must never be cast through pointer).
    compileMainHook*: proc (vmPtr: pointer, scriptPtr: pointer,
        chunkPtr: pointer): ForeignProc {.nimcall.}
      ## Eagerly JIT-compile a main chunk. Returns a ForeignProc closure
      ## run in place of interpret(), or nil to interpret normally.
    compileFragmentHook*: proc (vmPtr: pointer, scriptPtr: pointer,
        chunkPtr: pointer, fragPtr: pointer): ForeignProc {.nimcall.}
      ## Compile a recorded register loop fragment (see
      ## `LoopFragment` in register/vm.nim). The closure runs over
      ## the frame window (argc = frameSize): guards sampled kinds
      ## (returning int -2 on mismatch, no state change), else runs
      ## natively until the loop exit and returns the exit pc as
      ## int, with the frame window updated in place.
    getOutput*: proc (vmPtr: pointer): Value {.nimcall.}
      ## Host-provided main-chunk result accessor (the JIT cannot see
      ## interpret()'s `result` local). Nil = main-JIT stays disabled.

proc dynArrayPos*(idx: Value): tuple[ok: bool, n: int64] =
  ## Normalize a subscript to an array position: ints directly,
  ## integral floats that fit, and canonical numeric strings
  ## (`a["0"]`). Anything else is not a position.
  if idx == nil:
    return (false, 0)
  case idx.typeId
  of tyInt:
    result = (true, idx.intVal)
  of tyFloat:
    if idx.floatVal == trunc(idx.floatVal) and
        abs(idx.floatVal) < 9223372036854775807.0:
      result = (true, idx.floatVal.int64)
    else:
      result = (false, 0)
  of tyString:
    result = (false, 0)
    if idx.stringVal != nil:
      let s = strFlat(idx)
      if s.len > 0 and s.len <= 18:
        try:
          let n = parseBiggestInt(s)
          if $n == s:
            result = (true, n)
        except ValueError:
          discard
  else:
    result = (false, 0)

proc dynObjectKey*(idx: Value): tuple[ok: bool, key: string] =
  ## Normalize a subscript to an object key: ints stringify, integral
  ## floats stringify as ints, strings pass through.
  if idx == nil:
    return (false, "")
  case idx.typeId
  of tyInt:
    result = (true, $idx.intVal)
  of tyFloat:
    if idx.floatVal == trunc(idx.floatVal) and
        abs(idx.floatVal) < 9223372036854775807.0:
      result = (true, $idx.floatVal.int64)
    else:
      result = (false, "")
  of tyString:
    if idx.stringVal == nil: result = (false, "")
    else: result = (true, strFlat(idx))
  else:
    result = (false, "")

proc dynGetProp*(recv, key: Value): Value =
  ## Dynamic nil-safe property read (`opcGetDyn`): nil base or miss
  ## yields nil, never raises. Arrays take int/integral-float/
  ## canonical-numeric-string positions (out of range -> nil);
  ## objects take int/stringified keys; strings index by rune;
  ## parsed JSON reads either shape. `length` synthesizes the rune or
  ## element count on arrays, strings, and JSON arrays (stored fields
  ## otherwise win, so expandos keep working).
  if recv == nil:
    return nil
  case recv.typeId
  of tyArrayObject:
    if recv.objectVal == nil:
      return nil
    if strEqLit(key, "length"):
      return initValue(recv.objectVal.fields.len.int64)
    let (ok, n) = dynArrayPos(key)
    if ok and n >= 0 and n < recv.objectVal.fields.len.int64:
      return recv.objectVal.fields[n.int].toValue()
    return nil
  of tyObjectStorage:
    if recv.objectVal == nil:
      return nil
    let (ok, k) = dynObjectKey(key)
    if not ok:
      return nil
    for i, kk in recv.objectVal.keys.pairs:
      if kk == k and i < recv.objectVal.fields.len:
        return recv.objectVal.fields[i].toValue()
    return nil
  of tyString:
    if recv.stringVal == nil:
      return nil
    if strEqLit(key, "length"):
      return initValue(strRuneLen(recv))
    let (ok, n) = dynArrayPos(key)
    if not ok or n < 0:
      return nil
    let meta = strMeta(recv)
    if meta.ascii:
      if n < recv.stringVal.byteLen.int64:
        return initValue($strByteAt(recv, n.int))
      return nil
    ropeMaterialize(recv.stringVal)
    var pos = 0'i64
    for r in recv.stringVal.cache.runes():
      if pos == n:
        return initValue($r)
      inc pos
    return nil
  of tyJsonStorage:
    if recv.jsonVal == nil:
      return nil
    if recv.jsonVal.kind == JArray:
      if key != nil and key.typeId == tyString and key.stringVal != nil and
          strFlat(key) == "length":
        return initValue(recv.jsonVal.len.int64)
      let (ok, n) = dynArrayPos(key)
      if ok and n >= 0 and n < recv.jsonVal.len:
        let jv = recv.jsonVal[n.int]
        return if jv == nil: nil else: initValue(jv)
      return nil
    elif recv.jsonVal.kind == JObject:
      let (ok, k) = dynObjectKey(key)
      if not ok:
        return nil
      for kk, vv in recv.jsonVal.pairs:
        if kk == k:
          return if vv == nil: nil else: initValue(vv)
      return nil
    else:
      return nil
  else:
    return nil

proc dynSetProp*(recv, key, val: Value): Value =
  ## Dynamic property store (`opcSetDyn`): pops value + key + receiver,
  ## pushes the stored value (JS assignment completes with it). Nil base
  ## throws (JS TypeError); arrays grow with nil holes (4M cap, like the
  ## old host `optSet`); objects add/replace by name; `length` on arrays
  ## truncates/extends (invalid lengths throw); strings and parsed JSON
  ## are immutable no-ops (like the old host path).
  if recv == nil or recv.typeId == tyNil:
    raise newException(FieldDefect, "opcSetDyn on nil base")
  case recv.typeId
  of tyArrayObject:
    if recv.objectVal == nil:
      raise newException(FieldDefect, "opcSetDyn on nil base")
    if strEqLit(key, "length"):
      let (ok, n) = dynArrayPos(val)
      if not ok or n < 0:
        raise newException(FieldDefect, "opcSetDyn: invalid array length")
      if n > 4_000_000:
        raise newException(CatchableError, "array index too large")
      if n.int < recv.objectVal.fields.len:
        recv.objectVal.fields.setLen(n.int)
      elif n.int > recv.objectVal.fields.len:
        while recv.objectVal.fields.len < n.int:
          recv.objectVal.fields.add(ValueStorage(typeId: tyNil))
        arrNoteStore(recv.objectVal, tyNil)
      return val
    let (ok, n) = dynArrayPos(key)
    if not ok or n < 0:
      return val
    if n > 4_000_000:
      raise newException(CatchableError, "array index too large")
    let oldLen = recv.objectVal.fields.len
    while recv.objectVal.fields.len <= n.int:
      recv.objectVal.fields.add(ValueStorage(typeId: tyNil))
    if n.int > oldLen:
      arrNoteStore(recv.objectVal, tyNil)
    recv.objectVal.fields[n.int] = val.toStorage()
    arrNoteStore(recv.objectVal, if val == nil: tyNil else: val.typeId)
    return val
  of tyObjectStorage:
    if recv.objectVal == nil or key == nil:
      return val
    let (ok, k) = dynObjectKey(key)
    if not ok:
      return val
    for i, kk in recv.objectVal.keys.pairs:
      if kk == k and i < recv.objectVal.fields.len:
        recv.objectVal.fields[i] = val.toStorage()
        arrNoteStore(recv.objectVal, if val == nil: tyNil else: val.typeId)
        return val
    recv.objectVal.keys.add(k)
    recv.objectVal.fields.add(val.toStorage())
    arrNoteStore(recv.objectVal, if val == nil: tyNil else: val.typeId)
    return val
  else:
    return val

# ---------------------------------------------------------------------------
# Dynamic operators (`opcDynOp`): JS-shaped semantics for gradual
# frontends. These are the exact semantics frontend host operator
# procs implemented before the core took them over; the host
# registrations that remain (generic `(any,any)` fallbacks for the
# operator names) delegate here so both paths stay bit-identical.
# Nil (null/undefined conflated) coerces to NaN, so misuse stays
# visible instead of silently becoming 0.

type DynOpId* = enum
  dopAdd, dopSub, dopMul, dopDiv, dopMod, dopPow,
  dopEq, dopNe, dopLt, dopLe, dopGt, dopGe,
  dopBitAnd, dopBitOr, dopBitXor, dopShl, dopShr, dopUshr,
  dopNeg, dopPos, dopNot, dopBitNot, dopTypeof

proc dynToNumber*(v: Value): float =
  ## JS ToNumber coercion for arithmetic.
  if v == nil:
    return 0.0/0.0
  case v.typeId
  of tyInt: float(v.intVal)
  of tyFloat: v.floatVal
  of tyBool:
    if v.boolVal: 1.0 else: 0.0
  of tyNil: 0.0/0.0
  of tyString:
    if v.stringVal == nil:
      return 0.0/0.0
    let s = strFlat(v).strip()
    if s.len == 0:
      return 0.0
    try: parseFloat(s)
    except ValueError: 0.0/0.0
  else: 0.0/0.0

proc jsFloatString*(f: float64): string =
  ## JS Number::toString (ECMA-262, radix 10): shortest
  ## round-trip digits rendered in JS notation — positional
  ## decimal for 1e-6 <= |x| < 1e21, scientific outside that
  ## range. Nim's `$float` supplies the shortest digits but
  ## picks notation by its own thresholds ("1e+20" for 1e20,
  ## "0.0000001" for 1e-7, "15865458461461454.0" for 1.586e16),
  ## so parse its digits/exponent and re-render per JS rules.
  ## The digits are observable semantics: string concatenation
  ## feeds them back through ToNumber, so a ".0" here changes
  ## later arithmetic (the typeFlip fuzz case).
  if f != f:
    return "NaN"
  if f == Inf:
    return "Infinity"
  if f == -Inf:
    return "-Infinity"
  if f == 0.0:
    return "0"
  var s = $f
  var neg = false
  if s[0] == '-':
    neg = true
    s = s[1 .. ^1]
  var mant = s
  var expPart = 0
  let ePos = s.find('e')
  if ePos >= 0:
    mant = s[0 ..< ePos]
    expPart = parseInt(s[ePos + 1 .. ^1])
  var intDigits = mant
  var fracDigits = ""
  let dotPos = mant.find('.')
  if dotPos >= 0:
    intDigits = mant[0 ..< dotPos]
    fracDigits = mant[dotPos + 1 .. ^1]
  var digits = intDigits & fracDigits
  var n = intDigits.len + expPart
    ## Decimal point position: value = digits * 10^(n - k).
  var lead = 0
  while lead < digits.len and digits[lead] == '0':
    inc lead
  digits = digits[lead .. ^1]
  n -= lead
  var trail = digits.len
  while trail > 0 and digits[trail - 1] == '0':
    dec trail
  digits = digits[0 ..< trail]
  if digits.len == 0:
    return "0"
  let k = digits.len
  result = if neg: "-" else: ""
  if k <= n and n <= 21:
    result.add(digits & repeat("0", n - k))
  elif 0 < n and n <= 21:
    result.add(digits[0 ..< n] & "." & digits[n .. ^1])
  elif -6 < n and n <= 0:
    result.add("0." & repeat("0", -n) & digits)
  else:
    result.add(digits[0])
    if k > 1:
      result.add("." & digits[1 .. ^1])
    result.add("e" & (if n - 1 >= 0: "+" else: "") & $(n - 1))

proc dynDisplayString*(v: Value): string =
  ## JS ToString for the dynamic `+` concat path.
  if v == nil:
    return "undefined"
  case v.typeId
  of tyNil: "undefined"
  of tyBool: $v.boolVal
  of tyInt: $v.intVal
  of tyFloat:
    # JS prints integral floats without decimals (3, not 3.0),
    # NaN as "NaN" and infinities as "Infinity"/"-Infinity".
    if v.floatVal != v.floatVal:
      "NaN"
    elif v.floatVal == Inf:
      "Infinity"
    elif v.floatVal == -Inf:
      "-Infinity"
    elif v.floatVal == trunc(v.floatVal) and
        abs(v.floatVal) < 9007199254740991.0:
      $v.floatVal.int64
    else:
      jsFloatString(v.floatVal)
  of tyString:
    if v.stringVal == nil: ""
    else: strFlat(v)
  of tyJsonStorage: toJson(v.jsonVal)
  else: $v

proc dynTruthy*(v: Value): bool =
  ## JS truthiness: nil, false, 0, "", and NaN are falsy.
  if v == nil:
    return false
  case v.typeId
  of tyNil: false
  of tyBool: v.boolVal
  of tyInt: v.intVal != 0
  of tyFloat: v.floatVal != 0.0 and v.floatVal == v.floatVal
  of tyString: strByteLen(v) > 0
  else: true

proc dynToInt32*(v: Value): int32 {.inline.} =
  ## JS ToInt32 (modulo 2^32 into the signed range). NaN/Infinities/
  ## zeros map to 0; huge magnitudes follow double arithmetic like JS.
  let n = dynToNumber(v)
  if n != n or n == Inf or n == -Inf or n == 0.0:
    return 0
  var m = n - floor(n / 4294967296.0) * 4294967296.0
  if m >= 2147483648.0:
    m -= 4294967296.0
  m.int32

proc dynToUint32*(v: Value): uint32 {.inline.} =
  ## JS ToUint32 (modulo 2^32, unsigned).
  let n = dynToNumber(v)
  if n != n or n == Inf or n == -Inf or n == 0.0:
    return 0
  uint32(n - floor(n / 4294967296.0) * 4294967296.0)

proc dynStrictEq*(a, b: Value): bool =
  ## JS strict equality (`===`): no coercion except the int<->float
  ## numeric bridge; objects compare false (the frontend's pinned
  ## behavior: only primitives carry value equality here).
  try:
    let aNil = a == nil or a.typeId == tyNil
    let bNil = b == nil or b.typeId == tyNil
    if aNil and bNil:
      return true
    if aNil or bNil:
      return false
    if a.typeId != b.typeId:
      if a.typeId == tyInt and b.typeId == tyFloat:
        return float(a.intVal) == b.floatVal
      if a.typeId == tyFloat and b.typeId == tyInt:
        return a.floatVal == float(b.intVal)
      return false
    case a.typeId
    of tyBool: result = a.boolVal == b.boolVal
    of tyInt: result = a.intVal == b.intVal
    of tyFloat: result = a.floatVal == b.floatVal
    of tyString: result = strFlat(a) == strFlat(b)
    of tyNil: result = true
    else: result = false
  except CatchableError:
    result = false

proc dynBinaryOp*(op: DynOpId, a, b: Value): Value =
  ## Binary dynamic operator (`opcDynOp`): JS-shaped result for
  ## statically-unknown operands. Total: exotic inputs coerce (NaN)
  ## or compare false rather than raise, like the host procs did.
  case op
  of dopAdd:
    let aStr = a != nil and a.typeId == tyString
    let bStr = b != nil and b.typeId == tyString
    if aStr and bStr:
      result = strConcatValues(a, b)
      strCombineMeta(result, a, b)
    elif aStr or bStr:
      result = initValue(dynDisplayString(a) & dynDisplayString(b))
    elif a != nil and b != nil and a.typeId == tyInt and
        b.typeId == tyInt:
      # int64 overflow falls back to the float path (JS doubles lose
      # precision, never wrap).
      let ai = a.intVal
      let bi = b.intVal
      if (bi > 0 and ai > high(int64) - bi) or
          (bi < 0 and ai < low(int64) - bi):
        result = initValue(float(ai) + float(bi))
      else:
        result = initValue(ai + bi)
    else:
      result = initValue(dynToNumber(a) + dynToNumber(b))
  of dopSub:
    result = initValue(dynToNumber(a) - dynToNumber(b))
  of dopMul:
    result = initValue(dynToNumber(a) * dynToNumber(b))
  of dopDiv:
    result = initValue(dynToNumber(a) / dynToNumber(b))
  of dopMod:
    let fa = dynToNumber(a)
    let fb = dynToNumber(b)
    # truncated remainder (sign of dividend), like JS
    if fb == 0.0:
      result = initValue(0.0/0.0)
    else:
      result = initValue(fa - trunc(fa / fb) * fb)
  of dopPow:
    if a != nil and b != nil and a.typeId == tyInt and b.typeId == tyInt and
        b.intVal >= 0:
      # exact path for 0/1/-1 bases (result still float, like the host)
      if a.intVal == 0:
        return initValue(if b.intVal == 0: 1.0 else: 0.0)
      if a.intVal == 1:
        return initValue(1.0)
      if a.intVal == -1:
        return initValue(if b.intVal mod 2 == 0: 1.0 else: -1.0)
    result = initValue(pow(dynToNumber(a), dynToNumber(b)))
  of dopEq:
    result = initValue(dynStrictEq(a, b))
  of dopNe:
    result = initValue(not dynStrictEq(a, b))
  of dopLt, dopLe, dopGt, dopGe:
    try:
      if a != nil and b != nil and a.typeId == tyString and
          b.typeId == tyString and a.stringVal != nil and
          b.stringVal != nil:
        case op
        of dopLt: result = initValue(strFlat(a) < strFlat(b))
        of dopLe: result = initValue(strFlat(a) <= strFlat(b))
        of dopGt: result = initValue(strFlat(a) > strFlat(b))
        else: result = initValue(strFlat(a) >= strFlat(b))
      else:
        let fa = dynToNumber(a)
        let fb = dynToNumber(b)
        case op
        of dopLt: result = initValue(fa < fb)
        of dopLe: result = initValue(fa <= fb)
        of dopGt: result = initValue(fa > fb)
        else: result = initValue(fa >= fb)
    except CatchableError:
      result = initValue(false)
  of dopBitAnd:
    result = initValue((dynToInt32(a) and dynToInt32(b)).int64)
  of dopBitOr:
    result = initValue((dynToInt32(a) or dynToInt32(b)).int64)
  of dopBitXor:
    result = initValue((dynToInt32(a) xor dynToInt32(b)).int64)
  of dopShl:
    result = initValue((dynToInt32(a) shl (dynToInt32(b) and 31)).int64)
  of dopShr:
    result = initValue((dynToInt32(a) shr (dynToInt32(b) and 31)).int64)
  of dopUshr:
    result = initValue(int64(dynToUint32(a) shr
      (dynToInt32(b) and 31).uint32))
  else:
    result = nil

proc dynTypeof*(v: Value): string =
  ## JS `typeof` for dynamic values. Class-shaped objects (an object
  ## storage carrying a numeric `cid` field, the duck type JS-like
  ## frontends mint for classes) are functions, like JS.
  if v == nil:
    return "undefined"
  if v.typeId == tyObjectStorage and v.objectVal != nil:
    for i, k in v.objectVal.keys.pairs:
      if k == "cid" and i < v.objectVal.fields.len:
        let c = v.objectVal.fields[i].toValue()
        if c != nil and c.typeId == tyInt:
          return "function"
        break
  case v.typeId
  of tyNil: result = "undefined"
  of tyBool: result = "boolean"
  of tyInt, tyFloat: result = "number"
  of tyString: result = "string"
  of tyProc: result = "function"
  else: result = "object"

proc dynUnaryOp*(op: DynOpId, a: Value): Value =
  ## Unary dynamic operator (`opcDynOp` with a unary op id).
  case op
  of dopNeg: result = initValue(-dynToNumber(a))
  of dopPos: result = initValue(dynToNumber(a))
  of dopNot: result = initValue(not dynTruthy(a))
  of dopBitNot: result = initValue((not dynToInt32(a)).int64)
  of dopTypeof: result = initValue(dynTypeof(a))
  else: result = nil

# ---------------------------------------------------------------------------
# Pattern/spread shape operations (`opcPatOp`): the exact semantics
# Carne's host helpers (`patRoot`, `patRootArr`, `arrSpread`,
# `arrTail`, `objRest`, single-source `objAssign`) implemented before
# Family 5 moved them to the core. The host `Object.assign` impl
# delegates here per source so both paths stay bit-identical.

type PatOpId* = enum
  popRootObj, popRootArr, popIsArray, popArrSpread,
  popArrTail, popObjRest, popObjSpread, popDeleteProp, popArrConcat

proc dynToInteger*(v: Value): int64 {.inline.} =
  ## JS ToInteger (truncate toward zero; NaN -> +0; infinities
  ## saturate; nil -> +0, matching `dynToNumber(nil)` NaN).
  if v == nil:
    return 0
  let f = dynToNumber(v)
  if f != f:
    return 0
  if f == Inf:
    return high(int64)
  if f == -Inf:
    return low(int64)
  trunc(f).int64

proc dynStrCharCodeAt*(recv, idx: Value): Value =
  ## `String.prototype.charCodeAt` semantics, core-owned so the JIT
  ## intrinsic bridge and frontends share one implementation: nil
  ## receiver yields nil; non-string receivers coerce via the
  ## display string; ASCII strings read bytes in place; others
  ## walk runes. The index goes through JS ToInteger; out of range
  ## yields NaN.
  if recv == nil:
    return nil
  let i = dynToInteger(idx)
  if recv.typeId == tyString and recv.stringVal != nil and
      strMeta(recv).ascii:
    if i < 0 or i >= strByteLen(recv).int64:
      return initValue(0.0/0.0)
    return initValue(strByteAt(recv, i.int).ord.int64)
  let rs = dynDisplayString(recv).toRunes()
  if i < 0 or i >= rs.len.int64:
    return initValue(0.0/0.0)
  initValue(rs[i].ord.int64)

proc dynJsonEntries(j: JsonNode): seq[tuple[k: string, v: Value]] =
  ## JSON object/array as (key, value) pairs (indices as strings for
  ## arrays), so shape ops treat parsed JSON like native objects.
  if j == nil:
    return @[]
  if j.kind == JObject:
    for k, v in j.pairs:
      result.add((k, initValue(v)))
  elif j.kind == JArray:
    for i in 0 ..< j.len:
      result.add(($i, initValue(j[i])))

proc dynPatRootObj*(v: Value): Value =
  ## Object-pattern source check: nil throws, anything else passes
  ## through unchanged (the checked value is the binding source).
  if v == nil or v.typeId == tyNil:
    raise newException(CatchableError,
      "cannot destructure null or undefined")
  result = v

proc dynPatRootArr*(v: Value): Value =
  ## Array-pattern source check: nil throws the null message; arrays,
  ## strings (iterate by rune), and parsed JSON arrays pass; anything
  ## else throws the not-iterable message.
  if v == nil or v.typeId == tyNil:
    raise newException(CatchableError,
      "cannot destructure null or undefined")
  if v.typeId == tyArrayObject and v.objectVal != nil:
    return v
  if v.typeId == tyString and v.stringVal != nil:
    return v
  if v.typeId == tyJsonStorage and v.jsonVal != nil and
      v.jsonVal.kind == JArray:
    return v
  raise newException(CatchableError, "array pattern is not iterable")

proc dynIsArray*(v: Value): bool =
  ## `Array.isArray` shape test (plain arrays only; parsed JSON
  ## arrays are a distinct storage and report false, matching the
  ## host impl this replaces in pattern guards).
  v != nil and v.typeId == tyArrayObject

proc dynArrSpread*(v: Value): Value =
  ## Array-spread element source: arrays pass through, parsed JSON
  ## arrays copy into a mutable array, strings become rune arrays,
  ## anything else raises (JS: not iterable).
  if v == nil:
    raise newException(CatchableError,
      "array spread of nil is not iterable")
  if v.typeId == tyArrayObject and v.objectVal != nil:
    return v
  if v.typeId == tyJsonStorage and v.jsonVal != nil and
      v.jsonVal.kind == JArray:
    result = initArray(v.jsonVal.len)
    for i in 0 ..< v.jsonVal.len:
      result.objectVal.fields[i] = initValue(v.jsonVal[i]).toStorage()
    return result
  if v.typeId == tyString and v.stringVal != nil:
    let rs = strFlat(v).toRunes()
    result = initArray(rs.len)
    for i, r in rs:
      result.objectVal.fields[i] = initValue($r).toStorage()
    arrNoteStore(result.objectVal, tyString)
    return result
  raise newException(CatchableError, "array spread is not iterable")

proc dynArrTail*(v, nVal: Value): Value =
  ## Array-pattern rest (`[h, ...t]`): copy from element `n`. Strings
  ## yield rune arrays; anything else yields nil (lenient: binding
  ## position, not iteration).
  if v == nil:
    return nil
  let n = max(dynToInteger(nVal), 0'i64)
  if v.typeId == tyJsonStorage and v.jsonVal != nil and
      v.jsonVal.kind == JArray:
    if n >= v.jsonVal.len.int64:
      return initArray(0)
    result = initArray(v.jsonVal.len - n.int)
    for i in n ..< v.jsonVal.len.int64:
      result.objectVal.fields[i - n] =
        initValue(v.jsonVal[i.int]).toStorage()
    return result
  if v.typeId == tyArrayObject and v.objectVal != nil:
    let f = v.objectVal.fields
    if n >= f.len.int64:
      return initArray(0)
    result = initArray(f.len - n.int)
    for i in n ..< f.len.int64:
      result.objectVal.fields[i - n] = f[i]
    return result
  if v.typeId == tyString and v.stringVal != nil:
    let rs = strFlat(v).toRunes()
    if n >= rs.len.int64:
      return initArray(0)
    result = initArray(rs.len - n.int)
    for i in n ..< rs.len.int64:
      result.objectVal.fields[i - n] = initValue($rs[i]).toStorage()
    arrNoteStore(result.objectVal, tyString)
    return result
  nil

proc dynObjRest*(v, keysVal: Value): Value =
  ## Object-pattern rest (`{a, ...r}`): fresh object with own keys of
  ## `v` minus the string list in `keysVal`. Arrays contribute index
  ## keys, JSON contributes entries; non-objects yield `{}`.
  var skip: seq[string] = @[]
  if keysVal != nil and keysVal.typeId == tyArrayObject and
      keysVal.objectVal != nil:
    for f in keysVal.objectVal.fields:
      let fv = f.toValue()
      if fv != nil and fv.typeId == tyString and fv.stringVal != nil:
        skip.add(strFlat(fv))
  result = initObject(tyObjectStorage, 0)
  if v == nil:
    return result
  template keep(key: string, val: Value) =
    if key notin skip:
      discard dynSetProp(result, initValue(key), val)
  if v.typeId == tyObjectStorage and v.objectVal != nil:
    for i, key in v.objectVal.keys.pairs:
      if i < v.objectVal.fields.len:
        keep(key, v.objectVal.fields[i].toValue())
  elif v.typeId == tyArrayObject and v.objectVal != nil:
    for i, f in v.objectVal.fields:
      keep($i, f.toValue())
  elif v.typeId == tyJsonStorage:
    for (key, val) in dynJsonEntries(v.jsonVal):
      keep(key, val)

proc dynObjSpread*(target, src: Value): Value =
  ## Single-source `Object.assign` fold (object-literal spread and
  ## the host `Object.assign` impl): own keys of `src` copy over
  ## `target` in order; nil sources skip, strings spread rune
  ## indices, arrays spread index keys, JSON contributes entries.
  ## Non-object targets raise (mirroring TypeError).
  if target == nil:
    raise newException(CatchableError, "assign of nil target")
  if target.typeId != tyObjectStorage or target.objectVal == nil:
    raise newException(CatchableError, "assign target must be an object")
  if src == nil:
    return target
  if src.typeId == tyObjectStorage and src.objectVal != nil:
    for i, key in src.objectVal.keys.pairs:
      if i < src.objectVal.fields.len:
        discard dynSetProp(target, initValue(key),
          src.objectVal.fields[i].toValue())
  elif src.typeId == tyArrayObject and src.objectVal != nil:
    for i, f in src.objectVal.fields:
      discard dynSetProp(target, initValue(i.int64), f.toValue())
  elif src.typeId == tyString and src.stringVal != nil:
    var si = 0'i64
    for r in strFlat(src).runes():
      discard dynSetProp(target, initValue(si), initValue($r))
      inc si
  elif src.typeId == tyJsonStorage:
    for (key, val) in dynJsonEntries(src.jsonVal):
      discard dynSetProp(target, initValue(key), val)
  result = target

proc dynDeleteProp*(o, k: Value): Value =
  ## `delete o[k]` / `delete o.k`: nil base yields false (like an
  ## unqualified identifier in sloppy mode); objects and arrays get
  ## a nil hole in place (field access is positional, so physically
  ## removing a key would shift later fields); anything else yields
  ## true. Total.
  if o == nil or o.typeId == tyNil:
    return initValue(false)
  if o.typeId == tyObjectStorage and o.objectVal != nil:
    let (ok, key) = dynObjectKey(k)
    if ok:
      for i, kk in o.objectVal.keys.pairs:
        if kk == key and i < o.objectVal.fields.len:
          o.objectVal.fields[i] = ValueStorage(typeId: tyNil)
          break
    return initValue(true)
  if o.typeId == tyArrayObject and o.objectVal != nil:
    let (ok, n) = dynArrayPos(k)
    if ok and n >= 0 and n < o.objectVal.fields.len.int64:
      o.objectVal.fields[n] = ValueStorage(typeId: tyNil)
    return initValue(true)
  initValue(true)

proc dynArrConcat*(a, b: Value): Value =
  ## Two-source array fold for array-literal spreads (`[x, ...y, z]`
  ## folds pairwise): array sources spread one level; a non-array
  ## source contributes itself as one element.
  var items: seq[ValueStorage] = @[]
  for u in [a, b]:
    if u != nil and u.typeId == tyArrayObject and u.objectVal != nil:
      for f in u.objectVal.fields:
        items.add(f)
    else:
      items.add(u.toStorage())
  result = initArray(items.len)
  for i, f in items:
    result.objectVal.fields[i] = f

proc dynPatOp*(op: PatOpId, a, b: Value): Value =
  ## Pattern shape operation (`opcPatOp`): `b` is a dummy for the
  ## unary ids (roots, isArray, arrSpread).
  case op
  of popRootObj: result = dynPatRootObj(a)
  of popRootArr: result = dynPatRootArr(a)
  of popIsArray: result = initValue(dynIsArray(a))
  of popArrSpread: result = dynArrSpread(a)
  of popArrTail: result = dynArrTail(a, b)
  of popObjRest: result = dynObjRest(a, b)
  of popObjSpread: result = dynObjSpread(a, b)
  of popDeleteProp: result = dynDeleteProp(a, b)
  of popArrConcat: result = dynArrConcat(a, b)
