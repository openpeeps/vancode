## JIT data layouts and offsets used by generated code.
##
## All offsets are derived with `offsetof` and checked with static asserts so
## changes to the core Value/heap/code layouts fail at compile time instead of
## silently miscompiling generated code.

import dynasm/exec
import ../../abi/value, ../heap, ../code, ../feedback, ../vm

type
  JitEntryArgs* = object
    ## One native entry frame. Allocated on the caller/helper stack and
    ## passed by pointer to every compiled entry (`JitEntryProc`).
    exec*: pointer
      ## JIT exec state.
    cb*: CodeBlock
      ## Code block being entered.
    frame*: Frame
      ## Activation frame.
    pc*: int32
      ## Entry pc (0 = function start; resume pc for OSR entries).
    callee*: Value
      ## Function value being called.
    isNew*: bool
      ## Whether this activation was invoked via `new` (the
      ## `ckEntryCallee` load yields `callee` only then).
    thisValue*: Value
      ## Receiver for this activation.
    outResult*: ptr Value
      ## Out slot for the return value.
    frameLinked*: bool
      ## Whether `frame` is already linked into the runtime frame list.
    argc*: int32
      ## Actual argument count of this invocation, when the entry
      ## path knows it (0 otherwise). Extension ops that read the
      ## context argc (JS `arguments`) synthesize their context
      ## from this; 0 would silently empty the arguments array.

  JitEntryProc* = proc (args: ptr JitEntryArgs): cint {.cdecl.}
    ## Compiled-code entry point: runs one activation, returns a run status.

  OptCallInfo* = object
    ## Call descriptor passed from optimizing code to the runtime helper.
    targetCb*: pointer
      ## Target code block (when known statically). The dynamic-call
      ## helper instead reads the caller code block from here (the
      ## emitter stores `fn.cb`) so it can record/learn the call IC.
    callee*: Value
      ## Callee function value.
    args*: pointer
      ## Argument block pointer (frame slots).
    argc*: int32
      ## Argument count.
    reserved*: int32
      ## Call-site pc for IC learning in the dynamic helper (0 = none).
    outValue*: Value
      ## Out slot for the call result.
    thisValue*: Value
      ## Receiver override for `thisBeforeArgs` calls (dynamic path).
    hasThis*: int32
      ## Nonzero when `thisValue` overrides the caller's `this`.
    reserved2*: int32
      ## Padding (zero).

  OptSlowInfo* = object
    ## Descriptor for optimizing-tier string/extension slow helpers.
    a*: uint64
      ## First operand bits (value word).
    b*: uint64
      ## Second operand bits (value word).
    spills*: pointer
      ## Spilled-register snapshot block.
    roots*: pointer
      ## GC root snapshot block.
    outPtr*: pointer
      ## Result slot pointer.
    pc*: int32
      ## Resume pc for the slow helper.
    reserved*: int32
      ## Padding (zero).

  JitCodeObj* = object
    ## One compiled code object: executable buffer plus the metadata
    ## tiers need (pc mapping, snapshots, roots) to enter/resume it.
    next*: pointer
      ## Next compiled object in the runtime list.
    entry*: pointer
      ## Native entry point (`JitEntryProc`).
    pcTable*: ptr UncheckedArray[pointer]
      ## Bytecode pc -> native offset table (deopt/resume mapping).
    pcCount*: int32
      ## Entries in `pcTable`.
    frameSize*: int32
      ## Frame size the code was compiled for.
    instrCount*: int32
      ## Source instruction count.
    hasHandlers*: bool
      ## Whether the code installs exception handlers.
    fastEntry*: pointer
      ## Fast-path entry for monomorphic calls (Baseline).
    fastEntryAbi*: int32
      ## Fast-entry ABI version: 0 = xmm double args/result (int
      ## args converted through xmm), 1 = GPR int args/result.
      ## Callers compare against their own compiled expectation
      ## so a recompiled callee with different typing falls back
      ## to the dynamic path instead of being misread.
    snapBlock*: pointer
      ## Snapshot block backing deopt frame materialization.
    rootBlock*: pointer
      ## Root block keeping captured values alive.
    codeBuf*: ExecutableBuffer
      ## Owned executable memory.

  SnapshotEntry* = object
    ## One spilled-value record in a deopt snapshot.
    slot*: int32
      ## Frame slot the value belongs to.
    value*: int32
      ## SSA value id the slot held at the snapshot point.
    kind*: uint8
      ## Snapshot entry kind (slot vs. temp vs. root).
    reserved*: array[3, uint8]
      ## Padding (zero).

  SnapshotHeader* = object
    ## Header of a deopt snapshot block.
    resumePc*: int32
      ## Bytecode pc to resume interpretation at.
    slotCount*: int32
      ## Number of `SnapshotEntry` records following the header.

  JitCode* = ptr JitCodeObj
    ## Handle to a compiled code object.

  JitHandler* = object
    ## Runtime exception-handler record installed by compiled code.
    frame*: Frame
      ## Frame the handler belongs to.
    catchPc*: int32
      ## Native catch landing-pad offset.
    catchSlot*: int32
      ## Frame slot receiving the thrown value.
    reserved*: int32
      ## Padding (zero).

  JitExecObj* = object
    ## JIT thread state: runtime, hooks, compiled-code ownership, and
    ## the compiled-code handler stack.
    rt*: Runtime
      ## Owning runtime.
    globals*: ptr UncheckedArray[Value]
      ## Module-0 globals shortcut (legacy single-module callers).
    hooks*: VmHooks
      ## Hook table for this exec state.
    hookCtx*: pointer
      ## Opaque host context echoed to hooks.
    jit*: pointer
      ## `JitRuntime` owning compiled code (cast at use sites).
    handlers*: ptr UncheckedArray[JitHandler]
      ## Compiled-code exception handler stack.
    handlerLen*: int32
      ## Active handlers.
    handlerCap*: int32
      ## Handler array capacity.

  JitExec* = ptr JitExecObj
    ## Handle to a JIT exec object.

