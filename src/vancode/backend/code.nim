## Generic bytecode and per-executable metadata contracts.
##
## The split mirrors JSC: UnlinkedCode is immutable program metadata shared
## by executions, while CodeBlock is mutable per-executable state holding
## feedback, tier counters, constants, and invalidation state. Language
## adapters define opcode ids and semantics; vancode owns the metadata layout.
##
## This module contains no Nim managed types and is safe under --mm:none.
## CodeBlock constants are registered as GC root ranges when the block
## is created/registered with a runtime; blocks without a runtime must
## keep their constants rooted through frames, globals, or the explicit
## root stack for as long as the block can execute.

import ../abi/value
import ../abi/types
import ../abi/instr
import ./heap
import ./feedback

export instr

const
  icRootCapacity* = 64
    ## Call-inline-cache root slots reserved per code block created with a runtime.

type
  SiteFeedback* = object
    ## Per-site feedback record (one per instruction pc): value/shape
    ## profiles for the interpreter and JIT guards, inline caches for
    ## property/call/host sites, and exit accounting. Mutated only by
    ## the `record*At` procs below, which bump `feedbackVersion` when
    ## observed facts change so compiled code can be invalidated.
    value*: ValueProfile
      ## Types/shapes observed flowing through this site's result.
    array*: ArrayProfile
      ## Array-access modes/flags observed at this site.
    binaryArith*: BinaryArithProfile
      ## Operand/result type masks + flags for binary arithmetic here.
    unaryArith*: UnaryArithProfile
      ## Operand/result type masks for unary arithmetic here.
    call*: CallProfile
      ## Call-target polymorphism at this call site.
    property*: PropertyProfile
      ## Shape/offset polymorphism at this property site.
    argValue*: ValueProfile
      ## Types observed for the (single) argument value at this site.
    propIcShape*: uint32
      ## Property IC: shape id the fast path is specialized for.
    propIcOffset*: int32
      ## Property IC: slot offset for `propIcShape` (-1 = unlearned).
    propIcParentShape*: uint32
      ## Set-property transition IC: pre-write shape whose
      ## `propIcShape` child appends this site's key at
      ## `propIcOffset` (0 = unlearned).
    propIcGetter*: Value
      ## Accessor-read IC: learned getter cell bits for the
      ## accessor at `propIcOffset` on `propIcShape`'s prototype
      ## (empty = data-mode IC; the getter is only compared
      ## against, never dereferenced from feedback).
    propIcProtoShape*: uint32
      ## Inherited-data IC: shape of the direct prototype owning
      ## the learned inherited slot (0 = unlearned).
    propIcProtoOffset*: int32
      ## Inherited-data IC: slot offset on the direct prototype
      ## (-1 = unlearned); receiver shape is `propIcShape` with
      ## `propIcOffset` = -1 in this mode.
    propIcHits*: uint32
      ## Property IC hit count.
    propIcMisses*: uint32
      ## Property IC miss count.
    callIcRootIdx*: int32
      ## Call IC: index into the block's IC root array (-1 = unlearned).
    callIcCodeId*: uint32
      ## Call IC: code id of the learned target.
    callIcCode*: pointer
      ## Call IC: learned target code block (validated by id + root).
    callIcHits*: uint32
      ## Call IC hit count.
    callIcMisses*: uint32
      ## Call IC miss count.
    hostIcFn*: pointer
      ## Host IC: resolved fast-entry proc pointer (`HostFastProc2`).
    hostIcCtx*: pointer
      ## Host IC: context pointer handed to the fast entry (nil for
      ## context-free entries).
    hostIcCallee*: Value
      ## Host IC: callee value the fast entry was resolved for.
    hostIcHits*: uint32
      ## Host IC hit count.
    hostIcMisses*: uint32
      ## Host IC miss count.
    exitTotal*: uint32
      ## Tier exits recorded at this site.
    lastExitKind*: uint8
      ## Most recent exit kind (`exit*` constants).
    reserved*: array[3, uint8]
      ## Padding (zero).

  UnlinkedCode* = object
    ## Immutable program metadata shared by executions of one function
    ## body: the instruction array and frame layout. Created by
    ## `newUnlinkedCode`, linked into a `CodeBlock` by `newCodeBlock`.
    nameKey*: KeyId
      ## Interned function name key (0 = anonymous).
    paramCount*: uint32
      ## Leading frame slots bound to call arguments.
    frameSize*: uint32
      ## Total frame slots.
    instrCount*: int
      ## Number of instructions in `instrs`.
    instrs*: ptr UncheckedArray[Instr]
      ## Owned instruction copy (nil when `instrCount` is 0).
    isAsync*: bool
      ## Async/coroutine function: calls mint a promise-like value via
      ## the async hooks, the body may suspend at await points, and
      ## the code never enters a JIT tier. Appended last so existing
      ## field offsets (read by the JIT emitters) stay stable.
    locs*: ptr UncheckedArray[uint64]
      ## Per-instruction packed source location `(ln shl 32) or col`,
      ## parallel to `instrs` (nil when the frontend supplied none).
      ## Read only by error-context reporting, never by execution.
    locCount*: int
      ## Number of packed loc entries (<= instrCount).
    sourcePath*: string
      ## Source path the frontend compiled this body from ("" when
      ## unknown); paired with `locs` by error reporting.

  CodeBlockObj* = object
    ## Mutable per-executable state for one unlinked program: feedback,
    ## tier counters, constants, IC roots, and compiled-code pointers.
    ## Shared-nothing across executions except through this record;
    ## invalidate via `invalidateCodeBlock` when semantics change.
    id*: uint32
      ## Runtime code id (registry key).
    unlinked*: ptr UnlinkedCode
      ## Immutable program metadata (shared).
    feedback*: ptr UncheckedArray[SiteFeedback]
      ## Per-pc feedback (count = `instrCount`).
    feedbackCount*: int
      ## Number of feedback records.
    constants*: ptr UncheckedArray[Value]
      ## Constant pool copy.
    constantCount*: int
      ## Number of constants.
    constantRoot*: RootRange
      ## GC root range covering `constants` (when runtime-bound).
    icRoots*: ptr UncheckedArray[Value]
      ## Call-IC callee roots (`icRootCapacity` slots, runtime-bound only).
    icRootCount*: int
      ## Number of IC root slots.
    icRootRange*: RootRange
      ## GC root range covering `icRoots`.
    tier*: TierState
      ## Tier counters/backoff policy state.
    exits*: ExitProfile
      ## Aggregate tier-exit accounting.
    invalidated*: bool
      ## Set by `invalidateCodeBlock`; compiled tiers must not enter.
    reserved*: array[7, uint8]
      ## Padding (zero).
    version*: uint32
      ## Invalidation version (bumped on invalidate).
    jitCode*: pointer
      ## Baseline/native entry block, when compiled.
    optCode*: pointer
      ## Optimizing-tier compiled object, when compiled.
    optExitSites*: ptr UncheckedArray[OptExitSite]
      ## Per-pc optimizing-exit counters.
    optExitSiteCount*: int
      ## Number of optimizing-exit sites.
    feedbackVersion*: uint32
      ## Bumped whenever observed feedback facts change.
    module*: RuntimeModule
      ## Owning runtime module (globals namespace for this code).

  CodeBlock* = ptr CodeBlockObj
    ## Handle to a code block object (raw pointer; ownership follows the
    ## matching create/destroy pair, never GC-managed).

