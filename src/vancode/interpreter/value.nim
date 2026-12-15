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
      stringVal*: ref string
      strRunes*: int
        ## Cached rune count (JS `.length` uses rune semantics here, not
        ## UTF-16 units — pre-existing gap, unchanged). Valid only when
        ## `strHasMeta` is set.
      strAscii*: bool
        ## Cached ASCII-only flag (valid only when `strHasMeta` is set).
        ## ASCII strings index by byte, so `charCodeAt`/`s[i]` skip the
        ## rune walk entirely.
      strHasMeta*: bool
        ## Whether the two fields above are populated. String buffers
        ## are never mutated in place (every op builds a new buffer),
        ## so a lazily filled cache never goes stale; constructors
        ## leave it false (= unknown) by default.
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
    s.add("\"" & val.stringVal[] & "\"")
  of tyJsonStorage: 
    dumpHook(s, val.jsonVal)
  of tyArrayObject:
    for i in 0..<val.objectVal.fields.len:
      if i > 0: s.add(", ")
      let f = val.objectVal.fields[i]
      case f.typeId
      of tyString:
        s.add("\"" & f.refVal.stringVal[] & "\"")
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
    of tyString: value.stringVal[]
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
  result = Value(typeId: tyString)
  new(result.stringVal)
  result.stringVal[] = v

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
    for r in v.stringVal[].runes:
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
    result = newJString(if v.stringVal == nil: "" else: v.stringVal[])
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
      let s = idx.stringVal[]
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
    else: result = (true, idx.stringVal[])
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
    if key != nil and key.typeId == tyString and key.stringVal != nil and
        key.stringVal[] == "length":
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
    if key != nil and key.typeId == tyString and key.stringVal != nil and
        key.stringVal[] == "length":
      return initValue(strRuneLen(recv))
    let (ok, n) = dynArrayPos(key)
    if not ok or n < 0:
      return nil
    let meta = strMeta(recv)
    if meta.ascii:
      if n < recv.stringVal[].len.int64:
        return initValue($recv.stringVal[][n.int])
      return nil
    var pos = 0'i64
    for r in recv.stringVal[].runes():
      if pos == n:
        return initValue($r)
      inc pos
    return nil
  of tyJsonStorage:
    if recv.jsonVal == nil:
      return nil
    if recv.jsonVal.kind == JArray:
      if key != nil and key.typeId == tyString and key.stringVal != nil and
          key.stringVal[] == "length":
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
    if key != nil and key.typeId == tyString and key.stringVal != nil and
        key.stringVal[] == "length":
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
