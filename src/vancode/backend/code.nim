# Generic bytecode and per-executable metadata contracts.
#
# The split mirrors JSC: UnlinkedCode is immutable program metadata shared
# by executions, while CodeBlock is mutable per-executable state holding
# feedback, tier counters, constants, and invalidation state. Language
# adapters define opcode ids and semantics; vancode owns the metadata layout.
#
# This module contains no Nim managed types and is safe under --mm:none.
# GC root scanning for CodeBlock constants arrives with the runtime code
# registry; until then callers must keep constants rooted through frames,
# globals, or the explicit root stack.

import ../abi/value
import ../abi/types
import ../abi/instr
import ./heap
import ./feedback

export instr

const
  icRootCapacity* = 64

type
  SiteFeedback* = object
    value*: ValueProfile
    array*: ArrayProfile
    binaryArith*: BinaryArithProfile
    unaryArith*: UnaryArithProfile
    call*: CallProfile
    property*: PropertyProfile
    argValue*: ValueProfile
    propIcShape*: uint32
    propIcOffset*: int32
    propIcHits*: uint32
    propIcMisses*: uint32
    callIcRootIdx*: int32
    callIcCodeId*: uint32
    callIcCode*: pointer
    callIcHits*: uint32
    callIcMisses*: uint32
    hostIcFn*: pointer
    hostIcCallee*: Value
    hostIcHits*: uint32
    hostIcMisses*: uint32
    exitTotal*: uint32
    lastExitKind*: uint8
    reserved*: array[3, uint8]

  UnlinkedCode* = object
    nameKey*: KeyId
    paramCount*: uint32
    frameSize*: uint32
    instrCount*: int
    instrs*: ptr UncheckedArray[Instr]
    isAsync*: bool
      ## Async/coroutine function: calls mint a promise-like value via
      ## the async hooks, the body may suspend at await points, and
      ## the code never enters a JIT tier. Appended last so existing
      ## field offsets (read by the JIT emitters) stay stable.

  CodeBlockObj* = object
    id*: uint32
    unlinked*: ptr UnlinkedCode
    feedback*: ptr UncheckedArray[SiteFeedback]
    feedbackCount*: int
    constants*: ptr UncheckedArray[Value]
    constantCount*: int
    constantRoot*: RootRange
    icRoots*: ptr UncheckedArray[Value]
    icRootCount*: int
    icRootRange*: RootRange
    tier*: TierState
    exits*: ExitProfile
    invalidated*: bool
    reserved*: array[7, uint8]
    version*: uint32
    jitCode*: pointer
    optCode*: pointer
    optExitSites*: ptr UncheckedArray[OptExitSite]
    optExitSiteCount*: int
    feedbackVersion*: uint32
    module*: RuntimeModule

  CodeBlock* = ptr CodeBlockObj

proc checkAlloc(p: pointer) {.inline.} =
  if p == nil:
    assert false
    quit(1)

proc newUnlinkedCode*(instrs: ptr UncheckedArray[Instr], instrCount: int,
    paramCount: int, frameSize: int, nameKey: KeyId = KeyId(0),
    isAsync: bool = false): ptr UnlinkedCode =
  ## Copy an instruction array into owned unlinked metadata.
  assert instrCount >= 0
  assert paramCount >= 0
  assert frameSize >= 0
  assert instrCount == 0 or instrs != nil
  let mem = alloc0(sizeof(UnlinkedCode))
  checkAlloc(mem)
  result = cast[ptr UnlinkedCode](mem)
  result.nameKey = nameKey
  result.paramCount = uint32(paramCount)
  result.frameSize = uint32(frameSize)
  result.instrCount = instrCount
  result.isAsync = isAsync
  if instrCount > 0:
    let copyMemPtr = alloc0(instrCount * sizeof(Instr))
    checkAlloc(copyMemPtr)
    result.instrs = cast[ptr UncheckedArray[Instr]](copyMemPtr)
    copyMem(cast[pointer](result.instrs), cast[pointer](instrs),
      instrCount * sizeof(Instr))

