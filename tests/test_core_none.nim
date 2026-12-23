# Standalone core guard.
#
# Run with:
#   clue test test_core_none --mm:none
#
# This file intentionally avoids unittest so the same core can be checked in
# a binary built without Nim GC or reference counting.

import vancode

doAssert isInt32(int32Value(-99))
doAssert asInt32(int32Value(-99)) == -99
doAssert isDouble(doubleValue(3.25))
doAssert asDouble(doubleValue(3.25)) == 3.25
doAssert isBool(trueValue())
doAssert asBool(trueValue())
doAssert not asBool(falseValue())
doAssert isNullOrUndefined(nullValue())
doAssert isNullOrUndefined(undefinedValue())

let rt = newRuntime()
let frame = allocFrame(rt, 3)
let text = newStringValueZ(rt, "owned")
let arr = newArrayValue(rt, 2)
let objKey = internKeyZ(rt, "owned")
let objShape = transitionShape(rt, emptyShape(rt), objKey)
let obj = newObjectValue(rt, objShape)

setFrameSlot(frame, 0, arr)
setFrameSlot(frame, 1, obj)
arrayPush(arr, text)
objectSet(obj, 0, text)
doAssert objectLookupOwn(rt, obj, objKey).found
doAssert objectLookupOwn(rt, obj, objKey).value == text
discard newStringValueZ(rt, "garbage")

let stats = collectGarbage(rt)
doAssert stats.markedCells >= 3
doAssert stats.sweptCells >= 1
doAssert stringLength(text) == 5
doAssert stringEquals(arrayGet(arr, 0), text)
doAssert objectGet(obj, 0) == text

setFrameSlot(frame, 0, emptyValue())
setFrameSlot(frame, 1, emptyValue())
let stats2 = collectGarbage(rt)
doAssert stats2.sweptCells >= 2