proc checkAlloc(p: pointer) {.inline.} =
  if p == nil:
    assert false
    quit(1)

proc newUnlinkedCode*(instrs: ptr UncheckedArray[Instr], instrCount: int,
    paramCount: int, frameSize: int, nameKey: KeyId = KeyId(0),
    isAsync: bool = false, locs: ptr UncheckedArray[uint64] = nil,
    locCount: int = 0, sourcePath: string = ""): ptr UnlinkedCode =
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
  if locs != nil and locCount > 0:
    let locMemPtr = alloc0(locCount * sizeof(uint64))
    checkAlloc(locMemPtr)
    result.locs = cast[ptr UncheckedArray[uint64]](locMemPtr)
    result.locCount = locCount
    copyMem(cast[pointer](result.locs), cast[pointer](locs),
      locCount * sizeof(uint64))
  result.sourcePath = sourcePath

proc isAsyncCode*(cb: CodeBlock): bool {.inline.} =
  ## True when `cb` is an async/coroutine function body. Async code
  ## runs interpreter-only: it may suspend at await points, which a
  ## native-stack tier cannot represent.
  cb != nil and cb.unlinked != nil and cb.unlinked.isAsync

## Destroy unlinked metadata and its instruction copy (nil-safe).
proc destroyUnlinkedCode*(code: ptr UnlinkedCode) =
  if code == nil:
    return
  if code.instrs != nil:
    dealloc(cast[pointer](code.instrs))
  if code.locs != nil:
    dealloc(cast[pointer](code.locs))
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

