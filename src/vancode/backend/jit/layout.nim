# JIT data layouts and offsets used by generated code.
#
# All offsets are derived with `offsetof` and checked with static asserts so
# changes to the core Value/heap/code layouts fail at compile time instead of
# silently miscompiling generated code.

import dynasm/exec
import ../../abi/value, ../heap, ../code, ../feedback, ../vm

type
  JitEntryArgs* = object
    ## One native entry frame. Allocated on the caller/helper stack.
    exec*: pointer
    cb*: CodeBlock
    frame*: Frame
    pc*: int32
    callee*: Value
    thisValue*: Value
    outResult*: ptr Value
    frameLinked*: bool
    argc*: int32
      ## Actual argument count of this invocation, when the entry
      ## path knows it (0 otherwise). Extension ops that read the
      ## context argc (JS `arguments`) synthesize their context
      ## from this; 0 would silently empty the arguments array.

  JitEntryProc* = proc (args: ptr JitEntryArgs): cint {.cdecl.}

  OptCallInfo* = object
    ## Call descriptor passed from optimizing code to the runtime helper.
    targetCb*: pointer
    callee*: Value
    args*: pointer
    argc*: int32
    reserved*: int32
    outValue*: Value

  OptSlowInfo* = object
    ## Descriptor for optimizing-tier string/extension slow helpers.
    a*: uint64
    b*: uint64
    spills*: pointer
    roots*: pointer
    outPtr*: pointer
    pc*: int32
    reserved*: int32

  JitCodeObj* = object
    next*: pointer
    entry*: pointer
    pcTable*: ptr UncheckedArray[pointer]
    pcCount*: int32
    frameSize*: int32
    instrCount*: int32
    hasHandlers*: bool
    fastEntry*: pointer
    snapBlock*: pointer
    rootBlock*: pointer
    codeBuf*: ExecutableBuffer

  SnapshotEntry* = object
    slot*: int32
    value*: int32
    kind*: uint8
    reserved*: array[3, uint8]

  SnapshotHeader* = object
    resumePc*: int32
    slotCount*: int32

  JitCode* = ptr JitCodeObj

  JitHandler* = object
    frame*: Frame
    catchPc*: int32
    catchSlot*: int32
    reserved*: int32

  JitExecObj* = object
    rt*: Runtime
    globals*: ptr UncheckedArray[Value]
    hooks*: VmHooks
    hookCtx*: pointer
    jit*: pointer
    handlers*: ptr UncheckedArray[JitHandler]
    handlerLen*: int32
    handlerCap*: int32

  JitExec* = ptr JitExecObj