let moduleOne = ensureRuntimeModule(rt, 1'u32, 2)
let moduleText = newStringValueZ(rt, "module-owned")
setModuleGlobal(moduleOne, 0, int32Value(11))
setModuleGlobal(moduleOne, 1, moduleText)
setModuleNamespace(moduleOne, moduleText)
setModuleInitState(moduleOne, 2)
doAssert globalSlot(rt, 0) == emptyValue()
doAssert moduleGlobal(moduleOne, 0) == int32Value(11)
discard collectGarbage(rt)
let expectedModuleText = newStringValueZ(rt, "module-owned")
doAssert stringEquals(moduleGlobal(moduleOne, 1), expectedModuleText)
doAssert stringEquals(moduleNamespace(moduleOne), expectedModuleText)
doAssert moduleInitState(moduleOne) == 2
doAssert ensureRuntimeModule(rt, 1'u32, 4) == moduleOne
doAssert moduleGlobal(moduleOne, 3) == emptyValue()

var tierState = initTierState(tierInterpreter, thresholdForBaseline)
doAssert not addExecution(tierState, thresholdForBaseline - 1)
doAssert addExecution(tierState, 1)
var optTier = initTierState(tierOptimizing, thresholdForOptimizing)
for i in 0 ..< int(optExitThreshold):
  noteOptExit(optTier)
doAssert optBackoffDue(optTier)
enterOptBackoff(optTier)
doAssert optTier.optDisabled
doAssert optTier.counter == -optBackoffBase
optTier.counter = -1
doAssert advanceOptBackoff(optTier)
doAssert not optTier.optDisabled
var codeInstrs: array[1, Instr]
codeInstrs[0].op = OpcodeId(1)
codeInstrs[0].dst = 0
let unlinkedCode = newUnlinkedCode(
  cast[ptr UncheckedArray[Instr]](addr codeInstrs[0]), 1, 0, 1)
let codeBlock = newCodeBlock(1, unlinkedCode)
recordSiteValue(codeBlock, 0, int32Value(1))
doAssert feedbackAt(codeBlock, 0).value.samples == 1
doAssert codeBlock.feedbackVersion > 1
recordSiteExit(codeBlock, 0, exitBadType)
doAssert exitCount(codeBlock.exits, exitBadType) == 1
doAssert not noteOptDeopt(codeBlock, 0, exitBadType)
doAssert optExitCountAt(codeBlock, 0) == 1
doAssert optExitKindAt(codeBlock, 0) == exitBadType
doAssert codeBlock.tier.optExits == 1
destroyCodeBlock(codeBlock)
destroyUnlinkedCode(unlinkedCode)

var runIns: array[4, Instr]
runIns[0].op = opLoadInt32; runIns[0].dst = 0; runIns[0].imm = 20; runIns[0].site = 0
runIns[1].op = opLoadInt32; runIns[1].dst = 1; runIns[1].imm = 22; runIns[1].site = 1
runIns[2].op = opAddInt32; runIns[2].dst = 2; runIns[2].a = 0; runIns[2].b = 1; runIns[2].site = 2
runIns[3].op = opReturn; runIns[3].a = 2; runIns[3].site = 3
let runUnlinked = newUnlinkedCode(
  cast[ptr UncheckedArray[Instr]](addr runIns[0]), 4, 0, 3)
let runBlock = newCodeBlock(2, runUnlinked)
let runFrame = allocFrame(rt, 3)
let runCtx = newExecContext(rt, runBlock, runFrame, 0, emptyValue(), emptyValue(), 0, -1)
doAssert runInterpreter(runCtx, 10) == runReturn
doAssert asInt32(runCtx.result) == 42
destroyExecContext(runCtx)
freeFrame(rt, runFrame)
destroyCodeBlock(runBlock)
destroyUnlinkedCode(runUnlinked)

let constText = newStringValueZ(rt, "constant")
var constIns: array[1, Instr]
constIns[0].op = opLoadConst; constIns[0].dst = 0; constIns[0].imm = 0; constIns[0].site = 0
var constVals: array[1, Value]
constVals[0] = constText
let constUnlinked = newUnlinkedCode(
  cast[ptr UncheckedArray[Instr]](addr constIns[0]), 1, 0, 1)
let constBlock = newCodeBlock(98, constUnlinked,
  cast[ptr UncheckedArray[Value]](addr constVals[0]), 1, rt)
discard collectGarbage(rt)
doAssert constantAt(constBlock, 0) == constText
doAssert stringLength(constantAt(constBlock, 0)) == 8
destroyCodeBlock(constBlock, rt)
destroyUnlinkedCode(constUnlinked)

var calleeIns: array[1, Instr]
calleeIns[0].op = opReturn; calleeIns[0].a = 0; calleeIns[0].site = 0
let calleeUnlinked = newUnlinkedCode(
  cast[ptr UncheckedArray[Instr]](addr calleeIns[0]), 1, 0, 1)
let calleeBlock = newCodeBlock(99, calleeUnlinked)
discard registerCodeBlockWithRuntime(rt, calleeBlock)
let fnValue = newFunctionForCode(rt, calleeBlock)
doAssert kindOfCell(fnValue) == cellFunction
doAssert codeBlockOfFunction(rt, fnValue) == calleeBlock
destroyCodeBlock(calleeBlock, rt)
destroyUnlinkedCode(calleeUnlinked)

var utf16Units: array[2, uint16] = [65'u16, 8364'u16]
let utf16Text = newStringUtf16(rt,
  cast[ptr UncheckedArray[uint16]](addr utf16Units[0]), 2)
doAssert stringLength(utf16Text) == 2
doAssert stringUnitAt(utf16Text, 1) == 8364
doAssert stringEncoding(utf16Text) == stringUtf16Encoding

# Rope string concatenation, lazy flattening, GC tracing, and UTF-16 mixing.
let ropeRoot = pushRoot(rt, newStringValueZ(rt, "ab"))
for i in 0 ..< 500:
  let piece = newStringValueZ(rt, "c")
  setRoot(rt, ropeRoot, stringConcat(rt, rootAt(rt, ropeRoot), piece))
let rope = rootAt(rt, ropeRoot)
doAssert stringLength(rope) == 502
doAssert stringUnitAt(rope, 0) == 97
doAssert stringUnitAt(rope, 501) == 99
var expected: array[502, char]
expected[0] = 'a'
expected[1] = 'b'
for i in 2 ..< 502:
  expected[i] = 'c'
let expectedFlat = newStringValue(rt,
  cast[ptr UncheckedArray[char]](addr expected[0]), expected.len)
let expectedRoot = pushRoot(rt, expectedFlat)
discard collectGarbage(rt)
doAssert stringEquals(rootAt(rt, ropeRoot), rootAt(rt, expectedRoot))
let ropeFlat = flattenString(rt, rootAt(rt, ropeRoot))
doAssert stringLength(ropeFlat) == 502
doAssert stringUnitAt(ropeFlat, 501) == 99
doAssert stringEquals(ropeFlat, rootAt(rt, expectedRoot))
discard popRoot(rt)
discard popRoot(rt)

# Rope children stay alive while only the rope is rooted.
let childA = newStringValueZ(rt, "left")
let childB = newStringValueZ(rt, "right")
let gcRopeRoot = pushRoot(rt, stringConcat(rt, childA, childB))
discard collectGarbage(rt)
doAssert stringEquals(rootAt(rt, gcRopeRoot), newStringValueZ(rt, "leftright"))
discard popRoot(rt)

# Mixed Latin-1 and UTF-16 concat promotes the result to UTF-16.
var euroUnit: array[1, uint16] = [8364'u16]
let euro = newStringUtf16(rt, cast[ptr UncheckedArray[uint16]](addr euroUnit[0]), 1)
let mixed = stringConcat(rt, newStringValueZ(rt, "A"), euro)
doAssert stringLength(mixed) == 2
doAssert stringEncoding(mixed) == stringUtf16Encoding
doAssert stringUnitAt(mixed, 0) == 65
doAssert stringUnitAt(mixed, 1) == 8364
var mixedUnits: array[2, uint16] = [65'u16, 8364'u16]
let mixedFlat = newStringUtf16(rt,
  cast[ptr UncheckedArray[uint16]](addr mixedUnits[0]), 2)
doAssert stringEquals(mixed, mixedFlat)
let mixedFlattened = flattenString(rt, mixed)
doAssert stringEncoding(mixedFlattened) == stringUtf16Encoding
doAssert stringUnitAt(mixedFlattened, 1) == 8364
doAssert stringEquals(mixedFlattened, mixedFlat)
doAssert singleCharString(rt, 65) == singleCharString(rt, 65)
doAssert stringUnitAt(singleCharString(rt, 65), 0) == 65

# String builder growth, UTF-16 promotion, freeze, and collection.
let builder = newBuilder(rt, newStringValueZ(rt, "ab"))
let builderRoot = pushRoot(rt, builder)
doAssert kindOfCell(rootAt(rt, builderRoot)) == cellBuilder
doAssert builderLength(rootAt(rt, builderRoot)) == 2
let cPiece = newStringValueZ(rt, "c")
doAssert builderAppend(rt, rootAt(rt, builderRoot), cPiece)
doAssert builderLength(rootAt(rt, builderRoot)) == 3
let ropePiece = stringConcat(rt, cPiece, cPiece)
doAssert builderAppend(rt, rootAt(rt, builderRoot), ropePiece)
doAssert builderLength(rootAt(rt, builderRoot)) == 5
let frozen = builderFreeze(rt, rootAt(rt, builderRoot))
doAssert stringLength(frozen) == 5
doAssert stringEquals(frozen, newStringValueZ(rt, "abccc"))
doAssert builderAppend(rt, rootAt(rt, builderRoot), newStringValueZ(rt, "!"))
let frozen2 = builderFreeze(rt, rootAt(rt, builderRoot))
doAssert stringEquals(frozen2, newStringValueZ(rt, "abccc!"))
doAssert stringLength(frozen) == 5
var alphaUnits: array[1, uint16] = [945'u16]
let alpha = newStringUtf16(rt, cast[ptr UncheckedArray[uint16]](addr alphaUnits[0]), 1)
doAssert builderAppend(rt, rootAt(rt, builderRoot), alpha)
let frozenUtf16 = builderFreeze(rt, rootAt(rt, builderRoot))
let frozenRoot = pushRoot(rt, frozenUtf16)
doAssert stringEncoding(frozenUtf16) == stringUtf16Encoding
doAssert stringLength(frozenUtf16) == 7
doAssert stringUnitAt(frozenUtf16, 0) == 97
doAssert stringUnitAt(frozenUtf16, 6) == 945
doAssert builderLength(rootAt(rt, builderRoot)) == 7
discard collectGarbage(rt)
doAssert stringUnitAt(rootAt(rt, frozenRoot), 6) == 945
discard popRoot(rt)
discard popRoot(rt)
discard collectGarbage(rt)
destroyRuntime(rt)