proc codeIdHash(id: uint32): uint32 {.inline.} =
  var h = uint64(id) + 0x9E3779B97F4A7C15'u64
  h = (h xor (h shr 30)) * 0xBF58476D1CE4E5B9'u64
  h = (h xor (h shr 27)) * 0x94D049BB133111EB'u64
  uint32((h xor (h shr 31)) shr 32) xor uint32(h)

proc codeByIdProbeInsert(rt: Runtime, cb: CodeBlock) =
  ## Insert `cb` into the code-id index unless an entry with the same
  ## id is already present (first registration wins, matching the
  ## registry-scan semantics `findCodeBlock` had).
  let mask = uint32(rt.codeByIdCap - 1)
  var idx = int(codeIdHash(cb.id) and mask)
  while true:
    let cur = rt.codeById[idx]
    if cur == nil:
      rt.codeById[idx] = cast[pointer](cb)
      inc rt.codeByIdUsed
      return
    if cast[CodeBlock](cur).id == cb.id:
      return
    idx = int((uint32(idx) + 1) and mask)

proc growCodeById(rt: Runtime) =
  ## Rebuild the code-id index at double capacity from the registry
  ## (registration order, so first-wins survives growth).
  let newCap = if rt.codeByIdCap == 0: 256 else: rt.codeByIdCap * 2
  let mem = alloc0(newCap * sizeof(pointer))
  if mem == nil:
    quit(1)
  let table = cast[ptr UncheckedArray[pointer]](mem)
  let old = rt.codeById
  rt.codeById = table
  rt.codeByIdCap = newCap
  rt.codeByIdUsed = 0
  for i in 0 ..< rt.codeLen:
    let cb = cast[CodeBlock](rt.codeBlocks[i])
    if cb != nil:
      codeByIdProbeInsert(rt, cb)
  if old != nil:
    dealloc(cast[pointer](old))

proc codeByIdInsert(rt: Runtime, cb: CodeBlock) =
  if rt.codeById == nil or
      (rt.codeByIdUsed + 1) * 10 > rt.codeByIdCap * 7:
    growCodeById(rt)
  codeByIdProbeInsert(rt, cb)

proc codeByIdRemove(rt: Runtime, cb: CodeBlock) =
  ## Remove a block from the code-id index, reinserting the rest of
  ## its probe cluster so surviving entries stay reachable.
  if rt.codeById == nil or rt.codeByIdCap == 0:
    return
  let mask = uint32(rt.codeByIdCap - 1)
  var idx = int(codeIdHash(cb.id) and mask)
  while rt.codeById[idx] != nil:
    if rt.codeById[idx] == cast[pointer](cb):
      rt.codeById[idx] = nil
      dec rt.codeByIdUsed
      var j = int((uint32(idx) + 1) and mask)
      while rt.codeById[j] != nil:
        let moved = cast[CodeBlock](rt.codeById[j])
        rt.codeById[j] = nil
        dec rt.codeByIdUsed
        codeByIdProbeInsert(rt, moved)
        j = int((uint32(j) + 1) and mask)
      return
    idx = int((uint32(idx) + 1) and mask)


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
    codeByIdRemove(rt, cb)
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

## Bind a code block to a runtime module (inline setter).
proc setCodeBlockModule*(cb: CodeBlock, module: RuntimeModule) {.inline.} =
  if cb != nil:
    cb.module = module

## Instruction at `pc` (asserts bounds).
proc instrAt*(code: ptr UnlinkedCode, pc: int): Instr {.inline.} =
  assert code != nil
  assert pc >= 0 and pc < code.instrCount
  code.instrs[pc]

