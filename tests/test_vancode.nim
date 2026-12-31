import std/[unittest]
import vancode

var seenHostHookCtx: pointer
var seenExtensionHookCtx: pointer

proc testHostCall(ctx: pointer, rt: Runtime, callee: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  seenHostHookCtx = ctx
  discard callee
  if argc > 0 and args != nil and isInt32(args[0]):
    outValue[] = int32Value(asInt32(args[0]) + 1)
    return 1
  return 0

proc testExtension(ctx: pointer, rt: Runtime, execCtx: pointer,
    instr: ptr Instr, outValue: ptr Value): cint {.cdecl.} =
  seenExtensionHookCtx = ctx
  discard execCtx
  discard instr
  outValue[] = int32Value(8)
  1

proc testExtensionDecline(ctx: pointer, rt: Runtime, execCtx: pointer,
    instr: ptr Instr, outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard rt
  discard execCtx
  discard instr
  discard outValue
  0

proc testExtensionBoolTrue(ctx: pointer, rt: Runtime, execCtx: pointer,
    instr: ptr Instr, outValue: ptr Value): cint {.cdecl.} =
  discard ctx
  discard rt
  discard execCtx
  discard instr
  outValue[] = boolValue(true)
  1

suite "Value encoding":
  test "immediates round trip":
    check isInt32(int32Value(-12345))
    check asInt32(int32Value(-12345)) == -12345
    check isDouble(doubleValue(1.25))
    check asDouble(doubleValue(1.25)) == 1.25
    check asNumber(int32Value(42)) == 42.0
    check asNumber(doubleValue(-0.5)) == -0.5
    check isBool(trueValue())
    check asBool(trueValue())
    check not asBool(falseValue())
    check isNull(nullValue())
    check isUndefined(undefinedValue())
    check isNullOrUndefined(nullValue())
    check isNullOrUndefined(undefinedValue())
    check isEmpty(emptyValue())
    check isDeleted(deletedValue())
    check valueEquals(int32Value(7), int32Value(7))
    check not valueEquals(int32Value(7), doubleValue(7.0))

  test "NaNs are purified to a double encoding":
    let nanValue = doubleValue(0.0 / 0.0)
    check isDouble(nanValue)
    check asDouble(nanValue) != asDouble(nanValue)

suite "owned heap and GC":
  test "frames, roots, arrays, objects, and strings survive collection":
    let rt = newRuntime()
    let frame = allocFrame(rt, 4)
    let xKey = internKeyZ(rt, "x")
    let yKey = internKeyZ(rt, "y")
    let shape1 = transitionShape(rt, emptyShape(rt), xKey)
    let shape2 = transitionShape(rt, shape1, yKey)
    let obj = newObjectValue(rt, shape2)
    let arr = newArrayValue(rt, 4)
    let text = newStringValueZ(rt, "hello")
    let garbage = newStringValueZ(rt, "garbage")

    setFrameSlot(frame, 0, obj)
    setFrameSlot(frame, 1, arr)
    setFrameSlot(frame, 2, int32Value(7))
    arrayPush(arr, text)
    objectSet(obj, 0, arr)
    objectSet(obj, 1, doubleValue(2.5))
    check kindOfCell(obj) == cellObject
    check kindOfCell(arr) == cellArray
    check kindOfCell(text) == cellString
    check objectSlotCount(obj) == 2
    check objectShapeId(obj) == shape2
    check shapeFind(shapeOf(rt, shape2), xKey) == 0
    check shapeFind(shapeOf(rt, shape2), yKey) == 1
    check arrayLength(arr) == 1
    check stringLength(text) == 5
    check stringIsAscii(text)
    check stringEquals(text, newStringValueZ(rt, "hello"))
    check not stringEquals(text, garbage)

    let stats = collectGarbage(rt)
    check stats.markedCells >= 3
    check stats.sweptCells >= 1
    check asInt32(frameSlot(frame, 2)) == 7
    check stringEquals(arrayGet(arr, 0), text)
    check objectGet(obj, 0) == arr
    check asDouble(objectGet(obj, 1)) == 2.5

    setFrameSlot(frame, 0, emptyValue())
    setFrameSlot(frame, 1, emptyValue())
    let stats2 = collectGarbage(rt)
    check stats2.sweptCells >= 2

    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "explicit roots and globals are scanned":
    let rt = newRuntime()
    let rootIdx = pushRoot(rt, newStringValueZ(rt, "rooted"))
    let globalText = newStringValueZ(rt, "global")
    setGlobalSlot(rt, 3, globalText)
    discard newObjectValue(rt)
    let stats = collectGarbage(rt)
    check stats.sweptCells >= 1
    check stringEquals(rootAt(rt, rootIdx), newStringValueZ(rt, "rooted"))
    check stringEquals(globalSlot(rt, 3), globalText)
    check rootAt(rt, rootIdx) == rootAt(rt, rootIdx)
    discard popRoot(rt)
    destroyRuntime(rt)

  test "keys and shapes":
    let rt = newRuntime()
    check emptyShape(rt) != 0
    check shapeSlotCount(shapeOf(rt, emptyShape(rt))) == 0

    let xKey = internKeyZ(rt, "x")
    let yKey = internKeyZ(rt, "y")
    check xKey != KeyId(0)
    check internKeyZ(rt, "x") == xKey
    check findKey(rt, cast[ptr UncheckedArray[char]](cstring"missing"), 7) == KeyId(0)
    check keyLength(rt, xKey) == 1
    check keyByteAt(rt, xKey, 0) == 'x'

    let shape1 = transitionShape(rt, emptyShape(rt), xKey)
    let shape2 = transitionShape(rt, shape1, yKey)
    check shapeSlotCount(shapeOf(rt, shape1)) == 1
    check shapeSlotCount(shapeOf(rt, shape2)) == 2
    check shapeFind(shapeOf(rt, shape1), xKey) == 0
    check shapeFind(shapeOf(rt, shape1), yKey) == -1
    check shapeFind(shapeOf(rt, shape2), yKey) == 1
    check shapeKeyAt(shapeOf(rt, shape2), 0) == xKey
    check transitionShape(rt, emptyShape(rt), xKey) == shape1
    check transitionShape(rt, shape1, xKey) == shape1

    let protoText = newStringValueZ(rt, "proto")
    let protoShape = shapeWithPrototype(rt, shape2, protoText)
    check shapeWithPrototype(rt, shape2, protoText) == protoShape
    check shapePrototype(rt, protoShape) == protoText
    let obj = newObjectValue(rt, protoShape)
    discard pushRoot(rt, obj)
    discard collectGarbage(rt)
    check stringEquals(shapePrototype(rt, protoShape), protoText)
    check objectShapeId(obj) == protoShape
    destroyRuntime(rt)

  test "object keyed properties and prototype lookup":
    let rt = newRuntime()
    let xKey = internKeyZ(rt, "x")
    let yKey = internKeyZ(rt, "y")
    let pKey = internKeyZ(rt, "p")

    let proto = newObjectValue(rt)
    discard objectAddProperty(rt, proto, pKey, int32Value(99))

    let childShape0 = shapeWithPrototype(rt, emptyShape(rt), proto)
    let child = newObjectValue(rt, childShape0)
    let childAddr = bitsOf(child)
    discard objectAddProperty(rt, child, xKey, int32Value(1))
    discard objectAddProperty(rt, child, yKey, doubleValue(2.0))

    check bitsOf(child) == childAddr
    check objectSlotCount(child) == 2
    check objectOffsetOfKey(rt, child, xKey) == 0
    check objectOffsetOfKey(rt, child, yKey) == 1
    check asInt32(objectLookupOwn(rt, child, xKey).value) == 1
    check objectLookupOwn(rt, child, pKey).found == false
    let inherited = objectLookup(rt, child, pKey)
    check inherited.found
    check asInt32(inherited.value) == 99

    discard objectSetByKey(rt, child, xKey, int32Value(3))
    check asInt32(objectGet(child, 0)) == 3
    check objectSlotCount(child) == 2

    discard pushRoot(rt, child)
    discard collectGarbage(rt)
    check asInt32(objectLookup(rt, child, pKey).value) == 99
    destroyRuntime(rt)

  test "feedback profiles fold primitive facts":
    let rt = newRuntime()
    let xKey = internKeyZ(rt, "x")
    let objShape = transitionShape(rt, emptyShape(rt), xKey)
    let obj = newObjectValue(rt, objShape)
    var vp: ValueProfile
    recordValue(vp, int32Value(7))
    recordValue(vp, doubleValue(1.5))
    recordValue(vp, obj)
    check vp.samples == 3
    check hasType(vp.types, tmInt32)
    check hasType(vp.types, tmDouble)
    check hasType(vp.types, tmObject)
    check not isMonomorphicType(vp.types)
    check vp.lastShapeId == objShape
    recordSpecFail(vp)
    check vp.specFails == 1

    let arr = newArrayValue(rt, 4)
    arrayPush(arr, int32Value(1))
    arrayPush(arr, int32Value(2))
    var ap: ArrayProfile
    recordArrayAccess(ap, arr, 0, true)
    check (ap.observedModes and arrayModeInt32) != 0
    recordArrayAccess(ap, arr, 9, false)
    check (ap.flags and arrayFlagOutOfBounds) != 0
    check (ap.flags and arrayFlagHole) != 0

    var bp: BinaryArithProfile
    recordBinaryArith(bp, int32Value(2), int32Value(3), int32Value(5), overflow = true)
    check bp.samples == 1
    check (bp.flags and arithFlagOverflow) != 0
    var up: UnaryArithProfile
    recordUnaryArith(up, doubleValue(1.0), doubleValue(-0.0))
    check (up.flags and arithFlagNegativeZero) != 0

    var cp: CallProfile
    recordCall(cp, 7)
    recordCall(cp, 7)
    check cp.variantCount == 1 and cp.monomorphicCount == 2
    recordCall(cp, 9)
    recordCall(cp, 10)
    recordCall(cp, 11)
    recordCall(cp, 12)
    check cp.megamorphic

    var pp: PropertyProfile
    recordPropertyHit(pp, objShape, 0)
    recordPropertyHit(pp, objShape, 0)
    check pp.variantCount == 1 and pp.lastOffset == 0
    recordPropertyMiss(pp, objShape)
    check pp.lastOffset == -1

    var exits: ExitProfile
    recordExit(exits, exitOverflow)
    recordExit(exits, exitOverflow)
    check exitCount(exits, exitOverflow) == 2
    check hasFrequentExit(exits, exitOverflow, 2)
    destroyRuntime(rt)

  test "tier counters cross zero and back off":
    var ts = initTierState(tierInterpreter, thresholdForBaseline)
    check not addExecution(ts, thresholdForBaseline - 1)
    check addExecution(ts, 1)
    markTierSuccess(ts)
    check ts.quickTierUp
    check not ts.failed
    resetTierCounter(ts, thresholdForOptimizing)
    check not addExecution(ts, thresholdForOptimizing - 1)
    markTierFailure(ts)
    check ts.failed
    check not ts.quickTierUp
    check ts.compileFailures == 1
    check ts.counter == -thresholdForOptimizing

  test "optimizing exit backoff and feedback invalidation":
    var ts = initTierState(tierOptimizing, thresholdForOptimizing)
    for i in 0 ..< int(optExitThreshold) - 1:
      noteOptExit(ts)
      check not optBackoffDue(ts)
    noteOptExit(ts)
    check optBackoffDue(ts)
    enterOptBackoff(ts)
    check ts.optDisabled
    check ts.optExits == 0
    check ts.optBackoffCount == 1
    check ts.counter == -optBackoffBase
    enterOptBackoff(ts)
    check ts.optBackoffCount == 2
    check ts.counter == -(optBackoffBase * 2)
    for i in 0 ..< 8:
      enterOptBackoff(ts)
    check ts.counter == -(optBackoffBase shl int(optBackoffMaxShift))
    resetOptBackoff(ts)
    check not ts.optDisabled
    check ts.optBackoffCount == 0
    check ts.counter == 0

    var cooling = initTierState(tierOptimizing, thresholdForOptimizing)
    enterOptBackoff(cooling)
    check not advanceOptBackoff(cooling)
    check cooling.counter == -(optBackoffBase - 1)
    cooling.counter = -1
    check advanceOptBackoff(cooling)
    check not cooling.optDisabled
    check cooling.counter == 0

    let rt = newRuntime()
    var instrData: array[3, Instr]
    for i in 0 ..< instrData.len:
      instrData[i].op = OpcodeId(1)
      instrData[i].site = int32(i)
    let unlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr instrData[0]), 3, 0, 1)
    let cb = newCodeBlock(91, unlinked, nil, 0, rt)
    let v0 = cb.feedbackVersion
    check optExitCountAt(cb, 2) == 0
    recordSiteValue(cb, 0, int32Value(1))
    let v1 = cb.feedbackVersion
    check v1 > v0
    recordSiteValue(cb, 0, int32Value(2))
    check cb.feedbackVersion == v1
    recordSiteValue(cb, 0, doubleValue(2.5))
    let v2 = cb.feedbackVersion
    check v2 > v1
    recordBinaryArithAt(cb, 1, int32Value(1), int32Value(2), int32Value(3))
    let v3 = cb.feedbackVersion
    check v3 > v2
    recordBinaryArithAt(cb, 1, int32Value(4), int32Value(5), int32Value(9))
    check cb.feedbackVersion == v3
    recordBinaryArithAt(cb, 1, doubleValue(1.5), int32Value(2),
      doubleValue(3.5))
    let v4 = cb.feedbackVersion
    check v4 > v3
    recordArrayAccessAt(cb, 1, int32Value(1), 0, false)
    let v5 = cb.feedbackVersion
    check v5 > v4
    recordArrayAccessAt(cb, 1, int32Value(1), 0, false)
    check cb.feedbackVersion == v5
    recordCallAt(cb, 1, 7)
    let v6 = cb.feedbackVersion
    check v6 > v5
    recordCallAt(cb, 1, 7)
    check cb.feedbackVersion == v6
    recordCallAt(cb, 1, 8)
    check cb.feedbackVersion > v6

    cb.jitCode = cast[pointer](2)
    cb.optCode = cast[pointer](1)
    cb.tier.tier = tierOptimizing
    cb.tier.optFeedbackVersion = cb.feedbackVersion
    var backedOff = false
    for i in 0 ..< int(optExitThreshold):
      let due = noteOptDeopt(cb, 2, exitBadIndexing)
      check due == (i == int(optExitThreshold) - 1)
      backedOff = backedOff or due
    check backedOff
    check cb.optCode == nil
    check cb.tier.optDisabled
    check cb.tier.optBackoffCount == 1
    check cb.tier.tier == tierBaseline
    check optExitCountAt(cb, 2) == optExitThreshold
    check optExitKindAt(cb, 2) == exitBadIndexing
    check exitCount(cb.exits, exitBadIndexing) == optExitThreshold
    check feedbackAt(cb, 2).exitTotal == optExitThreshold

    recordSiteValue(cb, 0, boolValue(true))
    check refreshOptimizingPolicy(cb)
    check not cb.tier.optDisabled
    check cb.tier.optBackoffCount == 0
    check cb.tier.counter == 0
    check cb.tier.optFeedbackVersion == cb.feedbackVersion
    check not refreshOptimizingPolicy(cb)
    destroyCodeBlock(cb, rt)
    destroyUnlinkedCode(unlinked)
    destroyRuntime(rt)

  test "codeblock, context, and handler contracts":
    let rt = newRuntime()
    let frame = allocFrame(rt, 4)
    let nameKey = internKeyZ(rt, "main")
    var instrData: array[3, Instr]
    instrData[0].op = OpcodeId(1)
    instrData[0].dst = 0
    instrData[0].a = 1
    instrData[1].op = OpcodeId(2)
    instrData[1].dst = 2
    instrData[1].site = 1
    instrData[2].op = OpcodeId(3)
    instrData[2].dst = 3
    let unlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr instrData[0]), 3, 2, 4, nameKey)
    var consts: array[2, Value]
    consts[0] = int32Value(7)
    consts[1] = doubleValue(2.5)
    let cb = newCodeBlock(42, unlinked,
      cast[ptr UncheckedArray[Value]](addr consts[0]), 2, rt)
    check instrAt(unlinked, 1).op == OpcodeId(2)
    check asInt32(constantAt(cb, 0)) == 7
    check asDouble(constantAt(cb, 1)) == 2.5
    check feedbackAt(cb, 0).value.samples == 0
    recordSiteValue(cb, 0, int32Value(1))
    check feedbackAt(cb, 0).value.samples == 1
    recordSiteExit(cb, 0, exitOverflow)
    check exitCount(cb.exits, exitOverflow) == 1
    check feedbackAt(cb, 0).exitTotal == 1
    check codeBlockValid(cb)
    let beforeVersion = cb.version
    invalidateCodeBlock(cb)
    check not codeBlockValid(cb)
    check cb.version == beforeVersion + 1

    let ctx = newExecContext(rt, cb, frame, 2, int32Value(9),
      nullValue(), 1, 3)
    check ctx.pc == 2
    check ctx.argc == 1
    check ctx.returnPc == 3
    check ctx.code == cb

    let handlers = newHandlerStack(2)
    pushHandler(handlers, Handler(catchPc: 5, frameDepth: 1, stackDepth: 2, codeId: 42))
    pushHandler(handlers, Handler(catchPc: 9, frameDepth: 1, stackDepth: 3, codeId: 42))
    check handlerCount(handlers) == 2
    check topHandler(handlers).catchPc == 9
    check popHandler(handlers).catchPc == 9
    check handlerCount(handlers) == 1

    destroyHandlerStack(handlers)
    destroyExecContext(ctx)
    destroyCodeBlock(cb, rt)
    destroyUnlinkedCode(unlinked)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "interpreter arithmetic, feedback, and return":
    let rt = newRuntime()
    let frame = allocFrame(rt, 3)
    var ins: array[4, Instr]
    ins[0].op = opLoadInt32; ins[0].dst = 0; ins[0].imm = 40; ins[0].site = 0
    ins[1].op = opLoadInt32; ins[1].dst = 1; ins[1].imm = 2; ins[1].site = 1
    ins[2].op = opAddInt32; ins[2].dst = 2; ins[2].a = 0; ins[2].b = 1; ins[2].site = 2
    ins[3].op = opReturn; ins[3].a = 2; ins[3].site = 3
    let unlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr ins[0]), 4, 0, 3)
    let cb = newCodeBlock(10, unlinked)
    let ctx = newExecContext(rt, cb, frame, 0, emptyValue(), emptyValue(), 0, -1)
    check runInterpreter(ctx) == runReturn
    check asInt32(ctx.result) == 42
    check asInt32(frameSlot(frame, 2)) == 42
    check feedbackAt(cb, 2).binaryArith.samples == 1
    check hasType(feedbackAt(cb, 2).binaryArith.resultTypes, tmInt32)
    destroyExecContext(ctx)
    destroyCodeBlock(cb)
    destroyUnlinkedCode(unlinked)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "interpreter loop and tier check":
    let rt = newRuntime()
    let frame = allocFrame(rt, 5)
    var ins: array[11, Instr]
    ins[0].op = opLoadInt32; ins[0].dst = 0; ins[0].imm = 0; ins[0].site = 0
    ins[1].op = opLoadInt32; ins[1].dst = 1; ins[1].imm = 4; ins[1].site = 1
    ins[2].op = opLoadInt32; ins[2].dst = 2; ins[2].imm = 0; ins[2].site = 2
    ins[3].op = opLoadInt32; ins[3].dst = 4; ins[3].imm = 1; ins[3].site = 3
    ins[4].op = opLoopHint; ins[4].imm = 1; ins[4].site = 4
    ins[5].op = opGe; ins[5].dst = 3; ins[5].a = 0; ins[5].b = 1; ins[5].site = 5
    ins[6].op = opJumpIfTrue; ins[6].a = 3; ins[6].imm = 10; ins[6].site = 6
    ins[7].op = opAddInt32; ins[7].dst = 2; ins[7].a = 2; ins[7].b = 0; ins[7].site = 7
    ins[8].op = opAddInt32; ins[8].dst = 0; ins[8].a = 0; ins[8].b = 4; ins[8].site = 8
    ins[9].op = opJump; ins[9].imm = 4; ins[9].site = 9
    ins[10].op = opReturn; ins[10].a = 2; ins[10].site = 10
    let unlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr ins[0]), 11, 0, 5)
    let cb = newCodeBlock(11, unlinked)
    let ctx = newExecContext(rt, cb, frame, 0, emptyValue(), emptyValue(), 0, -1)
    check runInterpreter(ctx) == runReturn
    check asInt32(ctx.result) == 6
    check cb.tier.total >= 4
    destroyExecContext(ctx)

    var hotIns: array[2, Instr]
    hotIns[0].op = opLoopHint; hotIns[0].imm = thresholdForBaseline; hotIns[0].site = 0
    hotIns[1].op = opHalt; hotIns[1].site = 1
    let hotUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr hotIns[0]), 2, 0, 1)
    let hotBlock = newCodeBlock(12, hotUnlinked)
    let hotCtx = newExecContext(rt, hotBlock, frame, 0, emptyValue(), emptyValue(), 0, -1)
    check runInterpreter(hotCtx) == runTierCheck
    check hotCtx.pc == 1
    destroyExecContext(hotCtx)
    destroyCodeBlock(hotBlock)
    destroyUnlinkedCode(hotUnlinked)
    destroyCodeBlock(cb)
    destroyUnlinkedCode(unlinked)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "interpreter throw unwinds to handler":
    let rt = newRuntime()
    let frame = allocFrame(rt, 3)
    var ins: array[4, Instr]
    ins[0].op = opLoadInt32; ins[0].dst = 0; ins[0].imm = 77; ins[0].site = 0
    ins[1].op = opThrow; ins[1].a = 0; ins[1].site = 1
    ins[2].op = opReturn; ins[2].a = 2; ins[2].site = 2
    ins[3].op = opHalt; ins[3].site = 3
    let unlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr ins[0]), 4, 0, 3)
    let cb = newCodeBlock(13, unlinked)
    let handlers = newHandlerStack(2)
    pushHandler(handlers, Handler(catchPc: 2, catchSlot: 2, frameDepth: 0,
      stackDepth: 0, codeId: cb.id))
    let ctx = newExecContext(rt, cb, frame, 0, emptyValue(), emptyValue(), 0, -1)
    ctx.handlers = handlers
    check runInterpreter(ctx) == runReturn
    check asInt32(ctx.result) == 77
    check asInt32(frameSlot(frame, 2)) == 77
    check handlerCount(handlers) == 0
    destroyExecContext(ctx)
    destroyHandlerStack(handlers)
    destroyCodeBlock(cb)
    destroyUnlinkedCode(unlinked)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "interpreter host and extension hooks":
    let rt = newRuntime()
    let frame = allocFrame(rt, 5)
    setFrameSlot(frame, 0, int32Value(5))
    setFrameSlot(frame, 1, int32Value(41))
    var ins: array[4, Instr]
    ins[0].op = opCallHost; ins[0].dst = 2; ins[0].a = 0; ins[0].b = 1; ins[0].imm = 1; ins[0].site = 0
    ins[1].op = opExtension; ins[1].dst = 3; ins[1].a = 1; ins[1].site = 1
    ins[2].op = opAddInt32; ins[2].dst = 4; ins[2].a = 2; ins[2].b = 3; ins[2].site = 2
    ins[3].op = opReturn; ins[3].a = 4; ins[3].site = 3
    let unlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr ins[0]), 4, 0, 5)
    let cb = newCodeBlock(14, unlinked)
    let ctx = newExecContext(rt, cb, frame, 0, emptyValue(), emptyValue(), 0, -1)
    ctx.hookCtx = cast[pointer](0xBEEF)
    ctx.hooks.callHost = testHostCall
    ctx.hooks.execExtension = testExtension
    check runInterpreter(ctx) == runReturn
    check seenHostHookCtx == cast[pointer](0xBEEF)
    check seenExtensionHookCtx == cast[pointer](0xBEEF)
    check asInt32(ctx.result) == 50
    check feedbackAt(cb, 0).call.samples == 1
    check feedbackAt(cb, 1).value.samples == 1
    destroyExecContext(ctx)
    destroyCodeBlock(cb)
    destroyUnlinkedCode(unlinked)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "dynamic fused jump: numeric fast path and hook fallback":
    # imm-form, flag set: numeric operand takes the relation branch
    # without consulting the hook.
    block:
      let rt = newRuntime()
      let frame = allocFrame(rt, 6)
      setFrameSlot(frame, 1, int32Value(9))
      var ins: array[5, Instr]
      ins[0].op = opLoadInt32; ins[0].dst = 0; ins[0].imm = 3; ins[0].site = 0
      ins[1].op = opJumpIfLtImm; ins[1].dst = 3; ins[1].a = 0; ins[1].b = 4
      ins[1].key = KeyId(5); ins[1].flags = instrFlagDynFallback
      ins[1].imm = int64(cast[uint64](5.0)); ins[1].site = 1
      ins[2].op = opJump; ins[2].imm = 4; ins[2].site = 2
      ins[3].op = opLoadInt32; ins[3].dst = 1; ins[3].imm = 7; ins[3].site = 3
      ins[4].op = opReturn; ins[4].a = 1; ins[4].site = 4
      let unlinked = newUnlinkedCode(
        cast[ptr UncheckedArray[Instr]](addr ins[0]), 5, 0, 6)
      let cb = newCodeBlock(15, unlinked)
      let ctx = newExecContext(rt, cb, frame, 0, emptyValue(), emptyValue(), 0, -1)
      ctx.hooks.execExtension = testExtensionDecline
      check runInterpreter(ctx) == runReturn
      check asInt32(ctx.result) == 7
      destroyExecContext(ctx)
      destroyCodeBlock(cb)
      destroyUnlinkedCode(unlinked)
      freeFrame(rt, frame)
      destroyRuntime(rt)
    # imm-form, non-number operand: hook bool decides the branch.
    block:
      let rt = newRuntime()
      let frame = allocFrame(rt, 6)
      setFrameSlot(frame, 0, boolValue(true))
      setFrameSlot(frame, 1, int32Value(9))
      var ins: array[5, Instr]
      ins[0].op = opNop; ins[0].site = 0
      ins[1].op = opJumpIfLtImm; ins[1].dst = 3; ins[1].a = 0; ins[1].b = 4
      ins[1].key = KeyId(5); ins[1].flags = instrFlagDynFallback
      ins[1].imm = int64(cast[uint64](5.0)); ins[1].site = 1
      ins[2].op = opJump; ins[2].imm = 4; ins[2].site = 2
      ins[3].op = opLoadInt32; ins[3].dst = 1; ins[3].imm = 7; ins[3].site = 3
      ins[4].op = opReturn; ins[4].a = 1; ins[4].site = 4
      let unlinked = newUnlinkedCode(
        cast[ptr UncheckedArray[Instr]](addr ins[0]), 5, 0, 6)
      let cb = newCodeBlock(16, unlinked)
      let ctx = newExecContext(rt, cb, frame, 0, emptyValue(), emptyValue(), 0, -1)
      ctx.hooks.execExtension = testExtensionBoolTrue
      check runInterpreter(ctx) == runReturn
      check asInt32(ctx.result) == 7
      check isInt32(frameSlot(frame, 5)) # bound materialized in scratch
      destroyExecContext(ctx)
      destroyCodeBlock(cb)
      destroyUnlinkedCode(unlinked)
      freeFrame(rt, frame)
      destroyRuntime(rt)

  test "dynamic fused jump: declined Eq falls back to string content":
    let rt = newRuntime()
    let frame = allocFrame(rt, 6)
    setFrameSlot(frame, 0, newStringValueZ(rt, "ab"))
    setFrameSlot(frame, 1, newStringValueZ(rt, "ab"))
    setFrameSlot(frame, 3, int32Value(9))
    var ins: array[5, Instr]
    ins[0].op = opNop; ins[0].site = 0
    ins[1].op = opJumpIfEq; ins[1].dst = 3; ins[1].a = 0; ins[1].b = 1
    ins[1].imm = 2 # scratch result slot (slot-form dynamic encoding)
    ins[1].flags = instrFlagDynFallback; ins[1].site = 1
    ins[2].op = opJump; ins[2].imm = 4; ins[2].site = 2
    ins[3].op = opLoadInt32; ins[3].dst = 3; ins[3].imm = 7; ins[3].site = 3
    ins[4].op = opReturn; ins[4].a = 3; ins[4].site = 4
    let unlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr ins[0]), 5, 0, 6)
    let cb = newCodeBlock(17, unlinked)
    let ctx = newExecContext(rt, cb, frame, 0, emptyValue(), emptyValue(), 0, -1)
    ctx.hooks.execExtension = testExtensionDecline
    check runInterpreter(ctx) == runReturn
    check asInt32(ctx.result) == 7
    destroyExecContext(ctx)
    destroyCodeBlock(cb)
    destroyUnlinkedCode(unlinked)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "dynamic fused jump: declined relation is unhandled":
    let rt = newRuntime()
    let frame = allocFrame(rt, 6)
    setFrameSlot(frame, 0, boolValue(true))
    setFrameSlot(frame, 1, boolValue(false))
    var ins: array[3, Instr]
    ins[0].op = opNop; ins[0].site = 0
    ins[1].op = opJumpIfLt; ins[1].dst = 2; ins[1].a = 0; ins[1].b = 1
    ins[1].imm = 2; ins[1].flags = instrFlagDynFallback; ins[1].site = 1
    ins[2].op = opReturn; ins[2].a = 0; ins[2].site = 2
    let unlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr ins[0]), 3, 0, 6)
    let cb = newCodeBlock(18, unlinked)
    let ctx = newExecContext(rt, cb, frame, 0, emptyValue(), emptyValue(), 0, -1)
    ctx.hooks.execExtension = testExtensionDecline
    check runInterpreter(ctx) == runUnhandledOp
    destroyExecContext(ctx)
    destroyCodeBlock(cb)
    destroyUnlinkedCode(unlinked)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "nested call returns through caller":
    let rt = newRuntime()
    var calleeIns: array[3, Instr]
    calleeIns[0].op = opLoadInt32; calleeIns[0].dst = 1; calleeIns[0].imm = 1; calleeIns[0].site = 0
    calleeIns[1].op = opAddInt32; calleeIns[1].dst = 0; calleeIns[1].a = 0; calleeIns[1].b = 1; calleeIns[1].site = 1
    calleeIns[2].op = opReturn; calleeIns[2].a = 0; calleeIns[2].site = 2
    let calleeUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr calleeIns[0]), 3, 1, 2)
    let calleeBlock = newCodeBlock(20, calleeUnlinked)
    check registerCodeBlockWithRuntime(rt, calleeBlock) >= 0
    check findCodeBlock(rt, 20) == calleeBlock
    let fn = newFunctionForCode(rt, calleeBlock)
    check kindOfCell(fn) == cellFunction
    check functionCodeId(fn) == 20
    check codeBlockOfFunction(rt, fn) == calleeBlock

    var callerConsts: array[1, Value]
    callerConsts[0] = fn
    var callerIns: array[4, Instr]
    callerIns[0].op = opLoadConst; callerIns[0].dst = 0; callerIns[0].imm = 0; callerIns[0].site = 0
    callerIns[1].op = opLoadInt32; callerIns[1].dst = 1; callerIns[1].imm = 41; callerIns[1].site = 1
    callerIns[2].op = opCall; callerIns[2].dst = 2; callerIns[2].a = 0; callerIns[2].b = 1; callerIns[2].imm = 1; callerIns[2].site = 2
    callerIns[3].op = opReturn; callerIns[3].a = 2; callerIns[3].site = 3
    let callerUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr callerIns[0]), 4, 0, 3)
    let callerBlock = newCodeBlock(21, callerUnlinked,
      cast[ptr UncheckedArray[Value]](addr callerConsts[0]), 1, rt)
    let callerFrame = allocFrame(rt, 3)
    let ctx = newExecContext(rt, callerBlock, callerFrame, 0, emptyValue(), emptyValue(), 0, -1)
    check runInterpreter(ctx) == runReturn
    check asInt32(ctx.result) == 42
    check ctx.child == nil
    check feedbackAt(callerBlock, 2).call.samples == 1
    check feedbackAt(calleeBlock, 1).binaryArith.samples == 1
    destroyExecContext(ctx)
    destroyCodeBlock(callerBlock, rt)
    destroyUnlinkedCode(callerUnlinked)
    destroyCodeBlock(calleeBlock, rt)
    destroyUnlinkedCode(calleeUnlinked)
    freeFrame(rt, callerFrame)
    destroyRuntime(rt)

  test "host function cells dispatch through opCall":
    proc hostInc(ctx: pointer, rt: Runtime, thisValue: Value,
        args: ptr UncheckedArray[Value], argc: int32,
        outValue: ptr Value): cint {.cdecl.} =
      discard thisValue
      if argc != 1 or args == nil or not isInt32(args[0]):
        return 0
      outValue[] = int32Value(asInt32(args[0]) + 1)
      1
    let rt = newRuntime()
    let fn = newHostFunctionValue(rt, nil, cast[pointer](hostInc))
    check kindOfCell(fn) == cellFunction
    check functionCell(fn).hostFn == cast[pointer](hostInc)
    var callerConsts: array[1, Value]
    callerConsts[0] = fn
    var callerIns: array[4, Instr]
    callerIns[0].op = opLoadConst; callerIns[0].dst = 0; callerIns[0].imm = 0; callerIns[0].site = 0
    callerIns[1].op = opLoadInt32; callerIns[1].dst = 1; callerIns[1].imm = 41; callerIns[1].site = 1
    callerIns[2].op = opCall; callerIns[2].dst = 2; callerIns[2].a = 0; callerIns[2].b = 1; callerIns[2].imm = 1; callerIns[2].site = 2
    callerIns[3].op = opReturn; callerIns[3].a = 2; callerIns[3].site = 3
    let callerUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr callerIns[0]), 4, 0, 3)
    let callerBlock = newCodeBlock(22, callerUnlinked,
      cast[ptr UncheckedArray[Value]](addr callerConsts[0]), 1, rt)
    let callerFrame = allocFrame(rt, 3)
    let ctx = newExecContext(rt, callerBlock, callerFrame, 0, emptyValue(), emptyValue(), 0, -1)
    check runInterpreter(ctx) == runReturn
    check asInt32(ctx.result) == 42
    destroyExecContext(ctx)
    destroyCodeBlock(callerBlock, rt)
    destroyUnlinkedCode(callerUnlinked)
    freeFrame(rt, callerFrame)
    destroyRuntime(rt)

  test "host hook reenters via callFunctionValue":
    # Caller loads a function value + arg, calls a host proc, and the
    # host invokes the function reentrantly on the current context.
    var seenCtx: ExecContext = nil
    proc callbackHost(ctxPtr: pointer, rt: Runtime, callee: Value,
        args: ptr UncheckedArray[Value], argc: int32,
        outValue: ptr Value): cint {.cdecl.} =
      discard callee
      check argc == 2
      let parent = currentExecContext(rt)
      seenCtx = parent
      check parent != nil
      let (result, status) = callFunctionValue(parent, args[0],
        [args[1]])
      outValue[] = result
      if status == runUncaughtThrow:
        return 2 # hostCallThrow: vm raises into the caller
      if status == runReturn or status == runDone:
        return 1
      return 0
    let rt = newRuntime()
    var calleeIns: array[3, Instr]
    calleeIns[0].op = opLoadInt32; calleeIns[0].dst = 1; calleeIns[0].imm = 100; calleeIns[0].site = 0
    calleeIns[1].op = opAddInt32; calleeIns[1].dst = 0; calleeIns[1].a = 0; calleeIns[1].b = 1; calleeIns[1].site = 1
    calleeIns[2].op = opReturn; calleeIns[2].a = 0; calleeIns[2].site = 2
    let calleeUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr calleeIns[0]), 3, 1, 2)
    let calleeBlock = newCodeBlock(30, calleeUnlinked)
    discard registerCodeBlockWithRuntime(rt, calleeBlock)
    let fn = newFunctionForCode(rt, calleeBlock)
    var throwIns: array[2, Instr]
    throwIns[0].op = opLoadInt32; throwIns[0].dst = 0; throwIns[0].imm = 77; throwIns[0].site = 0
    throwIns[1].op = opThrow; throwIns[1].a = 0; throwIns[1].site = 1
    let throwUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr throwIns[0]), 2, 0, 1)
    let throwBlock = newCodeBlock(31, throwUnlinked)
    discard registerCodeBlockWithRuntime(rt, throwBlock)
    let throwFn = newFunctionForCode(rt, throwBlock)
    # Outside a run there is no current context and calls fail closed.
    check currentExecContext(rt) == nil
    check callFunctionValue(nil, fn, [int32Value(1)]).status == runError
    proc runCaller(f: Value, arg: int32): tuple[status: int32, result: Value] =
      var consts: array[1, Value]
      consts[0] = f
      var ins: array[5, Instr]
      ins[0].op = opLoadConst; ins[0].dst = 0; ins[0].imm = 0; ins[0].site = 0
      ins[1].op = opLoadInt32; ins[1].dst = 1; ins[1].imm = arg; ins[1].site = 1
      ins[2].op = opCallHost; ins[2].dst = 2; ins[2].a = 0; ins[2].b = 0; ins[2].imm = 2; ins[2].site = 2
      ins[3].op = opReturn; ins[3].a = 2; ins[3].site = 3
      ins[4].op = opHalt; ins[4].site = 4
      let unlinked = newUnlinkedCode(
        cast[ptr UncheckedArray[Instr]](addr ins[0]), 5, 0, 3)
      let blk = newCodeBlock(32, unlinked,
        cast[ptr UncheckedArray[Value]](addr consts[0]), 1, rt)
      let frame = allocFrame(rt, 3)
      let ctx = newExecContext(rt, blk, frame, 0, emptyValue(), emptyValue(), 0, -1)
      ctx.hooks.callHost = callbackHost
      let status = runInterpreter(ctx)
      let res = ctx.result
      check seenCtx == ctx
      check currentExecContext(rt) == nil
      destroyExecContext(ctx)
      destroyCodeBlock(blk, rt)
      destroyUnlinkedCode(unlinked)
      freeFrame(rt, frame)
      (status, res)
    let (st1, res1) = runCaller(fn, 41)
    check st1 == runReturn
    check asInt32(res1) == 141
    let (st2, res2) = runCaller(throwFn, 0)
    check st2 == runUncaughtThrow
    check asInt32(res2) == 77
    destroyCodeBlock(calleeBlock, rt)
    destroyUnlinkedCode(calleeUnlinked)
    destroyCodeBlock(throwBlock, rt)
    destroyUnlinkedCode(throwUnlinked)
    destroyRuntime(rt)

  test "nested call tier check resumes child":
    let rt = newRuntime()
    var calleeIns: array[3, Instr]
    calleeIns[0].op = opLoopHint; calleeIns[0].imm = thresholdForBaseline; calleeIns[0].site = 0
    calleeIns[1].op = opLoadInt32; calleeIns[1].dst = 0; calleeIns[1].imm = 9; calleeIns[1].site = 1
    calleeIns[2].op = opReturn; calleeIns[2].a = 0; calleeIns[2].site = 2
    let calleeUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr calleeIns[0]), 3, 0, 1)
    let calleeBlock = newCodeBlock(22, calleeUnlinked)
    discard registerCodeBlockWithRuntime(rt, calleeBlock)
    let fn = newFunctionForCode(rt, calleeBlock)
    var callerConsts: array[1, Value]
    callerConsts[0] = fn
    var callerIns: array[3, Instr]
    callerIns[0].op = opLoadConst; callerIns[0].dst = 0; callerIns[0].imm = 0; callerIns[0].site = 0
    callerIns[1].op = opCall; callerIns[1].dst = 1; callerIns[1].a = 0; callerIns[1].b = 0; callerIns[1].imm = 0; callerIns[1].site = 1
    callerIns[2].op = opReturn; callerIns[2].a = 1; callerIns[2].site = 2
    let callerUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr callerIns[0]), 3, 0, 2)
    let callerBlock = newCodeBlock(23, callerUnlinked,
      cast[ptr UncheckedArray[Value]](addr callerConsts[0]), 1, rt)
    let callerFrame = allocFrame(rt, 2)
    let ctx = newExecContext(rt, callerBlock, callerFrame, 0, emptyValue(), emptyValue(), 0, -1)
    check runInterpreter(ctx) == runTierCheck
    check ctx.child != nil
    check runInterpreter(ctx) == runReturn
    check asInt32(ctx.result) == 9
    check ctx.child == nil
    destroyExecContext(ctx)
    destroyCodeBlock(callerBlock, rt)
    destroyUnlinkedCode(callerUnlinked)
    destroyCodeBlock(calleeBlock, rt)
    destroyUnlinkedCode(calleeUnlinked)
    freeFrame(rt, callerFrame)
    destroyRuntime(rt)

  test "nested throw unwinds to caller handler":
    let rt = newRuntime()
    var calleeIns: array[2, Instr]
    calleeIns[0].op = opLoadInt32; calleeIns[0].dst = 0; calleeIns[0].imm = 77; calleeIns[0].site = 0
    calleeIns[1].op = opThrow; calleeIns[1].a = 0; calleeIns[1].site = 1
    let calleeUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr calleeIns[0]), 2, 0, 1)
    let calleeBlock = newCodeBlock(24, calleeUnlinked)
    discard registerCodeBlockWithRuntime(rt, calleeBlock)
    let fn = newFunctionForCode(rt, calleeBlock)
    var callerConsts: array[1, Value]
    callerConsts[0] = fn
    var callerIns: array[4, Instr]
    callerIns[0].op = opLoadConst; callerIns[0].dst = 0; callerIns[0].imm = 0; callerIns[0].site = 0
    callerIns[1].op = opCall; callerIns[1].dst = 1; callerIns[1].a = 0; callerIns[1].b = 0; callerIns[1].imm = 0; callerIns[1].site = 1
    callerIns[2].op = opLoadInt32; callerIns[2].dst = 2; callerIns[2].imm = 1; callerIns[2].site = 2
    callerIns[3].op = opReturn; callerIns[3].a = 3; callerIns[3].site = 3
    let callerUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr callerIns[0]), 4, 0, 4)
    let callerBlock = newCodeBlock(25, callerUnlinked,
      cast[ptr UncheckedArray[Value]](addr callerConsts[0]), 1, rt)
    let callerFrame = allocFrame(rt, 4)
    let handlers = newHandlerStack(2)
    pushHandler(handlers, Handler(catchPc: 3, catchSlot: 3, frameDepth: 0,
      stackDepth: 0, codeId: callerBlock.id))
    let ctx = newExecContext(rt, callerBlock, callerFrame, 0, emptyValue(), emptyValue(), 0, -1)
    ctx.handlers = handlers
    check runInterpreter(ctx) == runReturn
    check asInt32(ctx.result) == 77
    check handlerCount(handlers) == 0
    check ctx.child == nil
    destroyExecContext(ctx)
    destroyHandlerStack(handlers)
    destroyCodeBlock(callerBlock, rt)
    destroyUnlinkedCode(callerUnlinked)
    destroyCodeBlock(calleeBlock, rt)
    destroyUnlinkedCode(calleeUnlinked)
    freeFrame(rt, callerFrame)
    destroyRuntime(rt)

  test "property inline cache learns own offset":
    let rt = newRuntime()
    let xKey = internKeyZ(rt, "x")
    let obj = newObjectValue(rt)
    discard objectAddProperty(rt, obj, xKey, int32Value(42))
    var consts: array[1, Value]
    consts[0] = obj
    var ins: array[9, Instr]
    ins[0].op = opLoadConst; ins[0].dst = 0; ins[0].imm = 0; ins[0].site = 0
    ins[1].op = opLoadInt32; ins[1].dst = 2; ins[1].imm = 0; ins[1].site = 1
    ins[2].op = opLoadInt32; ins[2].dst = 3; ins[2].imm = 1; ins[2].site = 2
    ins[3].op = opLoadInt32; ins[3].dst = 4; ins[3].imm = 3; ins[3].site = 3
    ins[4].op = opGetProperty; ins[4].dst = 1; ins[4].a = 0; ins[4].key = xKey; ins[4].site = 4
    ins[5].op = opAddInt32; ins[5].dst = 2; ins[5].a = 2; ins[5].b = 3; ins[5].site = 5
    ins[6].op = opLt; ins[6].dst = 5; ins[6].a = 2; ins[6].b = 4; ins[6].site = 6
    ins[7].op = opJumpIfTrue; ins[7].a = 5; ins[7].imm = 4; ins[7].site = 7
    ins[8].op = opReturn; ins[8].a = 1; ins[8].site = 8
    let unlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr ins[0]), 9, 0, 6)
    let cb = newCodeBlock(30, unlinked,
      cast[ptr UncheckedArray[Value]](addr consts[0]), 1, rt)
    let frame = allocFrame(rt, 6)
    let ctx = newExecContext(rt, cb, frame, 0, emptyValue(), emptyValue(), 0, -1)
    check runInterpreter(ctx) == runReturn
    check asInt32(ctx.result) == 42
    check feedbackAt(cb, 4).propIcMisses == 1
    check feedbackAt(cb, 4).propIcHits == 2
    check feedbackAt(cb, 4).propIcShape == objectShapeId(obj)
    destroyExecContext(ctx)
    destroyCodeBlock(cb, rt)
    destroyUnlinkedCode(unlinked)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "call inline cache learns monomorphic target":
    let rt = newRuntime()
    var calleeIns: array[3, Instr]
    calleeIns[0].op = opLoadInt32; calleeIns[0].dst = 1; calleeIns[0].imm = 1; calleeIns[0].site = 0
    calleeIns[1].op = opAddInt32; calleeIns[1].dst = 0; calleeIns[1].a = 0; calleeIns[1].b = 1; calleeIns[1].site = 1
    calleeIns[2].op = opReturn; calleeIns[2].a = 0; calleeIns[2].site = 2
    let calleeUnlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr calleeIns[0]), 3, 1, 2)
    let calleeBlock = newCodeBlock(31, calleeUnlinked)
    discard registerCodeBlockWithRuntime(rt, calleeBlock)
    let fn = newFunctionForCode(rt, calleeBlock)
    var consts: array[1, Value]
    consts[0] = fn
    var ins: array[10, Instr]
    ins[0].op = opLoadConst; ins[0].dst = 0; ins[0].imm = 0; ins[0].site = 0
    ins[1].op = opLoadInt32; ins[1].dst = 1; ins[1].imm = 40; ins[1].site = 1
    ins[2].op = opLoadInt32; ins[2].dst = 3; ins[2].imm = 0; ins[2].site = 2
    ins[3].op = opLoadInt32; ins[3].dst = 4; ins[3].imm = 1; ins[3].site = 3
    ins[4].op = opLoadInt32; ins[4].dst = 5; ins[4].imm = 2; ins[4].site = 4
    ins[5].op = opCall; ins[5].dst = 2; ins[5].a = 0; ins[5].b = 1; ins[5].imm = 1; ins[5].site = 5
    ins[6].op = opAddInt32; ins[6].dst = 3; ins[6].a = 3; ins[6].b = 4; ins[6].site = 6
    ins[7].op = opLt; ins[7].dst = 6; ins[7].a = 3; ins[7].b = 5; ins[7].site = 7
    ins[8].op = opJumpIfTrue; ins[8].a = 6; ins[8].imm = 5; ins[8].site = 8
    ins[9].op = opReturn; ins[9].a = 2; ins[9].site = 9
    let unlinked = newUnlinkedCode(
      cast[ptr UncheckedArray[Instr]](addr ins[0]), 10, 0, 7)
    let cb = newCodeBlock(32, unlinked,
      cast[ptr UncheckedArray[Value]](addr consts[0]), 1, rt)
    let frame = allocFrame(rt, 7)
    let ctx = newExecContext(rt, cb, frame, 0, emptyValue(), emptyValue(), 0, -1)
    check runInterpreter(ctx) == runReturn
    check asInt32(ctx.result) == 41
    check feedbackAt(cb, 5).callIcHits == 1
    check feedbackAt(cb, 5).callIcCodeId == 31
    destroyExecContext(ctx)
    destroyCodeBlock(cb, rt)
    destroyUnlinkedCode(unlinked)
    destroyCodeBlock(calleeBlock, rt)
    destroyUnlinkedCode(calleeUnlinked)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "utf16 string cells":
    let rt = newRuntime()
    let frame = allocFrame(rt, 2)
    var units: array[3, uint16] = [65'u16, 233'u16, 8364'u16]
    let text = newStringUtf16(rt, cast[ptr UncheckedArray[uint16]](addr units[0]), 3)
    setFrameSlot(frame, 0, text)
    check stringLength(text) == 3
    check stringEncoding(text) == stringUtf16Encoding
    check stringUnitAt(text, 0) == 65
    check stringUnitAt(text, 2) == 8364
    check not stringEquals(text, newStringValueZ(rt, "A"))
    var units2: array[3, uint16] = [65'u16, 233'u16, 8364'u16]
    let text2 = newStringUtf16(rt, cast[ptr UncheckedArray[uint16]](addr units2[0]), 3)
    setFrameSlot(frame, 1, text2)
    check stringEquals(text, text2)
    discard collectGarbage(rt)
    check stringUnitAt(frameSlot(frame, 0), 2) == 8364
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "empty strings are falsy (flat and rope)":
    let rt = newRuntime()
    check not isTruthyValue(newStringValueZ(rt, ""))
    check isTruthyValue(newStringValueZ(rt, "x"))
    check not isTruthyValue(stringConcat(rt, newStringValueZ(rt, ""),
      newStringValueZ(rt, "")))
    check isTruthyValue(stringConcat(rt, newStringValueZ(rt, ""),
      newStringValueZ(rt, "y")))
    check not isTruthyValue(newStringUtf16(rt, nil, 0))
    destroyRuntime(rt)

  test "rope strings concatenate lazily and survive collection":
    let rt = newRuntime()
    let frame = allocFrame(rt, 4)
    let ropeRoot = pushRoot(rt, newStringValueZ(rt, "ab"))
    for i in 0 ..< 500:
      let piece = newStringValueZ(rt, "c")
      setRoot(rt, ropeRoot, stringConcat(rt, rootAt(rt, ropeRoot), piece))
    let rope = rootAt(rt, ropeRoot)
    setFrameSlot(frame, 0, rope)
    check stringLength(rope) == 502
    check stringUnitAt(rope, 0) == 97
    check stringUnitAt(rope, 501) == 99
    var expected: array[502, char]
    expected[0] = 'a'
    expected[1] = 'b'
    for i in 2 ..< 502:
      expected[i] = 'c'
    let expectedFlat = newStringValue(rt,
      cast[ptr UncheckedArray[char]](addr expected[0]), expected.len)
    setFrameSlot(frame, 1, expectedFlat)
    discard collectGarbage(rt)
    check stringEquals(frameSlot(frame, 0), frameSlot(frame, 1))
    check stringHash(rope) == stringHash(expectedFlat)
    let flat = flattenString(rt, frameSlot(frame, 0))
    setFrameSlot(frame, 2, flat)
    check stringLength(flat) == 502
    check stringUnitAt(flat, 501) == 99
    check stringEquals(flat, frameSlot(frame, 1))
    discard collectGarbage(rt)
    check stringUnitAt(frameSlot(frame, 2), 0) == 97
    discard popRoot(rt)
    var euro: array[1, uint16] = [8364'u16]
    let euroText = newStringUtf16(rt,
      cast[ptr UncheckedArray[uint16]](addr euro[0]), 1)
    let mixed = stringConcat(rt, newStringValueZ(rt, "A"), euroText)
    setFrameSlot(frame, 3, mixed)
    check stringLength(mixed) == 2
    check stringEncoding(mixed) == stringUtf16Encoding
    check stringUnitAt(mixed, 1) == 8364
    check stringEquals(mixed, flattenString(rt, mixed))
    check singleCharString(rt, 65) == singleCharString(rt, 65)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "string builders grow, promote to UTF-16, freeze, and collect":
    let rt = newRuntime()
    let frame = allocFrame(rt, 4)
    let builder = newBuilder(rt, newStringValueZ(rt, "ab"))
    setFrameSlot(frame, 0, builder)
    check kindOfCell(builder) == cellBuilder
    check builderLength(builder) == 2
    let piece = newStringValueZ(rt, "c")
    setFrameSlot(frame, 1, piece)
    check builderAppend(rt, builder, piece)
    check builderLength(builder) == 3
    let rope = stringConcat(rt, piece, piece)
    setFrameSlot(frame, 2, rope)
    check builderAppend(rt, builder, rope)
    check builderLength(builder) == 5
    let frozen = builderFreeze(rt, builder)
    setFrameSlot(frame, 3, frozen)
    check stringLength(frozen) == 5
    check stringEquals(frozen, newStringValueZ(rt, "abccc"))
    check builderAppend(rt, builder, newStringValueZ(rt, "!"))
    let frozen2 = builderFreeze(rt, builder)
    check stringEquals(frozen2, newStringValueZ(rt, "abccc!"))
    check stringLength(frameSlot(frame, 3)) == 5
    var alphaUnits: array[1, uint16] = [945'u16]
    let alpha = newStringUtf16(rt,
      cast[ptr UncheckedArray[uint16]](addr alphaUnits[0]), 1)
    check builderAppend(rt, builder, alpha)
    let frozenUtf16 = builderFreeze(rt, builder)
    setFrameSlot(frame, 3, frozenUtf16)
    check stringEncoding(frozenUtf16) == stringUtf16Encoding
    check stringLength(frozenUtf16) == 7
    check stringUnitAt(frozenUtf16, 0) == 97
    check stringUnitAt(frozenUtf16, 6) == 945
    check stringHash(frozenUtf16) == stringHash(frozenUtf16)
    discard collectGarbage(rt)
    check stringUnitAt(frameSlot(frame, 3), 6) == 945
    setFrameSlot(frame, 0, emptyValue())
    discard collectGarbage(rt)
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "runtime modules isolate globals and trace namespace values":
    let rt = newRuntime()
    let m0 = findRuntimeModule(rt, 0'u32)
    check m0 != nil
    check m0.globalCount == int32(globalSlotCount)
    setGlobalSlot(rt, 0, int32Value(1))
    let m1 = ensureRuntimeModule(rt, 1'u32, 2)
    check m1 != nil
    setModuleGlobal(m1, 0, int32Value(2))
    setModuleGlobal(m1, 1, newStringValueZ(rt, "module-one"))
    setModuleNamespace(m1, newStringValueZ(rt, "namespace"))
    setModuleInitState(m1, 2)
    check globalSlot(rt, 0) == int32Value(1)
    check moduleGlobal(m1, 0) == int32Value(2)
    discard collectGarbage(rt)
    check stringEquals(moduleGlobal(m1, 1),
      newStringValueZ(rt, "module-one"))
    check stringEquals(moduleNamespace(m1),
      newStringValueZ(rt, "namespace"))
    check moduleInitState(m1) == 2
    let grown = ensureRuntimeModule(rt, 1'u32, 4)
    check grown == m1
    check moduleGlobal(m1, 0) == int32Value(2)
    check stringEquals(moduleGlobal(m1, 1),
      newStringValueZ(rt, "module-one"))
    check moduleGlobal(m1, 3) == emptyValue()
    let m2 = ensureRuntimeModule(rt, 2'u32, 1)
    check moduleGlobal(m2, 0) == emptyValue()
    check moduleNamespace(m2) == emptyValue()
    destroyRuntime(rt)

  test "setObjectPrototype preserves own slots and links prototype":
    let rt = newRuntime()
    let proto = newObjectValue(rt)
    let protoKey = internKeyZ(rt, "greeting")
    discard objectAddProperty(rt, proto, protoKey, newStringValueZ(rt, "hi"))
    let obj = newObjectValue(rt)
    let ownKey = internKeyZ(rt, "name")
    discard objectAddProperty(rt, obj, ownKey, newStringValueZ(rt, "ada"))
    check objectLookup(rt, obj, protoKey).found == false
    setObjectPrototype(rt, obj, proto)
    check shapePrototype(rt, objectShapeId(obj)) == proto
    check stringEquals(objectGet(obj, 0), newStringValueZ(rt, "ada"))
    let own = objectLookupOwn(rt, obj, ownKey)
    check own.found
    check stringEquals(own.value, newStringValueZ(rt, "ada"))
    let inherited = objectLookup(rt, obj, protoKey)
    check inherited.found
    check stringEquals(inherited.value, newStringValueZ(rt, "hi"))
    destroyRuntime(rt)

  test "large cells use the large allocation path":
    let rt = newRuntime()
    let rootIdx = pushRoot(rt, emptyValue())
    var data: array[5000, char]
    for i in 0 ..< data.len:
      data[i] = char(65 + (i mod 26))
    let big = newStringValue(rt, cast[ptr UncheckedArray[char]](addr data[0]), data.len)
    setRoot(rt, rootIdx, big)
    check stringLength(big) == 5000
    check stringByteAt(big, 4999) == data[4999]
    discard collectGarbage(rt)
    check stringByteAt(rootAt(rt, rootIdx), 0) == 'A'
    discard popRoot(rt)
    discard collectGarbage(rt)
    destroyRuntime(rt)

suite "arena gc policy":
  test "committed bytes track pages, peaks, and large-cell churn":
    let rt = newRuntime()
    check heapStats(rt).committedBytes == 0
    check heapStats(rt).heapBytes == 0
    check heapStats(rt).gcKind == gcMarkSweep
    discard newStringValueZ(rt, "page opener")
    let s1 = heapStats(rt)
    check s1.committedBytes == pageSize
    check s1.heapBytes > 0
    check s1.peakCommittedBytes == pageSize
    check s1.peakHeapBytes >= s1.heapBytes
    # Unrooted garbage collects: heapBytes drops, the page is retained.
    discard collectGarbage(rt)
    let s2 = heapStats(rt)
    check s2.committedBytes == pageSize
    check s2.heapBytes == 0
    check s2.peakHeapBytes == s1.peakHeapBytes
    check s2.peakCommittedBytes == pageSize
    # A large cell grows both counters by its rounded size and
    # releases committed bytes when swept.
    var data: array[5000, char]
    for i in 0 ..< data.len:
      data[i] = 'A'
    discard newStringValue(rt, cast[ptr UncheckedArray[char]](addr data[0]),
      data.len)
    let s3 = heapStats(rt)
    check s3.committedBytes > pageSize
    check s3.committedBytes - s2.committedBytes ==
      s3.heapBytes - s2.heapBytes
    check s3.peakCommittedBytes == s3.committedBytes
    discard collectGarbage(rt)
    let s4 = heapStats(rt)
    check s4.committedBytes == pageSize
    check s4.heapBytes == 0
    check s4.peakCommittedBytes == s3.peakCommittedBytes
    destroyRuntime(rt)

  test "setGcMode selects arena only on a fresh runtime":
    let rt = newRuntime()
    check setGcMode(rt, gcArena, 0)
    check rt.gcKind == gcArena
    check rt.arenaThresholdBytes == defaultArenaThresholdBytes
    check rt.nextGcBytes == defaultArenaThresholdBytes
    destroyRuntime(rt)

    let rt2 = newRuntime()
    discard newStringValueZ(rt2, "too late")
    check not setGcMode(rt2, gcArena, 4096)
    check rt2.gcKind == gcMarkSweep
    check rt2.nextGcBytes == initialGcThreshold
    destroyRuntime(rt2)

  test "arena defers collection, flips one-way, live data survives":
    let rt = newRuntime()
    check setGcMode(rt, gcArena, 512 * 1024)
    let rootIdx = pushRoot(rt, newStringValueZ(rt, "alive"))
    var buf: array[512, char]
    for i in 0 ..< buf.len:
      buf[i] = 'x'
    let bufPtr = cast[ptr UncheckedArray[char]](addr buf[0])
    # ~192 KiB of unrooted churn stays under both projections
    # (heapBytes and committedBytes): no collection runs.
    for i in 0 ..< 192:
      discard newStringValue(rt, bufPtr, buf.len)
    var stats = heapStats(rt)
    check stats.gcKind == gcArena
    check stats.collections == 0
    check stats.heapBytes > 190 * 1024
    check stats.committedBytes == 5 * pageSize
    check stats.peakCommittedBytes == stats.committedBytes
    # Churn past the threshold: one-way flip plus exactly one collect.
    for i in 0 ..< 400:
      discard newStringValue(rt, bufPtr, buf.len)
    stats = heapStats(rt)
    check stats.gcKind == gcMarkSweep
    check stats.collections == 1
    check stringEquals(rootAt(rt, rootIdx), newStringValueZ(rt, "alive"))
    # Soft cutoff, not a hard cap: the heap grows past the former
    # arena threshold again under mark-sweep without flipping back.
    for i in 0 ..< 600:
      discard newStringValue(rt, bufPtr, buf.len)
    stats = heapStats(rt)
    check stats.gcKind == gcMarkSweep
    check stats.collections == 1
    check stats.heapBytes > 512 * 1024
    check stringEquals(rootAt(rt, rootIdx), newStringValueZ(rt, "alive"))
    discard popRoot(rt)
    destroyRuntime(rt)

  test "arena rope refill projection flips at the page-opening refill":
    let rt = newRuntime()
    check setGcMode(rt, gcArena, pageSize)
    # 960 pops: refills carve inside the first rope page (capacity
    # 1023 blocks), so neither projection crosses the threshold.
    for i in 0 ..< 960:
      discard allocRopeCell(rt)
    var stats = heapStats(rt)
    check stats.gcKind == gcArena
    check stats.collections == 0
    check stats.committedBytes == pageSize
    check stats.heapBytes == 960 * ropeCellSize
    # The next refill would open a second page: projection crosses,
    # the runtime flips and collects before any page is opened, and
    # the pending allocation pops a just-swept block instead.
    discard allocRopeCell(rt)
    stats = heapStats(rt)
    check stats.gcKind == gcMarkSweep
    check stats.collections == 1
    check stats.committedBytes == pageSize
    check stats.heapBytes == ropeCellSize
    destroyRuntime(rt)

  test "arena large allocation crossing flips, live large cell intact":
    let rt = newRuntime()
    check setGcMode(rt, gcArena, 64 * 1024)
    var data: array[8192, char]
    for i in 0 ..< data.len:
      data[i] = 'B'
    let rootIdx = pushRoot(rt, emptyValue())
    let big = newStringValue(rt, cast[ptr UncheckedArray[char]](addr data[0]),
      data.len)
    setRoot(rt, rootIdx, big)
    var buf: array[512, char]
    for i in 0 ..< buf.len:
      buf[i] = 'y'
    let bufPtr = cast[ptr UncheckedArray[char]](addr buf[0])
    for i in 0 ..< 100:
      discard newStringValue(rt, bufPtr, buf.len)
    let stats = heapStats(rt)
    check stats.gcKind == gcMarkSweep
    check stats.collections >= 1
    check stringLength(rootAt(rt, rootIdx)) == 8192
    check stringByteAt(rootAt(rt, rootIdx), 0) == 'B'
    check stringByteAt(rootAt(rt, rootIdx), 8191) == 'B'
    discard popRoot(rt)
    destroyRuntime(rt)