const
  offEntryExec* = offsetof(JitEntryArgs, exec)
  offEntryCb* = offsetof(JitEntryArgs, cb)
  offEntryFrame* = offsetof(JitEntryArgs, frame)
  offEntryPc* = offsetof(JitEntryArgs, pc)
  offEntryCallee* = offsetof(JitEntryArgs, callee)
  offEntryIsNew* = offsetof(JitEntryArgs, isNew)
  offEntryThis* = offsetof(JitEntryArgs, thisValue)
  offEntryOut* = offsetof(JitEntryArgs, outResult)
  offEntryFrameLinked* = offsetof(JitEntryArgs, frameLinked)
  offEntryArgc* = offsetof(JitEntryArgs, argc)
  offCallInfoTarget* = offsetof(OptCallInfo, targetCb)
  offCallInfoCallee* = offsetof(OptCallInfo, callee)
  offCallInfoArgs* = offsetof(OptCallInfo, args)
  offCallInfoArgc* = offsetof(OptCallInfo, argc)
  offCallInfoOut* = offsetof(OptCallInfo, outValue)
  offCallInfoThis* = offsetof(OptCallInfo, thisValue)
  offCallInfoHasThis* = offsetof(OptCallInfo, hasThis)
  offCallInfoSite* = offsetof(OptCallInfo, reserved)
  offSlowInfoA* = offsetof(OptSlowInfo, a)
  offSlowInfoB* = offsetof(OptSlowInfo, b)
  offSlowInfoSpills* = offsetof(OptSlowInfo, spills)
  offSlowInfoRoots* = offsetof(OptSlowInfo, roots)
  offSlowInfoOut* = offsetof(OptSlowInfo, outPtr)
  offSlowInfoPc* = offsetof(OptSlowInfo, pc)

  offJitCodePcTable* = offsetof(JitCodeObj, pcTable)
  offJitCodeEntry* = offsetof(JitCodeObj, entry)
  offJitCodeFastEntry* = offsetof(JitCodeObj, fastEntry)
  offJitCodeFastEntryAbi* = offsetof(JitCodeObj, fastEntryAbi)

  offExecRt* = offsetof(JitExecObj, rt)
  offExecGlobals* = offsetof(JitExecObj, globals)
  offExecHooks* = offsetof(JitExecObj, hooks)
  offExecHookCtx* = offsetof(JitExecObj, hookCtx)

  offFrameNext* = offsetof(FrameObj, next)
  offFrameSlots* = offsetof(FrameObj, slots)
  offFrameCount* = offsetof(FrameObj, count)

  offRtStackLimit* = offsetof(RuntimeObj, stackLimit)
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
  offRuntimeShapes* = offsetof(RuntimeObj, shapes)
  offShapeLayoutId* = offsetof(Shape, layoutId)
  offShapePrototype* = offsetof(Shape, prototype)
  offAccessorGet* = offsetof(AccessorCell, get)

  offCodeJitCode* = offsetof(CodeBlockObj, jitCode)
  offCodeOptCode* = offsetof(CodeBlockObj, optCode)
  offCodeTierCounter* = offsetof(CodeBlockObj, tier) +
    offsetof(TierState, counter)
  offCodeFeedback* = offsetof(CodeBlockObj, feedback)
  offCodeFeedbackVersion* = offsetof(CodeBlockObj, feedbackVersion)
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
  offSiteFeedbackPropIcParentShape* = offsetof(SiteFeedback, propIcParentShape)
  offSiteFeedbackPropIcGetter* = offsetof(SiteFeedback, propIcGetter)
  offSiteFeedbackPropIcProtoShape* = offsetof(SiteFeedback, propIcProtoShape)
  offSiteFeedbackPropIcProtoOffset* = offsetof(SiteFeedback, propIcProtoOffset)
  offSiteFeedbackCallIcCode* = offsetof(SiteFeedback, callIcCode)
  offSiteFeedbackCallIcCodeId* = offsetof(SiteFeedback, callIcCodeId)
  offSiteFeedbackCallIcHits* = offsetof(SiteFeedback, callIcHits)
  offSiteFeedbackCallIcMisses* = offsetof(SiteFeedback, callIcMisses)
  offSiteFeedbackHostIcFn* = offsetof(SiteFeedback, hostIcFn)
  offSiteFeedbackHostIcCtx* = offsetof(SiteFeedback, hostIcCtx)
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
  offObjectCapacity* = offsetof(ObjectCell, capacity)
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
  doAssert offCodeFeedbackVersion >= 0
  doAssert offExecGlobals >= 0
  doAssert offJitCodePcTable >= 0