## Feedback record for `pc` (asserts bounds).
proc feedbackAt*(cb: CodeBlock, pc: int): ptr SiteFeedback {.inline.} =
  assert cb != nil
  assert pc >= 0 and pc < cb.feedbackCount
  addr cb.feedback[pc]

## Constant pool entry `idx` (asserts bounds).
proc constantAt*(cb: CodeBlock, idx: int): Value {.inline.} =
  assert cb != nil
  assert idx >= 0 and idx < cb.constantCount
  cb.constants[idx]

## Record a value flowing through `pc`; bumps `feedbackVersion` when
## type facts change. Shape identity alone does not bump: workloads
## minting fresh shapes per activation (per-request wrapper objects,
## capture envs with distinct prototype cells) would otherwise retire
## optimizing code on every request, and every shape-sensitive
## optimized guard rechecks shape at runtime anyway.
proc recordSiteValue*(cb: CodeBlock, pc: int, v: Value) {.inline.} =
  let fb = feedbackAt(cb, pc)
  let oldTypes = fb.value.types
  recordValue(fb.value, v)
  if fb.value.types != oldTypes:
    inc cb.feedbackVersion

## Record a tier exit of `kind` at `pc` (site and block counters).
proc recordSiteExit*(cb: CodeBlock, pc: int, kind: uint8) =
  let site = feedbackAt(cb, pc)
  inc site.exitTotal
  site.lastExitKind = kind
  recordExit(cb.exits, kind)

## Record binary-arithmetic operand/result kinds at `site`; bumps `feedbackVersion` on fact change.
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

## Record numeric comparison operands at `site` (stored in the site's
## `binaryArith` profile: operand type masks + non-integral poison);
## bumps `feedbackVersion` on fact change. Lets the optimizing tier
## gate int32 comparison specialization the same way as arithmetic.
proc recordCompareAt*(cb: CodeBlock, site: int, a, b: Value) =
  let fb = feedbackAt(cb, site)
  let oldLhs = fb.binaryArith.lhsTypes
  let oldRhs = fb.binaryArith.rhsTypes
  let oldFlags = fb.binaryArith.flags
  if fb.binaryArith.samples < profileSampleCap:
    inc fb.binaryArith.samples
  fb.binaryArith.lhsTypes =
    TypeMask(uint32(fb.binaryArith.lhsTypes) or uint32(typeMaskOf(a)))
  fb.binaryArith.rhsTypes =
    TypeMask(uint32(fb.binaryArith.rhsTypes) or uint32(typeMaskOf(b)))
  if (fb.binaryArith.flags and arithFlagNonIntegral) == 0 and
      (isNonIntegralNumber(a) or isNonIntegralNumber(b)):
    fb.binaryArith.flags = uint16(uint32(fb.binaryArith.flags) or
      uint32(arithFlagNonIntegral))
  if fb.binaryArith.lhsTypes != oldLhs or
      fb.binaryArith.rhsTypes != oldRhs or
      fb.binaryArith.flags != oldFlags:
    inc cb.feedbackVersion

## Type mask for a value already verified numeric (one tag test instead
## of the full `typeMaskOf` walk).
proc numericTypeMask(v: Value): TypeMask {.inline.} =
  if isInt32(v): TypeMask(tmInt32) else: TypeMask(tmDouble)

## Fast-path `recordSiteValue` for interpreter stores: saturating sample
## count, one-test numeric mask, cell shape still tracked exactly.
proc recordSiteValueFast*(cb: CodeBlock, pc: int, v: Value) {.inline.} =
  let fb = feedbackAt(cb, pc)
  if fb.value.samples < profileSampleCap:
    inc fb.value.samples
  let m = if isNumber(v): numericTypeMask(v) else: typeMaskOf(v)
  let nt = TypeMask(uint32(fb.value.types) or uint32(m))
  if nt != fb.value.types:
    fb.value.types = nt
    inc cb.feedbackVersion
  if isCell(v):
    fb.value.lastShapeId = cellHeader(v).shapeId