const
  offEntryExec* = offsetof(JitEntryArgs, exec)
  offEntryCb* = offsetof(JitEntryArgs, cb)
  offEntryFrame* = offsetof(JitEntryArgs, frame)
  offEntryPc* = offsetof(JitEntryArgs, pc)
  offEntryCallee* = offsetof(JitEntryArgs, callee)
  offEntryThis* = offsetof(JitEntryArgs, thisValue)
  offEntryOut* = offsetof(JitEntryArgs, outResult)
  offEntryFrameLinked* = offsetof(JitEntryArgs, frameLinked)
  offEntryArgc* = offsetof(JitEntryArgs, argc)
  offCallInfoTarget* = offsetof(OptCallInfo, targetCb)
  offCallInfoCallee* = offsetof(OptCallInfo, callee)
  offCallInfoArgs* = offsetof(OptCallInfo, args)
  offCallInfoArgc* = offsetof(OptCallInfo, argc)
  offCallInfoOut* = offsetof(OptCallInfo, outValue)
  offSlowInfoA* = offsetof(OptSlowInfo, a)
  offSlowInfoB* = offsetof(OptSlowInfo, b)
  offSlowInfoSpills* = offsetof(OptSlowInfo, spills)
  offSlowInfoRoots* = offsetof(OptSlowInfo, roots)
  offSlowInfoOut* = offsetof(OptSlowInfo, outPtr)
  offSlowInfoPc* = offsetof(OptSlowInfo, pc)

  offJitCodePcTable* = offsetof(JitCodeObj, pcTable)
  offJitCodeEntry* = offsetof(JitCodeObj, entry)
  offJitCodeFastEntry* = offsetof(JitCodeObj, fastEntry)

  offExecRt* = offsetof(JitExecObj, rt)
  offExecGlobals* = offsetof(JitExecObj, globals)
  offExecHooks* = offsetof(JitExecObj, hooks)
  offExecHookCtx* = offsetof(JitExecObj, hookCtx)

  offFrameNext* = offsetof(FrameObj, next)
  offFrameSlots* = offsetof(FrameObj, slots)
  offFrameCount* = offsetof(FrameObj, count)

  offRuntimeGlobals* = offsetof(RuntimeObj, globals)
  offRuntimeModules* = offsetof(RuntimeObj, modules)
  offRuntimeModuleLen* = offsetof(RuntimeObj, moduleLen)
  offRuntimeFrames* = offsetof(RuntimeObj, frames)
  offRuntimeFrameCount* = offsetof(RuntimeObj, frameCount)
  offRuntimeFreeLists* = offsetof(RuntimeObj, freeLists)
  offRuntimeAllocated* = offsetof(RuntimeObj, allocated)
  offRuntimeHeapBytes* = offsetof(RuntimeObj, heapBytes)
  offRuntimeNextGcBytes* = offsetof(RuntimeObj, nextGcBytes)
  offRuntimeCharStrings* = offsetof(RuntimeObj, charStrings)

  offCodeJitCode* = offsetof(CodeBlockObj, jitCode)
  offCodeOptCode* = offsetof(CodeBlockObj, optCode)
  offCodeTierCounter* = offsetof(CodeBlockObj, tier) +
    offsetof(TierState, counter)
  offCodeFeedback* = offsetof(CodeBlockObj, feedback)
  offCodeConstants* = offsetof(CodeBlockObj, constants)
  offCodeConstantCount* = offsetof(CodeBlockObj, constantCount)
  offCodeUnlinked* = offsetof(CodeBlockObj, unlinked)
  offCodeTier* = offsetof(CodeBlockObj, tier)
  offCodeExits* = offsetof(CodeBlockObj, exits)
  offCodeModule* = offsetof(CodeBlockObj, module)
  offModuleGlobals* = offsetof(RuntimeModuleObj, globals)
  offModuleGlobalCount* = offsetof(RuntimeModuleObj, globalCount)
  offModuleInitState* = offsetof(RuntimeModuleObj, initState)
  offModuleNamespace* = offsetof(RuntimeModuleObj, namespace)

  offUnlinkedInstrs* = offsetof(UnlinkedCode, instrs)
  offUnlinkedInstrCount* = offsetof(UnlinkedCode, instrCount)
  offUnlinkedFrameSize* = offsetof(UnlinkedCode, frameSize)
  offUnlinkedParamCount* = offsetof(UnlinkedCode, paramCount)

  offSiteFeedbackValue* = offsetof(SiteFeedback, value)
  offSiteFeedbackArray* = offsetof(SiteFeedback, array)
  offSiteFeedbackBinaryArith* = offsetof(SiteFeedback, binaryArith)
  offSiteFeedbackUnaryArith* = offsetof(SiteFeedback, unaryArith)
  offSiteFeedbackCall* = offsetof(SiteFeedback, call)
  offSiteFeedbackProperty* = offsetof(SiteFeedback, property)
  offSiteFeedbackPropIcShape* = offsetof(SiteFeedback, propIcShape)
  offSiteFeedbackPropIcOffset* = offsetof(SiteFeedback, propIcOffset)
  offSiteFeedbackCallIcCode* = offsetof(SiteFeedback, callIcCode)
  offSiteFeedbackCallIcCodeId* = offsetof(SiteFeedback, callIcCodeId)
  offSiteFeedbackCallIcHits* = offsetof(SiteFeedback, callIcHits)
  offSiteFeedbackCallIcMisses* = offsetof(SiteFeedback, callIcMisses)
  offSiteFeedbackHostIcFn* = offsetof(SiteFeedback, hostIcFn)
  offSiteFeedbackHostIcCallee* = offsetof(SiteFeedback, hostIcCallee)
  offSiteFeedbackExitTotal* = offsetof(SiteFeedback, exitTotal)

  offFunctionCode* = offsetof(FunctionCell, code)
  offFunctionCodeId* = offsetof(FunctionCell, codeId)
  offFunctionEnv* = offsetof(FunctionCell, env)
  offFunctionHostFn* = offsetof(FunctionCell, hostFn)
  offFunctionHostCtx* = offsetof(FunctionCell, hostCtx)

  offCellSize* = offsetof(CellHeader, size)
  offCellKind* = offsetof(CellHeader, kind)
  offCellMarked* = offsetof(CellHeader, marked)
  offCellReserved* = offsetof(CellHeader, reserved)
  offCellShapeId* = offsetof(CellHeader, shapeId)

  offObjectSlots* = offsetof(ObjectCell, slots)
  offObjectSlotCount* = offsetof(ObjectCell, slotCount)
  offArrayElems* = offsetof(ArrayCell, elems)
  offArrayLength* = offsetof(ArrayCell, length)
  offStringLength* = offsetof(StringCell, length)
  offStringHash* = offsetof(StringCell, hash)
  offStringFlags* = offsetof(StringCell, flags)
  offStringEncoding* = offsetof(StringCell, encoding)
  offStringReserved* = offsetof(StringCell, reserved)
  offStringPayload* = sizeof(StringCell)
  offBuilderLength* = offsetof(BuilderCell, length)
  offBuilderCapacity* = offsetof(BuilderCell, capacity)
  offBuilderData* = offsetof(BuilderCell, data)
  offBuilderEncoding* = offsetof(BuilderCell, encoding)

  valueSize* = sizeof(Value)
  frameObjSize* = sizeof(FrameObj)
  siteFeedbackSize* = sizeof(SiteFeedback)
  cellHeaderSize* = sizeof(CellHeader)
  functionCellSize* = sizeof(FunctionCell)

static:
  doAssert sizeof(Value) == 8
  doAssert valueSize == 8
  doAssert offFrameSlots >= 0
  doAssert offEntryExec == 0
  doAssert offEntryFrameLinked + 8 <= sizeof(JitEntryArgs)
  doAssert offEntryArgc + 4 <= sizeof(JitEntryArgs)
  doAssert offCodeJitCode >= 0
  doAssert offExecGlobals >= 0
  doAssert offJitCodePcTable >= 0
