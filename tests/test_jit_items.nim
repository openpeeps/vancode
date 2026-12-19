import unittest
import std/tables
import dynasm

when defined(features.vancode.jit):
  import ../src/vancode/interpreter/value
  import ../src/vancode/interpreter/vm
  import ../src/vancode/interpreter/jit/jit_values
  import ../src/vancode/interpreter/jit/jit_layout
  import ../src/vancode/interpreter/jit/emit_nim
  import ../src/vancode/interpreter/jit/compiler_bridge

when defined(features.vancode.jit):
  type JitFn = proc(flatArgs: ptr int64, argc: int): int64 {.cdecl.}

  proc voidSentinelBridge(procId: int32, flatArgs: ptr int64, argc: int32,
      argTypes: ptr int32): int64 {.cdecl.} =
    ## Void-call stand-in: returns a sentinel that must never surface.
    result = 999

  test "layout consts match live objects":
    let arr = initArray(3)
    arr.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 11)
    arr.objectVal.fields[1] = ValueStorage(typeId: tyInt, intVal: 22)
    arr.objectVal.fields[2] = ValueStorage(typeId: tyBool, boolVal: true)
    let base = cast[int](addr(arr[]))
    # Value tag at +0
    check (cast[ptr int64](base + offValType))[] == tyArrayObject
    # Object pointer at +8
    let objp = (cast[ptr int](base + offValObj))[]
    check objp == cast[int](addr(arr.objectVal[]))
    # isForeign byte at +0 of Object
    check (cast[ptr byte](objp + offObjForeign))[] == 0
    # Seq value slot: inline length at +0, block pointer at +8
    let fslot = cast[int](addr(arr.objectVal.fields))
    check fslot == objp + offObjFields
    check (cast[ptr int64](fslot + seqLenOff))[] == 3
    let blk = (cast[ptr int](fslot + seqPtrOff))[]
    check blk != 0
    # Element 0 starts 8 past the block pointer
    check cast[int](addr(arr.objectVal.fields[0])) == blk + blockDataOff
    let e0 = blk + blockDataOff
    check (cast[ptr int64](e0 + offVsType))[] == tyInt
    check (cast[ptr int64](e0 + offVsInt))[] == 11
    check (cast[ptr int64](e0 + sizeVs + offVsInt))[] == 22
    check (cast[ptr int64](e0 + 2 * sizeVs + offVsType))[] == tyBool

  test "ngetI fast path loads int element":
    let arr = initArray(2)
    arr.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 111)
    arr.objectVal.fields[1] = ValueStorage(typeId: tyInt, intVal: 222)
    let tag = jitRootValue(arr)
    var s = initNimJit()
    nprologue(s.a)
    npushL(s.a, 0)
    npushI(s.a, 1)
    ngetI(s.a, jitGetItemSlow, (tyAny.int32 or (tyInt.int32 shl 8)).int32, 7001)
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    var locals = @[tag]
    check f(addr locals[0], 1) == 222
    buf.destroy()

  test "ngetI slow path raises like the interpreter":
    let arr = initArray(1)
    arr.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 9)
    let tag = jitRootValue(arr)
    var s = initNimJit()
    nprologue(s.a)
    npushL(s.a, 0)
    npushI(s.a, 5)
    ngetI(s.a, jitGetItemSlow, (tyAny.int32 or (tyInt.int32 shl 8)).int32, 7002)
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    var locals = @[tag]
    expect IndexDefect:
      discard f(addr locals[0], 1)
    buf.destroy()

  test "nsetI fast path stores int element":
    let arr = initArray(2)
    arr.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 1)
    arr.objectVal.fields[1] = ValueStorage(typeId: tyInt, intVal: 2)
    let tag = jitRootValue(arr)
    var s = initNimJit()
    nprologue(s.a)
    npushL(s.a, 0)
    npushI(s.a, 0)
    npushI(s.a, 42)
    nsetI(s.a, jitSetItemSlow,
      (tyAny.int32 or (tyInt.int32 shl 8) or (tyInt.int32 shl 16)).int32, 7003)
    npushI(s.a, 7)
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    var locals = @[tag]
    check f(addr locals[0], 1) == 7
    check arr.objectVal.fields[0].intVal == 42
    check arr.objectVal.fields[0].typeId == tyInt
    buf.destroy()

  test "nsetI unknown value kind takes the slow bridge":
    let arr = initArray(1)
    arr.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 1)
    let tag = jitRootValue(arr)
    var s = initNimJit()
    nprologue(s.a)
    npushL(s.a, 0)
    npushI(s.a, 0)
    npushTrue(s.a)
    # value kind unknown -> slow bridge; raw true (1) boxes as tyInt:
    # documented convention, same as the untyped CallD bridge
    nsetI(s.a, jitSetItemSlow,
      (tyAny.int32 or (tyInt.int32 shl 8) or (tyAny.int32 shl 16)).int32, 7004)
    npushI(s.a, 0)
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    var locals = @[tag]
    discard f(addr locals[0], 1)
    check arr.objectVal.fields[0].typeId == tyInt
    buf.destroy()

  test "slow bridges match interpreter semantics":
    let arr = initArray(2)
    arr.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 5)
    let tag = jitRootValue(arr)
    check jitGetItemSlow(tag, 0,
      (tyAny.int32 or (tyInt.int32 shl 8)).int32) == 5
    expect IndexDefect:
      discard jitGetItemSlow(tag, 9,
        (tyAny.int32 or (tyInt.int32 shl 8)).int32)
    # non-array container raises FieldDefect like opcGetI
    expect FieldDefect:
      discard jitGetItemSlow(7, 0,
        (tyInt.int32 or (tyInt.int32 shl 8)).int32)
    discard jitSetItemSlow(tag, 1, 77,
      (tyAny.int32 or (tyInt.int32 shl 8) or (tyInt.int32 shl 16)).int32)
    check arr.objectVal.fields[1].intVal == 77
    check arr.objectVal.fields[1].typeId == tyInt

  test "global bridges roundtrip live vm.globals":
    let vm = newVm()
    setJitVm(vm)
    vm.globals["gnum"] = initValue(41i64)
    check jitBridgePushG(jitImmortalStr("gnum")) == 41
    jitBridgePopG(jitImmortalStr("gnum"), 42, tyInt.int32)
    check vm.globals["gnum"].intVal == 42
    let arr = initArray(1)
    arr.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 7)
    vm.globals["garr"] = arr
    let t = jitBridgePushG(jitImmortalStr("garr"))
    let (rv, rok) = jitTryUnroot(t)
    check rok
    check rv == arr
    # the pushed tag feeds GetI directly (the hot-loop shape)
    check jitGetItemSlow(t, 0,
      (tyAny.int32 or (tyInt.int32 shl 8)).int32) == 7
    # missing keys raise like the interpreter's opcPushG
    expect KeyError:
      discard jitBridgePushG(jitImmortalStr("g-missing"))

  test "npushG npopG emitters roundtrip a global":
    let vmA = newVm()
    setJitVm(vmA)
    vmA.globals["xg"] = initValue(10i64)
    var s = initNimJit()
    nprologue(s.a)
    npushG(s.a, jitImmortalStr("xg"), cast[pointer](jitBridgePushG))
    npushI(s.a, 5)
    naddI(s.a)
    npopG(s.a, jitImmortalStr("xg"), cast[pointer](jitBridgePopG),
      tyInt.int32)
    npushG(s.a, jitImmortalStr("xg"), cast[pointer](jitBridgePushG))
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    check f(nil, 0) == 15
    check vmA.globals["xg"].intVal == 15
    buf.destroy()

  test "void calls leave no phantom slot behind":
    var s = initNimJit()
    nprologue(s.a)
    npushI(s.a, 10)
    npushI(s.a, 20)
    emitCallArgsNim(s.a, 2)
    ncallInvokeTyped(s.a, 2, 0, cast[pointer](voidSentinelBridge),
      jitImmortalTypes([tyInt.int32, tyInt.int32]))
    ncallFinishVoid(s.a, jitCallDropBytes(2))
    npushI(s.a, 1)
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    # with the pushing finish the sentinel 999 would surface instead of 1
    check f(nil, 0) == 1
    buf.destroy()

  test "ngetF nsetF fast paths roundtrip object fields":
    let obj = initObject(tyObjectStorage, 2)
    obj.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 111)
    obj.objectVal.fields[1] = ValueStorage(typeId: tyInt, intVal: 222)
    let tag = jitRootValue(obj)
    var s = initNimJit()
    nprologue(s.a)
    npushL(s.a, 0)
    ngetF(s.a, jitGetFieldSlow, tyAny.int32, 1, 7011)
    npopL(s.a, 1)
    npushL(s.a, 0)
    npushI(s.a, 42)
    nsetF(s.a, jitSetFieldSlow,
      (tyAny.int32 or (tyInt.int32 shl 8)).int32, 0, 7012)
    npushL(s.a, 1)
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    var locals = @[tag, 0i64]
    check f(addr locals[0], 2) == 222
    check obj.objectVal.fields[0].intVal == 42
    check obj.objectVal.fields[0].typeId == tyInt
    buf.destroy()

  test "field slow bridges match interpreter semantics":
    let obj = initObject(tyObjectStorage, 1)
    obj.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 5)
    let tag = jitRootValue(obj)
    check jitGetFieldSlow(tag, 0, tyAny.int32) == 5
    expect IndexDefect:
      discard jitGetFieldSlow(tag, 9, tyAny.int32)
    expect FieldDefect:
      discard jitGetFieldSlow(7, 0, tyInt.int32)
    discard jitSetFieldSlow(tag, 77, 0,
      (tyAny.int32 or (tyInt.int32 shl 8)).int32)
    check obj.objectVal.fields[0].intVal == 77
    check obj.objectVal.fields[0].typeId == tyInt

  test "float binops roundtrip bit-cast doubles":
    var s = initNimJit()
    nprologue(s.a)
    npushF(s.a, cast[int64](1.5))
    npushF(s.a, cast[int64](2.5))
    nfloatBinop(s.a, jitFloatAdd,
      (tyFloat.int32 or (tyFloat.int32 shl 8)).int32)
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    check cast[float64](f(nil, 0)) == 4.0
    buf.destroy()

  test "float comparisons and mixed int float operands":
    var s = initNimJit()
    nprologue(s.a)
    npushI(s.a, 2)
    npushF(s.a, cast[int64](0.5))
    nfloatBinop(s.a, jitFloatAdd,
      (tyInt.int32 or (tyFloat.int32 shl 8)).int32)
    npushF(s.a, cast[int64](2.5))
    nfloatBinop(s.a, jitFloatEq,
      (tyFloat.int32 or (tyFloat.int32 shl 8)).int32)
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    check f(nil, 0) == 1
    buf.destroy()
    # direct bridge checks incl. negation and ordering
    check cast[float64](jitFloatMul(cast[int64](3.0), cast[int64](2.0),
      (tyFloat.int32 or (tyFloat.int32 shl 8)).int32)) == 6.0
    check jitFloatLess(cast[int64](1.0), cast[int64](2.0),
      (tyFloat.int32 or (tyFloat.int32 shl 8)).int32) == 1
    check jitFloatGreater(cast[int64](1.0), cast[int64](2.0),
      (tyFloat.int32 or (tyFloat.int32 shl 8)).int32) == 0
    check cast[float64](jitFloatNeg(cast[int64](1.25),
      tyFloat.int32)) == -1.25
  test "jump-condition bridge mirrors interpreter bool truthiness":
    # Tagged bools from any-returning calls are ring indices: a raw
    # nonzero branch test would always be true. The bridge resolves.
    check jitJumpCond(jitRootValue(initValue(true)), tyAny.int32) == 1
    check jitJumpCond(jitRootValue(initValue(false)), tyAny.int32) == 0
    # Untagged raw int / float bits are non-bool Values -> false in
    # the interpreter's condition switch.
    check jitJumpCond(1, tyAny.int32) == 0
    check jitJumpCond(cast[int64](1.5), tyFloat.int32) == 0
  test "array kinds track stores monotonically":
    var e = initArray(0)
    check e.objectVal.arrKind == arrEmpty
    arrNoteStore(e.objectVal, tyInt)
    check e.objectVal.arrKind == arrIntOnly
    arrNoteStore(e.objectVal, tyFloat)
    check e.objectVal.arrKind == arrNumeric
    arrNoteStore(e.objectVal, tyString)
    check e.objectVal.arrKind == arrGeneric
    # Generic never narrows (safe, merely slow).
    arrNoteStore(e.objectVal, tyInt)
    check e.objectVal.arrKind == arrGeneric
    var n = initArray(2)
    n.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 1)
    n.objectVal.fields[1] = ValueStorage(typeId: tyFloat, floatVal: 2.5)
    arrKindRecompute(n.objectVal)
    check n.objectVal.arrKind == arrNumeric
    var g = initArray(1)
    check g.objectVal.arrKind == arrGeneric
  test "object kinds track field stores":
    var o = initObject(tyObjectStorage, 2)
    o.objectVal.keys.add("x")
    o.objectVal.keys.add("y")
    o.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 1)
    o.objectVal.fields[1] = ValueStorage(typeId: tyInt, intVal: 2)
    arrKindRecompute(o.objectVal)
    check o.objectVal.arrKind == arrIntOnly
    # A bool store widens to Generic (the JIT trusts IntOnly).
    o.objectVal.fields[1] = ValueStorage(typeId: tyBool, boolVal: true)
    arrNoteStore(o.objectVal, tyBool)
    check o.objectVal.arrKind == arrGeneric
  test "ngetF IntOnly lane loads without tag check":
    var o = initObject(tyObjectStorage, 2)
    o.objectVal.keys.add("x")
    o.objectVal.keys.add("y")
    o.objectVal.fields[0] = ValueStorage(typeId: tyInt, intVal: 111)
    o.objectVal.fields[1] = ValueStorage(typeId: tyInt, intVal: 222)
    arrKindRecompute(o.objectVal)
    check o.objectVal.arrKind == arrIntOnly
    let tag = jitRootValue(o)
    var s = initNimJit()
    nprologue(s.a)
    npushL(s.a, 0)
    ngetF(s.a, jitGetFieldSlow, tyAny.int32, 1, 7013)
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    var locals = @[tag]
    check f(addr locals[0], 1) == 222
    buf.destroy()
  test "ngetI IntOnly lane loads without tag check":
    let arr = initArray(0)
    # Build an IntOnly array through the tracked path (push-equivalent).
    arr.objectVal.fields.add(ValueStorage(typeId: tyInt, intVal: 111))
    arrNoteStore(arr.objectVal, tyInt)
    arr.objectVal.fields.add(ValueStorage(typeId: tyInt, intVal: 222))
    arrNoteStore(arr.objectVal, tyInt)
    check arr.objectVal.arrKind == arrIntOnly
    let tag = jitRootValue(arr)
    var s = initNimJit()
    nprologue(s.a)
    npushL(s.a, 0)
    npushI(s.a, 1)
    ngetI(s.a, jitGetItemSlow, (tyAny.int32 or (tyInt.int32 shl 8)).int32, 7010)
    nreturnVal(s.a)
    var buf = nimJitFinish(s)
    let f = cast[JitFn](buf.ptrAt(AssemblyOffset(0)))
    var locals = @[tag]
    check f(addr locals[0], 1) == 222
    buf.destroy()

else:
  test "jit items disabled":
    skip()