## Fast-path `recordBinaryArithAt` for verified-numeric operands/results:
## identical profile facts, numeric masks, and the non-integral test is
## skipped once its poison flag is set (it can never clear).
proc recordBinaryArithNumericAt*(cb: CodeBlock, site: int, a, b, result: Value,
    overflow: bool = false) {.inline.} =
  let fb = feedbackAt(cb, site)
  let oldLhs = fb.binaryArith.lhsTypes
  let oldRhs = fb.binaryArith.rhsTypes
  let oldResult = fb.binaryArith.resultTypes
  let oldFlags = fb.binaryArith.flags
  if fb.binaryArith.samples < profileSampleCap:
    inc fb.binaryArith.samples
  fb.binaryArith.lhsTypes =
    TypeMask(uint32(fb.binaryArith.lhsTypes) or uint32(numericTypeMask(a)))
  fb.binaryArith.rhsTypes =
    TypeMask(uint32(fb.binaryArith.rhsTypes) or uint32(numericTypeMask(b)))
  fb.binaryArith.resultTypes =
    TypeMask(uint32(fb.binaryArith.resultTypes) or uint32(numericTypeMask(result)))
  if overflow:
    fb.binaryArith.flags = uint16(uint32(fb.binaryArith.flags) or
      uint32(arithFlagOverflow) or uint32(arithFlagInt32Overflow))
  if isDouble(result):
    if cast[uint64](asDouble(result)) == 0x8000_0000_0000_0000'u64:
      fb.binaryArith.flags = uint16(uint32(fb.binaryArith.flags) or
        uint32(arithFlagNegativeZero))
    if (fb.binaryArith.flags and arithFlagNonIntegral) == 0 and
        isNonIntegralNumber(result):
      fb.binaryArith.flags = uint16(uint32(fb.binaryArith.flags) or
        uint32(arithFlagNonIntegral))
  if fb.binaryArith.lhsTypes != oldLhs or
      fb.binaryArith.rhsTypes != oldRhs or
      fb.binaryArith.resultTypes != oldResult or
      fb.binaryArith.flags != oldFlags:
    inc cb.feedbackVersion

## Fast-path `recordCompareAt` for verified-numeric operands.
proc recordCompareNumericAt*(cb: CodeBlock, site: int, a, b: Value) {.inline.} =
  let fb = feedbackAt(cb, site)
  let oldLhs = fb.binaryArith.lhsTypes
  let oldRhs = fb.binaryArith.rhsTypes
  let oldFlags = fb.binaryArith.flags
  if fb.binaryArith.samples < profileSampleCap:
    inc fb.binaryArith.samples
  fb.binaryArith.lhsTypes =
    TypeMask(uint32(fb.binaryArith.lhsTypes) or uint32(numericTypeMask(a)))
  fb.binaryArith.rhsTypes =
    TypeMask(uint32(fb.binaryArith.rhsTypes) or uint32(numericTypeMask(b)))
  if (fb.binaryArith.flags and arithFlagNonIntegral) == 0 and
      (isNonIntegralNumber(a) or isNonIntegralNumber(b)):
    fb.binaryArith.flags = uint16(uint32(fb.binaryArith.flags) or
      uint32(arithFlagNonIntegral))
  if fb.binaryArith.lhsTypes != oldLhs or
      fb.binaryArith.rhsTypes != oldRhs or
      fb.binaryArith.flags != oldFlags:
    inc cb.feedbackVersion

## Record an array access (base/index/found) at `site`; bumps `feedbackVersion` on fact change.
proc recordArrayAccessAt*(cb: CodeBlock, site: int, base: Value, idx: int,
    found: bool) =
  let fb = feedbackAt(cb, site)
  let oldModes = fb.array.observedModes
  let oldFlags = fb.array.flags
  recordArrayAccess(fb.array, base, idx, found)
  if fb.array.observedModes != oldModes or fb.array.flags != oldFlags:
    inc cb.feedbackVersion

## Record a call target id at `site`; bumps `feedbackVersion` on fact change.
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

## Record a property hit (shape+offset) at `site`; bumps
## `feedbackVersion` on fact change. A bare shape-id change does not
## bump (see `recordSiteValue`): baked property offsets are guarded
## by an exact shape compare at runtime, and fresh-shape workloads
## (per-request objects) would otherwise churn recompilation.
proc recordPropertyHitAt*(cb: CodeBlock, site: int, shapeId: uint32,
    offset: int) =
  let fb = feedbackAt(cb, site)
  let oldOffset = fb.property.lastOffset
  let oldVariants = fb.property.variantCount
  let oldMega = fb.property.megamorphic
  recordPropertyHit(fb.property, shapeId, offset)
  if fb.property.lastOffset != oldOffset or
      fb.property.variantCount != oldVariants or
      fb.property.megamorphic != oldMega:
    inc cb.feedbackVersion