proc isAsyncCode*(cb: CodeBlock): bool {.inline.} =
  ## True when `cb` is an async/coroutine function body. Async code
  ## runs interpreter-only: it may suspend at await points, which a
  ## native-stack tier cannot represent.
  cb != nil and cb.unlinked != nil and cb.unlinked.isAsync

proc destroyUnlinkedCode*(code: ptr UnlinkedCode) =
  if code == nil:
    return
  if code.instrs != nil:
    dealloc(cast[pointer](code.instrs))
  dealloc(cast[pointer](code))

proc newCodeBlock*(id: uint32, unlinked: ptr UnlinkedCode,
    constants: ptr UncheckedArray[Value] = nil,
    constantCount: int = 0, rt: Runtime = nil,
    module: RuntimeModule = nil): CodeBlock =
  ## Create mutable execution metadata for one unlinked program.
  assert unlinked != nil
  assert constantCount >= 0
  assert constantCount == 0 or constants != nil
  let mem = alloc0(sizeof(CodeBlockObj))
  checkAlloc(mem)
  result = cast[CodeBlock](mem)
  result.id = id
  result.unlinked = unlinked
  if module != nil:
    result.module = module
  elif rt != nil:
    result.module = findRuntimeModule(rt, 0'u32)
  result.feedbackCount = unlinked.instrCount
  if unlinked.instrCount > 0:
    let feedbackMem = alloc0(unlinked.instrCount * sizeof(SiteFeedback))
    checkAlloc(feedbackMem)
    result.feedback = cast[ptr UncheckedArray[SiteFeedback]](feedbackMem)
    for i in 0 ..< unlinked.instrCount:
      result.feedback[i].lastExitKind = exitOther
      result.feedback[i].propIcOffset = -1
      result.feedback[i].callIcRootIdx = -1
  result.constantCount = constantCount
  if constantCount > 0:
    let constMem = alloc0(constantCount * sizeof(Value))
    checkAlloc(constMem)
    result.constants = cast[ptr UncheckedArray[Value]](constMem)
    copyMem(cast[pointer](result.constants), cast[pointer](constants),
      constantCount * sizeof(Value))
  result.tier = initTierState(tierInterpreter, thresholdForBaseline)
  if rt != nil:
    let rootsMem = alloc0(icRootCapacity * sizeof(Value))
    checkAlloc(rootsMem)
    result.icRoots = cast[ptr UncheckedArray[Value]](rootsMem)
    result.icRootCount = icRootCapacity
    for i in 0 ..< icRootCapacity:
      result.icRoots[i] = emptyValue()
    result.icRootRange = registerRootRange(rt, result.icRoots, icRootCapacity)
  if rt != nil and constantCount > 0:
    result.constantRoot = registerRootRange(rt, result.constants, constantCount)
  result.exits.total = 0
  result.invalidated = false
  result.version = 1
  result.jitCode = nil
  result.optCode = nil
  if unlinked.instrCount > 0:
    let exitMem = alloc0(unlinked.instrCount * sizeof(OptExitSite))
    checkAlloc(exitMem)
    result.optExitSites = cast[ptr UncheckedArray[OptExitSite]](exitMem)
    result.optExitSiteCount = unlinked.instrCount
    for i in 0 ..< unlinked.instrCount:
      result.optExitSites[i].lastKind = exitOther
  result.feedbackVersion = 1

proc destroyCodeBlock*(cb: CodeBlock, rt: Runtime = nil) =
  ## Release mutable metadata. Does not release the unlinked program. When
  ## the block was created or registered with a runtime, pass the same
  ## runtime so its constant root range and registry entry are removed.
  if cb == nil:
    return
  if rt != nil:
    if cb.constantRoot != nil:
      unregisterRootRange(rt, cb.constantRoot)
      cb.constantRoot = nil
    if cb.icRootRange != nil:
      unregisterRootRange(rt, cb.icRootRange)
      cb.icRootRange = nil
    unregisterCodeBlock(rt, cast[pointer](cb))
  else:
    assert cb.constantRoot == nil
    assert cb.icRootRange == nil
  if cb.icRoots != nil:
    dealloc(cast[pointer](cb.icRoots))
  if cb.optExitSites != nil:
    dealloc(cast[pointer](cb.optExitSites))
    cb.optExitSites = nil
    cb.optExitSiteCount = 0
  if cb.feedback != nil:
    dealloc(cast[pointer](cb.feedback))
  if cb.constants != nil:
    dealloc(cast[pointer](cb.constants))
  dealloc(cast[pointer](cb))

proc setCodeBlockModule*(cb: CodeBlock, module: RuntimeModule) {.inline.} =
  if cb != nil:
    cb.module = module

proc instrAt*(code: ptr UnlinkedCode, pc: int): Instr {.inline.} =
  assert code != nil
  assert pc >= 0 and pc < code.instrCount
  code.instrs[pc]

proc feedbackAt*(cb: CodeBlock, pc: int): ptr SiteFeedback {.inline.} =
  assert cb != nil
  assert pc >= 0 and pc < cb.feedbackCount
  addr cb.feedback[pc]

proc constantAt*(cb: CodeBlock, idx: int): Value {.inline.} =
  assert cb != nil
  assert idx >= 0 and idx < cb.constantCount
  cb.constants[idx]

proc recordSiteValue*(cb: CodeBlock, pc: int, v: Value) =
  let fb = feedbackAt(cb, pc)
  let oldTypes = fb.value.types
  let oldShape = fb.value.lastShapeId
  recordValue(fb.value, v)
  if fb.value.types != oldTypes or fb.value.lastShapeId != oldShape:
    inc cb.feedbackVersion

proc recordSiteExit*(cb: CodeBlock, pc: int, kind: uint8) =
  let site = feedbackAt(cb, pc)
  inc site.exitTotal
  site.lastExitKind = kind
  recordExit(cb.exits, kind)

proc recordBinaryArithAt*(cb: CodeBlock, site: int, a, b, result: Value,
    overflow: bool = false) =
  let fb = feedbackAt(cb, site)
  let oldLhs = fb.binaryArith.lhsTypes
  let oldRhs = fb.binaryArith.rhsTypes
  let oldResult = fb.binaryArith.resultTypes
  let oldFlags = fb.binaryArith.flags
  recordBinaryArith(fb.binaryArith, a, b, result, overflow)
  if fb.binaryArith.lhsTypes != oldLhs or
      fb.binaryArith.rhsTypes != oldRhs or
      fb.binaryArith.resultTypes != oldResult or
      fb.binaryArith.flags != oldFlags:
    inc cb.feedbackVersion

proc recordArrayAccessAt*(cb: CodeBlock, site: int, base: Value, idx: int,
    found: bool) =
  let fb = feedbackAt(cb, site)
  let oldModes = fb.array.observedModes
  let oldFlags = fb.array.flags
  recordArrayAccess(fb.array, base, idx, found)
  if fb.array.observedModes != oldModes or fb.array.flags != oldFlags:
    inc cb.feedbackVersion

proc recordCallAt*(cb: CodeBlock, site: int, targetId: uint32) =
  let fb = feedbackAt(cb, site)
  let oldTarget = fb.call.monomorphicTarget
  let oldVariants = fb.call.variantCount
  let oldMega = fb.call.megamorphic
  recordCall(fb.call, targetId)
  if fb.call.monomorphicTarget != oldTarget or
      fb.call.variantCount != oldVariants or
      fb.call.megamorphic != oldMega:
    inc cb.feedbackVersion

proc recordPropertyHitAt*(cb: CodeBlock, site: int, shapeId: uint32,
    offset: int) =
  let fb = feedbackAt(cb, site)
  let oldShape = fb.property.lastShapeId
  let oldOffset = fb.property.lastOffset
  let oldVariants = fb.property.variantCount
  let oldMega = fb.property.megamorphic
  recordPropertyHit(fb.property, shapeId, offset)
  if fb.property.lastShapeId != oldShape or
      fb.property.lastOffset != oldOffset or
      fb.property.variantCount != oldVariants or
      fb.property.megamorphic != oldMega:
    inc cb.feedbackVersion

proc recordPropertyMissAt*(cb: CodeBlock, site: int, shapeId: uint32) =
  let fb = feedbackAt(cb, site)
  let oldShape = fb.property.lastShapeId
  let oldOffset = fb.property.lastOffset
  let oldVariants = fb.property.variantCount
  let oldMega = fb.property.megamorphic
  recordPropertyMiss(fb.property, shapeId)
  if fb.property.lastShapeId != oldShape or
      fb.property.lastOffset != oldOffset or
      fb.property.variantCount != oldVariants or
      fb.property.megamorphic != oldMega:
    inc cb.feedbackVersion

proc recordOptExit*(cb: CodeBlock, pc: int, kind: uint8) =
  ## Record one optimizing-tier deopt exit at a resume pc and exit reason.
  if cb == nil:
    return
  recordExit(cb.exits, kind)
  if pc >= 0 and pc < cb.optExitSiteCount and cb.optExitSites != nil:
    inc cb.optExitSites[pc].count
    cb.optExitSites[pc].lastKind = kind
  if pc >= 0 and pc < cb.feedbackCount:
    let site = feedbackAt(cb, pc)
    inc site.exitTotal
    site.lastExitKind = kind
  noteOptExit(cb.tier)

proc optExitCountAt*(cb: CodeBlock, pc: int): uint32 {.inline.} =
  if cb == nil or pc < 0 or pc >= cb.optExitSiteCount or
      cb.optExitSites == nil:
    return 0'u32
  cb.optExitSites[pc].count

proc optExitKindAt*(cb: CodeBlock, pc: int): uint8 {.inline.} =
  if cb == nil or pc < 0 or pc >= cb.optExitSiteCount or
      cb.optExitSites == nil:
    return exitOther
  cb.optExitSites[pc].lastKind

proc noteOptDeopt*(cb: CodeBlock, pc: int, kind: uint8): bool =
  ## Record an optimizing-tier deopt and enter backoff once repeated exits
  ## show that the compiled assumptions are no longer paying off.
  if cb == nil:
    return false
  recordOptExit(cb, pc, kind)
  if optBackoffDue(cb.tier):
    enterOptBackoff(cb.tier)
    cb.tier.optFeedbackVersion = cb.feedbackVersion
    if cb.optCode != nil:
      cb.optCode = nil
      if cb.jitCode != nil:
        cb.tier.tier = tierBaseline
    return true
  false

proc refreshOptimizingPolicy*(cb: CodeBlock): bool =
  ## Retire stale optimizing code and reset backoff when feedback facts have
  ## changed since the last optimizing compile or backoff decision.
  if cb == nil:
    return false
  if cb.feedbackVersion == cb.tier.optFeedbackVersion:
    return false
  if cb.optCode == nil and not cb.tier.optDisabled and
      cb.tier.optBackoffCount == 0'u32:
    return false
  if cb.optCode != nil:
    cb.optCode = nil
  resetOptBackoff(cb.tier)
  cb.tier.optFeedbackVersion = cb.feedbackVersion
  if cb.jitCode != nil:
    cb.tier.tier = tierBaseline
  true

proc advanceOptBackoff*(cb: CodeBlock): bool =
  ## Charge one call/entry to a cooling-down optimizing tier. Returns true
  ## when the backoff budget expires and optimizing entry is re-enabled.
  if cb == nil:
    return false
  advanceOptBackoff(cb.tier)

proc invalidateCodeBlock*(cb: CodeBlock) =
  ## Mark compiled code invalid. Running frames must check validity at
  ## safepoints and exit to the interpreter or Baseline tier.
  if cb == nil:
    return
  cb.invalidated = true
  inc cb.version

proc codeBlockValid*(cb: CodeBlock): bool {.inline.} =
  cb != nil and not cb.invalidated

proc setCodeBlockJitCode*(cb: CodeBlock, code: pointer) {.inline.} =
  assert cb != nil
  cb.jitCode = code

proc learnCallIc*(cb: CodeBlock, site: int, callee: Value, code: CodeBlock): bool =
  ## Learn a monomorphic call target for one site. The callee is stored in
  ## the block IC root array, which is registered as a GC root range when
  ## the block was created with a runtime. Returns false when IC roots are
  ## unavailable or full.
  if cb == nil or code == nil or cb.icRoots == nil:
    return false
  let fb = feedbackAt(cb, site)
  var firstEmpty = -1
  var rootIdx = -1
  for i in 0 ..< cb.icRootCount:
    if cb.icRoots[i] == callee:
      rootIdx = i
      break
    if firstEmpty < 0 and isEmpty(cb.icRoots[i]):
      firstEmpty = i
  if rootIdx < 0:
    rootIdx = firstEmpty
  if rootIdx < 0:
    return false
  cb.icRoots[rootIdx] = callee
  fb.callIcRootIdx = int32(rootIdx)
  fb.callIcCodeId = code.id
  fb.callIcCode = cast[pointer](code)
  inc cb.feedbackVersion
  true

proc callIcLookup*(cb: CodeBlock, site: int, callee: Value): CodeBlock =
  ## Resolve a monomorphic call IC. Returns nil on miss and updates the
  ## site hit/miss counters.
  if cb == nil or cb.icRoots == nil:
    return nil
  let fb = feedbackAt(cb, site)
  if fb.callIcRootIdx < 0 or fb.callIcCode == nil:
    return nil
  let idx = int(fb.callIcRootIdx)
  if idx < 0 or idx >= cb.icRootCount or cb.icRoots[idx] != callee:
    inc fb.callIcMisses
    return nil
  let cand = cast[CodeBlock](fb.callIcCode)
  if cand == nil or not codeBlockValid(cand) or cand.id != fb.callIcCodeId:
    inc fb.callIcMisses
    return nil
  inc fb.callIcHits
  cand

proc registerCodeBlockWithRuntime*(rt: Runtime, cb: CodeBlock): int =
  ## Register a code block in the runtime code registry.
  assert rt != nil
  assert cb != nil
  registerCodeBlock(rt, cast[pointer](cb))

proc findCodeBlock*(rt: Runtime, id: uint32): CodeBlock =
  ## Find a registered code block by id. Returns nil when absent.
  if rt == nil:
    return nil
  for i in 0 ..< rt.codeLen:
    let cb = cast[CodeBlock](rt.codeBlocks[i])
    if cb != nil and cb.id == id:
      return cb
  nil

proc newFunctionForCode*(rt: Runtime, cb: CodeBlock,
    env: Value = emptyValue()): Value =
  ## Create a function cell for a code block.
  assert rt != nil
  assert cb != nil
  newFunctionValue(rt, cast[pointer](cb), cb.id, env)

proc codeBlockOfFunction*(rt: Runtime, v: Value): CodeBlock =
  ## Resolve a function cell to its code block. Prefers the direct code
  ## pointer and falls back to the runtime registry by code id.
  if not isCell(v) or kindOfCell(v) != cellFunction:
    return nil
  let direct = cast[CodeBlock](functionCode(v))
  if direct != nil:
    return direct
  findCodeBlock(rt, functionCodeId(v))