## Record a property miss (shape) at `site`; bumps `feedbackVersion`
## on fact change (bare shape-id changes excluded, as in
## `recordPropertyHitAt`).
proc recordPropertyMissAt*(cb: CodeBlock, site: int, shapeId: uint32) =
  let fb = feedbackAt(cb, site)
  let oldOffset = fb.property.lastOffset
  let oldVariants = fb.property.variantCount
  let oldMega = fb.property.megamorphic
  recordPropertyMiss(fb.property, shapeId)
  if fb.property.lastOffset != oldOffset or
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
  # Barrier deopts are planned control flow (calls at handler depth
  # resume in Baseline by design), not failed specializations: they
  # must not count toward backoff, or any function with a call inside
  # try{} cycles install/backoff forever. Throw-to-handler exits
  # likewise deliver control flow, not guard failures.
  if kind != exitBarrier and kind != exitThrowToHandler:
    noteOptExit(cb.tier)

## Optimizing-exit count recorded for `pc` (0 when none).
proc optExitCountAt*(cb: CodeBlock, pc: int): uint32 {.inline.} =
  if cb == nil or pc < 0 or pc >= cb.optExitSiteCount or
      cb.optExitSites == nil:
    return 0'u32
  cb.optExitSites[pc].count

## Last optimizing-exit kind recorded for `pc` (`exitOther` when none).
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

## True when `cb` exists and has not been invalidated.
proc codeBlockValid*(cb: CodeBlock): bool {.inline.} =
  cb != nil and not cb.invalidated

## Install the Baseline/native entry pointer on a code block (inline setter).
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
  let prevCode = cast[CodeBlock](fb.callIcCode)
  cb.icRoots[rootIdx] = callee
  fb.callIcRootIdx = int32(rootIdx)
  fb.callIcCodeId = code.id
  fb.callIcCode = cast[pointer](code)
  # Relearning the same code for a fresh closure cell must not bump
  # the feedback version: per-request closures would otherwise
  # retire optimizing code (and force recompilation) on every call.
  if prevCode != code:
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
  if idx < 0 or idx >= cb.icRootCount:
    return nil
  let cand = cast[CodeBlock](fb.callIcCode)
  if cand == nil or not codeBlockValid(cand) or cand.id != fb.callIcCodeId:
    inc fb.callIcMisses
    return nil
  if cb.icRoots[idx] == callee:
    inc fb.callIcHits
    return cand
  # Fresh closure, same code: the IC is keyed by code block, not cell
  # identity, so a new closure cell for the learned code still hits
  # (the root slot is refreshed without a feedback-version bump).
  if isCell(callee) and kindOfCell(callee) == cellFunction and
      cast[CodeBlock](functionCode(callee)) == cand:
    cb.icRoots[idx] = callee
    inc fb.callIcHits
    return cand
  inc fb.callIcMisses
  nil

proc registerCodeBlockWithRuntime*(rt: Runtime, cb: CodeBlock): int =
  ## Register a code block in the runtime code registry.
  assert rt != nil
  assert cb != nil
  result = registerCodeBlock(rt, cast[pointer](cb))
  codeByIdInsert(rt, cb)

proc findCodeBlock*(rt: Runtime, id: uint32): CodeBlock =
  ## Find a registered code block by id. Returns nil when absent.
  ## Hash-index probe first (first-registration-wins); on a miss the
  ## index may simply not hold this id (duplicate registrations
  ## shadowed by an earlier block, blocks from before the index
  ## existed), so fall back to the registry scan, which stays
  ## authoritative.
  if rt == nil:
    return nil
  if rt.codeById != nil and rt.codeByIdCap > 0:
    let mask = uint32(rt.codeByIdCap - 1)
    var idx = int(codeIdHash(id) and mask)
    while true:
      let cur = rt.codeById[idx]
      if cur == nil:
        break
      let cb = cast[CodeBlock](cur)
      if cb.id == id:
        return cb
      idx = int((uint32(idx) + 1) and mask)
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
