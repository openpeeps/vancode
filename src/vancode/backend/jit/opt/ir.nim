## Optimizing-tier SSA/CFG IR built from vancode bytecode.
##
## The IR keeps the canonical frame as the deopt source of truth: every
## bytecode-level instruction that writes a slot records its boxed result in
## the frame slot, so a guard exit only needs to resume Baseline at the exact
## bytecode pc. SSA values carry typed unboxed spills (double/bool) or tagged
## values; conversions (number/bool guards, boxing) are inserted from use
## demand derived from feedback-specialized operations.

import ../../../abi/value
import ../../../abi/types
import ../../../abi/instr
import ../../heap
import ../../code
import ../../feedback
import ../../vm
import ../layout
import ./rawvec

const
  optNoValue* = -1'i32 ## No SSA value (sentinel).
  optNoBlock* = -1'i32 ## No IR block (sentinel).
  optMaxInlineInstrs* = 32 ## Inline budget: max callee instructions.
  optMaxInlineFrame* = 32 ## Inline budget: max callee frame slots.
  optMaxInlineDepth* = 2 ## Inline budget: max nesting depth (2 = one nested leaf call).
  irFlagForceTagged* = 1'u32 ## Instruction flag: force tagged (boxed) representation.
  irFlagInlined* = 2'u32 ## Instruction flag: produced by inlining.
  irFlagNoBoundsCheck* = 4'u32
  irFlagPlannedBarrier* = 8'u32
    ## Instruction flag: ioBarrierDeopt is planned control flow
    ## (handler-depth barrier, exempt from backoff counting) rather
    ## than a failed specialization (extension-op barrier).
    ## Instruction flag: array bounds check proven redundant by the
    ## loop condition (see eliminateBoundsChecks).

type
  OptType* = enum
    ## SSA value representation chosen by the optimizing tier.
    otTagged = 0'u8
    otDouble = 1'u8
    otBool = 2'u8
    otBuilder = 3'u8
    otInt32 = 4'u8
      ## Unboxed int32 in an 8-byte spill (sign-extended int64 bits).
      ## Overflow exits to Baseline at the exact pc.
    otUInt32 = 5'u8
      ## Unboxed uint32 in an 8-byte spill (zero-extended). Result
      ## of `>>>` and the input of unsigned-sensitive consumers;
      ## converts to otInt32 by sign-extension of the low word and
      ## to otDouble exactly (values are < 2^32).

  IrOp* = enum
    ## Typed SSA operation (subset of bytecode, plus conversions/guards
    ## and builder/string intrinsics).
    ioNop = 0
    ioEntrySlot
    ioConst
    ioPhi
    ioMove
    ioGuardNumber
    ioGuardBool
    ioGuardValue
    ioInlineGuard
    ioToBool
    ioBoxDouble
    ioBoxBool
    ioGuardInt32
      ## Tagged int32 -> unboxed int32 (guards the tag).
    ioGuardInt32D
      ## Double -> unboxed int32 (guards integral + int32 range).
    ioIntToDouble
      ## Unboxed int32 -> double (non-failing).
    ioBoxInt32
      ## Unboxed int32 -> tagged int32 (non-failing).
    ioIntToBool
      ## Unboxed int32 -> bool (nonzero test, non-failing).
    ioGuardUInt32
      ## Tagged number -> zero-extended uint32 (guards tag + range).
    ioGuardUInt32D
      ## Double -> zero-extended uint32 (guards integral + range).
    ioUIntToDouble
      ## Zero-extended uint32 -> double (non-failing parts via the
      ## shared int-to-double emission; spill is zero-extended).
    ioUIntToInt32
      ## Zero-extended uint32 -> sign-extended int32 (non-failing).
    ioIntToUInt32
      ## Int32 bits -> zero-extended uint32 (non-failing).
    ioBoxUInt32
      ## Zero-extended uint32 -> tagged number via double.
    ioAddD
    ioSubD
    ioMulD
    ioDivD
    ioModD
    ioAddI
    ioSubI
    ioMulI
    ioDivI
    ioModI
    ioBitAnd
    ioBitOr
    ioBitXor
    ioShl
    ioShr
    ioUShr
    ioBitNot
    ioBitAndI
    ioBitOrI
    ioBitXorI
    ioShlI
    ioShrI
    ioBitNotI
      ## `ioUShr` stays on the double path: its result can exceed
      ## int32 range and is not representable as `otInt32`.
    ioEqD
    ioLtD
    ioLeD
    ioGtD
    ioGeD
    ioEqI
    ioLtI
    ioLeI
    ioGtI
    ioGeI
    ioUShrI
      ## Logical shift right on uint32 operands (count masked to
      ## 5 bits); result zero-extended uint32.
    ioLoadGlobal
    ioStoreGlobal
    ioLoadModuleGlobal
    ioStoreModuleGlobal
    ioGetLength
    ioIsNumber
    ioStringConcat
    ioStringIndex
    ioStringCharCodeAt
    ioArrayGet
    ioArraySet
    ioPropGet
    ioPropSet
    ioNewArray
    ioNewObject
    ioNewFunction
    ioNewEnvScope
    ioLoadCapture
    ioStoreCapture
    ioPushHandler
    ioPopHandler
    ioThrow
    ioBarrierDeopt
    ioBuilderNew
    ioBuilderAppend
    ioBuilderLength
    ioBuilderFreeze
    ioHostCall
    ioCall
    ioIntrinsicFloor
    ioIntrinsicCeil
    ioIntrinsicAbs
    ioIntrinsicSqrt
    ioIntrinsicRound
    ioIntrinsicTrunc
    ioReturn
    ioReturnEmpty
    ioJump
    ioBranchFalse
    ioBranchTrue
    ioHalt
    ioDefineAccessor
    ioCompareGen
    ioExtensionCall
    ioNeI
    ioNeD
    ioNegD
    ioNotGen
    ioTypeofGen
    ioEntryValue

  IrInst* = object
    ## One SSA instruction. `a`/`b` are SSA value ids (or frame slots for
    ## slot ops); `imm` carries constants/call descriptors.
    op*: IrOp
      ## Operation.
    result*: int32
      ## Produced SSA value id (-1 = none).
    a*, b*: int32
      ## Operand value ids / slots.
    imm*: uint64
      ## Immediate payload (constant bits, code id, key, ...).
    pc*: int32
      ## Source bytecode pc.
    resumePc*: int32
      ## Deopt resume pc (= `pc` for most ops).
    syncSlot*: int32
      ## Canonical frame slot this instruction syncs its boxed result to.
    site*: int32
      ## Feedback site (= `pc`).
    aux*: int32
      ## Aux operand (block id, slot, ... per op).
    aux2*: int32
      ## Second aux operand.
    nextConv*: int32
      ## Next conversion in this value's conversion chain.
    flags*: uint32
      ## `irFlag*` bits.
    thisVal*: int32
      ## Receiver SSA value + 1 for `ioInlineGuard` (0 = none;
      ## receiver-threaded inline guards only). `ioCall` carries
      ## its receiver in `b` instead. Read via `instThisVal`.

  PhiIncoming* = object
    ## One phi edge: `value` flowing from predecessor block `pred`.
    pred*: int32
      ## Predecessor block id.
    value*: int32
      ## Incoming SSA value id.

  IrBlock* = object
    ## One basic block of the IR CFG (instruction ids in `insts`).
    id*: int32
      ## Block id.
    startPc*, endPc*: int32
      ## Source pc range [startPc, endPc).
    insts*: RawVec[int32]
      ## Instruction indices in `IrFunction.insts`.
    succ*: array[2, int32]
      ## Successor block ids (branch targets).
    succCount*: int32
      ## Live successor count (0/1/2).
    preds*: RawVec[int32]
      ## Predecessor block ids.
    phiCount*: int32
      ## Leading phi instructions.
    idom*: int32
      ## Immediate dominator block id.
    rpoIdx*: int32
      ## Reverse-postorder index.
    isLoopHeader*: bool
      ## Loop-header block (OSR/backedge target).

  CallTarget* = object
    ## Resolved call target for one call instruction.
    cb*: pointer
      ## Target code block (raw `CodeBlock`).
    calleeBits*: uint64
      ## Callee value bits the resolution was learned for.

  IrFunction* = object
    ## Whole-function IR: blocks/instructions plus per-value side tables
    ## (types, definitions, conversion chains, phi edges, call info).
    cb*: CodeBlock
      ## Source code block (nil while inlining helpers build).
    blocks*: RawVec[IrBlock]
      ## Basic blocks by id.
    insts*: RawVec[IrInst]
      ## Instructions by index.
    valType*: RawVec[uint8]
      ## Per-value `OptType` byte.
    valDefBlock*: RawVec[int32]
      ## Defining block per value.
    valDefPc*: RawVec[int32]
      ## Defining pc per value.
    valConvHead*: RawVec[int32]
      ## Head of each value's conversion chain.
    valConvTail*: RawVec[int32]
      ## Tail of each value's conversion chain.
    phiIns*: RawVec[PhiIncoming]
      ## Phi edge records (block-local ranges).
    callArgs*: RawVec[int32]
      ## Call argument value ids (per-call ranges).
    callTargets*: RawVec[CallTarget]
      ## Resolved call targets (per call instruction).
    frameSize*: int32
      ## Canonical frame size.
    instrCount*: int32
      ## Source instruction count.
    entryBlock*: int32
      ## Entry block id.
    entrySlots*: RawVec[int32]
      ## Frame slot per SSA value at entry (inlined frames).
    entryThisValue*: int32
      ## SSA value for the entry `thisValue` (single ioEntryValue def in
      ## the entry block; -1 until created in buildOptimizedIr).
    slotMap*: ptr UncheckedArray[int32]
      ## Slot -> SSA value map for the entry frame.
    liveVal*: RawVec[uint8]
      ## Liveness flags per value.
    liveInSet*: RawVec[uint64]
      ## Block liveness bitsets (liveInWords per block); see
      ## `computeBlockLiveness`. Empty until computed.
    liveOutSet*: RawVec[uint64]
      ## Block liveness bitsets (liveInWords per block).
    liveWords*: int32
      ## Words per block in `liveInSet`/`liveOutSet` (0 = none).
    promotedGlobals*: RawVec[tuple[slot, phi, header: int32]]
      ## Loop-global promotions applied by promoteLoopGlobals:
      ## (module global slot, header phi value, loop header block).
    hasUnsupported*: bool
      ## An unsupported opcode was seen (decline optimization).
    inlineCount*: int32
      ## Inlined instruction budget consumed.
    inlineEnds*: RawVec[tuple[guardIdx: int32, moveIdx: int32]]
      ## Per-inline-guard completing ioMove index (global inst id).
      ## The emitter derives block-local end positions from these
      ## after compaction passes have run.
    guardFoldFixups*: RawVec[tuple[guardIdx, target, convIdx: int32]]
      ## Fallback fixups from folds through ioInlineGuard completing
      ## moves: when the folded target is defined inside the inlined
      ## body, the guard-mismatch dynamic call writes only the guard
      ## result, so the emitter replays conversion `convIdx` from it
      ## into `target` on that path (see `foldConversionRoundtrips`).
      ## Keyed by guard instruction index: materializeTypes rewrites
      ## the guard's result operand to a newer version id.
    numValues*: int32
      ## SSA value count (high-water id + 1).

## Free all raw-vector storage of an IR function (leaves `fn` zeroed).
proc freeIrFunction*(fn: var IrFunction) =
  for i in 0 ..< fn.blocks.len:
    freeRawVec(fn.blocks.data[i].insts)
    freeRawVec(fn.blocks.data[i].preds)
  freeRawVec(fn.blocks)
  freeRawVec(fn.insts)
  freeRawVec(fn.valType)
  freeRawVec(fn.valDefBlock)
  freeRawVec(fn.valDefPc)
  freeRawVec(fn.valConvHead)
  freeRawVec(fn.valConvTail)
  freeRawVec(fn.phiIns)
  freeRawVec(fn.callArgs)
  freeRawVec(fn.callTargets)
  freeRawVec(fn.entrySlots)
  freeRawVec(fn.inlineEnds)
  freeRawVec(fn.guardFoldFixups)
  if fn.slotMap != nil:
    dealloc(cast[pointer](fn.slotMap))
    fn.slotMap = nil
  freeRawVec(fn.promotedGlobals)
  freeRawVec(fn.liveVal)
  freeRawVec(fn.liveInSet)
  freeRawVec(fn.liveOutSet)
  fn.liveWords = 0
  fn.numValues = 0

proc newValue(fn: var IrFunction, typ: OptType, defBlock: int32,
    defPc: int32): int32 =
  result = fn.numValues
  inc fn.numValues
  fn.valType.add(uint8(typ))
  fn.valDefBlock.add(defBlock)
  fn.valDefPc.add(defPc)
  fn.valConvHead.add(optNoValue)
  fn.valConvTail.add(optNoValue)

proc addInst(fn: var IrFunction, blk: int32, inst: IrInst): int32 =
  result = int32(fn.insts.len)
  fn.insts.add(inst)
  if blk >= 0:
    fn.blocks.data[blk].insts.add(result)

proc attachConv(fn: var IrFunction, value: int32, convIdx: int32) =
  let tail = fn.valConvTail.data[value]
  if tail == optNoValue:
    fn.valConvHead.data[value] = convIdx
    fn.valConvTail.data[value] = convIdx
  else:
    fn.insts.data[tail].nextConv = convIdx
    fn.valConvTail.data[value] = convIdx

proc writesDstSlot(op: OpcodeId): bool {.inline.} =
  if op == opStoreGlobal or op == opStoreModuleGlobal or op == opJump or
      op == opJumpIfFalse or op == opJumpIfTrue or isFusedJumpOp(op) or
      op == opReturn or
      op == opThrow or op == opHalt or op == opLoopHint or
      op == opPushHandler or op == opPopHandler or op == opSetIndex or
      op == opSetProperty or op == opStoreCapture or op == opNop:
    return false
  true

proc isTerminatorOp(op: IrOp): bool {.inline.} =
  op == ioReturn or op == ioReturnEmpty or op == ioJump or
    op == ioBranchFalse or op == ioBranchTrue or op == ioHalt or
    op == ioThrow or op == ioBarrierDeopt

# --------------------------------------------------------------------------
# Translation
# --------------------------------------------------------------------------

type
  TranslateOutcome* = enum
    ## Result of translating one bytecode instruction to IR.
    trOk
      ## Translated inline.
    trReturn
      ## Translated as a return terminator.
    trUnsupported
      ## Cannot translate (whole function declines).

  TranslateCtx = object
    exec: JitExec
    srcCb: CodeBlock
    blockAtPc: ptr UncheckedArray[int32]
    blockId: int32
    inlined: bool
    snapPc: int32
    callPc: int32
    depth: int32
    returnValue: int32
    handlerDepth: int32
    thisValue: int32
      ## Inlined frames only: call-site receiver SSA bound to
      ## the callee's entry-this reads (-1 = none/plain call).
    allowIntSpec: bool
      ## False for self-recursive functions: they keep the double path
      ## so the unboxed fast-entry ABI (double registers) stays valid.

proc instThisVal*(inst: IrInst): int32 {.inline.} =
  ## Receiver SSA value carried by an `ioInlineGuard` (or -1).
  if inst.thisVal > 0: inst.thisVal - 1 else: -1

proc findDefInst(fn: var IrFunction, v: int32): int32 =
  if v < 0 or v >= fn.numValues:
    return -1
  let defBlock = fn.valDefBlock.data[v]
  if defBlock < 0:
    return -1
  let b = fn.blocks.data[defBlock]
  for i in 0 ..< b.insts.len:
    let idx = b.insts.data[i]
    if fn.insts.data[idx].result == v:
      return idx
  -1

proc constValueOf*(fn: var IrFunction, v: int32,
    outBits: var uint64): bool =
  var cur = v
  for _ in 0 ..< 16:
    let defInst = findDefInst(fn, cur)
    if defInst < 0:
      return false
    let inst = fn.insts.data[defInst]
    if inst.op == ioConst:
      outBits = inst.imm
      return true
    if inst.op == ioMove:
      cur = inst.a
      continue
    return false

proc isStringConst(fn: var IrFunction, v: int32): bool =
  ## Whether SSA value `v` is a compile-time string constant (after
  ## move chains): such operands must never be typed otDouble by
  ## specialization (materializeTypes cannot represent them).
  var bits: uint64 = 0
  if not constValueOf(fn, v, bits):
    return false
  let val = fromBits(bits)
  isCell(val) and kindOfCell(val) == cellString

proc hasSelfCallSite(cb: CodeBlock): bool =
  ## True when any site's learned call IC targets `cb` itself.
  if cb == nil or cb.unlinked == nil:
    return false
  for pc in 0 ..< int(cb.unlinked.instrCount):
    let ins = cb.unlinked.instrs[pc]
    if ins.op == opCall and int(ins.site) >= 0 and
        int(ins.site) < cb.feedbackCount:
      let fb = feedbackAt(cb, int(ins.site))
      if fb.callIcCode != nil and
          cast[CodeBlock](fb.callIcCode) == cb:
        return true
  false

proc findInlineReturn(callee: CodeBlock, endPc: var int32,
    allowCalls: bool = false): bool =
  ## Shape check for an inlineable callee: straight-line body ending
  ## in opReturn. With allowCalls (one nesting level remaining), a
  ## nested opCall is accepted when its site IC is learned,
  ## monomorphic, and its target is itself a leaf (checked with
  ## allowCalls=false), so depth budgets hold by construction.
  if callee == nil or callee.unlinked == nil:
    return false
  let n = callee.unlinked.instrCount
  if n <= 0 or n > optMaxInlineInstrs:
    return false
  if int(callee.unlinked.frameSize) > optMaxInlineFrame:
    return false
  var pc = 0
  while pc < n:
    let ins = callee.unlinked.instrs[pc]
    case ins.op
    of opJump, opJumpIfFalse, opJumpIfTrue, opJumpIfLtImm, opJumpIfLeImm,
       opJumpIfGtImm, opJumpIfGeImm, opJumpIfEqImm, opJumpIfNeImm,
       opJumpIfLt, opJumpIfLe, opJumpIfGt, opJumpIfGe, opJumpIfEq,
       opJumpIfNe, opPushHandler, opPopHandler,
       opThrow, opHalt, opLoadCapture, opStoreCapture, opNewEnvScope:
      # Control flow cannot inline straight-line; capture-env ops
      # need the callee env threaded into the inlined frame
      # (not yet modeled). Everything else is attempted and
      # declines via translate rollback when the opt tier cannot
      # represent it in an inlined body.
      return false
    of opCall:
      if not allowCalls or ins.a < 0 or ins.imm < 0 or
          int(ins.site) < 0 or int(ins.site) >= callee.feedbackCount:
        return false
      let nfb = feedbackAt(callee, int(ins.site))
      if nfb.callIcCode == nil or nfb.callIcRootIdx < 0 or
          nfb.call.megamorphic or nfb.call.variantCount > 1:
        return false
      let nested = cast[CodeBlock](nfb.callIcCode)
      if nested == nil or nested.unlinked == nil or
          not codeBlockValid(nested) or nested.id != nfb.callIcCodeId or
          nested == callee:
        return false
      var nestedEnd = -1'i32
      if not findInlineReturn(nested, nestedEnd):
        return false
    of opReturn:
      endPc = int32(pc)
      return true
    else:
      discard
    inc pc
  false

proc translateCallFallback(fn: var IrFunction, ctx: var TranslateCtx,
    pc: int32, ins: Instr, slots: ptr UncheckedArray[int32],
    thisVal: int32, outcome: var TranslateOutcome) =
  ## Emit a generic `ioCall`. When the site IC is learned, the target is
  ## baked in (direct guarded call with dynamic fallback). When it is
  ## not learned yet, append a nil-target entry: the emitter routes the
  ## call straight to the dynamic helper, which resolves the callee,
  ## learns the IC, and retires this code via the feedback version
  ## bump. `thisVal` carries the receiver SSA value for
  ## `thisBeforeArgs` calls (optNoValue = inherit caller's `this`).
  outcome = trUnsupported
  if ins.a < 0 or ins.imm < 0:
    return
  let argc = int(ins.imm)
  if argc > 0:
    if ins.b < 0 or int(ins.b) + argc > fn.frameSize:
      return
  if int(ins.site) < 0 or int(ins.site) >= ctx.srcCb.feedbackCount:
    return
  let fb = feedbackAt(ctx.srcCb, int(ins.site))
  var target: CodeBlock = nil
  var expectedBits: uint64 = 0
  var dynReason = ""
  if fb.callIcCode == nil or fb.callIcRootIdx < 0:
    dynReason = "no-ic samples=" & $fb.call.samples
  else:
    let rootIdx = int(fb.callIcRootIdx)
    if ctx.srcCb.icRoots == nil or rootIdx >= ctx.srcCb.icRootCount:
      dynReason = "bad-root-idx"
    else:
      let expected = ctx.srcCb.icRoots[rootIdx]
      if isEmpty(expected):
        dynReason = "empty-root"
      else:
        let cand = cast[CodeBlock](fb.callIcCode)
        if cand == nil or cand.unlinked == nil or
            not codeBlockValid(cand) or cand.id != fb.callIcCodeId:
          dynReason = "bad-target"
        else:
          target = cand
          expectedBits = bitsOf(expected)
  if target == nil:
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt call dynamic cb=" & $ctx.srcCb.id &
        " pc=" & $pc & " reason=" & dynReason &
        " variants=" & $fb.call.variantCount &
        " mega=" & $fb.call.megamorphic)
  let callPc = pc
  let calleeVal = slots[int(ins.a)]
  let argOff = fn.callArgs.len
  for i in 0 ..< argc:
    fn.callArgs.add(slots[int(ins.b) + i])
  let targetIdx = fn.callTargets.len
  fn.callTargets.add(CallTarget(cb: cast[pointer](target),
    calleeBits: expectedBits))
  let res = newValue(fn, otTagged, ctx.blockId, ctx.snapPc)
  let syncDst = if ctx.inlined: -1'i32 else: ins.dst
  let pcForInst = if ctx.inlined: ctx.callPc else: pc
  discard addInst(fn, ctx.blockId, IrInst(op: ioCall, result: res,
    a: calleeVal, b: thisVal, imm: uint64(targetIdx), pc: pcForInst,
    resumePc: ctx.snapPc, syncSlot: syncDst, site: int32(ins.site),
    aux: int32(argOff), aux2: int32(argc), nextConv: optNoValue,
    flags: 0))
  if ins.dst >= 0:
    slots[int(ins.dst)] = res
  outcome = trOk

proc intSpecPoisoned(cb: CodeBlock, site: int32): bool {.inline.} =
  ## True when optimizing-tier exits at `site` already proved that the
  ## int32 specialization overflows or produces a deopt-guarded -0.0.
  ## Recompiling the same specialization after feedback-free exits would
  ## deopt again; the double path is the correct shape.
  if cb == nil or site < 0 or int(site) >= cb.feedbackCount:
    return false
  let sf = feedbackAt(cb, int(site))
  sf.exitTotal > 0'u32 and
    (sf.lastExitKind == exitOverflow or
      sf.lastExitKind == exitNegativeZero)

proc intArithProfileOk(ctx: TranslateCtx, site: int32): bool =
  ## Profile gate for int32 specialization of arithmetic/bitwise sites:
  ## enough samples, operands always numeric, result always numeric, and
  ## no overflow / non-integral / negative-zero fact ever recorded.
  if site < 0 or int(site) >= ctx.srcCb.feedbackCount:
    return false
  if intSpecPoisoned(ctx.srcCb, site):
    return false
  let p = feedbackAt(ctx.srcCb, int(site)).binaryArith
  if p.samples < 8:
    return false
  let numMask = uint32(tmInt32 or tmDouble)
  if (uint32(p.lhsTypes) and not numMask) != 0:
    return false
  if (uint32(p.rhsTypes) and not numMask) != 0:
    return false
  if uint32(p.resultTypes) != tmInt32 and
      uint32(p.resultTypes) != tmDouble:
    return false
  (p.flags and uint16(arithFlagOverflow or arithFlagInt32Overflow or
    arithFlagNonNumeric or arithFlagNegativeZero or
    arithFlagNonIntegral)) == 0

proc pureIntArithAt(ctx: TranslateCtx, site: int32): bool =
  ## `opAddNumber` results are always double-tagged in the interpreter
  ## (loop slots therefore carry integral doubles), so operand/result
  ## masks accept int32-or-double; the non-integral poison flag keeps
  ## float loops on the double path. Runtime guards still protect
  ## every execution; this gate only chooses the specialized shape.
  ctx.allowIntSpec and intArithProfileOk(ctx, site)

proc isIntOrigin(fn: var IrFunction, v: int32, depth: int32): bool =
  ## Heuristic: the value's definition chain consists only of int32
  ## constants, int32-specialized results, moves, and phis over those.
  ## Used for comparisons/bitwise where no operand profile exists.
  ## Correctness never depends on this (guards still emitted); it only
  ## chooses the specialized shape.
  if v < 0 or depth > 8 or int(v) >= int(fn.numValues):
    return false
  if fn.valType.data[int(v)] == uint8(otInt32):
    return true
  let di = findDefInst(fn, v)
  if di < 0:
    return false
  let inst = fn.insts.data[int(di)]
  case inst.op
  of ioConst:
    isInt32(fromBits(inst.imm))
  of ioStringCharCodeAt:
    # Integer code units when in range; materializeTypes types the
    # result otInt32 on int demand and the emitter deopts out-of-range
    # (NaN) back to Baseline at the host-call pc.
    true
  of ioMove:
    isIntOrigin(fn, inst.a, depth + 1)
  of ioPhi:
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    if cnt == 0:
      return false
    for k in 0 ..< cnt:
      if not isIntOrigin(fn, fn.phiIns.data[off + k].value, depth + 1):
        return false
    true
  else:
    false

proc liveIntCompareAt(ctx: TranslateCtx, site: int32, fn: var IrFunction,
    va, vb: int32): bool =
  ## Int-compare specialization gate: fires when exactly one
  ## operand is int-origin at translate time (the other side is a
  ## tagged phi/param) and the site profile is integral
  ## numeric-only. The blanket pure-int gate this replaces
  ## regressed binary_search by adding double-to-int guard
  ## conversions on live double operands; requiring a no-conversion
  ## int side and a tagged other side avoids that shape. Phi-vs-
  ## param loop bounds (both sides opaque at translate time) stay
  ## on the double path pending liveness-based phi typing.
  if not ctx.allowIntSpec:
    return false
  if site < 0 or int(site) >= ctx.srcCb.feedbackCount:
    return false
  let p = feedbackAt(ctx.srcCb, int(site)).binaryArith
  if p.samples < 8:
    return false
  let numMask = uint32(tmInt32 or tmDouble)
  if (uint32(p.lhsTypes) and not numMask) != 0:
    return false
  if (uint32(p.rhsTypes) and not numMask) != 0:
    return false
  if (p.flags and uint16(arithFlagNonIntegral or
      arithFlagNonNumeric)) != 0:
    return false
  let aInt = isIntOrigin(fn, va, 0)
  let bInt = isIntOrigin(fn, vb, 0)
  if aInt == bInt:
    return false
  let other = if aInt: vb else: va
  if other < 0 or int(other) >= int(fn.numValues):
    return false
  if fn.valType.data[int(other)] != uint8(otTagged):
    return false
  # Demanding otInt32 on a loop phi at translate time is unsafe:
  # phi incomings are not yet assigned, so the demand propagates
  # blind. Phi operands are handled post-translate by
  # `specializeIntCompares`, which sees completed incomings and
  # liveness. The compare operand is typically a move of the phi,
  # so chase moves to the defining instruction.
  var ov = other
  var di = findDefInst(fn, ov)
  while di >= 0 and fn.insts.data[int(di)].op == ioMove:
    ov = fn.insts.data[int(di)].a
    di = findDefInst(fn, ov)
  di < 0 or fn.insts.data[int(di)].op != ioPhi

proc translateBytecode(fn: var IrFunction, ctx: var TranslateCtx, pc: int32,
    ins: Instr, slots: ptr UncheckedArray[int32]): TranslateOutcome

proc tryInlineCall(fn: var IrFunction, ctx: var TranslateCtx, pc: int32,
    ins: Instr, slots: ptr UncheckedArray[int32], thisVal: int32,
    outcome: var TranslateOutcome) =
  outcome = trUnsupported
  if ctx.depth >= optMaxInlineDepth:
    return
  if ins.a < 0 or ins.imm < 0:
    return
  let calleeSlot = slots[int(ins.a)]
  let argc = int(ins.imm)
  if argc > 0:
    if ins.b < 0 or int(ins.b) + argc > fn.frameSize:
      return
  if int(ins.site) < 0 or int(ins.site) >= ctx.srcCb.feedbackCount:
    return
  let fb = feedbackAt(ctx.srcCb, int(ins.site))
  if fb.callIcCode == nil or fb.callIcRootIdx < 0:
    return
  let rootIdx = int(fb.callIcRootIdx)
  if rootIdx < 0 or rootIdx >= ctx.srcCb.icRootCount or
      ctx.srcCb.icRoots == nil:
    return
  let expectedCallee = ctx.srcCb.icRoots[rootIdx]
  if isEmpty(expectedCallee):
    return
  let calleeCb = cast[CodeBlock](fb.callIcCode)
  if calleeCb == nil or calleeCb.unlinked == nil or
      not codeBlockValid(calleeCb) or calleeCb.id != fb.callIcCodeId:
    return
  if calleeCb == ctx.srcCb:
    return
  if fb.call.megamorphic or fb.call.variantCount > 1:
    return
  var endPc: int32 = -1
  if not findInlineReturn(calleeCb, endPc,
      ctx.depth + 1 < optMaxInlineDepth):
    return

  let calleeFrame = int(calleeCb.unlinked.frameSize)
  let paramCount = int(calleeCb.unlinked.paramCount)
  if paramCount > calleeFrame:
    return
  let localSlots = cast[ptr UncheckedArray[int32]](
    alloc0(max(calleeFrame, 1) * sizeof(int32)))
  if localSlots == nil:
    return

  # Rollback point: a mid-body trUnsupported (e.g. an extension op in
  # the callee) must not leave the guard or partial body insts in
  # the block. Truncate every append-only structure the body
  # translation may have grown; value-id-indexed arrays are covered
  # by resetting numValues (later allocations overwrite the slots).
  let saveInsts = fn.insts.len
  let saveBlockInsts = fn.blocks.data[int(ctx.blockId)].insts.len
  let saveCallArgs = fn.callArgs.len
  let saveCallTargets = fn.callTargets.len
  let saveValues = fn.numValues
  let saveInlineEnds = fn.inlineEnds.len
  let saveInlineCount = fn.inlineCount
  template rollbackInline() =
    fn.insts.len = saveInsts
    fn.blocks.data[int(ctx.blockId)].insts.len = saveBlockInsts
    fn.callArgs.len = saveCallArgs
    fn.callTargets.len = saveCallTargets
    fn.numValues = saveValues
    fn.inlineEnds.len = saveInlineEnds
    fn.inlineCount = saveInlineCount

  let callPc = pc
  let calleeVal = slots[int(ins.a)]
  let res = newValue(fn, otTagged, ctx.blockId, callPc + 1)
  let argOff = fn.callArgs.len
  for i in 0 ..< argc:
    fn.callArgs.add(slots[int(ins.b) + i])
  # Guard the callee identity before executing the inlined body. On a
  # mismatch the emitted fallback performs a dynamic call for the same site.
  let guardIdx = addInst(fn, ctx.blockId, IrInst(op: ioInlineGuard,
    result: optNoValue, a: calleeVal, b: res,
    imm: bitsOf(expectedCallee), pc: callPc, resumePc: callPc,
    syncSlot: -1, site: int32(ins.site), aux: int32(argOff),
    aux2: int32(argc), nextConv: optNoValue, flags: 0,
    thisVal: (if thisVal >= 0: thisVal + 1 else: 0)))
  # Shared tagged empty constant for uninitialized / missing-argument slots.
  let emptyVal = newValue(fn, otTagged, ctx.blockId, callPc)
  discard addInst(fn, ctx.blockId, IrInst(op: ioConst, result: emptyVal,
    a: optNoValue, b: optNoValue, imm: uint64(emptyBits), pc: callPc,
    resumePc: callPc, syncSlot: -1, site: -1, aux: optNoValue, aux2: 0,
    nextConv: optNoValue, flags: 0))
  for i in 0 ..< calleeFrame:
    localSlots[i] = emptyVal
  for i in 0 ..< min(argc, paramCount):
    localSlots[i] = slots[int(ins.b) + i]

  var localCtx = TranslateCtx(
    exec: ctx.exec,
    srcCb: calleeCb,
    blockAtPc: ctx.blockAtPc,
    blockId: ctx.blockId,
    inlined: true,
    snapPc: callPc,
    callPc: callPc,
    depth: ctx.depth + 1,
    returnValue: optNoValue,
    handlerDepth: ctx.handlerDepth,
    thisValue: thisVal,
    # Int32 specialization stays off inside inlined bodies. The
    # status-4 failures that originally motivated this traced to
    # direct-call entry-args (frameLinked), and lifting was
    # stress-validated for correctness, but measured JS-shaped code
    # regresses (collatz 0.16s -> 0.22s): inlined arith on
    # double-valued operands pays guard/conversion overhead around
    # every op instead of direct double ops. Typed int helpers lose
    # only marginally (bodies are tiny). Self-recursive functions
    # keep the double path for the fast-entry ABI regardless.
    allowIntSpec: false)
  var retVal = emptyVal
  var calleePc: int32 = 0
  while calleePc <= endPc:
    let calleeIns = calleeCb.unlinked.instrs[int(calleePc)]
    let st = translateBytecode(fn, localCtx, calleePc, calleeIns, localSlots)
    if st == trUnsupported:
      rollbackInline()
      dealloc(cast[pointer](localSlots))
      return
    if st == trReturn:
      if localCtx.returnValue >= 0:
        retVal = localCtx.returnValue
      break
    inc calleePc
  dealloc(cast[pointer](localSlots))

  inc fn.inlineCount
  let moveIdx = addInst(fn, ctx.blockId, IrInst(op: ioMove, result: res,
    a: retVal, b: optNoValue, imm: 0, pc: callPc,
    resumePc: callPc + 1, syncSlot: (if ins.dst >= 0: ins.dst else: -1'i32),
    site: int32(ins.site), aux: optNoValue, aux2: 0,
    nextConv: optNoValue, flags: irFlagForceTagged))
  if ins.dst >= 0:
    slots[int(ins.dst)] = res
  fn.insts.data[int(guardIdx)].flags =
    uint32(fn.blocks.data[int(ctx.blockId)].insts.len)
  fn.inlineEnds.add((guardIdx, moveIdx))
  outcome = trOk

proc translateBytecode(fn: var IrFunction, ctx: var TranslateCtx, pc: int32,
    ins: Instr, slots: ptr UncheckedArray[int32]): TranslateOutcome =
  let blk = ctx.blockId
  let snapPc = ctx.snapPc
  let callPc = ctx.callPc
  let syncDst = if ctx.inlined: -1'i32 else: ins.dst
  let pcForInst = if ctx.inlined: callPc else: pc
  let site = int32(ins.site)

  template makeInst(irOp: IrOp, res: int32, aa: int32, bb: int32,
      im: uint64, sync: int32, resume: int32, auxv: int32,
      aux2v: int32): int32 =
    addInst(fn, blk, IrInst(op: irOp, result: res, a: aa, b: bb, imm: im,
      pc: pcForInst, resumePc: resume, syncSlot: sync, site: site,
      aux: auxv, aux2: aux2v, nextConv: optNoValue, flags: 0))

  # Registered `opCustom` entry-value kinds remap the dst slot to
  # the single entry-block def with no per-use inst; inlined
  # bodies bind to the call-site receiver (ctx.thisValue) when
  # the call carried one, else decline the inline. Unregistered
  # identifiers fall through to the generic extension branch in
  # the case below (opCustom >= opExtension).
  if ins.op == opCustom and ctx.exec != nil and ctx.exec.rt != nil:
    let co = findCustomOp(ctx.exec.rt, ins.key)
    if co.found and co.kind == ckEntryCallee:
      # `new.target` is per-activation entry state the optimizing
      # tier does not model; decline (Baseline/interpreter run it).
      return trUnsupported
    if co.found and co.kind == ckEntryThis:
      if ins.dst < 0:
        return trUnsupported
      if ctx.inlined:
        # Bound to the call-site receiver threaded through
        # tryInlineCall; plain calls (no receiver) decline.
        if ctx.thisValue < 0:
          return trUnsupported
        slots[int(ins.dst)] = ctx.thisValue
      elif fn.entryThisValue < 0:
        return trUnsupported
      else:
        slots[int(ins.dst)] = fn.entryThisValue
      return trOk

  case ins.op
  of opNop:
    return trOk
  of opLoopHint:
    return trOk
  of opMove:
    if ins.dst < 0 or ins.a < 0:
      return trUnsupported
    let src = slots[int(ins.a)]
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioMove, res, src, optNoValue, 0, syncDst, snapPc,
      optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opLoadEmpty:
    if ins.dst < 0:
      return trUnsupported
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioConst, res, optNoValue, optNoValue, uint64(emptyBits),
      syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opLoadInt32:
    if ins.dst < 0:
      return trUnsupported
    let v = int32Value(cast[int32](ins.imm))
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioConst, res, optNoValue, optNoValue, bitsOf(v),
      syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opLoadConst:
    if ins.dst < 0 or ins.imm < 0 or ins.imm >= int64(ctx.srcCb.constantCount):
      return trUnsupported
    let v = ctx.srcCb.constants[int(ins.imm)]
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioConst, res, optNoValue, optNoValue, bitsOf(v),
      syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opLoadGlobal:
    if ins.dst < 0 or ins.a < 0 or ctx.srcCb.module == nil:
      return trUnsupported
    if ins.a >= ctx.srcCb.module.globalCount:
      return trUnsupported
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioLoadGlobal, res, optNoValue, optNoValue,
      uint64(uint32(ins.a)), syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opStoreGlobal:
    if ins.dst < 0 or ins.a < 0 or ctx.srcCb.module == nil:
      return trUnsupported
    if ins.a >= ctx.srcCb.module.globalCount:
      return trUnsupported
    let src = slots[int(ins.dst)]
    discard makeInst(ioStoreGlobal, optNoValue, src, optNoValue,
      uint64(uint32(ins.a)), -1, snapPc, optNoValue, 0)
    return trOk
  of opLoadModuleGlobal:
    if ins.dst < 0 or ins.a < 0 or ins.imm < 0 or
        ins.imm > int64(high(uint32)):
      return trUnsupported
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioLoadModuleGlobal, res, optNoValue, optNoValue,
      uint64(uint32(ins.a)), syncDst, snapPc, int32(ins.imm), 0)
    slots[int(ins.dst)] = res
    return trOk
  of opStoreModuleGlobal:
    if ins.dst < 0 or ins.a < 0 or ins.imm < 0 or
        ins.imm > int64(high(uint32)):
      return trUnsupported
    let src = slots[int(ins.dst)]
    discard makeInst(ioStoreModuleGlobal, optNoValue, src, optNoValue,
      uint64(uint32(ins.a)), -1, snapPc, int32(ins.imm), 0)
    return trOk
  of opAddInt32, opSubInt32, opMulInt32, opDivInt32, opModInt32:
    # Typed int32 opcodes (hand-built bytecode, C hosts): translate
    # straight to the int IR ops; materializeTypes inserts the
    # ioGuardInt32 conversions for the tagged operands exactly as
    # for number-op int specialization, and the int emitters guard
    # div/mod-by-zero and INT_MIN/-1 back to Baseline. Without this
    # case the optimizing tier declines every int-opcode program.
    if ins.dst < 0 or ins.a < 0 or ins.b < 0:
      return trUnsupported
    let va = slots[int(ins.a)]
    let vb = slots[int(ins.b)]
    let iop =
      case ins.op
      of opAddInt32: ioAddI
      of opSubInt32: ioSubI
      of opMulInt32: ioMulI
      of opDivInt32: ioDivI
      else: ioModI
    let res = newValue(fn, otInt32, blk, snapPc)
    discard makeInst(iop, res, va, vb, 0, syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opAddNumber:
    if ins.dst < 0 or ins.a < 0 or ins.b < 0:
      return trUnsupported
    let va = slots[int(ins.a)]
    let vb = slots[int(ins.b)]
    var useStringConcat = false
    if ctx.exec != nil and ctx.exec.hooks.stringAddConcat and
        int(ins.site) >= 0 and int(ins.site) < ctx.srcCb.feedbackCount:
      let prof = feedbackAt(ctx.srcCb, int(ins.site)).binaryArith
      let numMask = uint32(tmInt32 or tmDouble)
      let numericOnly = prof.samples > 0 and
        (uint32(prof.lhsTypes) and not numMask) == 0 and
        (uint32(prof.rhsTypes) and not numMask) == 0 and
        (uint32(prof.resultTypes) and not numMask) == 0
      # String concat only on observed non-numeric operands or a
      # string-constant operand: unobserved sites default to the
      # numeric path (guard conversions deopt to Baseline for
      # actual strings), avoiding a permanent concat lowering in
      # call-free loops that never recompile.
      if (prof.samples > 0 and not numericOnly) or
          isStringConst(fn, va) or isStringConst(fn, vb):
        useStringConcat = true
    if useStringConcat:
      let res = newValue(fn, otTagged, blk, snapPc)
      let idx = makeInst(ioStringConcat, res, va, vb, 0, syncDst, snapPc,
        optNoValue, 0)
      if ctx.inlined: fn.insts.data[int(idx)].flags = irFlagInlined
      slots[int(ins.dst)] = res
      return trOk
    if pureIntArithAt(ctx, ins.site) or
        (ctx.allowIntSpec and isIntOrigin(fn, va, 0) and
          isIntOrigin(fn, vb, 0)):
      let res = newValue(fn, otInt32, blk, snapPc)
      discard makeInst(ioAddI, res, va, vb, 0, syncDst, snapPc,
        optNoValue, 0)
      slots[int(ins.dst)] = res
      return trOk
    let res = newValue(fn, otDouble, blk, snapPc)
    discard makeInst(ioAddD, res, va, vb, 0, syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opSubNumber, opMulNumber, opDivNumber, opModNumber:
    if ins.dst < 0 or ins.a < 0 or ins.b < 0:
      return trUnsupported
    let va = slots[int(ins.a)]
    let vb = slots[int(ins.b)]
    # JS `/` is floating-point division: never specialize it to
    # truncating int division. `ioDivI` exists for a future
    # opDivInt32 translation only.
    if ins.op != opDivNumber and
        (pureIntArithAt(ctx, ins.site) or
          (ctx.allowIntSpec and isIntOrigin(fn, va, 0) and
            isIntOrigin(fn, vb, 0))):
      let iop =
        case ins.op
        of opSubNumber: ioSubI
        of opMulNumber: ioMulI
        else: ioModI
      let res = newValue(fn, otInt32, blk, snapPc)
      discard makeInst(iop, res, va, vb, 0, syncDst, snapPc,
        optNoValue, 0)
      slots[int(ins.dst)] = res
      return trOk
    if ins.op == opDivNumber:
      # Division by a power-of-two constant strength-reduces to
      # multiplication by its exact reciprocal (bit-identical for
      # every input, including subnormal results and overflow).
      var cbits: uint64 = 0
      if constValueOf(fn, vb, cbits):
        let cv = fromBits(cbits)
        if isNumber(cv):
          let dbits = cast[uint64](asNumber(cv))
          let expBits = (dbits shr 52) and 0x7FF'u64
          let frac = dbits and ((1'u64 shl 52) - 1'u64)
          if frac == 0'u64 and expBits != 0'u64 and expBits != 0x7FF'u64:
            var recipBits = dbits and (1'u64 shl 63)
            if expBits == 2046'u64:
              recipBits = recipBits or (1'u64 shl 51)
            else:
              recipBits = recipBits or ((2046'u64 - expBits) shl 52)
            let rc = newValue(fn, otDouble, blk, snapPc)
            discard makeInst(ioConst, rc, optNoValue, optNoValue,
              bitsOf(doubleValue(cast[float64](recipBits))), syncDst,
              snapPc, optNoValue, 0)
            let res = newValue(fn, otDouble, blk, snapPc)
            discard makeInst(ioMulD, res, va, rc, 0, syncDst, snapPc,
              optNoValue, 0)
            slots[int(ins.dst)] = res
            return trOk
    let op =
      case ins.op
      of opSubNumber: ioSubD
      of opMulNumber: ioMulD
      of opDivNumber: ioDivD
      else: ioModD
    let res = newValue(fn, otDouble, blk, snapPc)
    discard makeInst(op, res, va, vb, 0, syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opAddNumberImm, opSubNumberImm, opMulNumberImm, opDivNumberImm,
      opModNumberImm:
    # Immediate-operand number arithmetic: materialize the bound as
    # an ioConst operand, then mirror the register-register lowering
    # (string-concat profile check, int specialization except div,
    # double fallthrough). Semantics match the interpreter arm.
    if ins.dst < 0 or ins.a < 0:
      return trUnsupported
    let va = slots[int(ins.a)]
    let vbVal = doubleValue(cast[float64](uint64(ins.imm)))
    let vb = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioConst, vb, optNoValue, optNoValue, bitsOf(vbVal),
      -1, snapPc, optNoValue, 0)
    let kind = numberImmKind(ins.op)
    var useStringConcat = false
    if ins.op == opAddNumberImm and ctx.exec != nil and
        ctx.exec.hooks.stringAddConcat and
        int(ins.site) >= 0 and int(ins.site) < ctx.srcCb.feedbackCount:
      let prof = feedbackAt(ctx.srcCb, int(ins.site)).binaryArith
      let numMask = uint32(tmInt32 or tmDouble)
      let numericOnly = prof.samples > 0 and
        (uint32(prof.lhsTypes) and not numMask) == 0 and
        (uint32(prof.rhsTypes) and not numMask) == 0 and
        (uint32(prof.resultTypes) and not numMask) == 0
      if (prof.samples > 0 and not numericOnly) or isStringConst(fn, va):
        useStringConcat = true
    if useStringConcat:
      let res = newValue(fn, otTagged, blk, snapPc)
      let idx = makeInst(ioStringConcat, res, va, vb, 0, syncDst, snapPc,
        optNoValue, 0)
      if ctx.inlined: fn.insts.data[int(idx)].flags = irFlagInlined
      slots[int(ins.dst)] = res
      return trOk
    if kind != 3 and
        (pureIntArithAt(ctx, ins.site) or
          (ctx.allowIntSpec and isIntOrigin(fn, va, 0) and
            isIntOrigin(fn, vb, 0))):
      let iop = case kind
        of 0: ioAddI
        of 1: ioSubI
        of 2: ioMulI
        else: ioModI
      let res = newValue(fn, otInt32, blk, snapPc)
      discard makeInst(iop, res, va, vb, 0, syncDst, snapPc, optNoValue, 0)
      slots[int(ins.dst)] = res
      return trOk
    let dop = case kind
      of 0: ioAddD
      of 1: ioSubD
      of 2: ioMulD
      of 3: ioDivD
      else: ioModD
    let res = newValue(fn, otDouble, blk, snapPc)
    discard makeInst(dop, res, va, vb, 0, syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opGetLength:
    if ins.dst < 0 or ins.a < 0:
      return trUnsupported
    let base = slots[int(ins.a)]
    let res = newValue(fn, otTagged, blk, snapPc)
    let idx = makeInst(ioGetLength, res, base, optNoValue, 0, syncDst,
      snapPc, optNoValue, 0)
    if ctx.inlined: fn.insts.data[int(idx)].flags = irFlagInlined
    slots[int(ins.dst)] = res
    return trOk
  of opIsNumber:
    if ins.dst < 0 or ins.a < 0:
      return trUnsupported
    let v = slots[int(ins.a)]
    let res = newValue(fn, otBool, blk, snapPc)
    let idx = makeInst(ioIsNumber, res, v, optNoValue, 0, syncDst,
      snapPc, optNoValue, 0)
    if ctx.inlined: fn.insts.data[int(idx)].flags = irFlagInlined
    slots[int(ins.dst)] = res
    return trOk
  of opNegNumber:
    if ins.dst < 0 or ins.a < 0:
      return trUnsupported
    let v = slots[int(ins.a)]
    let res = newValue(fn, otDouble, blk, snapPc)
    discard makeInst(ioNegD, res, v, optNoValue, 0, syncDst, snapPc,
      optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opNot:
    if ins.dst < 0 or ins.a < 0:
      return trUnsupported
    let v = slots[int(ins.a)]
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioNotGen, res, v, optNoValue, 0, syncDst, snapPc,
      optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opTypeof:
    if ins.dst < 0 or ins.a < 0:
      return trUnsupported
    let v = slots[int(ins.a)]
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioTypeofGen, res, v, optNoValue, 0, syncDst,
      snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opGetIndex:
    if ins.dst < 0 or ins.a < 0 or ins.b < 0:
      return trUnsupported
    if int(ins.site) < 0 or int(ins.site) >= ctx.srcCb.feedbackCount:
      return trUnsupported
    let prof = feedbackAt(ctx.srcCb, int(ins.site)).array
    let modes = uint32(prof.observedModes)
    let stringMode = (modes and arrayModeString) != 0
    let arrayMode = (modes and (arrayModeInt32 or arrayModeDouble or
      arrayModeContiguous or arrayModeGeneric)) != 0
    # Unlearned sites emit the guarded array variant: a string base
    # deopts to Baseline once, which records the mode and bumps the
    # feedback version so recompilation picks the string variant.
    # Genuinely mixed sites keep declining the whole function.
    if stringMode == arrayMode and modes != 0:
      return trUnsupported
    let base = slots[int(ins.a)]
    let index = slots[int(ins.b)]
    let res = newValue(fn, otTagged, blk, snapPc)
    let idx = makeInst(
      if stringMode and not arrayMode: ioStringIndex else: ioArrayGet,
      res, base, index, 0, syncDst, snapPc, optNoValue, 0)
    if ctx.inlined: fn.insts.data[int(idx)].flags = irFlagInlined
    slots[int(ins.dst)] = res
    return trOk
  of opSetIndex:
    if ins.a < 0 or ins.b < 0 or ins.dst < 0:
      return trUnsupported
    if int(ins.site) < 0 or int(ins.site) >= ctx.srcCb.feedbackCount:
      return trUnsupported
    let modes = uint32(
      feedbackAt(ctx.srcCb, int(ins.site)).array.observedModes)
    let hasStringMode = (modes and arrayModeString) != 0
    let hasArrayMode = (modes and (arrayModeInt32 or arrayModeDouble or
      arrayModeContiguous or arrayModeGeneric)) != 0
    # Same unlearned-site policy as `opGetIndex`: guarded `ioArraySet`
    # deopts once for a string base and lets Baseline teach the mode.
    if hasStringMode and not hasArrayMode:
      return trUnsupported
    if hasStringMode and hasArrayMode:
      return trUnsupported
    let base = slots[int(ins.a)]
    let index = slots[int(ins.b)]
    let value = slots[int(ins.dst)]
    discard makeInst(ioArraySet, optNoValue, base, index, 0, -1,
      snapPc, value, 0)
    return trOk
  of opGetProperty:
    if ins.dst < 0 or ins.a < 0:
      return trUnsupported
    let base = slots[int(ins.a)]
    let res = newValue(fn, otTagged, blk, snapPc)
    var shapeImm = uint64(uint32(ins.key))
    var offsetAux = -1'i32
    if int(ins.site) >= 0 and int(ins.site) < ctx.srcCb.feedbackCount:
      let fb = feedbackAt(ctx.srcCb, int(ins.site))
      if fb.propIcShape != 0 and fb.propIcOffset >= 0 and
          isEmpty(fb.propIcGetter) and
          not (ctx.exec != nil and ctx.exec.rt != nil and
            shapeSlotIsAccessor(ctx.exec.rt, fb.propIcShape,
              int(fb.propIcOffset))):
        # Accessor slots never take the baked fast path (the raw
        # slot holds the descriptor cell, not the value): they keep
        # the generic helper, which invokes the getter.
        shapeImm = uint64(fb.propIcShape)
        offsetAux = fb.propIcOffset
    # Generic reads invoke user getters: at handler depth the
    # emitter's throw path delivers to the catch block instead of
    # exiting uncaught (see emitPropGetOp). Baked reads load a raw
    # data slot and cannot throw.
    var layoutAux = 0'i32
    if offsetAux >= 0 and ctx.exec != nil and ctx.exec.rt != nil:
      # Layout fallback for the baked guard: shapes with the same
      # layout (per-request wrappers with distinct prototype cells
      # share one) hit the same slot offset without deopting.
      layoutAux = int32(shapeLayoutId(ctx.exec.rt, uint32(shapeImm)))
    let idx = makeInst(ioPropGet, res, base, optNoValue,
      shapeImm, syncDst, snapPc, offsetAux, layoutAux)
    if ctx.inlined: fn.insts.data[int(idx)].flags = irFlagInlined
    slots[int(ins.dst)] = res
    return trOk
  of opSetProperty:
    if ins.a < 0 or ins.dst < 0:
      return trUnsupported
    let base = slots[int(ins.a)]
    let value = slots[int(ins.dst)]
    var shapeImm = uint64(uint32(ins.key))
    var offsetAux = -1'i32
    if int(ins.site) >= 0 and int(ins.site) < ctx.srcCb.feedbackCount:
      let fb = feedbackAt(ctx.srcCb, int(ins.site))
      if fb.propIcShape != 0 and fb.propIcOffset >= 0 and
          isEmpty(fb.propIcGetter) and
          not (ctx.exec != nil and ctx.exec.rt != nil and
            ((shapeSlotKind(ctx.exec.rt, fb.propIcShape,
              int(fb.propIcOffset)) and 5'u8) != 0)):
        # Accessor (bit 0) slots never take the baked fast path (a
        # raw store would clobber the descriptor), and neither do
        # non-writable (bit 2) slots: the generic helper enforces.
        shapeImm = uint64(fb.propIcShape)
        offsetAux = fb.propIcOffset
    # Generic writes invoke user setters: catch-deopt at handler
    # depth like reads (see the opGetProperty case).
    var layoutAux = 0'i32
    if offsetAux >= 0 and ctx.exec != nil and ctx.exec.rt != nil:
      layoutAux = int32(shapeLayoutId(ctx.exec.rt, uint32(shapeImm)))
    discard makeInst(ioPropSet, optNoValue, base, value,
      shapeImm, -1, snapPc, offsetAux, layoutAux)
    return trOk
  of opDefineAccessor:
    # a=base, aux=setter (value in bytecode dst), b=getter; baked key
    # in imm with irFlagHasKey semantics mirrored in imm==0+aux2 key
    # value for computed keys. Lowered to a generic helper call in
    # emit (side-effecting, never hoisted/CSE'd; see operand walks).
    if ins.a < 0 or ins.b < 0 or ins.dst < 0:
      return trUnsupported
    let base = slots[int(ins.a)]
    let getter = slots[int(ins.b)]
    let setter = slots[int(ins.dst)]
    var keyVal = optNoValue
    var keyImm = uint64(uint32(ins.key))
    if (ins.flags and instrFlagHasKey) == 0:
      if ins.imm < 0 or int(ins.imm) >= int(fn.frameSize):
        return trUnsupported
      keyVal = slots[int32(ins.imm)]
      keyImm = 0
    let idx = makeInst(ioDefineAccessor, optNoValue, base, getter,
      keyImm, -1, snapPc, setter, keyVal)
    if ctx.inlined:
      fn.insts.data[int(idx)].flags = irFlagInlined
    return trOk
  of opNewArray:
    if ins.dst < 0 or ins.imm < 0:
      return trUnsupported
    let count = int(ins.imm)
    if count > 0 and (ins.a < 0 or int(ins.a) + count > fn.frameSize):
      return trUnsupported
    let argOff = fn.callArgs.len
    for i in 0 ..< count:
      fn.callArgs.add(slots[int(ins.a) + int32(i)])
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioNewArray, res, optNoValue, optNoValue, 0,
      syncDst, snapPc, int32(argOff), int32(count))
    slots[int(ins.dst)] = res
    return trOk
  of opNewObject:
    if ins.dst < 0:
      return trUnsupported
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioNewObject, res, optNoValue, optNoValue, 0,
      syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opNewFunction:
    if ins.dst < 0 or ins.imm < 0 or ins.imm > int64(high(uint32)):
      return trUnsupported
    var envVal = optNoValue
    if ins.a >= 0:
      envVal = slots[int(ins.a)]
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioNewFunction, res, envVal, optNoValue,
      uint64(uint32(ins.imm)), syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opNewEnvScope:
    if ins.dst < 0:
      return trUnsupported
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioNewEnvScope, res, optNoValue, optNoValue, 0,
      syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opLoadCapture:
    if ins.dst < 0 or ins.a < 0:
      return trUnsupported
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioLoadCapture, res, slots[int(ins.a)], optNoValue,
      uint64(uint32(ins.key)), syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opStoreCapture:
    if ins.a < 0 or ins.dst < 0:
      return trUnsupported
    discard makeInst(ioStoreCapture, optNoValue, slots[int(ins.a)],
      slots[int(ins.dst)], uint64(uint32(ins.key)), -1, snapPc,
      optNoValue, 0)
    return trOk
  of opBitAnd, opBitOr, opBitXor, opShl, opShr, opUShr:
    if ins.dst < 0 or ins.a < 0 or ins.b < 0:
      return trUnsupported
    let va = slots[int(ins.a)]
    let vb = slots[int(ins.b)]
    if ins.op == opUShr and (ctx.allowIntSpec or ctx.inlined) and
        (intArithProfileOk(ctx, ins.site) or
          (isIntOrigin(fn, va, 0) and isIntOrigin(fn, vb, 0))):
      let res = newValue(fn, otUInt32, blk, snapPc)
      discard makeInst(ioUShrI, res, va, vb, 0, syncDst, snapPc,
        optNoValue, 0)
      slots[int(ins.dst)] = res
      return trOk
    if ins.op != opUShr and (ctx.allowIntSpec or ctx.inlined) and
        (intArithProfileOk(ctx, ins.site) or
          (isIntOrigin(fn, va, 0) and isIntOrigin(fn, vb, 0))):
      let iop =
        case ins.op
        of opBitAnd: ioBitAndI
        of opBitOr: ioBitOrI
        of opBitXor: ioBitXorI
        of opShl: ioShlI
        of opShr: ioShrI
        else: ioShrI ## opUShr excluded above; unreachable
      let res = newValue(fn, otInt32, blk, snapPc)
      discard makeInst(iop, res, va, vb, 0, syncDst, snapPc,
        optNoValue, 0)
      slots[int(ins.dst)] = res
      return trOk
    let op =
      case ins.op
      of opBitAnd: ioBitAnd
      of opBitOr: ioBitOr
      of opBitXor: ioBitXor
      of opShl: ioShl
      of opShr: ioShr
      else: ioUShr
    let res = newValue(fn, otDouble, blk, snapPc)
    discard makeInst(op, res, va, vb, 0, syncDst, snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opBitNot:
    if ins.dst < 0 or ins.a < 0:
      return trUnsupported
    let va = slots[int(ins.a)]
    if ctx.allowIntSpec and isIntOrigin(fn, va, 0):
      let res = newValue(fn, otInt32, blk, snapPc)
      discard makeInst(ioBitNotI, res, va, optNoValue, 0, syncDst, snapPc,
        optNoValue, 0)
      slots[int(ins.dst)] = res
      return trOk
    let res = newValue(fn, otDouble, blk, snapPc)
    discard makeInst(ioBitNot, res, va, optNoValue, 0, syncDst, snapPc,
      optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opEq, opNe, opLt, opLe, opGt, opGe:
    if ins.dst < 0 or ins.a < 0 or ins.b < 0:
      return trUnsupported
    let va = slots[int(ins.a)]
    let vb = slots[int(ins.b)]
    if ctx.allowIntSpec and
        (liveIntCompareAt(ctx, ins.site, fn, va, vb) or
          (isIntOrigin(fn, va, 0) and isIntOrigin(fn, vb, 0))):
      let iop =
        case ins.op
        of opEq: ioEqI
        of opNe: ioNeI
        of opLt: ioLtI
        of opLe: ioLeI
        of opGt: ioGtI
        else: ioGeI
      let res = newValue(fn, otBool, blk, snapPc)
      discard makeInst(iop, res, va, vb, 0, syncDst, snapPc,
        optNoValue, 0)
      slots[int(ins.dst)] = res
      return trOk
    # Double specialization unless an operand is a compile-time
    # non-number constant (string literals in `x === "GET"`): those
    # cannot be typed otDouble (materializeTypes would decline the
    # function), so they take the generic compare. Runtime
    # non-number operands keep the guarded double path (deopt to
    # Baseline decides), as before.
    var constBad = false
    block:
      var bitsA: uint64 = 0
      var bitsB: uint64 = 0
      if constValueOf(fn, va, bitsA) and not isNumber(fromBits(bitsA)):
        constBad = true
      elif constValueOf(fn, vb, bitsB) and
          not isNumber(fromBits(bitsB)):
        constBad = true
    # Recorded non-numeric operands (string/object compares seen by
    # the interpreter, Baseline string path, or slow helper) also
    # force the generic compare: specializing to ioEqD there would
    # guard-churn on every execution until backoff disables opt.
    # Unrecorded sites keep the constBad default above (Baseline
    # numeric fast paths do not record, and they want ioEqD).
    var specializeDouble = not constBad
    if int(ins.site) >= 0 and int(ins.site) < ctx.srcCb.feedbackCount:
      let prof = feedbackAt(ctx.srcCb, int(ins.site)).binaryArith
      if prof.samples > 0:
        let numMask = uint32(tmInt32 or tmDouble)
        let numericOnly =
          (uint32(prof.lhsTypes) and not numMask) == 0 and
          (uint32(prof.rhsTypes) and not numMask) == 0
        specializeDouble = numericOnly and not constBad
    if specializeDouble:
      let op =
        case ins.op
        of opEq: ioEqD
        of opNe: ioNeD
        of opLt: ioLtD
        of opLe: ioLeD
        of opGt: ioGtD
        else: ioGeD
      let res = newValue(fn, otBool, blk, snapPc)
      discard makeInst(op, res, va, vb, 0, syncDst, snapPc, optNoValue, 0)
      slots[int(ins.dst)] = res
      return trOk
    let cmpKind =
      case ins.op
      of opEq: 0'u64
      of opNe: 1'u64
      of opLt: 2'u64
      of opLe: 3'u64
      of opGt: 4'u64
      else: 5'u64
    let res = newValue(fn, otBool, blk, snapPc)
    discard makeInst(ioCompareGen, res, va, vb, cmpKind, syncDst,
      snapPc, optNoValue, 0)
    slots[int(ins.dst)] = res
    return trOk
  of opJump:
    let targetPc = int32(ins.imm)
    if targetPc < 0 or targetPc >= fn.instrCount:
      return trUnsupported
    let targetBlk = ctx.blockAtPc[int(targetPc)]
    if targetBlk < 0:
      return trUnsupported
    discard makeInst(ioJump, optNoValue, optNoValue, optNoValue, 0, -1,
      snapPc, targetBlk, 0)
    return trOk
  of opJumpIfFalse, opJumpIfTrue:
    if ins.a < 0:
      return trUnsupported
    let targetPc = int32(ins.imm)
    if targetPc < 0 or targetPc >= fn.instrCount:
      return trUnsupported
    let targetBlk = ctx.blockAtPc[int(targetPc)]
    if targetBlk < 0:
      return trUnsupported
    let cond = slots[int(ins.a)]
    let op = if ins.op == opJumpIfFalse: ioBranchFalse else: ioBranchTrue
    discard makeInst(op, optNoValue, cond, optNoValue, 0, -1, snapPc,
      targetBlk, 0)
    return trOk
  of opJumpIfLtImm, opJumpIfLeImm, opJumpIfGtImm, opJumpIfGeImm,
      opJumpIfEqImm, opJumpIfNeImm, opJumpIfLt, opJumpIfLe, opJumpIfGt,
      opJumpIfGe, opJumpIfEq, opJumpIfNe:
    # Fused compare-and-branch: emit the same compare selection as
    # the value compares (int-spec / double-spec / generic) with no
    # slot sync, then branch-true to the target block in `dst`.
    if ctx.inlined or ins.a < 0 or ins.dst < 0:
      return trUnsupported
    let targetPc = ins.dst
    if targetPc >= fn.instrCount:
      return trUnsupported
    let targetBlk = ctx.blockAtPc[int(targetPc)]
    if targetBlk < 0:
      return trUnsupported
    let va = slots[int(ins.a)]
    var vb: int32
    if isFusedJumpImmOp(ins.op):
      let vbVal = doubleValue(cast[float64](uint64(ins.imm)))
      vb = newValue(fn, otTagged, blk, snapPc)
      discard makeInst(ioConst, vb, optNoValue, optNoValue, bitsOf(vbVal),
        -1, snapPc, optNoValue, 0)
    else:
      if ins.b < 0:
        return trUnsupported
      vb = slots[int(ins.b)]
    let rel = fusedJumpRelation(ins.op)
    var cmpRes: int32
    if ctx.allowIntSpec and
        (liveIntCompareAt(ctx, ins.site, fn, va, vb) or
          (isIntOrigin(fn, va, 0) and isIntOrigin(fn, vb, 0))):
      let iop = case rel
        of 0: ioEqI
        of 1: ioNeI
        of 2: ioLtI
        of 3: ioLeI
        of 4: ioGtI
        else: ioGeI
      cmpRes = newValue(fn, otBool, blk, snapPc)
      discard makeInst(iop, cmpRes, va, vb, 0, -1, snapPc, optNoValue, 0)
    else:
      var constBad = false
      block:
        var bitsA: uint64 = 0
        var bitsB: uint64 = 0
        if constValueOf(fn, va, bitsA) and not isNumber(fromBits(bitsA)):
          constBad = true
        elif constValueOf(fn, vb, bitsB) and
            not isNumber(fromBits(bitsB)):
          constBad = true
      var specializeDouble = not constBad
      if int(ins.site) >= 0 and int(ins.site) < ctx.srcCb.feedbackCount:
        let prof = feedbackAt(ctx.srcCb, int(ins.site)).binaryArith
        if prof.samples > 0:
          let numMask = uint32(tmInt32 or tmDouble)
          let numericOnly =
            (uint32(prof.lhsTypes) and not numMask) == 0 and
            (uint32(prof.rhsTypes) and not numMask) == 0
          specializeDouble = numericOnly and not constBad
      cmpRes = newValue(fn, otBool, blk, snapPc)
      if specializeDouble:
        let dop = case rel
          of 0: ioEqD
          of 1: ioNeD
          of 2: ioLtD
          of 3: ioLeD
          of 4: ioGtD
          else: ioGeD
        discard makeInst(dop, cmpRes, va, vb, 0, -1, snapPc,
          optNoValue, 0)
      else:
        discard makeInst(ioCompareGen, cmpRes, va, vb, uint64(rel), -1,
          snapPc, optNoValue, 0)
    discard makeInst(ioBranchTrue, optNoValue, cmpRes, optNoValue, 0, -1,
      snapPc, targetBlk, 0)
    return trOk
  of opReturn:
    if ctx.inlined:
      ctx.returnValue = if ins.a >= 0: slots[int(ins.a)] else: optNoValue
      return trReturn
    if ins.a >= 0:
      let v = slots[int(ins.a)]
      discard makeInst(ioReturn, optNoValue, v, optNoValue, 0, -1,
        snapPc, optNoValue, 0)
    else:
      discard makeInst(ioReturnEmpty, optNoValue, optNoValue, optNoValue,
        0, -1, snapPc, optNoValue, 0)
    return trOk
  of opHalt:
    if ctx.inlined:
      return trUnsupported
    discard makeInst(ioHalt, optNoValue, optNoValue, optNoValue, 0, -1,
      snapPc, optNoValue, 0)
    return trOk
  of opPushHandler:
    if ctx.inlined:
      return trUnsupported
    if ins.imm < 0 or ins.imm >= int64(fn.instrCount):
      return trUnsupported
    discard makeInst(ioPushHandler, optNoValue, optNoValue, optNoValue,
      uint64(uint32(ins.imm)), -1, snapPc, ins.a, 0)
    return trOk
  of opPopHandler:
    if ctx.inlined:
      return trUnsupported
    discard makeInst(ioPopHandler, optNoValue, optNoValue, optNoValue, 0,
      -1, snapPc, optNoValue, 0)
    return trOk
  of opThrow:
    if ctx.inlined or ins.a < 0:
      return trUnsupported
    let v = slots[int(ins.a)]
    discard makeInst(ioThrow, optNoValue, v, optNoValue, 0, -1,
      snapPc, optNoValue, 0)
    return trOk
  of opCall:
    # Receiver-`this` calls carry the receiver in the slot before the
    # argument block. Inlining threads it through (ctx.thisValue /
    # guard thisVal); the generic fallback records it in `ioCall.b`
    # (so snapshots keep the receiver slot's definition live).
    var thisVal = optNoValue
    let hasThis = (ins.flags and instrFlagThisBeforeArgs) != 0
    if hasThis:
      if ins.b <= 0:
        return trUnsupported
      thisVal = slots[int(ins.b) - 1]
      if thisVal < 0:
        return trUnsupported
    # Calls at handler depth emit normally: emitted throw paths
    # deliver to the enclosing catch via catch-deopt (see emit.nim).
    # Receiver calls attempt inlining too: the receiver SSA is
    # threaded into the callee (ctx.thisValue) and recorded on
    # the guard for the dynamic fallback.
    var outcome = trUnsupported
    let savedInsts = fn.insts.len
    let savedBlockInsts = fn.blocks.data[int(blk)].insts.len
    let savedCallArgs = fn.callArgs.len
    let savedCallTargets = fn.callTargets.len
    let savedNumValues = fn.numValues
    tryInlineCall(fn, ctx, pc, ins, slots, thisVal, outcome)
    if outcome == trOk:
      return trOk
    # Roll back partial inline state before trying a generic call.
    fn.insts.len = savedInsts
    fn.blocks.data[int(blk)].insts.len = savedBlockInsts
    fn.callArgs.len = savedCallArgs
    fn.callTargets.len = savedCallTargets
    fn.numValues = savedNumValues
    fn.valType.len = savedNumValues
    fn.valDefBlock.len = savedNumValues
    fn.valDefPc.len = savedNumValues
    fn.valConvHead.len = savedNumValues
    fn.valConvTail.len = savedNumValues
    translateCallFallback(fn, ctx, pc, ins, slots, thisVal, outcome)
    return outcome
  of opCallHost:
    if ins.dst < 0 or ins.a < 0 or ins.imm < 0:
      return trUnsupported
    let argc = int(ins.imm)
    if argc > 0:
      if ins.b < 0 or int(ins.b) + argc > fn.frameSize:
        return trUnsupported
    # Host calls at handler depth emit normally (catch-deopt on
    # throw, like opCall above).
    let calleeVal = slots[int(ins.a)]
    var calleeBits: uint64 = 0
    if not constValueOf(fn, calleeVal, calleeBits):
      return trUnsupported
    if ctx.exec != nil and (argc == 1 or argc == 2) and
        ctx.exec.hooks.resolveHostIntrinsic != nil:
      let kind = ctx.exec.hooks.resolveHostIntrinsic(ctx.exec.hookCtx,
        ctx.exec.rt, fromBits(calleeBits), int32(argc))
      if argc == 2 and kind == hiStringCharCodeAt:
        let base = slots[int(ins.b)]
        let index = slots[int(ins.b) + 1]
        let res = newValue(fn, otTagged, blk, snapPc)
        let idx = makeInst(ioStringCharCodeAt, res, base, index, 0,
          syncDst, snapPc, optNoValue, 0)
        if ctx.inlined: fn.insts.data[int(idx)].flags = irFlagInlined
        slots[int(ins.dst)] = res
        return trOk
      if argc == 1:
        var intrOp = ioNop
        if kind == hiFloorDouble: intrOp = ioIntrinsicFloor
        elif kind == hiCeilDouble: intrOp = ioIntrinsicCeil
        elif kind == hiAbsDouble: intrOp = ioIntrinsicAbs
        elif kind == hiSqrtDouble: intrOp = ioIntrinsicSqrt
        elif kind == hiRoundDouble: intrOp = ioIntrinsicRound
        elif kind == hiTruncDouble: intrOp = ioIntrinsicTrunc
        if intrOp != ioNop:
          let arg = slots[int(ins.b)]
          let res = newValue(fn, otDouble, blk, snapPc)
          discard makeInst(intrOp, res, arg, optNoValue, 0, syncDst, snapPc,
            optNoValue, 0)
          slots[int(ins.dst)] = res
          return trOk
    if int(ins.site) < 0 or int(ins.site) >= ctx.srcCb.feedbackCount:
      return trUnsupported
    # Fast-entry resolution is deferred to runtime: the emitter loads
    # the feedback IC directly and falls back to a dynamic-resolve
    # helper on miss, so unlearned sites no longer decline the tier.
    let argOff = fn.callArgs.len
    for i in 0 ..< argc:
      fn.callArgs.add(slots[int(ins.b) + i])
    let res = newValue(fn, otTagged, blk, snapPc)
    discard makeInst(ioHostCall, res, calleeVal, optNoValue, 0,
      syncDst, snapPc, int32(argOff), int32(argc))
    slots[int(ins.dst)] = res
    return trOk
  else:
    # Host extension opcode (id >= opExtension) with no core IR shape:
    # lowered to a generic extension call (ioExtensionCall) executing
    # through the hook on a scratch frame; declined hooks deopt to
    # Baseline exactly once per activation. Operand values are
    # recorded in fixed order [a?, b?, dst?, imm-slot?] (the emitter
    # mirrors this order from the bytecode fields when boxing).
    if uint16(ins.op) < uint16(opExtension):
      return trUnsupported
    if ctx.inlined:
      # The emitter mirrors operand slots from this function's own
      # bytecode; inlined bodies carry callee pcs, so decline the
      # inline attempt (the caller stays a dynamic call) rather than
      # boxing hook operands from the wrong code block.
      return trUnsupported
    var res = optNoValue
    if ins.dst >= 0:
      if int(ins.dst) >= int(fn.frameSize):
        return trUnsupported
      res = newValue(fn, otTagged, blk, snapPc)
    let argOff = fn.callArgs.len
    var argc = 0
    if ins.a >= 0:
      if int(ins.a) >= int(fn.frameSize):
        return trUnsupported
      fn.callArgs.add(slots[int(ins.a)])
      inc argc
    if ins.b >= 0:
      if int(ins.b) >= int(fn.frameSize):
        return trUnsupported
      fn.callArgs.add(slots[int(ins.b)])
      inc argc
    if ins.dst >= 0:
      fn.callArgs.add(slots[int(ins.dst)])
      inc argc
    if ins.imm >= 0 and ins.imm < int64(fn.frameSize):
      # Some extension encodings carry a fourth operand slot in
      # `imm`; recording it is harmless when `imm` is really a
      # literal (the scratch slot then holds that frame slot's
      # current value, unread by the hook).
      fn.callArgs.add(slots[int(ins.imm)])
      inc argc
    let eidx = makeInst(ioExtensionCall, res, optNoValue, optNoValue, 0,
      syncDst, snapPc, int32(argOff), int32(argc))
    if ctx.inlined:
      fn.insts.data[int(eidx)].flags = irFlagInlined
    if ins.dst >= 0:
      slots[int(ins.dst)] = res
    return trOk

# --------------------------------------------------------------------------
# CFG / dominators / SSA construction
# --------------------------------------------------------------------------

proc computeRpo(fn: var IrFunction, rpo: var RawVec[int32],
    rpoIdx: ptr UncheckedArray[int32]) =
  let n = fn.blocks.len
  let visited = cast[ptr UncheckedArray[bool]](alloc0(n * sizeof(bool)))
  var stack = initRawVec[tuple[b: int32, nextSucc: int32]]()
  stack.add((0'i32, 0'i32))
  visited[0] = true
  while stack.len > 0:
    let top = stack.len - 1
    let b = stack.data[top].b
    let si = stack.data[top].nextSucc
    if si < fn.blocks.data[int(b)].succCount:
      stack.data[top].nextSucc = si + 1
      let s = fn.blocks.data[int(b)].succ[int(si)]
      if not visited[int(s)]:
        visited[int(s)] = true
        stack.add((s, 0'i32))
    else:
      rpo.add(b)
      stack.len -= 1
  freeRawVec(stack)
  dealloc(cast[pointer](visited))
  # Reverse postorder.
  var i = 0
  var j = rpo.len - 1
  while i < j:
    let tmp = rpo.data[i]
    rpo.data[i] = rpo.data[j]
    rpo.data[j] = tmp
    inc i
    dec j
  for k in 0 ..< rpo.len:
    rpoIdx[int(rpo.data[k])] = int32(k)

proc intersectDom(a, b: int32, idom: ptr UncheckedArray[int32],
    rpoIdx: ptr UncheckedArray[int32]): int32 =
  var x = a
  var y = b
  while x != y:
    while rpoIdx[int(x)] > rpoIdx[int(y)]:
      x = idom[int(x)]
    while rpoIdx[int(y)] > rpoIdx[int(x)]:
      y = idom[int(y)]
  x

proc buildCfg(fn: var IrFunction, blockAtPc: ptr UncheckedArray[int32],
    df: var RawVec[uint64]): bool =
  let cb = fn.cb
  let instrCount = fn.instrCount
  let frameSize = int(fn.frameSize)
  # Leaders.
  let isLeader = cast[ptr UncheckedArray[bool]](
    alloc0(instrCount * sizeof(bool)))
  isLeader[0] = true
  for pc in 0 ..< instrCount:
    let ins = cb.unlinked.instrs[pc]
    case ins.op
    of opJump, opJumpIfFalse, opJumpIfTrue:
      let t = int(ins.imm)
      if t < 0 or t >= instrCount:
        dealloc(cast[pointer](isLeader))
        return false
      isLeader[t] = true
      if pc + 1 < instrCount:
        isLeader[pc + 1] = true
    of opJumpIfLtImm, opJumpIfLeImm, opJumpIfGtImm, opJumpIfGeImm,
        opJumpIfEqImm, opJumpIfNeImm, opJumpIfLt, opJumpIfLe, opJumpIfGt,
        opJumpIfGe, opJumpIfEq, opJumpIfNe:
      let t = int(ins.dst)
      if t < 0 or t >= instrCount:
        dealloc(cast[pointer](isLeader))
        return false
      isLeader[t] = true
      if pc + 1 < instrCount:
        isLeader[pc + 1] = true
    of opReturn, opHalt, opThrow:
      if pc + 1 < instrCount:
        isLeader[pc + 1] = true
    else:
      discard
  # Build raw blocks.
  var blocks = initRawVec[IrBlock]()
  var pc = 0
  while pc < instrCount:
    if not isLeader[pc]:
      inc pc
      continue
    let startPc = pc
    inc pc
    while pc < instrCount and not isLeader[pc]:
      inc pc
    let endPc = pc - 1
    let b = IrBlock(id: int32(blocks.len), startPc: int32(startPc),
      endPc: int32(endPc), succ: [-1'i32, -1'i32], succCount: 0,
      idom: -1, rpoIdx: -1, phiCount: 0, isLoopHeader: false)
    blocks.add(b)
  dealloc(cast[pointer](isLeader))
  # Fill blockAtPc.
  for i in 0 ..< instrCount:
    blockAtPc[i] = -1
  for i in 0 ..< blocks.len:
    for p in int(blocks.data[i].startPc) .. int(blocks.data[i].endPc):
      blockAtPc[p] = int32(i)
  # Successors.
  for i in 0 ..< blocks.len:
    let b = addr blocks.data[i]
    let lastPc = int(b.endPc)
    let ins = cb.unlinked.instrs[lastPc]
    case ins.op
    of opJump:
      b.succ[0] = blockAtPc[int(ins.imm)]
      b.succCount = 1
    of opJumpIfFalse, opJumpIfTrue:
      b.succ[0] = blockAtPc[int(ins.imm)]
      if lastPc + 1 < instrCount and blockAtPc[lastPc + 1] >= 0:
        b.succ[1] = blockAtPc[lastPc + 1]
        b.succCount = 2
      else:
        b.succCount = 1
    of opJumpIfLtImm, opJumpIfLeImm, opJumpIfGtImm, opJumpIfGeImm,
        opJumpIfEqImm, opJumpIfNeImm, opJumpIfLt, opJumpIfLe, opJumpIfGt,
        opJumpIfGe, opJumpIfEq, opJumpIfNe:
      b.succ[0] = blockAtPc[int(ins.dst)]
      if lastPc + 1 < instrCount and blockAtPc[lastPc + 1] >= 0:
        b.succ[1] = blockAtPc[lastPc + 1]
        b.succCount = 2
      else:
        b.succCount = 1
    of opReturn, opHalt, opThrow:
      b.succCount = 0
    else:
      if lastPc + 1 < instrCount and blockAtPc[lastPc + 1] >= 0:
        b.succ[0] = blockAtPc[lastPc + 1]
        b.succCount = 1
      else:
        b.succCount = 0
    for s in 0 ..< int(b.succCount):
      if b.succ[s] < 0:
        return false
      blocks.data[int(b.succ[s])].preds.add(int32(i))
  # Reachability from entry block 0.
  let reachable = cast[ptr UncheckedArray[bool]](
    alloc0(blocks.len * sizeof(bool)))
  var stack = initRawVec[int32]()
  reachable[0] = true
  stack.add(0)
  while stack.len > 0:
    let x = stack.data[stack.len - 1]
    stack.len -= 1
    for s in 0 ..< int(blocks.data[int(x)].succCount):
      let y = blocks.data[int(x)].succ[int(s)]
      if not reachable[int(y)]:
        reachable[int(y)] = true
        stack.add(y)
  freeRawVec(stack)
  # Remap reachable blocks to dense ids in pc order.
  let remap = cast[ptr UncheckedArray[int32]](
    alloc0(blocks.len * sizeof(int32)))
  for i in 0 ..< blocks.len:
    remap[i] = -1
  var newBlocks = initRawVec[IrBlock]()
  for i in 0 ..< blocks.len:
    if reachable[i]:
      remap[i] = int32(newBlocks.len)
      var copy = blocks.data[i]
      copy.insts = initRawVec[int32]()
      copy.preds = initRawVec[int32]()
      newBlocks.add(copy)
  for i in 0 ..< blocks.len:
    freeRawVec(blocks.data[i].insts)
    freeRawVec(blocks.data[i].preds)
  freeRawVec(blocks)
  dealloc(cast[pointer](reachable))
  blocks = newBlocks
  # Rebuild ids, preds, succ, blockAtPc.
  for i in 0 ..< blocks.len:
    blocks.data[i].id = int32(i)
  for i in 0 ..< instrCount:
    blockAtPc[i] = -1
  for i in 0 ..< blocks.len:
    let b = addr blocks.data[i]
    for p in int(b.startPc) .. int(b.endPc):
      blockAtPc[p] = int32(i)
    for s in 0 ..< int(b.succCount):
      let oldSucc = b.succ[s]
      if oldSucc < 0 or remap[int(oldSucc)] < 0:
        b.succ[s] = -1
        return false
      b.succ[s] = remap[int(oldSucc)]
      blocks.data[int(b.succ[s])].preds.add(int32(i))
  dealloc(cast[pointer](remap))
  fn.blocks = blocks
  fn.entryBlock = 0

  # Dominators (Cooper-Harvey-Kennedy over RPO).
  let n = fn.blocks.len
  var rpo = initRawVec[int32]()
  let rpoIdx = cast[ptr UncheckedArray[int32]](
    alloc0(n * sizeof(int32)))
  for i in 0 ..< n:
    rpoIdx[i] = -1
  computeRpo(fn, rpo, rpoIdx)
  if rpo.len != n:
    # Some block was not reached from entry; should not happen after remap.
    freeRawVec(rpo)
    dealloc(cast[pointer](rpoIdx))
    return false
  let idom = cast[ptr UncheckedArray[int32]](
    alloc0(n * sizeof(int32)))
  for i in 0 ..< n:
    idom[i] = -1
  idom[0] = 0
  var changed = true
  while changed:
    changed = false
    for ri in 1 ..< rpo.len:
      let b = int(rpo.data[ri])
      var newIdom: int32 = -1
      for pi in 0 ..< fn.blocks.data[b].preds.len:
        let p = fn.blocks.data[b].preds.data[pi]
        if idom[int(p)] == -1:
          continue
        if newIdom == -1:
          newIdom = p
        else:
          newIdom = intersectDom(p, newIdom, idom, rpoIdx)
      if idom[b] != newIdom:
        idom[b] = newIdom
        changed = true
  for i in 0 ..< n:
    fn.blocks.data[i].idom = idom[i]
    fn.blocks.data[i].rpoIdx = rpoIdx[i]
  # Loop headers: target of a back edge (predecessor starts later).
  for i in 0 ..< n:
    for pi in 0 ..< fn.blocks.data[i].preds.len:
      let p = fn.blocks.data[i].preds.data[pi]
      if fn.blocks.data[int(p)].startPc > fn.blocks.data[i].startPc:
        fn.blocks.data[i].isLoopHeader = true
  # Dominance frontiers as bitsets.
  let words = (n + 63) div 64
  df = initRawVec[uint64]()
  df.ensureCap(n * words)
  zeroMem(cast[pointer](df.data), n * words * sizeof(uint64))
  df.len = n * words
  for b in 0 ..< n:
    if fn.blocks.data[b].preds.len < 2:
      continue
    for pi in 0 ..< fn.blocks.data[b].preds.len:
      var runner = fn.blocks.data[b].preds.data[pi]
      while runner != idom[b]:
        let idx = int(runner) * words + (b shr 6)
        df.data[idx] = df.data[idx] or (1'u64 shl (b and 63))
        runner = idom[int(runner)]
  dealloc(cast[pointer](idom))
  dealloc(cast[pointer](rpoIdx))
  freeRawVec(rpo)
  true

proc dfHas(df: RawVec[uint64], n: int, blk, target: int): bool {.inline.} =
  let words = (n + 63) div 64
  (df.data[blk * words + (target shr 6)] and (1'u64 shl (target and 63))) != 0

proc blockDefinesSlot(fn: var IrFunction, blk: int, slot: int): bool =
  let b = fn.blocks.data[blk]
  let cb = fn.cb
  for pc in int(b.startPc) .. int(b.endPc):
    let ins = cb.unlinked.instrs[pc]
    if writesDstSlot(ins.op) and int(ins.dst) == slot:
      return true
  false

proc placePhis(fn: var IrFunction, df: RawVec[uint64]): bool =
  let n = fn.blocks.len
  let fs = int(fn.frameSize)
  if n > 0 and fn.blocks.data[0].preds.len > 0:
    # Loop header is the entry block itself: our DF has no virtual
    # entry predecessor, so loop-carried slots would get no phis
    # (and DCE would prune the body, miscompiling the loop).
    # Decline to Baseline, which executes entry loops correctly.
    return false
  let hasPhi = cast[ptr UncheckedArray[uint8]](
    alloc0(n * fs * sizeof(uint8)))
  let inWork = cast[ptr UncheckedArray[bool]](
    alloc0(n * sizeof(bool)))
  let handlerSlots = cast[ptr UncheckedArray[bool]](
    alloc0(max(fs, 1) * sizeof(bool)))
  let cb = fn.cb
  if hasPhi == nil or inWork == nil or handlerSlots == nil:
    if hasPhi != nil: dealloc(cast[pointer](hasPhi))
    if inWork != nil: dealloc(cast[pointer](inWork))
    if handlerSlots != nil: dealloc(cast[pointer](handlerSlots))
    return false
  # Exception handlers are outside the optimized CFG (throws transfer
  # to Baseline at the catch pc), so their slot writes are invisible to
  # normal dominance-frontier phi placement. A handler inside a loop can
  # update locals that are then re-entered through OSR at the loop
  # header. Force phis for such slots at every loop header so OSR
  # materializes the current canonical frame values and later deopts do
  # not write stale pre-loop constants back into the frame.
  let ic = int(cb.unlinked.instrCount)
  let covered = cast[ptr UncheckedArray[bool]](
    alloc0(max(ic, 1) * sizeof(bool)))
  if covered == nil:
    dealloc(cast[pointer](hasPhi))
    dealloc(cast[pointer](inWork))
    dealloc(cast[pointer](handlerSlots))
    return false
  for bi in 0 ..< n:
    let b = fn.blocks.data[bi]
    for pc in int(b.startPc) .. int(b.endPc):
      if pc >= 0 and pc < ic:
        covered[pc] = true
  var hasHandlers = false
  for pc in 0 ..< ic:
    if cb.unlinked.instrs[pc].op == opPushHandler:
      hasHandlers = true
      break
  if hasHandlers:
    for pc in 0 ..< ic:
      if covered[pc]:
        continue
      let ins = cb.unlinked.instrs[pc]
      if writesDstSlot(ins.op) and ins.dst >= 0 and int(ins.dst) < fs:
        handlerSlots[int(ins.dst)] = true
  dealloc(cast[pointer](covered))
  template addPhiAt(slot, y: int) =
    let res = newValue(fn, otTagged, int32(y),
      fn.blocks.data[y].startPc)
    let off = fn.phiIns.len
    let predCount = fn.blocks.data[y].preds.len
    for pi in 0 ..< predCount:
      fn.phiIns.add(PhiIncoming(pred: fn.blocks.data[y].preds.data[pi],
        value: optNoValue))
    let phiIdx = int32(fn.insts.len)
    fn.insts.add(IrInst(op: ioPhi, result: res, a: optNoValue,
      b: optNoValue, imm: uint64(slot), pc: fn.blocks.data[y].startPc,
      resumePc: fn.blocks.data[y].startPc, syncSlot: -1, site: -1,
      aux: int32(off), aux2: int32(predCount), nextConv: optNoValue,
      flags: 0))
    fn.blocks.data[y].insts.add(phiIdx)
    fn.blocks.data[y].phiCount += 1
  for slot in 0 ..< fs:
    var work = initRawVec[int32]()
    for i in 0 ..< n:
      inWork[i] = false
    # Entry block defines every slot (initial frame state).
    work.add(0)
    inWork[0] = true
    for b in 1 ..< n:
      if blockDefinesSlot(fn, b, slot):
        work.add(int32(b))
        inWork[b] = true
    if handlerSlots[slot]:
      for y in 1 ..< n:
        if fn.blocks.data[y].isLoopHeader and hasPhi[y * fs + slot] == 0:
          hasPhi[y * fs + slot] = 1
          addPhiAt(slot, y)
          if not inWork[y]:
            inWork[y] = true
            work.add(int32(y))
    while work.len > 0:
      let b = work.data[work.len - 1]
      work.len -= 1
      inWork[int(b)] = false
      for y in 0 ..< n:
        if not dfHas(df, n, int(b), y):
          continue
        if hasPhi[y * fs + slot] != 0:
          continue
        hasPhi[y * fs + slot] = 1
        if y == 0:
          # Phis on the entry block need a separate entry/OSR initialization
          # path; leave those functions to Baseline for now.
          freeRawVec(work)
          dealloc(cast[pointer](hasPhi))
          dealloc(cast[pointer](inWork))
          dealloc(cast[pointer](handlerSlots))
          return false
        # Create the phi instruction at the start of block y.
        addPhiAt(slot, y)
        if not inWork[y]:
          inWork[y] = true
          work.add(int32(y))
    freeRawVec(work)
  dealloc(cast[pointer](hasPhi))
  dealloc(cast[pointer](inWork))
  dealloc(cast[pointer](handlerSlots))
  true

type
  RenameCtx = object
    fn: ptr IrFunction
    currentDef: ptr UncheckedArray[int32]
    changes: RawVec[tuple[slot: int32, old: int32]]
    blockAtPc: ptr UncheckedArray[int32]
    slotMap: ptr UncheckedArray[int32]
    exec: JitExec
    failed: bool
    handlerDepthAt: ptr UncheckedArray[int32]
    allowIntSpec: bool

proc renameBlock(rc: var RenameCtx, blk: int32) =
  let fn = cast[ptr IrFunction](rc.fn)
  if rc.failed:
    return
  let mark = rc.changes.len
  let b = addr fn.blocks.data[int(blk)]
  # Phi definitions.
  for i in 0 ..< int(b.phiCount):
    let idx = b.insts.data[i]
    let phi = fn.insts.data[idx]
    let slot = int(phi.imm)
    rc.changes.add((int32(slot), rc.currentDef[slot]))
    rc.currentDef[slot] = phi.result
  # Translate bytecode instructions in this block.
  var pc = b.startPc
  while pc <= b.endPc:
    let row = int(pc) * int(fn.frameSize)
    for s in 0 ..< int(fn.frameSize):
      rc.slotMap[row + s] = rc.currentDef[s]
    let ins = fn.cb.unlinked.instrs[int(pc)]
    if writesDstSlot(ins.op) and ins.dst >= 0:
      let dst = int(ins.dst)
      if dst < int(fn.frameSize):
        rc.changes.add((ins.dst, rc.currentDef[dst]))
    var ctx = TranslateCtx(
      exec: rc.exec,
      srcCb: fn.cb,
      blockAtPc: rc.blockAtPc,
      blockId: blk,
      inlined: false,
      snapPc: pc + 1,
      callPc: pc,
      depth: 0,
      returnValue: optNoValue,
      handlerDepth: (if rc.handlerDepthAt != nil:
        rc.handlerDepthAt[int(pc)] else: 0'i32),
      thisValue: -1,
      allowIntSpec: rc.allowIntSpec)
    let st = translateBytecode(fn[], ctx, pc, ins, rc.currentDef)
    if st == trUnsupported:
      when defined(features.vancode.jitLog):
        stderr.writeLine("opt ir unsupported cb=" & $fn.cb.id & " pc=" & $pc &
          " op=" & $uint16(ins.op))
      rc.failed = true
      break
    inc pc
  if rc.failed:
    while rc.changes.len > mark:
      let c = rc.changes.data[rc.changes.len - 1]
      rc.changes.len -= 1
      rc.currentDef[int(c.slot)] = c.old
    return
  # Ensure block ends with a terminator; implicit fallthrough becomes a jump.
  if b.insts.len == 0:
    rc.failed = true
  else:
    let lastIdx = b.insts.data[b.insts.len - 1]
    if not isTerminatorOp(fn.insts.data[lastIdx].op):
      if b.succCount == 1 and b.succ[0] >= 0:
        discard addInst(fn[], blk, IrInst(op: ioJump, result: optNoValue,
          a: optNoValue, b: optNoValue, imm: 0, pc: b.endPc,
          resumePc: b.endPc + 1, syncSlot: -1, site: -1,
          aux: b.succ[0], aux2: 0, nextConv: optNoValue, flags: 0))
      else:
        when defined(features.vancode.jitLog):
          stderr.writeLine("opt ir block missing terminator cb=" & $fn.cb.id &
            " block=" & $blk)
        rc.failed = true
  if rc.failed:
    while rc.changes.len > mark:
      let c = rc.changes.data[rc.changes.len - 1]
      rc.changes.len -= 1
      rc.currentDef[int(c.slot)] = c.old
    return
  # Propagate values into successor phi incoming slots.
  for si in 0 ..< int(b.succCount):
    let s = int(b.succ[int(si)])
    let sb = addr fn.blocks.data[s]
    for pi in 0 ..< int(sb.phiCount):
      let idx = sb.insts.data[pi]
      let phi = fn.insts.data[idx]
      let slot = int(phi.imm)
      let off = int(phi.aux)
      let cnt = int(phi.aux2)
      var found = false
      for k in 0 ..< cnt:
        if fn.phiIns.data[off + k].pred == blk:
          fn.phiIns.data[off + k].value = rc.currentDef[slot]
          found = true
          break
      if not found:
        rc.failed = true
        break
    if rc.failed:
      break
  if rc.failed:
    while rc.changes.len > mark:
      let c = rc.changes.data[rc.changes.len - 1]
      rc.changes.len -= 1
      rc.currentDef[int(c.slot)] = c.old
    return
  # Recurse into dominator-tree children.
  for child in 0 ..< fn.blocks.len:
    if int(child) != int(blk) and fn.blocks.data[child].idom == blk:
      renameBlock(rc, int32(child))
      if rc.failed:
        break
  # Restore definitions changed in this block.
  while rc.changes.len > mark:
    let c = rc.changes.data[rc.changes.len - 1]
    rc.changes.len -= 1
    rc.currentDef[int(c.slot)] = c.old

# --------------------------------------------------------------------------
# Block liveness (Layer 2 slice 1: read-only analysis)
# --------------------------------------------------------------------------

proc computeBlockLiveness*(fn: var IrFunction) =
  ## Block-level SSA liveness: liveIn/liveOut bitsets per block,
  ## stored in `fn.liveInSet`/`liveOutSet` (`fn.liveWords` words per
  ## block). Uses include instruction operands (call arguments,
  ## aux operands, inline receivers), phi incomings attributed to
  ## predecessor blocks, conversion-chain operands attributed to
  ## the defining instruction's block, and every snapshot `slotMap`
  ## row attributed to the block containing its pc, so guard, call,
  ## and deopt snapshots keep their values live. Defs mask uses per
  ## block. Recomputation replaces the stored sets. This is the
  ## analysis later allocation slices consume; emission does not
  ## depend on it yet.
  let nb = int(fn.blocks.len)
  let nv = int(fn.numValues)
  freeRawVec(fn.liveInSet)
  freeRawVec(fn.liveOutSet)
  fn.liveWords = 0
  if nb <= 0 or nv <= 0:
    return
  let words = max((nv + 63) div 64, 1)
  let useSet = cast[ptr UncheckedArray[uint64]](
    alloc0(max(nb * words, 1) * sizeof(uint64)))
  let defSet = cast[ptr UncheckedArray[uint64]](
    alloc0(max(nb * words, 1) * sizeof(uint64)))
  let liveIn = cast[ptr UncheckedArray[uint64]](
    alloc0(max(nb * words, 1) * sizeof(uint64)))
  let liveOut = cast[ptr UncheckedArray[uint64]](
    alloc0(max(nb * words, 1) * sizeof(uint64)))
  if useSet == nil or defSet == nil or liveIn == nil or liveOut == nil:
    if useSet != nil: dealloc(cast[pointer](useSet))
    if defSet != nil: dealloc(cast[pointer](defSet))
    if liveIn != nil: dealloc(cast[pointer](liveIn))
    if liveOut != nil: dealloc(cast[pointer](liveOut))
    return
  template setBit(bs: ptr UncheckedArray[uint64], b, v: int32) =
    if v >= 0 and int(v) < nv and b >= 0 and b < nb:
      bs[int(b) * words + (int(v) shr 6)] =
        bs[int(b) * words + (int(v) shr 6)] or
        (1'u64 shl (int(v) and 63))
  var convStack = initRawVec[int32]()
  template processConvs(b: int32, root: int32) =
    if root >= 0 and int(root) < nv:
      convStack.len = 0
      let head = fn.valConvHead.data[int(root)]
      if head != optNoValue:
        convStack.add(head)
      while convStack.len > 0:
        let c = convStack.data[convStack.len - 1]
        convStack.len -= 1
        let conv = fn.insts.data[int(c)]
        setBit(useSet, b, conv.a)
        if conv.result >= 0 and int(conv.result) < nv:
          setBit(defSet, b, conv.result)
          let sub = fn.valConvHead.data[int(conv.result)]
          if sub != optNoValue:
            convStack.add(sub)
        if conv.nextConv != optNoValue:
          convStack.add(conv.nextConv)
  for bi in 0 ..< nb:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[ii])]
      if inst.op == ioPhi:
        setBit(defSet, int32(bi), inst.result)
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let inc = fn.phiIns.data[off + k]
          setBit(useSet, inc.pred, inc.value)
        processConvs(int32(bi), inst.result)
        continue
      if inst.op == ioHostCall or inst.op == ioCall or
          inst.op == ioInlineGuard or inst.op == ioNewArray or
          inst.op == ioBarrierDeopt or inst.op == ioExtensionCall:
        if inst.op in {ioCall, ioInlineGuard, ioBarrierDeopt,
            ioHostCall}:
          setBit(useSet, int32(bi), inst.a)
        if inst.op in {ioCall, ioBarrierDeopt}:
          setBit(useSet, int32(bi), inst.b)
        if inst.op == ioInlineGuard and inst.thisVal > 0:
          setBit(useSet, int32(bi), inst.thisVal - 1)
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          if off + k >= 0 and off + k < fn.callArgs.len:
            setBit(useSet, int32(bi), fn.callArgs.data[off + k])
      else:
        setBit(useSet, int32(bi), inst.a)
        setBit(useSet, int32(bi), inst.b)
        if inst.op == ioArraySet:
          setBit(useSet, int32(bi), inst.aux)
        if inst.op == ioDefineAccessor:
          setBit(useSet, int32(bi), inst.aux)
          if inst.aux2 >= 0:
            setBit(useSet, int32(bi), inst.aux2)
      setBit(defSet, int32(bi), inst.result)
      processConvs(int32(bi), inst.result)
  freeRawVec(convStack)
  # Snapshot uses: every slotMap row keeps its values live in the
  # block containing the row's pc.
  if fn.slotMap != nil and fn.frameSize > 0:
    let npc = int(fn.instrCount) + 1
    let blockOfPc = cast[ptr UncheckedArray[int32]](
      alloc0(max(npc, 1) * sizeof(int32)))
    if blockOfPc != nil:
      for i in 0 ..< npc:
        blockOfPc[i] = -1
      for bi in 0 ..< nb:
        let b = fn.blocks.data[bi]
        var pc = int(b.startPc)
        while pc >= 0 and pc <= int(b.endPc) and pc < npc:
          blockOfPc[pc] = int32(bi)
          inc pc
      let fs = int(fn.frameSize)
      for pc in 0 ..< npc:
        let blk = blockOfPc[pc]
        if blk < 0:
          continue
        for slot in 0 ..< fs:
          setBit(useSet, blk, fn.slotMap[pc * fs + slot])
      dealloc(cast[pointer](blockOfPc))
  var changed = true
  while changed:
    changed = false
    for bi in 0 ..< nb:
      let b = fn.blocks.data[bi]
      for w in 0 ..< words:
        var outv = 0'u64
        for si in 0 ..< int(b.succCount):
          let sb = int(b.succ[si])
          if sb >= 0 and sb < nb:
            outv = outv or liveIn[sb * words + w]
        liveOut[bi * words + w] = outv
        let newv = (useSet[bi * words + w] or outv) and
          not defSet[bi * words + w]
        if liveIn[bi * words + w] != newv:
          liveIn[bi * words + w] = newv
          changed = true
  fn.liveInSet = initRawVec[uint64]()
  fn.liveOutSet = initRawVec[uint64]()
  for i in 0 ..< nb * words:
    fn.liveInSet.add(liveIn[i])
    fn.liveOutSet.add(liveOut[i])
  fn.liveWords = int32(words)
  dealloc(cast[pointer](useSet))
  dealloc(cast[pointer](defSet))
  dealloc(cast[pointer](liveIn))
  dealloc(cast[pointer](liveOut))

proc liveInHas*(fn: IrFunction, blk: int32, v: int32): bool {.inline.} =
  ## True when SSA value `v` is live at entry of block `blk`
  ## (per the last `computeBlockLiveness` run; false when none).
  if fn.liveWords <= 0 or blk < 0 or v < 0 or
      int(v) >= int(fn.numValues) or
      int(blk) >= int(int(fn.liveInSet.len) div max(int(fn.liveWords), 1)):
    return false
  (fn.liveInSet.data[int(blk) * int(fn.liveWords) + (int(v) shr 6)] and
    (1'u64 shl (int(v) and 63))) != 0

proc liveOutHas*(fn: IrFunction, blk: int32, v: int32): bool {.inline.} =
  ## True when SSA value `v` is live at exit of block `blk`.
  if fn.liveWords <= 0 or blk < 0 or v < 0 or
      int(v) >= int(fn.numValues) or
      int(blk) >= int(int(fn.liveOutSet.len) div max(int(fn.liveWords), 1)):
    return false
  (fn.liveOutSet.data[int(blk) * int(fn.liveWords) + (int(v) shr 6)] and
    (1'u64 shl (int(v) and 63))) != 0

proc intShaped(fn: var IrFunction, v: int32,
    state: ptr UncheckedArray[int8], depth: int32): bool =
  ## Post-translate int-shape predicate for compare operands: the
  ## definition chain consists of int32 constants (tagged or
  ## integral double), int32-typed values, moves, phis over shaped
  ## incomings, and arithmetic over shaped operands. Back-edge
  ## cycles through the phi being evaluated count as shaped
  ## (greatest-fixpoint reading); runtime guards and the site
  ## profile carry correctness. `state` memoizes verdicts
  ## (0 unknown, 1 visiting, 2 shaped, 3 not) because the phi graph
  ## of nested loops shares subgraphs heavily.
  if v < 0 or int(v) >= int(fn.numValues) or depth > 64:
    return false
  if fn.valType.data[int(v)] == uint8(otInt32) or
      fn.valType.data[int(v)] == uint8(otUInt32):
    return true
  case state[int(v)]
  of 2: return true
  of 3: return false
  of 1: return true
  else: discard
  let di = findDefInst(fn, v)
  if di < 0:
    state[int(v)] = 3
    return false
  let inst = fn.insts.data[int(di)]
  state[int(v)] = 1
  var shaped = false
  case inst.op
  of ioConst:
    let vv = fromBits(inst.imm)
    shaped = isInt32(vv) or (isDouble(vv) and
      asDouble(vv) >= -2147483648.0 and asDouble(vv) <= 2147483647.0 and
      asDouble(vv) == float64(int32(asDouble(vv))))
  of ioMove:
    shaped = intShaped(fn, inst.a, state, depth + 1)
  of ioStringCharCodeAt:
    shaped = true
  of ioPhi:
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    if cnt > 0:
      shaped = true
      for k in 0 ..< cnt:
        let iv = fn.phiIns.data[off + k].value
        if iv < 0 or not intShaped(fn, iv, state, depth + 1):
          shaped = false
          break
  of ioAddD, ioAddI, ioSubD, ioSubI, ioMulD, ioMulI, ioDivD, ioDivI,
      ioModD, ioModI, ioBitAnd, ioBitAndI, ioBitOr, ioBitOrI, ioBitXor,
      ioBitXorI, ioShl, ioShlI, ioShr, ioShrI, ioUShr, ioUShrI:
    shaped = intShaped(fn, inst.a, state, depth + 1) and
      intShaped(fn, inst.b, state, depth + 1)
  of ioBitNot, ioBitNotI, ioNegD, ioGuardNumber, ioGuardInt32,
      ioGuardInt32D, ioIntToDouble, ioBoxInt32, ioBoxDouble,
      ioGuardUInt32, ioGuardUInt32D, ioUIntToDouble, ioUIntToInt32,
      ioIntToUInt32, ioBoxUInt32:
    # Conversions preserve the source's shape verdict: a guard or
    # box over a shaped value is itself shaped (the fallback-edge
    # incoming of update-op phis is exactly this shape).
    shaped = intShaped(fn, inst.a, state, depth + 1)
  else:
    shaped = false
  state[int(v)] = (if shaped: 2'i8 else: 3'i8)
  shaped

proc isNumberConst(fn: var IrFunction, v: int32): bool =
  ## True when `v` chases moves to a numeric ioConst.
  var cur = v
  for _ in 0 ..< 16:
    if cur < 0 or int(cur) >= int(fn.numValues):
      return false
    let di = findDefInst(fn, cur)
    if di < 0:
      return false
    let inst = fn.insts.data[int(di)]
    if inst.op == ioConst:
      return isNumber(fromBits(inst.imm))
    if inst.op != ioMove:
      return false
    cur = inst.a
  false

proc guardableShape(fn: var IrFunction, v: int32,
    state: ptr UncheckedArray[int8], depth: int32): bool =
  ## True when `v`'s chain consists of integral constants,
  ## int-shaped arithmetic, phis over guardable incomings, and
  ## tagged producer leaves (entry slots, loads, calls, extension
  ## calls). Such a value can feed an otInt32 phi: materializeTypes
  ## guards it once on the phi edge. Memoized like `intShaped`.
  if v < 0 or int(v) >= int(fn.numValues) or depth > 64:
    return false
  if fn.valType.data[int(v)] == uint8(otInt32) or
      fn.valType.data[int(v)] == uint8(otUInt32):
    return true
  case state[int(v)]
  of 2: return true
  of 3: return false
  of 1: return true
  else: discard
  let di = findDefInst(fn, v)
  if di < 0:
    state[int(v)] = 3
    return false
  let inst = fn.insts.data[int(di)]
  state[int(v)] = 1
  var ok = false
  case inst.op
  of ioConst:
    let vv = fromBits(inst.imm)
    ok = isInt32(vv) or (isDouble(vv) and
      asDouble(vv) >= -2147483648.0 and asDouble(vv) <= 2147483647.0 and
      asDouble(vv) == float64(int32(asDouble(vv))))
  of ioMove, ioGuardNumber, ioGuardInt32, ioGuardInt32D,
      ioIntToDouble, ioBoxInt32, ioBoxDouble, ioNegD, ioBitNot,
      ioBitNotI, ioGuardUInt32, ioGuardUInt32D, ioUIntToDouble,
      ioUIntToInt32, ioIntToUInt32, ioBoxUInt32:
    ok = guardableShape(fn, inst.a, state, depth + 1)
  of ioPhi:
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    if cnt > 0:
      ok = true
      for k in 0 ..< cnt:
        let iv = fn.phiIns.data[off + k].value
        if iv < 0 or not guardableShape(fn, iv, state, depth + 1):
          ok = false
          break
  of ioAddD, ioAddI, ioSubD, ioSubI, ioMulD, ioMulI, ioDivD, ioDivI,
      ioModD, ioModI, ioBitAnd, ioBitAndI, ioBitOr, ioBitOrI, ioBitXor,
      ioBitXorI, ioShl, ioShlI, ioShr, ioShrI, ioUShr, ioUShrI:
    # Arithmetic over a guardable value and a numeric constant is
    # guardable (collatz `x * 0.5` feeding a guarded phi edge): the
    # edge guard deopts when the result is not integral.
    let ga = guardableShape(fn, inst.a, state, depth + 1)
    let gb = guardableShape(fn, inst.b, state, depth + 1)
    ok = (ga and gb) or
      (ga and isNumberConst(fn, inst.b)) or
      (gb and isNumberConst(fn, inst.a))
  of ioEntrySlot, ioEntryValue, ioLoadGlobal, ioLoadModuleGlobal,
      ioGetLength, ioStringConcat, ioStringIndex, ioStringCharCodeAt,
      ioArrayGet, ioPropGet, ioNotGen, ioTypeofGen, ioNewArray,
      ioNewObject, ioNewFunction, ioNewEnvScope, ioLoadCapture,
      ioCall, ioHostCall, ioExtensionCall, ioBarrierDeopt:
    ok = true
  else:
    ok = false
  state[int(v)] = (if ok: 2'i8 else: 3'i8)
  ok

proc phiIntCandidate(fn: var IrFunction, p: int32): bool =
  ## True when every phi incoming is guardable-shaped (see
  ## `guardableShape`): integral constants, shaped arithmetic, and
  ## tagged producer leaves such as parameters, loads, and the
  ## extension-call fallback of update operators. Lets a loop phi
  ## take otInt32 when the site profile is integral; edge guards
  ## deopt to Baseline if a leaf value is not integral at runtime.
  let di = findDefInst(fn, p)
  if di < 0 or fn.insts.data[int(di)].op != ioPhi:
    return false
  let inst = fn.insts.data[int(di)]
  let off = int(inst.aux)
  let cnt = int(inst.aux2)
  if cnt == 0:
    return false
  let gstate = cast[ptr UncheckedArray[int8]](
    alloc0(max(int(fn.numValues), 1) * sizeof(int8)))
  if gstate == nil:
    return false
  var ok = true
  for k in 0 ..< cnt:
    let iv = fn.phiIns.data[off + k].value
    if iv < 0 or not guardableShape(fn, iv, gstate, 0):
      ok = false
      break
  dealloc(cast[pointer](gstate))
  ok

proc chaseToPhi(fn: var IrFunction, v: int32): int32 =
  ## Phi value reached by chasing moves from `v`, or -1.
  var cur = v
  for _ in 0 ..< 16:
    if cur < 0 or int(cur) >= int(fn.numValues):
      return -1
    let di = findDefInst(fn, cur)
    if di < 0:
      return -1
    let inst = fn.insts.data[int(di)]
    if inst.op == ioPhi:
      return cur
    if inst.op != ioMove:
      return -1
    cur = inst.a
  -1

proc phiSnapshotCovered(fn: var IrFunction, p: int32, cmpBlk: int32,
    blockOfPc: ptr UncheckedArray[int32], npc: int): bool =
  ## True when `cmpBlk` and every block whose snapshot rows refer to
  ## phi `p` lie in p's live range (its defining block or a block
  ## where liveness keeps it live), so snapshots materialize p from
  ## a spill that edge copies actually wrote.
  if p < 0:
    return false
  let defBlk = fn.valDefBlock.data[int(p)]
  template inRange(blk: int32): bool =
    blk == defBlk or liveInHas(fn, blk, p) or liveOutHas(fn, blk, p)
  if not inRange(cmpBlk):
    return false
  if blockOfPc == nil or fn.slotMap == nil or fn.frameSize <= 0:
    return true
  let fs = int(fn.frameSize)
  for pc in 0 ..< npc:
    let blk = blockOfPc[pc]
    if blk < 0:
      continue
    for slot in 0 ..< fs:
      if fn.slotMap[pc * fs + slot] == p and not inRange(blk):
        return false
  true

proc specializeIntCompares(fn: var IrFunction) =
  ## Post-translate rewrite of double compares to int compares for
  ## phi-shaped loop bounds (the case `liveIntCompareAt` cannot see
  ## at translate time: phi incomings are unassigned while the
  ## header translates). Runs before `materializeTypes`, so flipped
  ## compares demand otInt32 through the normal version machinery.
  ## Gates: integral numeric-only site profile; shaped operands (see
  ## `intShaped`); the non-shaped side tagged (its guard replaces
  ## the double compare's conversion instead of adding one on a
  ## live double); no flip inside inlined ranges or functions with
  ## syntactic tail calls; and, from block liveness, every snapshot block
  ## referencing a phi operand (plus the compare block) lies in the
  ## phi's live range, so version-exit and deopt snapshots always
  ## materialize from a live spill.
  if fn.cb == nil or fn.cb.feedbackCount <= 0 or
      hasSelfCallSite(fn.cb):
    return
  computeBlockLiveness(fn)
  let nb = int(fn.blocks.len)
  let nv = int(fn.numValues)
  if nb <= 0 or nv <= 0:
    return
  let instBlock = cast[ptr UncheckedArray[int32]](
    alloc0(max(int(fn.insts.len), 1) * sizeof(int32)))
  let seen = cast[ptr UncheckedArray[int8]](
    alloc0(max(nv, 1) * sizeof(int8)))
  var blockOfPc: ptr UncheckedArray[int32] = nil
  let npc = int(fn.instrCount) + 1
  if fn.slotMap != nil:
    blockOfPc = cast[ptr UncheckedArray[int32]](
      alloc0(max(npc, 1) * sizeof(int32)))
  if instBlock == nil or seen == nil:
    if instBlock != nil: dealloc(cast[pointer](instBlock))
    if seen != nil: dealloc(cast[pointer](seen))
    if blockOfPc != nil: dealloc(cast[pointer](blockOfPc))
    return
  for i in 0 ..< int(fn.insts.len):
    instBlock[i] = -1
  for bi in 0 ..< nb:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      instBlock[int(b.insts.data[ii])] = int32(bi)
  if blockOfPc != nil:
    for i in 0 ..< npc:
      blockOfPc[i] = -1
    for bi in 0 ..< nb:
      let b = fn.blocks.data[bi]
      var pc = int(b.startPc)
      while pc >= 0 and pc <= int(b.endPc) and pc < npc:
        blockOfPc[pc] = int32(bi)
        inc pc
  for idx in 0 ..< int(fn.insts.len):
    let inst = fn.insts.data[idx]
    var iop = ioNop
    case inst.op
    of ioEqD: iop = ioEqI
    of ioNeD: iop = ioNeI
    of ioLtD: iop = ioLtI
    of ioLeD: iop = ioLeI
    of ioGtD: iop = ioGtI
    of ioGeD: iop = ioGeI
    else: discard
    if iop == ioNop:
      continue
    var inlined = false
    for e in 0 ..< int(fn.inlineEnds.len):
      let en = fn.inlineEnds.data[e]
      if int32(idx) >= en.guardIdx and int32(idx) <= en.moveIdx:
        inlined = true
        break
    if inlined:
      continue
    let site = inst.site
    if site < 0 or int(site) >= fn.cb.feedbackCount:
      continue
    let p = feedbackAt(fn.cb, int(site)).binaryArith
    if p.samples < 8:
      continue
    let numMask = uint32(tmInt32 or tmDouble)
    if (uint32(p.lhsTypes) and not numMask) != 0:
      continue
    if (uint32(p.rhsTypes) and not numMask) != 0:
      continue
    if (p.flags and uint16(arithFlagNonIntegral or
        arithFlagNonNumeric)) != 0:
      continue
    let aShaped = intShaped(fn, inst.a, seen, 0)
    let bShaped = intShaped(fn, inst.b, seen, 0)
    let phiA = chaseToPhi(fn, inst.a)
    let phiB = chaseToPhi(fn, inst.b)
    var fire = false
    if aShaped != bShaped:
      let other = if aShaped: inst.b else: inst.a
      let otherPhi = if aShaped: phiB else: phiA
      if other >= 0 and int(other) < nv and
          fn.valType.data[int(other)] == uint8(otTagged) and
          (otherPhi < 0 or phiIntCandidate(fn, otherPhi)):
        fire = true
    elif aShaped and bShaped and (phiA >= 0 or phiB >= 0):
      fire = true
    if not fire:
      # Phi-candidate loop bounds: a phi whose incomings are all
      # guardable (parameters, loads, extension fallbacks) against
      # a tagged other side. The site profile above is integral
      # numeric-only, and edge guards deopt if that stops holding.
      if phiA >= 0 and inst.b >= 0 and int(inst.b) < nv and
          fn.valType.data[int(inst.b)] == uint8(otTagged) and
          phiIntCandidate(fn, phiA):
        fire = true
      elif phiB >= 0 and inst.a >= 0 and int(inst.a) < nv and
          fn.valType.data[int(inst.a)] == uint8(otTagged) and
          phiIntCandidate(fn, phiB):
        fire = true
    if not fire:
      continue
    let cmpBlk = instBlock[idx]
    if cmpBlk < 0:
      continue
    if phiA >= 0 and
        not phiSnapshotCovered(fn, phiA, cmpBlk, blockOfPc, npc):
      continue
    if phiB >= 0 and
        not phiSnapshotCovered(fn, phiB, cmpBlk, blockOfPc, npc):
      continue
    fn.insts.data[idx].op = iop
  dealloc(cast[pointer](instBlock))
  dealloc(cast[pointer](seen))
  if blockOfPc != nil:
    dealloc(cast[pointer](blockOfPc))

proc pow2ConstExp(fn: var IrFunction, v: int32): int32 =
  ## Exponent e when v is a constant exactly 2^e (e in -30..30),
  ## else int32.high. Accepts positive double constants with zero
  ## mantissa and positive int32 constants.
  var bits: uint64
  if not constValueOf(fn, v, bits):
    return int32.high
  let vv = fromBits(bits)
  if isDouble(vv):
    let db = cast[uint64](asDouble(vv))
    if (db and 0x8000000000000000'u64) != 0:
      return int32.high
    if (db and 0x000FFFFFFFFFFFFF'u64) != 0:
      return int32.high
    let e = int32((db shr 52) and 0x7FF'u64) - 1023
    if e < -30 or e > 30:
      return int32.high
    return e
  if isInt32(vv):
    let n = asInt32(vv)
    if n <= 0 or (n and (n - 1)) != 0:
      return int32.high
    var e: int32 = 0
    var m = n
    while m > 1:
      m = m shr 1
      inc e
    return e
  int32.high

proc int32Origin(fn: var IrFunction, v: int32,
    state: ptr UncheckedArray[int8], gstate: ptr UncheckedArray[int8],
    depth: int32): bool =
  ## True when v's value is int32-domain after versioning: defined
  ## by an int32 arithmetic op, an int32-producing guard/
  ## conversion, an int32 constant, or a phi/move over such values
  ## (greatest fixpoint through backedges). Phi incomings may also
  ## be merely guardable-shaped (see guardableShape): they are
  ## guarded to int32 on the phi edge. Runtime guards inserted by
  ## materializeTypes carry correctness for other shapes; this
  ## predicate additionally excludes negative-zero-sensitive
  ## doubles, which an int32-domain value cannot be.
  if v < 0 or int(v) >= int(fn.numValues) or depth > 64:
    return false
  case state[int(v)]
  of 2: return true
  of 3: return false
  of 1: return true
  else: discard
  let di = findDefInst(fn, v)
  if di < 0:
    state[int(v)] = 3
    return false
  let inst = fn.insts.data[int(di)]
  state[int(v)] = 1
  var ok = false
  case inst.op
  of ioAddI, ioSubI, ioMulI, ioDivI, ioModI, ioBitAndI, ioBitOrI,
      ioBitXorI, ioShlI, ioShrI, ioUShrI, ioBitNotI,
      ioGuardInt32, ioGuardInt32D, ioUIntToInt32:
    ok = true
  of ioConst:
    ok = isInt32(fromBits(inst.imm))
  of ioMove:
    ok = int32Origin(fn, inst.a, state, gstate, depth + 1)
  of ioPhi:
    ok = true
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    if cnt <= 0:
      ok = false
    else:
      for k in 0 ..< cnt:
        let iv = fn.phiIns.data[off + k].value
        if iv < 0:
          ok = false
          break
        if int32Origin(fn, iv, state, gstate, depth + 1):
          continue
        # Guardable incomings (parameters, loads, arithmetic over
        # shaped operands feeding the edge guard) become int32 on
        # the phi edge under materializeTypes, so the phi's int32
        # version is int32-domain (the same reading as
        # phiIntCandidate).
        if not guardableShape(fn, iv, gstate, 0):
          ok = false
          break
  else:
    ok = false
  state[int(v)] = (if ok: 2'i8 else: 3'i8)
  ok

proc blockOfInst(fn: var IrFunction, idx: int32): int32 =
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      if b.insts.data[ii] == idx:
        return int32(bi)
  -1

proc insertShiftConst(fn: var IrFunction, blk: int32, beforeIdx: int32,
    pc: int32, k: int32): int32 =
  ## Create an int32 constant value for shift count k and insert
  ## its ioConst definition just before beforeIdx in blk's
  ## instruction list (emission order matters: the shift reads the
  ## constant's spill).
  result = newValue(fn, otTagged, blk, pc)
  let cIdx = int32(fn.insts.len)
  fn.insts.add(IrInst(op: ioConst, result: result, a: optNoValue,
    b: optNoValue, imm: cast[uint64](int32Value(k)), pc: pc,
    resumePc: pc, syncSlot: -1, site: -1, aux: optNoValue, aux2: 0,
    nextConv: optNoValue, flags: 0))
  let bl = addr fn.blocks.data[int(blk)].insts
  var bp = -1
  for i in 0 ..< bl[].len:
    if bl[].data[i] == beforeIdx:
      bp = i
      break
  if bp >= 0:
    ensureCap(bl[], bl[].len + 1)
    # Overlapping shift: moveMem (memmove), not copyMem (memcpy
    # smears the tail on some libcs/compilers).
    moveMem(addr bl[].data[bp + 1], addr bl[].data[bp],
      (bl[].len - bp) * sizeof(int32))
    bl[].data[bp] = cIdx
    inc bl[].len

proc specializeFloorScales(fn: var IrFunction) =
  ## Strength-reduce power-of-two scaling of int32-domain values:
  ## floor(v * 2^-k) becomes v >> k and floor(v * 2^k) becomes
  ## v << k (arithmetic shift rounds toward -inf, matching
  ## floor); a standalone v * 2^k becomes v << k. Runs before
  ## materializeTypes, so flipped ops demand otInt32 through the
  ## normal version machinery and non-int32 runtime values deopt
  ## via the inserted guards. The operand must be int32-origin
  ## (see int32Origin), which also keeps -0.0 semantics intact:
  ## int32-domain values cannot be negative zero.
  let nv0 = int(fn.numValues)
  if nv0 <= 0:
    return
  let state = cast[ptr UncheckedArray[int8]](
    alloc0(max(nv0, 1) * sizeof(int8)))
  let gstate = cast[ptr UncheckedArray[int8]](
    alloc0(max(nv0, 1) * sizeof(int8)))
  let counts = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv0, 1) * sizeof(int32)))
  if state == nil or gstate == nil or counts == nil:
    if state != nil: dealloc(cast[pointer](state))
    if gstate != nil: dealloc(cast[pointer](gstate))
    if counts != nil: dealloc(cast[pointer](counts))
    return
  template cntUse(v: int32) =
    if v >= 0 and int(v) < nv0:
      inc counts[int(v)]
  template countAllUses() =
    for i in 0 ..< nv0:
      counts[i] = 0
    for bi in 0 ..< fn.blocks.len:
      let bb = fn.blocks.data[bi]
      for ii in 0 ..< bb.insts.len:
        let ins = fn.insts.data[int(bb.insts.data[ii])]
        case ins.op
        of ioPhi:
          let off = int(ins.aux)
          let cnt2 = int(ins.aux2)
          for k in 0 ..< cnt2:
            cntUse(fn.phiIns.data[off + k].value)
        of ioCall, ioHostCall, ioNewArray, ioBarrierDeopt,
            ioExtensionCall:
          cntUse(ins.a)
          cntUse(ins.b)
          let off = int(ins.aux)
          let cnt2 = int(ins.aux2)
          for k in 0 ..< cnt2:
            if off + k >= 0 and off + k < fn.callArgs.len:
              cntUse(fn.callArgs.data[off + k])
        of ioInlineGuard:
          cntUse(ins.a)
          cntUse(ins.b)
          if ins.thisVal > 0:
            cntUse(ins.thisVal - 1)
          let off = int(ins.aux)
          let cnt2 = int(ins.aux2)
          for k in 0 ..< cnt2:
            if off + k >= 0 and off + k < fn.callArgs.len:
              cntUse(fn.callArgs.data[off + k])
        of ioArraySet:
          cntUse(ins.a)
          cntUse(ins.b)
          cntUse(ins.aux)
        of ioDefineAccessor:
          cntUse(ins.a)
          cntUse(ins.b)
          cntUse(ins.aux)
          cntUse(ins.aux2)
        else:
          cntUse(ins.a)
          cntUse(ins.b)
  # Floor of a scaled int32-origin value.
  countAllUses()
  let initNi = fn.insts.len
  for idx in 0 ..< initNi:
    let inst = fn.insts.data[idx]
    if inst.op != ioIntrinsicFloor or inst.a < 0:
      continue
    # Chase moves to the multiply feeding the floor.
    var mulVal = inst.a
    var md = -1
    for steps in 0 ..< 16:
      md = findDefInst(fn, mulVal)
      if md < 0:
        break
      let d = fn.insts.data[int(md)]
      if d.op == ioMove and d.a >= 0:
        mulVal = d.a
        continue
      break
    if md < 0:
      continue
    let mul = fn.insts.data[int(md)]
    if mul.op notin {ioMulD, ioDivD} or mul.result < 0 or
        int(mul.result) >= nv0 or counts[int(mul.result)] != 1:
      continue
    var intSide: int32 = optNoValue
    var e: int32 = 0
    if mul.op == ioMulD:
      let ea = pow2ConstExp(fn, mul.a)
      let eb = pow2ConstExp(fn, mul.b)
      if ea != int32.high and ea != 0 and
          int32Origin(fn, mul.b, state, gstate, 0):
        intSide = mul.b
        e = ea
      elif eb != int32.high and eb != 0 and
          int32Origin(fn, mul.a, state, gstate, 0):
        intSide = mul.a
        e = eb
    else:
      let eb = pow2ConstExp(fn, mul.b)
      if eb != int32.high and int32Origin(fn, mul.a, state, gstate, 0):
        intSide = mul.a
        e = -eb
    if intSide < 0:
      continue
    let blk = blockOfInst(fn, int32(idx))
    if blk < 0:
      continue
    let shift = if e < 0: -e else: e
    let cv = insertShiftConst(fn, blk, int32(idx), inst.pc, shift)
    fn.insts.data[idx].op = (if e < 0: ioShrI else: ioShlI)
    fn.insts.data[idx].a = intSide
    fn.insts.data[idx].b = cv
  # Standalone multiply by a positive power of two.
  zeroMem(cast[pointer](state), max(nv0, 1) * sizeof(int8))
  zeroMem(cast[pointer](gstate), max(nv0, 1) * sizeof(int8))
  countAllUses()
  for idx in 0 ..< fn.insts.len:
    let inst = fn.insts.data[idx]
    if inst.op != ioMulD or inst.result < 0 or
        int(inst.result) >= nv0 or counts[int(inst.result)] == 0:
      continue
    var intSide: int32 = optNoValue
    var e: int32 = 0
    let ea = pow2ConstExp(fn, inst.a)
    let eb = pow2ConstExp(fn, inst.b)
    if eb != int32.high and eb > 0 and
        int32Origin(fn, inst.a, state, gstate, 0):
      intSide = inst.a
      e = eb
    elif ea != int32.high and ea > 0 and
        int32Origin(fn, inst.b, state, gstate, 0):
      intSide = inst.b
      e = ea
    if intSide < 0:
      continue
    let blk = blockOfInst(fn, int32(idx))
    if blk < 0:
      continue
    let cv = insertShiftConst(fn, blk, int32(idx), inst.pc, e)
    fn.insts.data[idx].op = ioShlI
    fn.insts.data[idx].a = intSide
    fn.insts.data[idx].b = cv
  # Sub/compare pair against zero over int32-origin operands:
  # (a - b) == 0 (or != 0) becomes int subtract + int compare.
  # The int subtract's overflow guard deopts to the exact double
  # computation; operand guards come from the version machinery.
  zeroMem(cast[pointer](state), max(nv0, 1) * sizeof(int8))
  zeroMem(cast[pointer](gstate), max(nv0, 1) * sizeof(int8))
  countAllUses()
  for idx in 0 ..< fn.insts.len:
    let inst = fn.insts.data[idx]
    if inst.op notin {ioEqD, ioNeD}:
      continue
    var subVal: int32 = optNoValue
    var zeroVal: int32 = optNoValue
    for side in 0 ..< 2:
      let cand = if side == 0: inst.a else: inst.b
      let other = if side == 0: inst.b else: inst.a
      if cand < 0 or cand >= nv0:
        continue
      var zbits: uint64
      if constValueOf(fn, other, zbits):
        let zv = fromBits(zbits)
        if (isInt32(zv) and asInt32(zv) == 0) or
            (isDouble(zv) and asDouble(zv) == 0.0):
          zeroVal = other
          subVal = cand
          break
    if subVal < 0:
      continue
    # Chase moves to the subtract.
    var cur = subVal
    var sdi = -1
    for steps in 0 ..< 16:
      sdi = findDefInst(fn, cur)
      if sdi < 0:
        break
      let d = fn.insts.data[int(sdi)]
      if d.op == ioMove and d.a >= 0:
        cur = d.a
        continue
      break
    if sdi < 0:
      continue
    let subInst = fn.insts.data[int(sdi)]
    if subInst.op != ioSubD or subInst.result < 0 or
        int(subInst.result) >= nv0 or counts[int(subInst.result)] != 1 or
        counts[int(subVal)] != 1:
      continue
    if not int32Origin(fn, subInst.a, state, gstate, 0) or
        not int32Origin(fn, subInst.b, state, gstate, 0):
      continue
    # Non-inlined compares carry a caller-cb site profile: require
    # integral numeric evidence and no recorded int-spec poison, so
    # shape-only flips cannot deopt-thrash on overflow-prone sites.
    # Inlined compares have no caller profile; shape gates them.
    var inlinedInst = false
    for e in 0 ..< fn.inlineEnds.len:
      let en = fn.inlineEnds.data[e]
      if int32(idx) >= en.guardIdx and int32(idx) <= en.moveIdx:
        inlinedInst = true
        break
    if not inlinedInst:
      if fn.cb == nil or inst.site < 0 or
          int(inst.site) >= fn.cb.feedbackCount or
          intSpecPoisoned(fn.cb, inst.site):
        continue
      let p = feedbackAt(fn.cb, int(inst.site)).binaryArith
      if p.samples < 8:
        continue
      let numMask = uint32(tmInt32 or tmDouble)
      if (uint32(p.lhsTypes) and not numMask) != 0 or
          (uint32(p.rhsTypes) and not numMask) != 0:
        continue
      if (p.flags and uint16(arithFlagNonIntegral or
          arithFlagNonNumeric)) != 0:
        continue
    fn.insts.data[int(sdi)].op = ioSubI
    fn.insts.data[idx].op = (if inst.op == ioEqD: ioEqI else: ioNeI)
  dealloc(cast[pointer](state))
  dealloc(cast[pointer](gstate))
  dealloc(cast[pointer](counts))

# --------------------------------------------------------------------------
# Demand analysis and typed materialization
# --------------------------------------------------------------------------

type
  MatCtx = object
    fn: ptr IrFunction
    nv: int
    baseType: ptr UncheckedArray[uint8]
    guardD: ptr UncheckedArray[int32]
    boolVer: ptr UncheckedArray[int32]
    boxVer: ptr UncheckedArray[int32]
    intVer: ptr UncheckedArray[int32]
    uintVer: ptr UncheckedArray[int32]

proc resumePcFor(fn: ptr IrFunction, v: int32): int32 =
  ## Snapshot resume pc for a conversion of v: v's def pc, clamped
  ## back one pc when it lands on a different block's phi start.
  ## The row at a phi block start holds phi versions whose edge
  ## copies have not run on a guard-fail path jumping out of v's
  ## block, so the snapshot would read stale phi spills; the
  ## previous pc's row holds the pre-edge slot versions instead.
  result = fn.valDefPc.data[int(v)]
  if result <= 0:
    return
  let defBlk = fn.valDefBlock.data[int(v)]
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    if b.startPc == result and b.phiCount > 0 and int32(bi) != defBlk:
      dec result
      break

proc versionOf(mc: var MatCtx, v: int32, typ: OptType): int32 =
  if v < 0 or v >= mc.nv:
    return optNoValue
  let fn = cast[ptr IrFunction](mc.fn)
  let bt = mc.baseType[v]
  if typ == otBuilder:
    if bt == uint8(otBuilder):
      return v
    return optNoValue
  if bt == uint8(otBuilder):
    return optNoValue
  if typ == otDouble:
    if bt == uint8(otDouble):
      return v
    if bt == uint8(otBool):
      return optNoValue
    if mc.guardD[v] != optNoValue:
      return mc.guardD[v]
    if bt == uint8(otInt32) or bt == uint8(otUInt32):
      let resume = resumePcFor(fn, v)
      let res = newValue(fn[], otDouble, -1, resume)
      if res >= mc.nv:
        return optNoValue
      mc.baseType[int(res)] = uint8(otDouble)
      mc.guardD[int(res)] = optNoValue
      mc.boolVer[int(res)] = optNoValue
      mc.boxVer[int(res)] = optNoValue
      mc.intVer[int(res)] = optNoValue
      mc.uintVer[int(res)] = optNoValue
      let idx = addInst(fn[], -1, IrInst(op: (if bt == uint8(otUInt32):
        ioUIntToDouble else: ioIntToDouble), result: res,
        a: v, b: optNoValue, imm: 0, pc: resume, resumePc: resume,
        syncSlot: -1, site: -1, aux: optNoValue, aux2: 0,
        nextConv: optNoValue, flags: 0))
      mc.guardD[v] = res
      attachConv(fn[], v, idx)
      return res
    let resume = resumePcFor(fn, v)
    let res = newValue(fn[], otDouble, -1, resume)
    if res >= mc.nv:
      return optNoValue
    mc.baseType[int(res)] = uint8(otDouble)
    mc.guardD[int(res)] = optNoValue
    mc.boolVer[int(res)] = optNoValue
    mc.boxVer[int(res)] = optNoValue
    mc.intVer[int(res)] = optNoValue
    mc.uintVer[int(res)] = optNoValue
    let idx = addInst(fn[], -1, IrInst(op: ioGuardNumber, result: res,
      a: v, b: optNoValue, imm: 0, pc: resume, resumePc: resume,
      syncSlot: -1, site: -1, aux: optNoValue, aux2: 0,
      nextConv: optNoValue, flags: 0))
    mc.guardD[v] = res
    attachConv(fn[], v, idx)
    return res
  if typ == otBool:
    if bt == uint8(otBool):
      return v
    if mc.boolVer[v] != optNoValue:
      return mc.boolVer[v]
    let resume = resumePcFor(fn, v)
    let res = newValue(fn[], otBool, -1, resume)
    if res >= mc.nv:
      return optNoValue
    mc.baseType[int(res)] = uint8(otBool)
    mc.guardD[int(res)] = optNoValue
    mc.boolVer[int(res)] = optNoValue
    mc.boxVer[int(res)] = optNoValue
    mc.intVer[int(res)] = optNoValue
    mc.uintVer[int(res)] = optNoValue
    # Tagged sources take ioToBool (truthiness, never deopts):
    # ioGuardBool would deopt on every truthy non-bool (the common
    # JS branch shape) and backoff-disable the function.
    let op = if bt == uint8(otInt32) or bt == uint8(otUInt32): ioIntToBool
      else: ioToBool
    let idx = addInst(fn[], -1, IrInst(op: op, result: res, a: v,
      b: optNoValue, imm: 0, pc: resume, resumePc: resume, syncSlot: -1,
      site: -1, aux: optNoValue, aux2: 0, nextConv: optNoValue,
      flags: 0))
    mc.boolVer[v] = res
    attachConv(fn[], v, idx)
    return res
  if typ == otInt32:
    if bt == uint8(otInt32):
      return v
    if bt == uint8(otBool):
      return optNoValue
    if mc.intVer[v] != optNoValue:
      return mc.intVer[v]
    let resume = resumePcFor(fn, v)
    let res = newValue(fn[], otInt32, -1, resume)
    if res >= mc.nv:
      return optNoValue
    mc.baseType[int(res)] = uint8(otInt32)
    mc.guardD[int(res)] = optNoValue
    mc.boolVer[int(res)] = optNoValue
    mc.boxVer[int(res)] = optNoValue
    mc.intVer[int(res)] = optNoValue
    mc.uintVer[int(res)] = optNoValue
    let op = if bt == uint8(otDouble): ioGuardInt32D
      elif bt == uint8(otUInt32): ioUIntToInt32
      else: ioGuardInt32
    let idx = addInst(fn[], -1, IrInst(op: op, result: res, a: v,
      b: optNoValue, imm: 0, pc: resume, resumePc: resume, syncSlot: -1,
      site: -1, aux: optNoValue, aux2: 0, nextConv: optNoValue, flags: 0))
    mc.intVer[v] = res
    attachConv(fn[], v, idx)
    return res
  if typ == otUInt32:
    if bt == uint8(otUInt32):
      return v
    if bt == uint8(otBool):
      return optNoValue
    if mc.uintVer[v] != optNoValue:
      return mc.uintVer[v]
    let resume = resumePcFor(fn, v)
    let res = newValue(fn[], otUInt32, -1, resume)
    if res >= mc.nv:
      return optNoValue
    mc.baseType[int(res)] = uint8(otUInt32)
    mc.guardD[int(res)] = optNoValue
    mc.boolVer[int(res)] = optNoValue
    mc.boxVer[int(res)] = optNoValue
    mc.intVer[int(res)] = optNoValue
    mc.uintVer[int(res)] = optNoValue
    let op = if bt == uint8(otDouble): ioGuardUInt32D
      elif bt == uint8(otInt32): ioIntToUInt32
      else: ioGuardUInt32
    let idx = addInst(fn[], -1, IrInst(op: op, result: res, a: v,
      b: optNoValue, imm: 0, pc: resume, resumePc: resume, syncSlot: -1,
      site: -1, aux: optNoValue, aux2: 0, nextConv: optNoValue, flags: 0))
    mc.uintVer[v] = res
    attachConv(fn[], v, idx)
    return res
  # otTagged
  if bt == uint8(otTagged):
    return v
  if mc.boxVer[v] != optNoValue:
    return mc.boxVer[v]
  let resume = resumePcFor(fn, v)
  let res = newValue(fn[], otTagged, -1, resume)
  if res >= mc.nv:
    return optNoValue
  mc.baseType[int(res)] = uint8(otTagged)
  mc.guardD[int(res)] = optNoValue
  mc.boolVer[int(res)] = optNoValue
  mc.boxVer[int(res)] = optNoValue
  mc.intVer[int(res)] = optNoValue
  mc.uintVer[int(res)] = optNoValue
  let op = if bt == uint8(otDouble): ioBoxDouble
    elif bt == uint8(otInt32): ioBoxInt32
    elif bt == uint8(otUInt32): ioBoxUInt32
    else: ioBoxBool
  let idx = addInst(fn[], -1, IrInst(op: op, result: res, a: v,
    b: optNoValue, imm: 0, pc: resume, resumePc: resume, syncSlot: -1,
    site: -1, aux: optNoValue, aux2: 0, nextConv: optNoValue, flags: 0))
  mc.boxVer[v] = res
  attachConv(fn[], v, idx)
  res

proc domDominates(fn: ptr IrFunction, d, b: int32): bool

proc promNumericShaped(fn: var IrFunction, v: int32, g: int32,
    state: ptr UncheckedArray[int8], depth: int32): bool =
  ## Numeric-shape predicate for promotion store operands: the chain
  ## consists of numeric constants/arithmetic/conversions/phis and
  ## loads of the promoted global itself (other loads/calls/cells are
  ## unshaped). Memoized like intShaped (2 = yes, 3 = no, 1 = visiting).
  if v < 0 or int(v) >= int(fn.numValues) or depth > 64:
    return false
  if fn.valType.data[int(v)] == uint8(otInt32):
    return true
  case state[int(v)]
  of 2: return true
  of 3: return false
  of 1: return true
  else: discard
  let di = findDefInst(fn, v)
  if di < 0:
    state[int(v)] = 3
    return false
  let inst = fn.insts.data[int(di)]
  state[int(v)] = 1
  var ok = false
  case inst.op
  of ioConst:
    ok = isNumber(fromBits(inst.imm))
  of ioMove, ioGuardNumber, ioIntToDouble, ioBoxDouble, ioBoxInt32,
      ioGuardInt32, ioGuardInt32D:
    ok = promNumericShaped(fn, inst.a, g, state, depth + 1)
  of ioPhi:
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    if cnt > 0:
      ok = true
      for k in 0 ..< cnt:
        let iv = fn.phiIns.data[off + k].value
        if iv < 0 or not promNumericShaped(fn, iv, g, state, depth + 1):
          ok = false
          break
  of ioAddD, ioSubD, ioMulD, ioDivD, ioModD, ioAddI, ioSubI, ioMulI,
      ioDivI, ioModI, ioNegD:
    ok = promNumericShaped(fn, inst.a, g, state, depth + 1) and
      promNumericShaped(fn, inst.b, g, state, depth + 1)
  of ioLoadGlobal:
    ok = int32(inst.imm) == g
  of ioExtensionCall:
    # Update-op fallback leaves: edge guards convert them at phi
    # edges, so they do not block numeric typing of the phi.
    ok = true
  else:
    ok = false
  state[int(v)] = (if ok: 2'i8 else: 3'i8)
  ok

proc refreshDominators(fn: var IrFunction) =
  ## Recompute RPO/idom/loop-header flags after CFG-changing passes
  ## (promotion adds stub blocks; stale idom/rpoIdx would send
  ## domNcd/domDominates walks into the entry self-loop forever).
  let n = fn.blocks.len
  if n == 0:
    return
  var rpo = initRawVec[int32]()
  let rpoIdx = cast[ptr UncheckedArray[int32]](
    alloc0(n * sizeof(int32)))
  for i in 0 ..< n:
    rpoIdx[i] = -1
  computeRpo(fn, rpo, rpoIdx)
  if rpo.len != n:
    freeRawVec(rpo)
    dealloc(cast[pointer](rpoIdx))
    return
  let idom = cast[ptr UncheckedArray[int32]](
    alloc0(n * sizeof(int32)))
  for i in 0 ..< n:
    idom[i] = -1
  idom[fn.entryBlock] = fn.entryBlock
  var changed = true
  while changed:
    changed = false
    for ri in 0 ..< rpo.len:
      let b = int(rpo.data[ri])
      if int32(b) == fn.entryBlock:
        continue
      var newIdom: int32 = -1
      let preds = fn.blocks.data[b].preds
      for pi in 0 ..< preds.len:
        let p = preds.data[pi]
        if p < 0 or int(p) >= n or idom[int(p)] == -1:
          continue
        if newIdom == -1:
          newIdom = p
        else:
          newIdom = intersectDom(p, newIdom, idom, rpoIdx)
      if idom[b] != newIdom:
        idom[b] = newIdom
        changed = true
  for i in 0 ..< n:
    fn.blocks.data[i].idom = idom[i]
    fn.blocks.data[i].rpoIdx = rpoIdx[i]
  for i in 0 ..< n:
    let preds = fn.blocks.data[i].preds
    for pi in 0 ..< preds.len:
      let p = preds.data[pi]
      if p >= 0 and int(p) < n and
          fn.blocks.data[int(p)].startPc > fn.blocks.data[i].startPc:
        fn.blocks.data[i].isLoopHeader = true
  dealloc(cast[pointer](idom))
  dealloc(cast[pointer](rpoIdx))
  freeRawVec(rpo)

proc promHasDoubleArith(fn: var IrFunction, v: int32,
    state: ptr UncheckedArray[int8], depth: int32): bool =
  ## Whether v's chain (through moves/convs/phis/arith) contains a
  ## double arithmetic op. Promotion requires this so the header phi
  ## types otDouble from the first install: an otInt32 phi would
  ## overflow-deopt mid-loop and then ping-pong OSR declines (guard
  ## exits at site -1 never engage backoff).
  if v < 0 or int(v) >= int(fn.numValues) or depth > 64:
    return false
  case state[int(v)]
  of 2: return true
  of 3: return false
  of 1: return false
  else: discard
  let di = findDefInst(fn, v)
  if di < 0:
    state[int(v)] = 3
    return false
  let inst = fn.insts.data[int(di)]
  state[int(v)] = 1
  var ok = inst.op in {ioAddD, ioSubD, ioMulD, ioDivD, ioModD}
  if not ok:
    case inst.op
    of ioMove, ioGuardNumber, ioIntToDouble, ioBoxDouble, ioBoxInt32,
        ioGuardInt32, ioGuardInt32D, ioNegD:
      ok = promHasDoubleArith(fn, inst.a, state, depth + 1)
    of ioPhi:
      # Stop at phi boundaries: fallback-path incomings of update-op
      # phis can reach double ops that the main path never takes;
      # only the store operand's own chain decides the phi type.
      ok = false
    of ioAddI, ioSubI, ioMulI, ioDivI, ioModI:
      ok = promHasDoubleArith(fn, inst.a, state, depth + 1) or
        promHasDoubleArith(fn, inst.b, state, depth + 1)
    else:
      ok = false
  state[int(v)] = (if ok: 2'i8 else: 3'i8)
  ok

proc promoteLoopGlobals(fn: var IrFunction) =
  ## Loop-global promotion (features.vancode.globalPromote): when all
  ## accesses to a module global are confined to one natural loop with
  ## no user-code-observing ops, replace in-loop loads/stores with a
  ## header phi (initial value loaded on the entry edge) and write the
  ## phi back to the global on each exit edge (stub blocks) and at deopt
  ## snapshots (kind 9-12 entries, see emit snapshot build). Runs before
  ## materializeTypes so demand typing sees phi uses directly.
  when defined(features.vancode.globalPromoteDisable):
    discard
  else:
    let nb = fn.blocks.len
    let nv = int(fn.numValues)
    if nb < 3 or nv < 1:
      return
    let shapeState = cast[ptr UncheckedArray[int8]](
      alloc0(max(nv, 1) * sizeof(int8)))
    if shapeState == nil:
      return
    let inLoop = cast[ptr UncheckedArray[bool]](
      alloc0(max(nb, 1) * sizeof(bool)))
    let reachH = cast[ptr UncheckedArray[bool]](
      alloc0(max(nb, 1) * sizeof(bool)))
    let availIn = cast[ptr UncheckedArray[int32]](
      alloc0(max(nb, 1) * sizeof(int32)))
    let availOut = cast[ptr UncheckedArray[int32]](
      alloc0(max(nb, 1) * sizeof(int32)))
    let stubFor = cast[ptr UncheckedArray[int32]](
      alloc0(max(nb, 1) * sizeof(int32)))
    if inLoop == nil or reachH == nil or availIn == nil or
        availOut == nil or stubFor == nil:
      if inLoop != nil: dealloc(cast[pointer](inLoop))
      if reachH != nil: dealloc(cast[pointer](reachH))
      if availIn != nil: dealloc(cast[pointer](availIn))
      if availOut != nil: dealloc(cast[pointer](availOut))
      if stubFor != nil: dealloc(cast[pointer](stubFor))
      dealloc(cast[pointer](shapeState))
      return
    let promotedBefore = fn.promotedGlobals.len
    const phiTok = -2'i32
    const unknownTok = -3'i32
    for hi in 0 ..< nb:
      let hb = fn.blocks.data[hi]
      if not hb.isLoopHeader:
        continue
      # Natural loop blocks: dominated by header and can reach it.
      for i in 0 ..< nb:
        inLoop[i] = false
        reachH[i] = false
      reachH[hi] = true
      var work = initRawVec[int32]()
      work.add(int32(hi))
      while work.len > 0:
        let x = work.data[work.len - 1]
        work.len -= 1
        let pb = fn.blocks.data[int(x)].preds
        for pi in 0 ..< pb.len:
          let p = pb.data[pi]
          if p >= 0 and int(p) < nb and not reachH[int(p)]:
            reachH[int(p)] = true
            work.add(p)
      freeRawVec(work)
      var loopOk = true
      for i in 0 ..< nb:
        if reachH[i] and domDominates(addr fn, int32(hi), int32(i)):
          inLoop[i] = true
      inLoop[hi] = true
      # Exactly one outside predecessor (the entry edge).
      var entryPred = -1
      var outsideCount = 0
      let hpreds = fn.blocks.data[hi].preds
      for pi in 0 ..< hpreds.len:
        let p = hpreds.data[pi]
        if p < 0 or int(p) >= nb or not inLoop[int(p)]:
          inc outsideCount
          entryPred = p
      if outsideCount != 1 or entryPred < 0:
        continue
      # Exclusion scan + candidate global slots.
      var candSlots = initRawVec[int32]()
      for bi in 0 ..< nb:
        if not inLoop[bi] or not loopOk:
          continue
        let b = fn.blocks.data[bi]
        for ii in 0 ..< b.insts.len:
          let inst = fn.insts.data[int(b.insts.data[ii])]
          if inst.op in {ioCall, ioHostCall, ioInlineGuard,
              ioPropGet, ioPropSet,
              ioDefineAccessor, ioThrow, ioReturn, ioReturnEmpty,
              ioNewFunction, ioNewEnvScope, ioLoadCapture,
              ioStoreCapture}:
            loopOk = false
            break
          if inst.op in {ioLoadGlobal, ioStoreGlobal} and
              inst.imm <= 0xffffff'u64:
            let g = int32(inst.imm)
            var seen = false
            for ci in 0 ..< candSlots.len:
              if candSlots.data[ci] == g:
                seen = true
                break
            if not seen:
              candSlots.add(g)
        if not loopOk:
          break
      if not loopOk:
        freeRawVec(candSlots)
        continue
      for ci in 0 ..< candSlots.len:
        let g = candSlots.data[ci]
        # Availability fixpoint over loop blocks (phiTok = header phi).
        for i in 0 ..< nb:
          availIn[i] = unknownTok
          availOut[i] = unknownTok
        availIn[hi] = phiTok
        var stable = false
        var conflict = false
        for round in 0 ..< nb + 2:
          var anyChange = false
          for bi in 0 ..< nb:
            if not inLoop[bi]:
              continue
            if bi != hi:
              # Join predecessor availOuts (loop preds only).
              var joined = unknownTok
              var joinedSet = false
              let pb = fn.blocks.data[bi].preds
              for pi in 0 ..< pb.len:
                let p = pb.data[pi]
                if p < 0 or int(p) >= nb or not inLoop[int(p)]:
                  continue
                let av = availOut[int(p)]
                if av == unknownTok:
                  continue
                if not joinedSet:
                  joined = av
                  joinedSet = true
                elif av != joined:
                  conflict = true
                  break
              if conflict:
                break
              if joinedSet and joined != availIn[bi]:
                availIn[bi] = joined
                anyChange = true
            if availIn[bi] == unknownTok:
              continue
            var cur = availIn[bi]
            let b = fn.blocks.data[bi]
            for ii in 0 ..< b.insts.len:
              let inst = fn.insts.data[int(b.insts.data[ii])]
              if inst.op == ioStoreGlobal and
                  int32(inst.imm) == g:
                cur = inst.a
            if cur != availOut[bi]:
              availOut[bi] = cur
              anyChange = true
          if conflict or not anyChange:
            stable = not conflict
            break
        if not stable:
          continue
        var complete = true
        for bi in 0 ..< nb:
          if inLoop[bi] and availIn[bi] == unknownTok:
            complete = false
            break
        if not complete:
          continue
        # Store operands must be numeric-shaped (phi becomes a typed
        # numeric phi; cell-valued globals stay on the global path).
        # Read-only globals gain nothing from promotion (phi copies
        # replace direct loads), so require at least one store.
        var shapeOk = false
        for bi in 0 ..< nb:
          if not inLoop[bi]:
            continue
          let b = fn.blocks.data[bi]
          for ii in 0 ..< b.insts.len:
            let inst = fn.insts.data[int(b.insts.data[ii])]
            if inst.op == ioStoreGlobal and int32(inst.imm) == g:
              shapeOk = true
              break
          if shapeOk:
            break
        if not shapeOk:
          continue
        shapeOk = true
        for bi in 0 ..< nb:
          if not inLoop[bi] or not shapeOk:
            continue
          let b = fn.blocks.data[bi]
          for ii in 0 ..< b.insts.len:
            let inst = fn.insts.data[int(b.insts.data[ii])]
            if inst.op == ioStoreGlobal and int32(inst.imm) == g:
              for si in 0 ..< nv:
                shapeState[si] = 0
              if inst.a < 0 or
                  not promNumericShaped(fn, inst.a, g, shapeState, 0):
                shapeOk = false
                break
              for si in 0 ..< nv:
                shapeState[si] = 0
              if not promHasDoubleArith(fn, inst.a, shapeState, 0):
                shapeOk = false
                break
        if not shapeOk:
          continue
        # ---- Transform ----
        let entryBlk = fn.blocks.data[int(entryPred)]
        let initPc = entryBlk.endPc
        let initVal = newValue(fn, otTagged, int32(entryPred), initPc)
        let phiRes = newValue(fn, otTagged, int32(hi),
          fn.blocks.data[hi].startPc)
        template mapTok(tok: int32): int32 =
          if tok == phiTok: phiRes else: tok
        # Rewrite loads/stores in loop blocks.
        for bi in 0 ..< nb:
          if not inLoop[bi]:
            continue
          var cur = mapTok(availIn[bi])
          let bLen = fn.blocks.data[bi].insts.len
          for ii in 0 ..< bLen:
            let idx = fn.blocks.data[bi].insts.data[ii]
            var inst = fn.insts.data[int(idx)]
            if inst.op == ioLoadGlobal and int32(inst.imm) == g:
              inst.op = ioMove
              inst.a = cur
              inst.b = optNoValue
              inst.imm = 0
              fn.insts.data[int(idx)] = inst
            elif inst.op == ioStoreGlobal and int32(inst.imm) == g:
              cur = inst.a
              inst.op = ioNop
              inst.a = optNoValue
              inst.b = optNoValue
              inst.imm = 0
              inst.syncSlot = -1
              fn.insts.data[int(idx)] = inst
        # Header phi (append phiIns entries at the end of the vec).
        let phiOff = int32(fn.phiIns.len)
        var phiCnt: int32 = 0
        let hpreds2 = fn.blocks.data[hi].preds
        for pi in 0 ..< hpreds2.len:
          let p = hpreds2.data[pi]
          var incVal: int32 = -1
          if p == entryPred:
            incVal = initVal
          elif p >= 0 and int(p) < nb and inLoop[int(p)]:
            incVal = mapTok(availOut[int(p)])
          if incVal < 0:
            incVal = phiRes
          fn.phiIns.add(PhiIncoming(pred: p, value: incVal))
          inc phiCnt
        let phiInst = IrInst(op: ioPhi, result: phiRes,
          a: optNoValue, b: optNoValue,
          imm: 0x80000000'u64 or uint64(g),
          pc: fn.blocks.data[hi].startPc,
          resumePc: fn.blocks.data[hi].startPc, syncSlot: -1, site: -1,
          aux: phiOff, aux2: phiCnt, nextConv: optNoValue, flags: 0)
        let phiIdx = int32(fn.insts.len)
        fn.insts.add(phiInst)
        # Insert phi at header start (phi prefix).
        block:
          var hb2 = fn.blocks.data[hi]
          hb2.insts.add(phiIdx)
          for k in countdown(hb2.insts.len - 2, 0):
            hb2.insts.data[k + 1] = hb2.insts.data[k]
          hb2.insts.data[0] = phiIdx
          hb2.phiCount += 1
          fn.blocks.data[hi] = hb2
        # Init load at entry predecessor end (before terminator).
        let initInst = IrInst(op: ioLoadGlobal, result: initVal,
          a: optNoValue, b: optNoValue, imm: uint64(g), pc: initPc,
          resumePc: initPc + 1, syncSlot: -1, site: -1, aux: optNoValue,
          aux2: 0, nextConv: optNoValue, flags: 0)
        let initIdx = int32(fn.insts.len)
        fn.insts.add(initInst)
        block:
          var eb = fn.blocks.data[int(entryPred)]
          let at = eb.insts.len - 1
          eb.insts.add(initIdx)
          for k in countdown(eb.insts.len - 2, at):
            eb.insts.data[k + 1] = eb.insts.data[k]
          eb.insts.data[at] = initIdx
          fn.blocks.data[int(entryPred)] = eb
        # Exit stubs: one per loop->outside edge.
        for i in 0 ..< nb:
          stubFor[i] = -1
        for bi in 0 ..< nb:
          if not inLoop[bi]:
            continue
          let bb = fn.blocks.data[bi]
          for si in 0 ..< int(bb.succCount):
            let x = bb.succ[si]
            if x < 0 or (int(x) < nb and inLoop[int(x)]):
              continue
            if stubFor[bi] >= 0 and
                fn.blocks.data[int(stubFor[bi])].succ[0] == x:
              continue
            let stubId = int32(fn.blocks.len)
            let wv = mapTok(availOut[bi])
            var stub = IrBlock(id: stubId,
              startPc: fn.blocks.data[int(x)].startPc,
              endPc: fn.blocks.data[int(x)].startPc,
              succ: [x, -1'i32], succCount: 1, phiCount: 0,
              idom: -1, rpoIdx: -1, isLoopHeader: false)
            stub.insts.add(int32(fn.insts.len))
            fn.insts.add(IrInst(op: ioStoreGlobal, result: optNoValue,
              a: wv, b: optNoValue, imm: uint64(g),
              pc: fn.blocks.data[int(x)].startPc,
              resumePc: fn.blocks.data[int(x)].startPc, syncSlot: -1,
              site: -1, aux: optNoValue, aux2: 0,
              nextConv: optNoValue, flags: 0))
            stub.insts.add(int32(fn.insts.len))
            fn.insts.add(IrInst(op: ioJump, result: optNoValue,
              a: optNoValue, b: optNoValue, imm: 0,
              pc: fn.blocks.data[int(x)].startPc,
              resumePc: fn.blocks.data[int(x)].startPc + 1, syncSlot: -1,
              site: -1, aux: x, aux2: 0, nextConv: optNoValue, flags: 0))
            stub.preds.add(int32(bi))
            fn.blocks.add(stub)
            stubFor[bi] = stubId
            # Preds of X: swap bi -> stub.
            var xb = fn.blocks.data[int(x)]
            for pi in 0 ..< xb.preds.len:
              if xb.preds.data[pi] == int32(bi):
                xb.preds.data[pi] = stubId
            fn.blocks.data[int(x)] = xb
            # Pred terminator/succ retarget.
            var pb2 = fn.blocks.data[bi]
            for sj in 0 ..< int(pb2.succCount):
              if pb2.succ[sj] == x:
                pb2.succ[sj] = stubId
            fn.blocks.data[bi] = pb2
            if pb2.insts.len > 0:
              let tIdx = pb2.insts.data[pb2.insts.len - 1]
              var tInst = fn.insts.data[int(tIdx)]
              if tInst.op in {ioJump, ioBranchFalse, ioBranchTrue} and
                  tInst.aux == x:
                tInst.aux = stubId
                fn.insts.data[int(tIdx)] = tInst
        fn.promotedGlobals.add((slot: g, phi: phiRes, header: int32(hi)))
        when defined(features.vancode.jitLog):
          stderr.writeLine("opt promote cb=" & $fn.cb.id & " global=" &
            $g & " phi=" & $phiRes & " header=" & $hi)
      freeRawVec(candSlots)
    if fn.promotedGlobals.len > promotedBefore:
      refreshDominators(fn)
    dealloc(cast[pointer](shapeState))
    dealloc(cast[pointer](inLoop))
    dealloc(cast[pointer](reachH))
    dealloc(cast[pointer](availIn))
    dealloc(cast[pointer](availOut))
    dealloc(cast[pointer](stubFor))

proc hoistLoopGuardLoads(fn: var IrFunction) =
  ## Hoist the module-global load feeding a loop's only inline
  ## guard to the loop's single entry predecessor: the in-loop
  ## load becomes a move from the preheader load. Eligibility:
  ## the load's sole use is that guard, no store to the same slot
  ## anywhere in the loop blocks, and no other user-code-observing
  ## op in the loop (the guard's own dynamic fallback is the only
  ## execution that could rebind the slot, on a mismatch; the
  ## fallback reloads the current cell before calling, see the
  ## inline pop section in emit). Runs after the
  ## first pruneDeadCode (dead extension markers already gone,
  ## dominators still valid); OSR stubs materialize the
  ## preheader load (ioLoadGlobal is materializable in
  ## emitOsrMaterialize).
  let nb = fn.blocks.len
  let nv = int(fn.numValues)
  if nb < 3 or nv < 1:
    return
  let inLoop = cast[ptr UncheckedArray[bool]](
    alloc0(max(nb, 1) * sizeof(bool)))
  let reachH = cast[ptr UncheckedArray[bool]](
    alloc0(max(nb, 1) * sizeof(bool)))
  if inLoop == nil or reachH == nil:
    if inLoop != nil: dealloc(cast[pointer](inLoop))
    if reachH != nil: dealloc(cast[pointer](reachH))
    return
  for hi in 0 ..< nb:
    let hb = fn.blocks.data[hi]
    if not hb.isLoopHeader:
      continue
    for i in 0 ..< nb:
      inLoop[int(i)] = false
      reachH[int(i)] = false
    reachH[hi] = true
    var work = initRawVec[int32]()
    work.add(int32(hi))
    while work.len > 0:
      let x = work.data[work.len - 1]
      work.len -= 1
      let pb = fn.blocks.data[int(x)].preds
      for pi in 0 ..< pb.len:
        let p = pb.data[pi]
        if p >= 0 and int(p) < nb and not reachH[int(p)]:
          reachH[int(p)] = true
          work.add(p)
    freeRawVec(work)
    for i in 0 ..< nb:
      if reachH[int(i)] and domDominates(addr fn, int32(hi), int32(i)):
        inLoop[int(i)] = true
    inLoop[hi] = true
    var entryPred = -1
    var outsideCount = 0
    let hpreds = fn.blocks.data[hi].preds
    for pi in 0 ..< hpreds.len:
      let p = hpreds.data[pi]
      if p < 0 or int(p) >= nb or not inLoop[int(p)]:
        inc outsideCount
        entryPred = p
    if outsideCount != 1 or entryPred < 0:
      continue
    var guardIdx = -1
    var guardCount = 0
    var badLoop = false
    for bi in 0 ..< nb:
      if not inLoop[int(bi)]:
        continue
      let b = fn.blocks.data[bi]
      for ii in 0 ..< b.insts.len:
        let idx = b.insts.data[ii]
        let inst = fn.insts.data[int(idx)]
        case inst.op
        of ioCall, ioHostCall, ioBarrierDeopt,
            ioPropGet, ioPropSet, ioDefineAccessor, ioThrow,
            ioReturn, ioReturnEmpty, ioNewFunction, ioNewEnvScope,
            ioLoadCapture, ioStoreCapture:
          when defined(features.vancode.jitLogVerbose):
            stderr.writeLine("hoistguard badop blk=" & $bi & " op=" & $inst.op &
              " imm=" & $inst.imm & " pc=" & $inst.pc &
              " predCount=" & $fn.blocks.data[bi].preds.len)
          badLoop = true
        of ioExtensionCall:
          # A result-unused extension call is a removable marker
          # (pruneDeadCode drops it later); only a used result can
          # carry hook side effects that matter here.
          if inst.result >= 0:
            var extUses = 0
            for bj in 0 ..< nb:
              let bb2 = fn.blocks.data[bj]
              for jj in 0 ..< bb2.insts.len:
                let ins2 = fn.insts.data[int(bb2.insts.data[jj])]
                template cntExt(v: int32) =
                  if v == inst.result:
                    inc extUses
                case ins2.op
                of ioPhi:
                  let off2 = int(ins2.aux)
                  let cnt2 = int(ins2.aux2)
                  for k in 0 ..< cnt2:
                    cntExt(fn.phiIns.data[off2 + k].value)
                of ioCall, ioHostCall, ioNewArray, ioBarrierDeopt,
                    ioExtensionCall, ioInlineGuard:
                  cntExt(ins2.a)
                  cntExt(ins2.b)
                  if ins2.op == ioInlineGuard and ins2.thisVal > 0:
                    cntExt(ins2.thisVal - 1)
                  let off2 = int(ins2.aux)
                  let cnt2 = int(ins2.aux2)
                  for k in 0 ..< cnt2:
                    if off2 + k >= 0 and off2 + k < fn.callArgs.len:
                      cntExt(fn.callArgs.data[off2 + k])
                of ioArraySet:
                  cntExt(ins2.a)
                  cntExt(ins2.b)
                  cntExt(ins2.aux)
                of ioDefineAccessor:
                  cntExt(ins2.a)
                  cntExt(ins2.b)
                  cntExt(ins2.aux)
                  cntExt(ins2.aux2)
                else:
                  cntExt(ins2.a)
                  cntExt(ins2.b)
            if extUses > 0:
              when defined(features.vancode.jitLogVerbose):
                stderr.writeLine("hoistguard badop blk=" & $bi &
                  " op=" & $inst.op & " imm=" & $inst.imm &
                  " pc=" & $inst.pc &
                  " predCount=" & $fn.blocks.data[bi].preds.len)
              badLoop = true
        of ioInlineGuard:
          inc guardCount
          guardIdx = idx
        else:
          discard
      if badLoop:
        break
    when defined(features.vancode.jitLogVerbose):
      stderr.writeLine("hoistguard hi=" & $hi & " bad=" & $badLoop &
        " guards=" & $guardCount)
    if badLoop or guardCount != 1 or guardIdx < 0:
      continue
    let guard = fn.insts.data[int(guardIdx)]
    let loadVal = guard.a
    if loadVal < 0 or int(loadVal) >= nv:
      continue
    let md = findDefInst(fn, loadVal)
    if md < 0:
      continue
    let loadInst = fn.insts.data[int(md)]
    if loadInst.op != ioLoadGlobal or loadInst.imm > 0xffffff'u64:
      continue
    let loadBlk = fn.valDefBlock.data[int(loadVal)]
    if loadBlk < 0 or int(loadBlk) >= nb or not inLoop[int(loadBlk)]:
      continue
    let slot = loadInst.imm
    # Sole use must be the guard itself.
    var useCount = 0
    var badUse = false
    for bi in 0 ..< nb:
      if badUse:
        break
      let b = fn.blocks.data[bi]
      for ii in 0 ..< b.insts.len:
        let idx = b.insts.data[ii]
        let inst = fn.insts.data[int(idx)]
        template checkUse(v: int32, isGuardA: bool) =
          if v == loadVal:
            inc useCount
            if not isGuardA:
              badUse = true
        case inst.op
        of ioPhi:
          let off = int(inst.aux)
          let cnt = int(inst.aux2)
          for k in 0 ..< cnt:
            checkUse(fn.phiIns.data[off + k].value, false)
        of ioCall, ioHostCall, ioNewArray, ioBarrierDeopt,
            ioExtensionCall:
          checkUse(inst.a, false)
          checkUse(inst.b, false)
          let off = int(inst.aux)
          let cnt = int(inst.aux2)
          for k in 0 ..< cnt:
            if off + k >= 0 and off + k < fn.callArgs.len:
              checkUse(fn.callArgs.data[off + k], false)
        of ioInlineGuard:
          checkUse(inst.a, idx == guardIdx)
          checkUse(inst.b, false)
          if inst.thisVal > 0:
            checkUse(inst.thisVal - 1, false)
          let off = int(inst.aux)
          let cnt = int(inst.aux2)
          for k in 0 ..< cnt:
            if off + k >= 0 and off + k < fn.callArgs.len:
              checkUse(fn.callArgs.data[off + k], false)
        of ioArraySet:
          checkUse(inst.a, false)
          checkUse(inst.b, false)
          checkUse(inst.aux, false)
        of ioDefineAccessor:
          checkUse(inst.a, false)
          checkUse(inst.b, false)
          checkUse(inst.aux, false)
          checkUse(inst.aux2, false)
        else:
          checkUse(inst.a, false)
          checkUse(inst.b, false)
        if badUse:
          break
    when defined(features.vancode.jitLogVerbose):
      stderr.writeLine("hoistguard hi=" & $hi & " badUse=" & $badUse &
        " uses=" & $useCount & " slot=" & $slot)
    if badUse or useCount != 1:
      continue
    # No store to the slot inside the loop.
    var slotStored = false
    for bi in 0 ..< nb:
      if not inLoop[int(bi)]:
        continue
      let b = fn.blocks.data[bi]
      for ii in 0 ..< b.insts.len:
        let inst = fn.insts.data[int(b.insts.data[ii])]
        if inst.op == ioStoreGlobal and inst.imm == slot:
          slotStored = true
          break
      if slotStored:
        break
    when defined(features.vancode.jitLogVerbose):
      stderr.writeLine("hoistguard hi=" & $hi & " stored=" & $slotStored)
    if slotStored:
      continue
    # Preheader load + in-loop move.
    let entryBlk = fn.blocks.data[int(entryPred)]
    let initPc = entryBlk.endPc
    let initVal = newValue(fn, otTagged, int32(entryPred), initPc)
    let initInst = IrInst(op: ioLoadGlobal, result: initVal,
      a: optNoValue, b: optNoValue, imm: slot, pc: initPc,
      resumePc: initPc + 1, syncSlot: -1, site: -1, aux: optNoValue,
      aux2: 0, nextConv: optNoValue, flags: 0)
    let initIdx = int32(fn.insts.len)
    fn.insts.add(initInst)
    block:
      var eb = fn.blocks.data[int(entryPred)]
      if eb.insts.len > 0:
        let at = eb.insts.len - 1
        eb.insts.add(initIdx)
        for k in countdown(eb.insts.len - 2, at):
          eb.insts.data[k + 1] = eb.insts.data[k]
        eb.insts.data[at] = initIdx
        fn.blocks.data[int(entryPred)] = eb
    var mv = fn.insts.data[int(md)]
    mv.op = ioMove
    mv.a = initVal
    mv.b = optNoValue
    mv.imm = 0
    fn.insts.data[int(md)] = mv
    when defined(features.vancode.jitLogVerbose):
      stderr.writeLine("hoistguard fired hi=" & $hi & " slot=" & $slot &
        " entry=" & $entryPred)
  dealloc(cast[pointer](inLoop))
  dealloc(cast[pointer](reachH))

proc materializeTypes(fn: var IrFunction): bool =
  let nv = int(fn.numValues)
  let fs = int(fn.frameSize)
  let cap = nv * 5 + 64
  let needD = cast[ptr UncheckedArray[bool]](alloc0(cap * sizeof(bool)))
  let needB = cast[ptr UncheckedArray[bool]](alloc0(cap * sizeof(bool)))
  let needI = cast[ptr UncheckedArray[bool]](alloc0(cap * sizeof(bool)))
  let needU = cast[ptr UncheckedArray[bool]](alloc0(cap * sizeof(bool)))
  let baseType = cast[ptr UncheckedArray[uint8]](alloc0(cap * sizeof(uint8)))
  let resolved = cast[ptr UncheckedArray[bool]](alloc0(cap * sizeof(bool)))
  let defInst = cast[ptr UncheckedArray[int32]](
    alloc0(cap * sizeof(int32)))
  let guardD = cast[ptr UncheckedArray[int32]](
    alloc0(cap * sizeof(int32)))
  let boolVer = cast[ptr UncheckedArray[int32]](
    alloc0(cap * sizeof(int32)))
  let boxVer = cast[ptr UncheckedArray[int32]](
    alloc0(cap * sizeof(int32)))
  let intVer = cast[ptr UncheckedArray[int32]](
    alloc0(cap * sizeof(int32)))
  let uintVer = cast[ptr UncheckedArray[int32]](
    alloc0(cap * sizeof(int32)))

  template cleanup(): untyped =
    dealloc(cast[pointer](needD))
    dealloc(cast[pointer](needB))
    dealloc(cast[pointer](needI))
    dealloc(cast[pointer](needU))
    dealloc(cast[pointer](baseType))
    dealloc(cast[pointer](resolved))
    dealloc(cast[pointer](defInst))
    dealloc(cast[pointer](guardD))
    dealloc(cast[pointer](boolVer))
    dealloc(cast[pointer](boxVer))
    dealloc(cast[pointer](intVer))
    dealloc(cast[pointer](uintVer))

  for i in 0 ..< cap:
    defInst[i] = -1
    guardD[i] = optNoValue
    boolVer[i] = optNoValue
    boxVer[i] = optNoValue
    intVer[i] = optNoValue
    uintVer[i] = optNoValue
    baseType[i] = uint8(otTagged)
    resolved[i] = true
  for i in 0 ..< nv:
    baseType[i] = uint8(fn.valType.data[i])
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      let r = fn.insts.data[idx].result
      if r >= 0 and r < nv:
        defInst[r] = idx
        if fn.insts.data[idx].op == ioMove:
          resolved[r] = false

  # Direct demands from uses.
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let inst = fn.insts.data[b.insts.data[ii]]
      case inst.op
      of ioAddD, ioSubD, ioMulD, ioDivD, ioModD, ioBitAnd, ioBitOr,
          ioBitXor, ioShl, ioShr, ioUShr, ioEqD, ioNeD, ioLtD, ioLeD,
          ioGtD, ioGeD:
        if inst.a >= 0: needD[inst.a] = true
        if inst.b >= 0: needD[inst.b] = true
      of ioIntrinsicFloor, ioIntrinsicCeil, ioIntrinsicAbs,
          ioIntrinsicSqrt, ioIntrinsicRound, ioIntrinsicTrunc, ioBitNot:
        if inst.a >= 0: needD[inst.a] = true
      of ioAddI, ioSubI, ioMulI, ioDivI, ioModI, ioBitAndI, ioBitOrI,
          ioBitXorI, ioShlI, ioShrI, ioEqI, ioNeI, ioLtI, ioLeI, ioGtI,
          ioGeI:
        if inst.a >= 0: needI[inst.a] = true
        if inst.b >= 0: needI[inst.b] = true
      of ioUShrI:
        if inst.a >= 0: needU[inst.a] = true
        if inst.b >= 0: needU[inst.b] = true
      of ioBitNotI:
        if inst.a >= 0: needI[inst.a] = true
      of ioBranchFalse, ioBranchTrue:
        if inst.a >= 0: needB[inst.a] = true
      else:
        discard

  # Fixed point: propagate demands through moves and phis.
  var changed = true
  while changed:
    changed = false
    for bi in 0 ..< fn.blocks.len:
      let b = fn.blocks.data[bi]
      for ii in 0 ..< b.insts.len:
        let idx = b.insts.data[ii]
        let inst = fn.insts.data[idx]
        if inst.op == ioMove:
          let r = inst.result
          let a = inst.a
          if (inst.flags and irFlagForceTagged) != 0:
            continue
          if r >= 0 and a >= 0:
            if needD[r] and not needD[a]:
              needD[a] = true
              changed = true
            if needB[r] and not needB[a]:
              needB[a] = true
              changed = true
            if needI[r] and not needI[a]:
              needI[a] = true
              changed = true
            if needU[r] and not needU[a]:
              needU[a] = true
              changed = true
        elif inst.op == ioPhi:
          let r = inst.result
          var t = if needI[r]: otInt32
                  elif needU[r] and not needD[r]: otUInt32
                  elif needD[r]: otDouble
                  elif needB[r]: otBool
                  else: otTagged
          if t == otUInt32:
            # Const incomings must be uint32-representable exactly.
            let off4 = int(inst.aux)
            let cnt4 = int(inst.aux2)
            for k in 0 ..< cnt4:
              var v = fn.phiIns.data[off4 + k].value
              var steps = 0
              while v >= 0 and v < nv and steps < 8:
                let di2 = defInst[v]
                if di2 < 0:
                  break
                let dinst = fn.insts.data[di2]
                if dinst.op == ioConst:
                  let vv = fromBits(dinst.imm)
                  let okConst = isInt32(vv) or
                    (isDouble(vv) and asDouble(vv) >= 0.0 and
                      asDouble(vv) < 4294967296.0 and
                      float64(int64(asDouble(vv))) == asDouble(vv))
                  if not okConst:
                    t = otDouble
                  break
                elif dinst.op == ioMove:
                  v = dinst.a
                  inc steps
                else:
                  break
              if t == otDouble:
                break
          if t == otInt32 and needD[r]:
            # Int preference propagates needI (not needD) to incomings.
            # A non-integral/non-number const incoming (possibly through
            # moves) would then decline in const finalize; keep double
            # in that case (edge guards serve the int uses instead).
            let off2 = int(inst.aux)
            let cnt2 = int(inst.aux2)
            for k in 0 ..< cnt2:
              var v = fn.phiIns.data[off2 + k].value
              var steps = 0
              while v >= 0 and v < nv and steps < 8:
                let di2 = defInst[v]
                if di2 < 0:
                  break
                let dinst = fn.insts.data[di2]
                if dinst.op == ioConst:
                  let vv = fromBits(dinst.imm)
                  let okConst = isInt32(vv) or
                    (isDouble(vv) and asDouble(vv) >= -2147483648.0 and
                     asDouble(vv) <= 2147483647.0 and
                     asDouble(vv) == float64(int32(asDouble(vv))))
                  if not okConst:
                    t = otDouble
                  break
                elif dinst.op == ioMove:
                  v = dinst.a
                  inc steps
                else:
                  break
              if t == otDouble:
                break
          if baseType[r] != uint8(t):
            baseType[r] = uint8(t)
            changed = true
          let off = int(inst.aux)
          let cnt = int(inst.aux2)
          for k in 0 ..< cnt:
            let v = fn.phiIns.data[off + k].value
            if v < 0:
              continue
            if t == otDouble and not needD[v]:
              needD[v] = true
              changed = true
            elif t == otInt32 and not needI[v]:
              needI[v] = true
              changed = true
            elif t == otUInt32 and not needU[v]:
              needU[v] = true
              changed = true
            elif t == otBool and not needB[v]:
              needB[v] = true
              changed = true

  # Finalize non-move base types.
  for v in 0 ..< nv:
    let di = defInst[v]
    if di < 0:
      continue
    let op = fn.insts.data[di].op
    if op == ioMove:
      continue
    case op
    of ioConst:
      let raw = fn.insts.data[di].imm
      let vv = fromBits(raw)
      let intOk = isInt32(vv) or (isDouble(vv) and
        asDouble(vv) >= -2147483648.0 and asDouble(vv) <= 2147483647.0 and
        asDouble(vv) == float64(int32(asDouble(vv))))
      let uintOk = isInt32(vv) or (isDouble(vv) and
        asDouble(vv) >= 0.0 and asDouble(vv) < 4294967296.0 and
        float64(int64(asDouble(vv))) == asDouble(vv))
      if needU[v] and not needD[v] and not needI[v] and uintOk:
        baseType[v] = uint8(otUInt32)
        fn.insts.data[di].imm = cast[uint64](uint32(
          if isInt32(vv): int64(asInt32(vv)) else: int64(asDouble(vv))))
      elif needI[v] and intOk:
        # Int32 first when representable: double consumers take a
        # cheap int-to-double conversion instead of every int use
        # paying a runtime guard on a compile-time-known value.
        baseType[v] = uint8(otInt32)
        fn.insts.data[di].imm = cast[uint64](
          if isInt32(vv): int64(asInt32(vv))
          else: int64(int32(asDouble(vv))))
      elif needD[v]:
        if not isNumber(vv):
          when defined(features.vancode.jitLog):
            stderr.writeLine("opt mat fail const needD v=" & $v)
          cleanup()
          return false
        baseType[v] = uint8(otDouble)
        fn.insts.data[di].imm = cast[uint64](asNumber(vv))
      elif needI[v]:
        when defined(features.vancode.jitLog):
          stderr.writeLine("opt mat fail const needI v=" & $v)
        cleanup()
        return false
      elif needB[v]:
        if isBool(vv):
          baseType[v] = uint8(otBool)
          fn.insts.data[di].imm = if asBool(vv): 1'u64 else: 0'u64
        elif isNumber(vv):
          baseType[v] = uint8(otDouble)
          fn.insts.data[di].imm = cast[uint64](asNumber(vv))
        else:
          when defined(features.vancode.jitLog):
            stderr.writeLine("opt mat fail const needB v=" & $v)
          cleanup()
          return false
      else:
        baseType[v] = uint8(otTagged)
    of ioEntrySlot, ioLoadGlobal, ioLoadModuleGlobal, ioGetLength,
        ioStringConcat, ioStringIndex, ioArrayGet,
        ioPropGet, ioNotGen, ioTypeofGen, ioEntryValue, ioNewArray, ioNewObject,
        ioNewFunction,
        ioNewEnvScope, ioLoadCapture, ioBarrierDeopt, ioExtensionCall,
        ioBuilderLength, ioBuilderFreeze, ioHostCall, ioCall:
      baseType[v] = uint8(otTagged)
    of ioStringCharCodeAt:
      # charCodeAt yields an integer code (or NaN out of range). When
      # the result is consumed as int32, emit a raw int32 fast path and
      # deopt to Baseline for NaN / slow string shapes.
      if needI[v]:
        baseType[v] = uint8(otInt32)
      else:
        baseType[v] = uint8(otTagged)
    of ioBuilderNew:
      baseType[v] = uint8(otBuilder)
    of ioAddD, ioSubD, ioMulD, ioDivD, ioModD, ioNegD, ioBitAnd, ioBitOr,
        ioBitXor, ioShl, ioShr, ioUShr, ioBitNot, ioIntrinsicFloor,
        ioIntrinsicCeil, ioIntrinsicAbs, ioIntrinsicSqrt,
        ioIntrinsicRound, ioIntrinsicTrunc:
      baseType[v] = uint8(otDouble)
    of ioEqD, ioNeD, ioLtD, ioLeD, ioGtD, ioGeD, ioCompareGen, ioIsNumber:
      baseType[v] = uint8(otBool)
    of ioAddI, ioSubI, ioMulI, ioDivI, ioModI, ioBitAndI, ioBitOrI,
        ioBitXorI, ioShlI, ioShrI, ioBitNotI:
      baseType[v] = uint8(otInt32)
    of ioUShrI:
      baseType[v] = uint8(otUInt32)
    of ioEqI, ioNeI, ioLtI, ioLeI, ioGtI, ioGeI:
      baseType[v] = uint8(otBool)
    of ioPhi:
      discard
    else:
      discard
    if baseType[v] == uint8(otBool) and needI[v]:
      when defined(features.vancode.jitLog):
        stderr.writeLine("opt mat fail bool needI v=" & $v)
      cleanup()
      return false
    if baseType[v] == uint8(otBool) and needD[v]:
      when defined(features.vancode.jitLog):
        stderr.writeLine("opt mat fail bool needD v=" & $v)
      cleanup()
      return false

  # Resolve move result types from their sources.
  var pending = true
  while pending:
    pending = false
    for bi in 0 ..< fn.blocks.len:
      let b = fn.blocks.data[bi]
      for ii in 0 ..< b.insts.len:
        let idx = b.insts.data[ii]
        let inst = fn.insts.data[idx]
        if inst.op != ioMove:
          continue
        let r = inst.result
        if resolved[r]:
          continue
        let a = inst.a
        if a < 0 or not resolved[a]:
          continue
        let st = baseType[a]
        var rt = st
        if (inst.flags and irFlagForceTagged) != 0:
          rt = uint8(otTagged)
        elif needD[r]:
          rt = uint8(otDouble)
        elif needI[r]:
          rt = uint8(otInt32)
        elif needB[r]:
          rt = uint8(otBool)
        if rt == uint8(otInt32) and st == uint8(otBool):
          when defined(features.vancode.jitLog):
            stderr.writeLine("opt mat fail move bool->int v=" & $r)
          cleanup()
          return false
        if rt == uint8(otDouble) and st == uint8(otBool):
          when defined(features.vancode.jitLog):
            stderr.writeLine("opt mat fail move bool->double v=" & $r)
          cleanup()
          return false
        baseType[r] = rt
        resolved[r] = true
        pending = true
  for v in 0 ..< nv:
    if not resolved[v]:
      when defined(features.vancode.jitLog):
        stderr.writeLine("opt mat fail unresolved move v=" & $v)
      cleanup()
      return false

  var mc = MatCtx(fn: addr fn, nv: cap, baseType: baseType, guardD: guardD,
    boolVer: boolVer, boxVer: boxVer, intVer: intVer, uintVer: uintVer)

  # Rewrite uses to their typed versions.
  var ok = true
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      var inst = fn.insts.data[idx]
      case inst.op
      of ioAddD, ioSubD, ioMulD, ioDivD, ioModD, ioBitAnd, ioBitOr,
          ioBitXor, ioShl, ioShr, ioUShr, ioEqD, ioNeD, ioLtD, ioLeD,
          ioGtD, ioGeD:
        inst.a = versionOf(mc, inst.a, otDouble)
        inst.b = versionOf(mc, inst.b, otDouble)
        if inst.a < 0 or inst.b < 0: ok = false
      of ioIntrinsicFloor, ioIntrinsicCeil, ioIntrinsicAbs,
          ioIntrinsicSqrt, ioIntrinsicRound, ioIntrinsicTrunc, ioBitNot,
          ioNegD:
        inst.a = versionOf(mc, inst.a, otDouble)
        if inst.a < 0: ok = false
      of ioAddI, ioSubI, ioMulI, ioDivI, ioModI, ioBitAndI, ioBitOrI,
          ioBitXorI, ioShlI, ioShrI, ioEqI, ioNeI, ioLtI, ioLeI, ioGtI,
          ioGeI:
        inst.a = versionOf(mc, inst.a, otInt32)
        inst.b = versionOf(mc, inst.b, otInt32)
        if inst.a < 0 or inst.b < 0: ok = false
      of ioUShrI:
        inst.a = versionOf(mc, inst.a, otUInt32)
        inst.b = versionOf(mc, inst.b, otUInt32)
        if inst.a < 0 or inst.b < 0: ok = false
      of ioBitNotI:
        inst.a = versionOf(mc, inst.a, otInt32)
        if inst.a < 0: ok = false
      of ioBranchFalse, ioBranchTrue:
        inst.a = versionOf(mc, inst.a, otBool)
        if inst.a < 0: ok = false
      of ioMove:
        let rt = OptType(baseType[inst.result])
        inst.a = versionOf(mc, inst.a, rt)
        if inst.a < 0: ok = false
      of ioPhi:
        let t = OptType(baseType[inst.result])
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let v = fn.phiIns.data[off + k].value
          let nv2 = versionOf(mc, v, t)
          if nv2 < 0: ok = false
          else: fn.phiIns.data[off + k].value = nv2
      of ioGuardValue, ioInlineGuard:
        inst.a = versionOf(mc, inst.a, otTagged)
        if inst.a < 0: ok = false
        if inst.op == ioInlineGuard and inst.thisVal > 0:
          let tv = versionOf(mc, inst.thisVal - 1, otTagged)
          if tv < 0: ok = false
          else: inst.thisVal = tv + 1
      of ioStoreGlobal, ioStoreModuleGlobal:
        inst.a = versionOf(mc, inst.a, otTagged)
        if inst.a < 0: ok = false
      of ioGetLength:
        inst.a = versionOf(mc, inst.a, otTagged)
        if inst.a < 0: ok = false
      of ioIsNumber:
        let src = inst.a
        if src >= 0 and int(src) < nv:
          let st = baseType[int(src)]
          if st == uint8(otInt32) or st == uint8(otDouble):
            # Typed numeric SSA values are numbers by construction; do
            # not box them to tagged only to fold isNumber back to true.
            inst.op = ioConst
            inst.a = optNoValue
            inst.b = optNoValue
            inst.imm = 1'u64
          elif st == uint8(otBool):
            inst.op = ioConst
            inst.a = optNoValue
            inst.b = optNoValue
            inst.imm = 0'u64
          else:
            inst.a = versionOf(mc, inst.a, otTagged)
            if inst.a < 0: ok = false
        else:
          inst.a = versionOf(mc, inst.a, otTagged)
          if inst.a < 0: ok = false
      of ioStringConcat:
        inst.a = versionOf(mc, inst.a, otTagged)
        inst.b = versionOf(mc, inst.b, otTagged)
        if inst.a < 0 or inst.b < 0: ok = false
      of ioStringIndex:
        inst.a = versionOf(mc, inst.a, otTagged)
        # Integral-typed indices use the raw-int index path in the
        # emitter, mirroring charCodeAt; tagged indices keep the
        # generic tagged fast path.
        inst.b = (if baseType[inst.b] == uint8(otDouble) or
            baseType[inst.b] == uint8(otInt32):
          versionOf(mc, inst.b, otInt32)
        else:
          versionOf(mc, inst.b, otTagged))
        if inst.a < 0 or inst.b < 0: ok = false
      of ioStringCharCodeAt:
        inst.a = versionOf(mc, inst.a, otTagged)
        inst.b = (if baseType[inst.b] == uint8(otDouble) or
            baseType[inst.b] == uint8(otInt32):
          versionOf(mc, inst.b, otInt32)
        else:
          versionOf(mc, inst.b, otTagged))
        if inst.a < 0 or inst.b < 0: ok = false
      of ioArrayGet:
        inst.a = versionOf(mc, inst.a, otTagged)
        # Integral-typed indices (otInt32 phis, otDouble loop vars)
        # get the otInt32 version so emission takes the raw-int
        # index path; tagged sources (globals, call results) keep
        # the tagged dispatch to avoid guard churn on doubles.
        inst.b = (if baseType[inst.b] == uint8(otDouble) or
            baseType[inst.b] == uint8(otInt32):
          versionOf(mc, inst.b, otInt32)
        else:
          versionOf(mc, inst.b, otTagged))
        if inst.a < 0 or inst.b < 0: ok = false
      of ioArraySet:
        inst.a = versionOf(mc, inst.a, otTagged)
        inst.b = (if baseType[inst.b] == uint8(otDouble) or
            baseType[inst.b] == uint8(otInt32):
          versionOf(mc, inst.b, otInt32)
        else:
          versionOf(mc, inst.b, otTagged))
        inst.aux = versionOf(mc, inst.aux, otTagged)
        if inst.a < 0 or inst.b < 0 or inst.aux < 0: ok = false
      of ioPropGet, ioNotGen, ioTypeofGen:
        inst.a = versionOf(mc, inst.a, otTagged)
        if inst.a < 0: ok = false
      of ioPropSet:
        inst.a = versionOf(mc, inst.a, otTagged)
        inst.b = versionOf(mc, inst.b, otTagged)
        if inst.a < 0 or inst.b < 0: ok = false
      of ioDefineAccessor:
        inst.a = versionOf(mc, inst.a, otTagged)
        inst.b = versionOf(mc, inst.b, otTagged)
        inst.aux = versionOf(mc, inst.aux, otTagged)
        if inst.aux2 >= 0:
          inst.aux2 = versionOf(mc, inst.aux2, otTagged)
        if inst.a < 0 or inst.b < 0 or inst.aux < 0: ok = false
      of ioCompareGen:
        inst.a = versionOf(mc, inst.a, otTagged)
        inst.b = versionOf(mc, inst.b, otTagged)
        if inst.a < 0 or inst.b < 0: ok = false
      of ioNewArray:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let v = fn.callArgs.data[off + k]
          let nv2 = versionOf(mc, v, otTagged)
          if nv2 < 0: ok = false
          else: fn.callArgs.data[off + k] = nv2
      of ioNewFunction, ioLoadCapture:
        if inst.a >= 0:
          inst.a = versionOf(mc, inst.a, otTagged)
          if inst.a < 0: ok = false
      of ioStoreCapture:
        inst.a = versionOf(mc, inst.a, otTagged)
        inst.b = versionOf(mc, inst.b, otTagged)
        if inst.a < 0 or inst.b < 0: ok = false
      of ioBuilderNew:
        inst.a = versionOf(mc, inst.a, otTagged)
        if inst.a < 0: ok = false
      of ioBuilderAppend:
        inst.a = versionOf(mc, inst.a, otBuilder)
        inst.b = versionOf(mc, inst.b, otTagged)
        if inst.a < 0 or inst.b < 0: ok = false
      of ioBuilderLength, ioBuilderFreeze:
        inst.a = versionOf(mc, inst.a, otBuilder)
        if inst.a < 0: ok = false
      of ioHostCall, ioCall, ioBarrierDeopt, ioExtensionCall:
        if inst.a >= 0:
          inst.a = versionOf(mc, inst.a, otTagged)
          if inst.a < 0: ok = false
        if inst.b >= 0:
          inst.b = versionOf(mc, inst.b, otTagged)
          if inst.b < 0: ok = false
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let v = fn.callArgs.data[off + k]
          let nv2 = versionOf(mc, v, otTagged)
          if nv2 < 0: ok = false
          else: fn.callArgs.data[off + k] = nv2
      of ioReturn, ioThrow:
        if inst.a >= 0:
          inst.a = versionOf(mc, inst.a, otTagged)
          if inst.a < 0: ok = false
      else:
        discard
      fn.insts.data[idx] = inst
      if not ok:
        when defined(features.vancode.jitLog):
          stderr.writeLine("opt mat fail rewrite op=" & $inst.op)
        cleanup()
        return false
  # Set final value types.
  for v in 0 ..< nv:
    fn.valType.data[v] = baseType[v]
  cleanup()
  true

# --------------------------------------------------------------------------
# Copy propagation for pure moves
# --------------------------------------------------------------------------

proc resolveAlias(alias: ptr UncheckedArray[int32], v: int32): int32 {.inline.} =
  var x = v
  var steps = 0
  while x >= 0 and alias[int(x)] != x and steps < 64:
    x = alias[int(x)]
    inc steps
  x

proc mayClobberModuleGlobals(op: IrOp): bool =
  ## Conservative side-effect test for block-local global load forwarding.
  ## Guards/conversions either fall through or exit the optimized code;
  ## pure arithmetic and moves cannot write module globals.
  case op
  of ioNop, ioConst, ioMove, ioPhi, ioGuardNumber, ioGuardBool,
      ioGuardValue, ioGuardInt32, ioGuardInt32D, ioGuardUInt32,
      ioGuardUInt32D, ioUIntToDouble, ioUIntToInt32, ioIntToUInt32,
      ioBoxUInt32, ioUShrI, ioToBool, ioIntToBool,
      ioIntToDouble, ioBoxDouble, ioBoxBool, ioBoxInt32, ioBranchFalse,
      ioBranchTrue, ioAddD, ioSubD, ioMulD, ioDivD, ioModD, ioAddI,
      ioSubI, ioMulI, ioDivI, ioModI, ioNegD, ioBitAnd, ioBitOr,
      ioBitXor, ioShl, ioShr, ioUShr, ioBitNot, ioBitAndI, ioBitOrI,
      ioBitXorI, ioShlI, ioShrI, ioBitNotI, ioEqD, ioNeD, ioLtD,
      ioLeD, ioGtD, ioGeD, ioEqI, ioNeI, ioLtI, ioLeI, ioGtI, ioGeI,
      ioIntrinsicFloor, ioIntrinsicCeil, ioIntrinsicAbs,
      ioIntrinsicSqrt, ioIntrinsicRound, ioIntrinsicTrunc:
    false
  else:
    true

proc forwardGlobalLoads(fn: var IrFunction) =
  ## Forward block-local module-global loads from prior stores/loads of
  ## the same slot while no side-effecting instruction intervenes. Turns
  ## the redundant ioLoadGlobal into an ioMove so conversion folding and
  ## move elimination can drop the reload and its guards.
  var maxSlot = -1
  for i in 0 ..< fn.insts.len:
    let inst = fn.insts.data[i]
    if inst.op in {ioLoadGlobal, ioStoreGlobal} and inst.imm <= 0x100000'u64:
      let sl = int(inst.imm)
      if sl > maxSlot:
        maxSlot = sl
  if maxSlot < 0:
    return
  let slotVal = cast[ptr UncheckedArray[int32]](
    alloc0((maxSlot + 1) * sizeof(int32)))
  if slotVal == nil:
    return
  for bi in 0 ..< fn.blocks.len:
    for s in 0 .. maxSlot:
      slotVal[s] = optNoValue
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = int(b.insts.data[ii])
      var inst = fn.insts.data[idx]
      if inst.op == ioLoadGlobal and inst.result >= 0 and
          inst.imm <= 0x100000'u64:
        let sl = int(inst.imm)
        let have = slotVal[sl]
        if have >= 0 and have != inst.result and
            int(have) < int(fn.numValues) and
            fn.valType.data[int(have)] == uint8(otTagged) and
            fn.valType.data[int(inst.result)] == uint8(otTagged):
          inst.op = ioMove
          inst.a = have
          inst.b = optNoValue
          inst.imm = 0
          fn.insts.data[idx] = inst
        else:
          slotVal[sl] = inst.result
      elif inst.op == ioStoreGlobal and inst.a >= 0 and
          inst.imm <= 0x100000'u64:
        let sl = int(inst.imm)
        slotVal[sl] = inst.a
      elif mayClobberModuleGlobals(inst.op):
        for s in 0 .. maxSlot:
          slotVal[s] = optNoValue
  dealloc(cast[pointer](slotVal))

proc foldResolve(alias: ptr UncheckedArray[int32], v: int32,
    nv: int): int32 {.inline.} =
  if v < 0 or v >= nv:
    return v
  var x = v
  var steps = 0
  while x >= 0 and x < nv and alias[int(x)] != x and steps < 64:
    x = alias[int(x)]
    inc steps
  x

proc foldRewriteOperands(fn: var IrFunction,
    alias: ptr UncheckedArray[int32], nv: int) =
  for i in 0 ..< fn.insts.len:
    var inst = fn.insts.data[i]
    if inst.op == ioPhi:
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        let v = fn.phiIns.data[off + k].value
        if v >= 0:
          fn.phiIns.data[off + k].value = foldResolve(alias, v, nv)
      continue
    if inst.op in {ioHostCall, ioCall, ioInlineGuard, ioNewArray,
        ioBarrierDeopt, ioExtensionCall}:
      if inst.op in {ioCall, ioBarrierDeopt, ioHostCall} and inst.a >= 0:
        inst.a = foldResolve(alias, inst.a, nv)
      if inst.op in {ioCall, ioBarrierDeopt} and inst.b >= 0:
        inst.b = foldResolve(alias, inst.b, nv)
      if inst.op == ioInlineGuard:
        if inst.a >= 0:
          inst.a = foldResolve(alias, inst.a, nv)
        if inst.b >= 0:
          inst.b = foldResolve(alias, inst.b, nv)
        if inst.thisVal > 0:
          let tv = foldResolve(alias, inst.thisVal - 1, nv)
          if tv >= 0:
            inst.thisVal = tv + 1
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        let v = fn.callArgs.data[off + k]
        if v >= 0:
          fn.callArgs.data[off + k] = foldResolve(alias, v, nv)
      fn.insts.data[i] = inst
    else:
      if inst.a >= 0:
        inst.a = foldResolve(alias, inst.a, nv)
      if inst.b >= 0:
        inst.b = foldResolve(alias, inst.b, nv)
      if inst.op == ioArraySet and inst.aux >= 0:
        inst.aux = foldResolve(alias, inst.aux, nv)
      if inst.op == ioDefineAccessor:
        if inst.aux >= 0:
          inst.aux = foldResolve(alias, inst.aux, nv)
        if inst.aux2 >= 0:
          inst.aux2 = foldResolve(alias, inst.aux2, nv)
      fn.insts.data[i] = inst

proc foldCountUses(fn: var IrFunction,
    alias: ptr UncheckedArray[int32], nv: int,
    uses: ptr UncheckedArray[int32]) =
  for v in 0 ..< nv:
    uses[v] = 0
  for i in 0 ..< fn.insts.len:
    let inst = fn.insts.data[i]
    if inst.result >= 0 and int(inst.result) < nv and
        alias[int(inst.result)] != inst.result:
      continue
    if inst.op == ioPhi:
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        let v = foldResolve(alias, fn.phiIns.data[off + k].value, nv)
        if v >= 0 and v < nv:
          inc uses[int(v)]
      continue
    template bump(v: int32) =
      let rv = foldResolve(alias, v, nv)
      if rv >= 0 and rv < nv:
        inc uses[int(rv)]
    if inst.a >= 0:
      bump(inst.a)
    if inst.b >= 0:
      bump(inst.b)
    if inst.op == ioArraySet and inst.aux >= 0:
      bump(inst.aux)
    if inst.op == ioDefineAccessor:
      if inst.aux >= 0:
        bump(inst.aux)
      if inst.aux2 >= 0:
        bump(inst.aux2)
    if inst.op == ioInlineGuard and inst.thisVal > 0:
      bump(inst.thisVal - 1)
    if inst.op in {ioHostCall, ioCall, ioInlineGuard, ioNewArray,
        ioBarrierDeopt, ioExtensionCall}:
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        let v = fn.callArgs.data[off + k]
        if v >= 0:
          bump(v)

proc foldConversionRoundtrips(fn: var IrFunction) =
  ## Fold exact conversion round-trips such as `ioToBool(ioBoxBool(x))`,
  ## `ioGuardNumber(ioBoxDouble(x))`, `ioGuardInt32(ioBoxInt32(x))`,
  ## and `ioGuardInt32D(ioIntToDouble(x))` (including through ioMove
  ## chains). Done before eliminateMoves, which then reattaches any
  ## surviving conversion chains to the folded source.
  const convOps = {ioGuardNumber, ioGuardBool, ioGuardInt32,
    ioGuardInt32D, ioGuardUInt32, ioGuardUInt32D, ioUIntToInt32,
    ioIntToUInt32, ioToBool, ioIntToBool,
    ioIntToDouble, ioUIntToDouble, ioBoxDouble,
    ioBoxBool, ioBoxInt32, ioBoxUInt32}
  let nv = int(fn.numValues)
  if nv <= 0:
    return
  let defOf = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let alias = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let uses = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let fallback = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  if defOf == nil or alias == nil or uses == nil or fallback == nil:
    if defOf != nil: dealloc(cast[pointer](defOf))
    if alias != nil: dealloc(cast[pointer](alias))
    if uses != nil: dealloc(cast[pointer](uses))
    if fallback != nil: dealloc(cast[pointer](fallback))
    return
  for v in 0 ..< nv:
    defOf[v] = optNoValue
    alias[v] = int32(v)
    fallback[v] = optNoValue
  for i in 0 ..< fn.insts.len:
    let r = fn.insts.data[i].result
    if r >= 0 and int(r) < nv:
      defOf[int(r)] = int32(i)
  # Inline-guard results arrive tagged from the fallback dynamic
  # call regardless of their typed move result. Folding a roundtrip
  # through the guard's completing move rewires typed uses to the
  # inlined body value, which the fallback never writes: record a
  # fixup (res, target, convIdx) whenever the fold target is defined
  # inside the inlined body, and the emitter replays the folded
  # conversion from `res` into `target` on the mismatch path.
  let guardB = cast[ptr UncheckedArray[bool]](
    alloc0(max(nv, 1) * sizeof(bool)))
  let guardIdxOf = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  if guardB == nil or guardIdxOf == nil:
    if guardB != nil: dealloc(cast[pointer](guardB))
    if guardIdxOf != nil: dealloc(cast[pointer](guardIdxOf))
    dealloc(cast[pointer](defOf))
    dealloc(cast[pointer](alias))
    dealloc(cast[pointer](uses))
    dealloc(cast[pointer](fallback))
    return
  for v in 0 ..< nv:
    guardIdxOf[int(v)] = -1
  for i in 0 ..< fn.insts.len:
    let gi = fn.insts.data[i]
    if gi.op == ioInlineGuard and gi.b >= 0 and int(gi.b) < nv:
      guardB[int(gi.b)] = true
      guardIdxOf[int(gi.b)] = int32(i)
  var folded = initRawVec[tuple[res, target: int32]]()
  for i in 0 ..< fn.insts.len:
    let inst = fn.insts.data[i]
    if inst.op notin {ioGuardNumber, ioGuardBool, ioGuardInt32,
        ioGuardInt32D, ioGuardUInt32, ioGuardUInt32D, ioToBool}:
      continue
    let r = inst.result
    if r < 0 or int(r) >= nv or inst.a < 0 or int(inst.a) >= nv:
      continue
    var mids: array[33, int32]
    var midCount = 0
    let ov = foldResolve(alias, inst.a, nv)
    if ov < 0 or ov >= nv:
      continue
    mids[0] = ov
    midCount = 1
    var cur = ov
    var target: int32 = optNoValue
    var steps = 0
    var passedGuards: array[32, int32]
    var passedCount = 0
    while steps < 32:
      let di = if cur >= 0 and cur < nv: defOf[int(cur)] else: optNoValue
      if di < 0:
        break
      let dinst = fn.insts.data[int(di)]
      if dinst.op == ioMove:
        if guardB[int(cur)]:
          passedGuards[passedCount] = cur
          inc passedCount
          if passedCount >= passedGuards.len:
            break
        let msrc = foldResolve(alias, dinst.a, nv)
        if msrc < 0 or msrc >= nv or msrc == cur or
            fn.valType.data[int(cur)] != fn.valType.data[int(msrc)]:
          break
        cur = msrc
        mids[midCount] = cur
        inc midCount
        inc steps
        continue
      let xs = foldResolve(alias, dinst.a, nv)
      if xs >= 0 and xs < nv and
          fn.valType.data[int(r)] == fn.valType.data[int(xs)]:
        case inst.op
        of ioToBool, ioGuardBool:
          if dinst.op == ioBoxBool and
              fn.valType.data[int(xs)] == uint8(otBool):
            target = xs
        of ioGuardNumber:
          if dinst.op == ioBoxDouble and
              fn.valType.data[int(xs)] == uint8(otDouble):
            target = xs
        of ioGuardInt32:
          if dinst.op == ioBoxInt32 and
              fn.valType.data[int(xs)] == uint8(otInt32):
            target = xs
        of ioGuardInt32D:
          if dinst.op == ioIntToDouble and
              fn.valType.data[int(xs)] == uint8(otInt32):
            target = xs
        of ioGuardUInt32:
          if dinst.op == ioBoxUInt32 and
              fn.valType.data[int(xs)] == uint8(otUInt32):
            target = xs
        of ioGuardUInt32D:
          if dinst.op == ioUIntToDouble and
              fn.valType.data[int(xs)] == uint8(otUInt32):
            target = xs
        else:
          discard
      break
    if target == optNoValue or target == r:
      continue
    let tgt = foldResolve(alias, target, nv)
    if tgt < 0 or tgt >= nv or tgt == r:
      continue
    for pg in 0 ..< passedCount:
      let res = passedGuards[pg]
      let gIdx = guardIdxOf[int(res)]
      let mIdx = defOf[int(res)]
      let tDef = defOf[int(tgt)]
      if gIdx >= 0 and tDef > gIdx and tDef < mIdx:
        var dup = false
        for f in 0 ..< fn.guardFoldFixups.len:
          let fx = fn.guardFoldFixups.data[f]
          if fx.guardIdx == gIdx and fx.target == tgt:
            dup = true
            break
        if not dup:
          fn.guardFoldFixups.add((gIdx, tgt, int32(i)))
    alias[int(r)] = tgt
    folded.add((r, tgt))
    for k in 0 ..< midCount:
      let mv = mids[k]
      if mv != tgt and mv != r:
        let t = fallback[int(mv)]
        if t == optNoValue:
          fallback[int(mv)] = tgt
        elif t != tgt:
          fallback[int(mv)] = -2
  if folded.len == 0:
    freeRawVec(folded)
    dealloc(cast[pointer](guardB))
    dealloc(cast[pointer](guardIdxOf))
    dealloc(cast[pointer](defOf))
    dealloc(cast[pointer](alias))
    dealloc(cast[pointer](uses))
    dealloc(cast[pointer](fallback))
    return
  # Alias sole-use intermediates (box conversion results or moves that
  # only fed the folded guard) so snapshot slot maps keep a live value.
  for _ in 0 ..< 8:
    foldCountUses(fn, alias, nv, uses)
    var changed = false
    for v in 0 ..< nv:
      if alias[v] != v or fallback[v] < 0 or uses[v] != 0:
        continue
      let tgt = foldResolve(alias, fallback[v], nv)
      if tgt < 0 or tgt >= nv or tgt == v:
        continue
      alias[v] = tgt
      changed = true
    if not changed:
      break
  foldRewriteOperands(fn, alias, nv)
  if fn.slotMap != nil:
    let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
    for i in 0 ..< total:
      let v = fn.slotMap[i]
      if v >= 0 and int(v) < nv:
        fn.slotMap[i] = foldResolve(alias, v, nv)
  # Rebuild conversion chains from surviving conversion instructions.
  for v in 0 ..< nv:
    fn.valConvHead.data[v] = optNoValue
    fn.valConvTail.data[v] = optNoValue
  for i in 0 ..< fn.insts.len:
    var inst = fn.insts.data[i]
    if inst.op notin convOps:
      continue
    let r = inst.result
    if r >= 0 and int(r) < nv and alias[int(r)] != r:
      inst.nextConv = optNoValue
      fn.insts.data[i] = inst
      continue
    if r < 0 or int(r) >= nv:
      continue
    inst.nextConv = optNoValue
    fn.insts.data[i] = inst
    let owner = inst.a
    if owner >= 0 and owner < nv:
      let tail = fn.valConvTail.data[int(owner)]
      if tail == optNoValue:
        fn.valConvHead.data[int(owner)] = int32(i)
        fn.valConvTail.data[int(owner)] = int32(i)
      else:
        fn.insts.data[int(tail)].nextConv = int32(i)
        fn.valConvTail.data[int(owner)] = int32(i)
  freeRawVec(folded)
  dealloc(cast[pointer](guardB))
  dealloc(cast[pointer](guardIdxOf))
  dealloc(cast[pointer](defOf))
  dealloc(cast[pointer](alias))
  dealloc(cast[pointer](uses))
  dealloc(cast[pointer](fallback))

proc eliminateMoves(fn: var IrFunction) =
  let nv = int(fn.numValues)
  let alias = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let removedMove = cast[ptr UncheckedArray[bool]](
    alloc0(max(nv, 1) * sizeof(bool)))
  for i in 0 ..< nv:
    alias[i] = int32(i)
  # Collect pure moves: same typed representation. Non-failing conversion
  # chains (boxing/truthiness) are reattached to the source value; failing
  # guards stay attached to the move's own resume point.
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      let inst = fn.insts.data[int(idx)]
      if inst.op != ioMove:
        continue
      let r = inst.result
      let a = inst.a
      if r < 0 or a < 0 or r == a:
        continue
      if fn.valType.data[int(r)] != fn.valType.data[int(a)]:
        continue
      var hasFailing = false
      var c = fn.valConvHead.data[int(r)]
      while c != optNoValue:
        let op = fn.insts.data[int(c)].op
        if op == ioGuardNumber or op == ioGuardBool or
            op == ioGuardInt32 or op == ioGuardInt32D or
            op == ioGuardUInt32 or op == ioGuardUInt32D:
          hasFailing = true
          break
        c = fn.insts.data[int(c)].nextConv
      if hasFailing:
        continue
      let src = resolveAlias(alias, a)
      # Reattach any non-failing conversion chain to the source value,
      # dropping conversions the source chain already provides (two
      # moves of one source otherwise emit identical boxes twice).
      if fn.valConvHead.data[int(r)] != optNoValue:
        var cc = fn.valConvHead.data[int(r)]
        while cc != optNoValue:
          let nxt = fn.insts.data[int(cc)].nextConv
          fn.insts.data[int(cc)].a = src
          fn.insts.data[int(cc)].nextConv = optNoValue
          var dup = optNoValue
          var s2 = fn.valConvHead.data[int(src)]
          while s2 != optNoValue:
            let sinst = fn.insts.data[int(s2)]
            if sinst.op == fn.insts.data[int(cc)].op and sinst.a == src:
              dup = s2
              break
            s2 = sinst.nextConv
          if dup != optNoValue and
              fn.valConvHead.data[int(fn.insts.data[int(cc)].result)] ==
                optNoValue:
            # Only drop when the dropped result owns no deeper
            # chain: deeper conversions emit off its definition,
            # which dedupe would orphan.
            alias[int(fn.insts.data[int(cc)].result)] =
              fn.insts.data[int(dup)].result
          else:
            let tailSrc = fn.valConvTail.data[int(src)]
            if tailSrc == optNoValue:
              fn.valConvHead.data[int(src)] = cc
            else:
              fn.insts.data[int(tailSrc)].nextConv = cc
            fn.valConvTail.data[int(src)] = cc
          cc = nxt
        fn.valConvHead.data[int(r)] = optNoValue
        fn.valConvTail.data[int(r)] = optNoValue
      alias[int(r)] = src
      removedMove[int(r)] = true
  # Remove eliminated moves from block instruction lists.
  for bi in 0 ..< fn.blocks.len:
    let b = addr fn.blocks.data[bi]
    var write = 0
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      let inst = fn.insts.data[int(idx)]
      if inst.op == ioMove and inst.result >= 0 and
          removedMove[int(inst.result)]:
        continue
      b.insts.data[write] = idx
      inc write
    b.insts.len = write
  # Rewrite operands in all instructions (including conversions).
  for i in 0 ..< fn.insts.len:
    var inst = fn.insts.data[i]
    if inst.op == ioPhi:
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        let v = fn.phiIns.data[off + k].value
        if v >= 0:
          fn.phiIns.data[off + k].value = resolveAlias(alias, v)
    elif inst.op == ioHostCall or inst.op == ioCall or
        inst.op == ioInlineGuard or inst.op == ioNewArray or
        inst.op == ioBarrierDeopt or inst.op == ioExtensionCall:
      if inst.op in {ioCall, ioBarrierDeopt, ioHostCall} and inst.a >= 0:
        inst.a = resolveAlias(alias, inst.a)
        if inst.op in {ioCall, ioBarrierDeopt} and inst.b >= 0:
          inst.b = resolveAlias(alias, inst.b)
        fn.insts.data[i] = inst
      elif inst.op == ioInlineGuard:
        if inst.a >= 0:
          inst.a = resolveAlias(alias, inst.a)
        if inst.b >= 0:
          inst.b = resolveAlias(alias, inst.b)
        if inst.thisVal > 0:
          inst.thisVal = resolveAlias(alias, inst.thisVal - 1) + 1
        fn.insts.data[i] = inst
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        let v = fn.callArgs.data[off + k]
        if v >= 0:
          fn.callArgs.data[off + k] = resolveAlias(alias, v)
    else:
      if inst.a >= 0:
        inst.a = resolveAlias(alias, inst.a)
      if inst.b >= 0:
        inst.b = resolveAlias(alias, inst.b)
      if inst.op == ioArraySet and inst.aux >= 0:
        inst.aux = resolveAlias(alias, inst.aux)
      if inst.op == ioDefineAccessor:
        if inst.aux >= 0:
          inst.aux = resolveAlias(alias, inst.aux)
        if inst.aux2 >= 0:
          inst.aux2 = resolveAlias(alias, inst.aux2)
      fn.insts.data[i] = inst
  # Rewrite snapshot slot maps.
  if fn.slotMap != nil:
    let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
    for i in 0 ..< total:
      let v = fn.slotMap[i]
      if v >= 0:
        fn.slotMap[i] = resolveAlias(alias, v)
  dealloc(cast[pointer](alias))
  dealloc(cast[pointer](removedMove))

# --------------------------------------------------------------------------
# Dead code elimination
# --------------------------------------------------------------------------

proc pruneDeadCode(fn: var IrFunction) =
  let nInsts = fn.insts.len
  let nVals = int(fn.numValues)
  let liveInst = cast[ptr UncheckedArray[bool]](
    alloc0(max(nInsts, 1) * sizeof(bool)))
  let liveVal = cast[ptr UncheckedArray[bool]](
    alloc0(max(nVals, 1) * sizeof(bool)))
  let inBlock = cast[ptr UncheckedArray[bool]](
    alloc0(max(nInsts, 1) * sizeof(bool)))
  let defInst = cast[ptr UncheckedArray[int32]](
    alloc0(max(nVals, 1) * sizeof(int32)))
  for v in 0 ..< nVals:
    defInst[v] = optNoValue
  for i in 0 ..< nInsts:
    let r = fn.insts.data[i].result
    if r >= 0 and r < nVals:
      defInst[r] = int32(i)
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for k in 0 ..< b.insts.len:
      let idx = int(b.insts.data[k])
      if idx >= 0 and idx < nInsts:
        inBlock[idx] = true

  var work = initRawVec[int32]()
  proc markInst(idx: int32) =
    if idx < 0 or liveInst[int(idx)]:
      return
    liveInst[int(idx)] = true
    work.add(idx)

  proc markVal(v: int32) =
    if v < 0 or v >= nVals or liveVal[int(v)]:
      return
    liveVal[int(v)] = true
    let di = defInst[int(v)]
    if di >= 0:
      markInst(di)

  # Seed with side-effecting instructions and terminators. Only
  # instructions still present in a reachable block participate; orphan
  # instructions left behind by block removal must not keep values live.
  for i in 0 ..< nInsts:
    if not inBlock[i]:
      continue
    let op = fn.insts.data[i].op
    case op
    of ioStoreGlobal, ioStoreModuleGlobal, ioGetLength, ioIsNumber,
        ioStringConcat,
        ioStringIndex, ioStringCharCodeAt, ioArrayGet, ioArraySet,
        ioPropGet, ioPropSet, ioDefineAccessor, ioTypeofGen, ioEntryValue,
        ioNewArray,
        ioNewObject,
        ioNewFunction,
        ioNewEnvScope, ioLoadCapture, ioStoreCapture, ioBuilderNew,
        ioBuilderAppend,
        ioBuilderFreeze, ioHostCall, ioCall, ioGuardValue, ioInlineGuard,
        ioReturn, ioReturnEmpty, ioJump, ioBranchFalse, ioBranchTrue,
        ioHalt, ioPushHandler, ioPopHandler, ioThrow, ioBarrierDeopt,
        ioExtensionCall:
      markInst(int32(i))
    else:
      discard
  # Keep constant / entry-slot values referenced by snapshot rows live:
  # deopt materialization reads their spill, and for ops whose callee or
  # setup slots are folded out of SSA (e.g. host calls) the Baseline
  # resume needs the slot value.
  if fn.slotMap != nil and fn.frameSize > 0:
    let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
    for i in 0 ..< total:
      let v = fn.slotMap[i]
      if v >= 0 and int(v) < nVals:
        let di = defInst[int(v)]
        if di >= 0 and fn.insts.data[int(di)].op in
            {ioConst, ioEntrySlot, ioEntryValue}:
          markVal(v)

  while work.len > 0:
    let idx = work.data[work.len - 1]
    work.len -= 1
    let inst = fn.insts.data[int(idx)]
    case inst.op
    of ioPhi:
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        markVal(fn.phiIns.data[off + k].value)
    of ioHostCall, ioCall, ioInlineGuard, ioNewArray, ioBarrierDeopt,
        ioExtensionCall:
      if inst.op in {ioCall, ioInlineGuard, ioBarrierDeopt, ioHostCall} and
          inst.a >= 0:
        markVal(inst.a)
      if inst.op in {ioCall, ioBarrierDeopt} and inst.b >= 0:
        markVal(inst.b)
      if inst.op == ioInlineGuard and inst.thisVal > 0:
        markVal(inst.thisVal - 1)
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        markVal(fn.callArgs.data[off + k])
    else:
      if inst.a >= 0: markVal(inst.a)
      if inst.b >= 0: markVal(inst.b)
      if inst.op == ioArraySet and inst.aux >= 0: markVal(inst.aux)
      if inst.op == ioDefineAccessor:
        if inst.aux >= 0: markVal(inst.aux)
        if inst.aux2 >= 0: markVal(inst.aux2)
  freeRawVec(work)

  # Filter block instruction lists and phi counts.
  for bi in 0 ..< fn.blocks.len:
    let b = addr fn.blocks.data[bi]
    var write = 0
    var keptPhis = 0
    for i in 0 ..< b.insts.len:
      let idx = b.insts.data[i]
      if liveInst[int(idx)]:
        b.insts.data[write] = idx
        inc write
        if fn.insts.data[int(idx)].op == ioPhi:
          inc keptPhis
    b.insts.len = write
    b.phiCount = int32(keptPhis)

  # Rebuild conversion chains with only live conversions.
  for v in 0 ..< nVals:
    var c = fn.valConvHead.data[v]
    var head: int32 = optNoValue
    var tail: int32 = optNoValue
    while c != optNoValue:
      let nxt = fn.insts.data[int(c)].nextConv
      if liveInst[int(c)]:
        fn.insts.data[int(c)].nextConv = optNoValue
        if tail == optNoValue:
          head = c
          tail = c
        else:
          fn.insts.data[int(tail)].nextConv = c
          tail = c
      c = nxt
    fn.valConvHead.data[v] = head
    fn.valConvTail.data[v] = tail
  freeRawVec(fn.liveVal)
  fn.liveVal = initRawVec[uint8]()
  for v in 0 ..< nVals:
    fn.liveVal.add(if liveVal[v]: 1'u8 else: 0'u8)
  dealloc(cast[pointer](liveInst))
  dealloc(cast[pointer](liveVal))
  dealloc(cast[pointer](inBlock))
  dealloc(cast[pointer](defInst))

proc isPureArithOp(op: IrOp): bool {.inline.} =
  ## Side-effect-free typed ops whose result depends only on operands:
  ## safe for CSE and (with invariant operands) LICM. Excludes guards
  ## and conversions that can deopt, memory ops, and calls.
  case op
  of ioMove, ioAddD, ioSubD, ioMulD, ioDivD, ioModD, ioBitAnd, ioBitOr,
      ioBitXor, ioShl, ioShr, ioUShr, ioBitNot, ioEqD, ioLtD, ioLeD,
      ioGtD, ioGeD, ioNeD, ioCompareGen, ioNegD, ioNotGen,
      ioIntrinsicFloor, ioIntrinsicCeil,
      ioIntrinsicAbs,
      ioIntrinsicSqrt, ioIntrinsicRound, ioIntrinsicTrunc, ioToBool,
      ioIsNumber, ioAddI, ioSubI, ioMulI,
      ioDivI, ioModI, ioBitAndI, ioBitOrI, ioBitXorI, ioShlI, ioShrI,
      ioBitNotI, ioEqI, ioNeI, ioLtI, ioLeI, ioGtI, ioGeI, ioUShrI,
      ioIntToBool, ioIntToDouble, ioUIntToDouble:
    true
  else:
    false

proc isHoistableOp(op: IrOp): bool {.inline.} =
  ## LICM eligibility: pure ops that additionally cannot deopt.
  ## Int add/sub/mul/div/mod range-check and exit to Baseline at
  ## their own pc; hoisting them to the entry predecessor would fire
  ## that exit with a snapshot whose slots describe the loop body,
  ## not the predecessor. Bitwise/shift/compare int ops never exit.
  isPureArithOp(op) and op notin {ioAddI, ioSubI, ioMulI, ioDivI, ioModI,
    ioCompareGen}

proc hasFailingGuardConv(fn: var IrFunction, v: int32,
    depth: int = 0): bool =
  ## Whether value `v`'s conversion chain contains a guard that can
  ## deopt (ioGuardNumber/Int32/Bool/Value). Guard chains emit right
  ## after the defining inst and deopt with a snapshot keyed to the
  ## value's defining pc, so hoisting the definition (LICM or
  ## hoistConstants) would fire the guard at the entry/preheader
  ## with a snapshot row describing the original block: successor
  ## spills read back unwritten. Such values must not be hoisted.
  if v < 0 or int(v) >= int(fn.numValues) or depth > 16:
    return false
  var c = fn.valConvHead.data[int(v)]
  var steps = 0
  while c != optNoValue and steps < 64:
    inc steps
    let conv = fn.insts.data[int(c)]
    if conv.op in {ioGuardNumber, ioGuardInt32, ioGuardInt32D,
        ioGuardUInt32, ioGuardUInt32D, ioGuardBool, ioGuardValue}:
      return true
    if conv.result >= 0 and
        hasFailingGuardConv(fn, conv.result, depth + 1):
      return true
    c = conv.nextConv
  false

type
  CseCtx = object
    fn: ptr IrFunction
    alias: ptr UncheckedArray[int32]
    cseOp: ptr UncheckedArray[int32]
    cseA: ptr UncheckedArray[int32]
    cseB: ptr UncheckedArray[int32]
    cseImm: ptr UncheckedArray[uint64]
    cseRes: ptr UncheckedArray[int32]
    availCount: int
    anyAlias: bool

proc cseResolve(ctx: var CseCtx, v: int32): int32 {.inline.} =
  var x = v
  var steps = 0
  while x >= 0 and ctx.alias[int(x)] != x and steps < 64:
    x = ctx.alias[int(x)]
  x

proc cseVisit(ctx: var CseCtx, blk: int32) =
  let fn = ctx.fn
  let mark = ctx.availCount
  let b = addr fn.blocks.data[int(blk)]
  for ii in 0 ..< b.insts.len:
    let inst = fn.insts.data[int(b.insts.data[ii])]
    if inst.result < 0:
      continue
    if not isPureArithOp(inst.op) and inst.op != ioConst:
      continue
    if inst.op == ioConst and hasFailingGuardConv(fn[], inst.result):
      continue
    var hit = -1
    for e in 0 ..< ctx.availCount:
      if ctx.cseOp[e] == int32(inst.op) and ctx.cseA[e] == inst.a and
          ctx.cseB[e] == inst.b and
          (inst.op != ioConst or ctx.cseImm[e] == inst.imm) and
          fn.valType.data[int(ctx.cseRes[e])] ==
            fn.valType.data[int(inst.result)]:
        hit = e
        break
    if hit >= 0:
      ctx.alias[int(inst.result)] = cseResolve(ctx, ctx.cseRes[hit])
      ctx.anyAlias = true
    else:
      ctx.cseOp[ctx.availCount] = int32(inst.op)
      ctx.cseA[ctx.availCount] = inst.a
      ctx.cseB[ctx.availCount] = inst.b
      ctx.cseImm[ctx.availCount] = inst.imm
      ctx.cseRes[ctx.availCount] = inst.result
      inc ctx.availCount
  for child in 0 ..< fn.blocks.len:
    if int32(child) != blk and fn.blocks.data[child].idom == blk:
      cseVisit(ctx, int32(child))
  ctx.availCount = mark

proc eliminateCommonSubexpressions(fn: var IrFunction) =
  ## Dominator-ordered CSE over pure arithmetic ops: a repeated
  ## computation whose first occurrence dominates the use is replaced
  ## by the first result (uses, call args, phi edges, conversion
  ## sources, and snapshot slot maps are rewritten through the alias).
  let nv = int(fn.numValues)
  if nv <= 0 or fn.blocks.len == 0:
    return
  let alias = cast[ptr UncheckedArray[int32]](alloc0(max(nv, 1) * sizeof(int32)))
  let cseOp = cast[ptr UncheckedArray[int32]](
    alloc0(max(fn.insts.len, 1) * sizeof(int32)))
  let cseA = cast[ptr UncheckedArray[int32]](
    alloc0(max(fn.insts.len, 1) * sizeof(int32)))
  let cseB = cast[ptr UncheckedArray[int32]](
    alloc0(max(fn.insts.len, 1) * sizeof(int32)))
  let cseImm = cast[ptr UncheckedArray[uint64]](
    alloc0(max(fn.insts.len, 1) * sizeof(uint64)))
  let cseRes = cast[ptr UncheckedArray[int32]](
    alloc0(max(fn.insts.len, 1) * sizeof(int32)))
  if alias == nil or cseOp == nil or cseA == nil or cseB == nil or
      cseImm == nil or cseRes == nil:
    if alias != nil: dealloc(cast[pointer](alias))
    if cseOp != nil: dealloc(cast[pointer](cseOp))
    if cseA != nil: dealloc(cast[pointer](cseA))
    if cseB != nil: dealloc(cast[pointer](cseB))
    if cseImm != nil: dealloc(cast[pointer](cseImm))
    if cseRes != nil: dealloc(cast[pointer](cseRes))
    return
  for v in 0 ..< nv:
    alias[v] = int32(v)
  var ctx = CseCtx(fn: addr fn, alias: alias, cseOp: cseOp, cseA: cseA,
    cseB: cseB, cseImm: cseImm, cseRes: cseRes, availCount: 0,
    anyAlias: false)
  cseVisit(ctx, fn.entryBlock)
  if not ctx.anyAlias:
    dealloc(cast[pointer](alias))
    dealloc(cast[pointer](cseOp))
    dealloc(cast[pointer](cseA))
    dealloc(cast[pointer](cseB))
    dealloc(cast[pointer](cseImm))
    dealloc(cast[pointer](cseRes))
    return
  # Splice conversion chains of aliased-away values onto the surviving
  # value so emitConversionChain at the survivor's definition still
  # materializes every conversion its consumers reference.
  for v in 0 ..< nv:
    if alias[v] == v:
      continue
    let head = fn.valConvHead.data[v]
    if head == optNoValue:
      continue
    let surv = alias[v]
    let tail = fn.valConvTail.data[int(surv)]
    if tail == optNoValue:
      fn.valConvHead.data[int(surv)] = head
    else:
      fn.insts.data[int(tail)].nextConv = head
    fn.valConvTail.data[int(surv)] = fn.valConvTail.data[v]
    fn.valConvHead.data[v] = optNoValue
    fn.valConvTail.data[v] = optNoValue
  # Rewrite operands everywhere (instructions incl. conversions,
  # call args, phi edges) and snapshot slot maps.
  for i in 0 ..< fn.insts.len:
    var inst = fn.insts.data[i]
    if inst.op == ioPhi:
      continue
    if inst.a >= 0:
      inst.a = cseResolve(ctx, inst.a)
    if inst.b >= 0:
      inst.b = cseResolve(ctx, inst.b)
    if inst.thisVal > 0:
      inst.thisVal = cseResolve(ctx, inst.thisVal - 1) + 1
    if inst.op == ioArraySet and inst.aux >= 0:
      inst.aux = cseResolve(ctx, inst.aux)
    if inst.op == ioDefineAccessor:
      if inst.aux >= 0:
        inst.aux = cseResolve(ctx, inst.aux)
      if inst.aux2 >= 0:
        inst.aux2 = cseResolve(ctx, inst.aux2)
    fn.insts.data[i] = inst
  for i in 0 ..< fn.phiIns.len:
    let v = fn.phiIns.data[i].value
    if v >= 0:
      fn.phiIns.data[i].value = cseResolve(ctx, v)
  for i in 0 ..< fn.callArgs.len:
    let v = fn.callArgs.data[i]
    if v >= 0:
      fn.callArgs.data[i] = cseResolve(ctx, v)
  if fn.slotMap != nil:
    let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
    for i in 0 ..< total:
      let v = fn.slotMap[i]
      if v >= 0:
        fn.slotMap[i] = cseResolve(ctx, v)
  # Drop the aliased-away definitions from block lists.
  for bi in 0 ..< fn.blocks.len:
    let b = addr fn.blocks.data[bi]
    var write = 0
    for i in 0 ..< b.insts.len:
      let idx = b.insts.data[i]
      let r = fn.insts.data[int(idx)].result
      if r >= 0 and alias[int(r)] != r:
        continue
      b.insts.data[write] = idx
      inc write
    b.insts.len = write
  dealloc(cast[pointer](alias))
  dealloc(cast[pointer](cseOp))
  dealloc(cast[pointer](cseA))
  dealloc(cast[pointer](cseB))
  dealloc(cast[pointer](cseImm))
  dealloc(cast[pointer](cseRes))

proc blockDominates(fn: ptr IrFunction, a, b: int32): bool

proc hoistLoopInvariants(fn: var IrFunction) =
  ## LICM for pure arithmetic ops: hoist loop-invariant computations
  ## from loop bodies into the unique entry predecessor block, when
  ## every operand is available there (defined in a block dominating
  ## the entry pred, already hoisted in this pass, or a non-failing
  ## conversion of such a value) and every use is dominated by the
  ## entry pred. Memory ops, guards, and calls are never hoisted:
  ## their results can change across iterations or deopt.
  let nb = fn.blocks.len
  if nb <= 1:
    return
  let nv = int(fn.numValues)

  block:
    # Collect loop headers, innermost (latest startPc) first so outer
    # loops can hoist what inner loops moved into their bodies.
    var headers = initRawVec[int32]()
    for bi in 0 ..< nb:
      if fn.blocks.data[bi].isLoopHeader:
        headers.add(int32(bi))
    # Insertion sort by startPc descending (header counts are small).
    for i in 1 ..< headers.len:
      var j = i
      while j > 0 and
          fn.blocks.data[int(headers.data[j - 1])].startPc <
            fn.blocks.data[int(headers.data[j])].startPc:
        let tmp = headers.data[j - 1]
        headers.data[j - 1] = headers.data[j]
        headers.data[j] = tmp
        dec j

    let inLoop = cast[ptr UncheckedArray[bool]](
      alloc0(max(nb, 1) * sizeof(bool)))
    let hoisted = cast[ptr UncheckedArray[bool]](
      alloc0(max(nv, 1) * sizeof(bool)))
    let removed = cast[ptr UncheckedArray[bool]](
      alloc0(max(fn.insts.len, 1) * sizeof(bool)))
    if inLoop == nil or hoisted == nil or removed == nil:
      if inLoop != nil: dealloc(cast[pointer](inLoop))
      if hoisted != nil: dealloc(cast[pointer](hoisted))
      if removed != nil: dealloc(cast[pointer](removed))
      freeRawVec(headers)
      return

    template availableAt(v: int32, entryPred: int32): bool =
      block:
        var ok = false
        if v < 0:
          ok = true
        elif int(v) < nv and hoisted[int(v)]:
          ok = true
        elif int(v) < nv:
          let db = fn.valDefBlock.data[int(v)]
          if db >= 0 and not inLoop[int(db)] and
              blockDominates(addr fn, db, entryPred):
            ok = true
          elif db < 0:
            # Conversion result: available when its non-failing
            # conversion's base is available in a dominating block.
            let di = findDefInst(fn, v)
            if di >= 0:
              let defInst = fn.insts.data[int(di)]
              if defInst.op in {ioToBool, ioBoxDouble, ioBoxBool,
                  ioIntToBool, ioIntToDouble, ioBoxInt32} and
                  defInst.a >= 0 and int(defInst.a) < nv and
                  not hoisted[int(defInst.a)]:
                let bdb = fn.valDefBlock.data[int(defInst.a)]
                if bdb >= 0 and not inLoop[int(bdb)] and
                    blockDominates(addr fn, bdb, entryPred):
                  ok = true
        ok

    template usesDominatedBy(res: int32, entryPred: int32): bool =
      block:
        var ok = true
        for bi in 0 ..< nb:
          if not ok:
            break
          let b = addr fn.blocks.data[bi]
          for ii in 0 ..< b.insts.len:
            let uidx = b.insts.data[ii]
            let uinst = fn.insts.data[int(uidx)]
            var hit = uinst.a == res or uinst.b == res or
              (uinst.op == ioInlineGuard and uinst.thisVal > 0 and
                uinst.thisVal - 1 == res)
            if not hit and uinst.op in {ioCall, ioHostCall,
                ioInlineGuard, ioNewArray, ioBarrierDeopt,
                ioExtensionCall}:
              let off = int(uinst.aux)
              let cnt = int(uinst.aux2)
              for k in 0 ..< cnt:
                if fn.callArgs.data[off + k] == res:
                  hit = true
                  break
            if hit and not blockDominates(addr fn, entryPred, int32(bi)):
              ok = false
              break
        if ok:
          for i in 0 ..< fn.phiIns.len:
            if fn.phiIns.data[i].value == res and
                not blockDominates(addr fn, entryPred,
                  fn.phiIns.data[i].pred):
              ok = false
              break
        ok

    for hi in 0 ..< headers.len:
      let header = headers.data[hi]
      # Natural loop blocks via reverse reachability from backedges.
      for i in 0 ..< nb:
        inLoop[i] = false
      inLoop[int(header)] = true
      block:
        var work = initRawVec[int32]()
        let hb = addr fn.blocks.data[int(header)]
        for pi in 0 ..< hb.preds.len:
          let p = hb.preds.data[pi]
          if fn.blocks.data[int(p)].startPc > hb.startPc:
            work.add(p)
        while work.len > 0:
          let x = work.data[work.len - 1]
          work.len -= 1
          if x == header or inLoop[int(x)]:
            continue
          inLoop[int(x)] = true
          let xb = addr fn.blocks.data[int(x)]
          for pi in 0 ..< xb.preds.len:
            work.add(xb.preds.data[pi])
        freeRawVec(work)
      # Unique entry predecessor outside the loop, dominating header.
      var entryPred = -1'i32
      var entryCount = 0
      block:
        let hb = addr fn.blocks.data[int(header)]
        for pi in 0 ..< hb.preds.len:
          let p = hb.preds.data[pi]
          if not inLoop[int(p)]:
            entryPred = p
            inc entryCount
      if entryCount != 1 or entryPred == header or
          not blockDominates(addr fn, entryPred, header):
        continue
      # Fixpoint scan: hoist newly-eligible insts in discovery order.
      var movedAny = true
      while movedAny:
        movedAny = false
        for bi in 0 ..< nb:
          if not inLoop[bi]:
            continue
          let b = addr fn.blocks.data[bi]
          for ii in 0 ..< b.insts.len:
            let idx = b.insts.data[ii]
            let inst = fn.insts.data[int(idx)]
            if inst.result >= 0 and
                fn.valDefBlock.data[int(inst.result)] == entryPred:
              continue
            if inst.op == ioPhi or not isHoistableOp(inst.op) or
                inst.result < 0 or
                hasFailingGuardConv(fn, inst.result):
              continue
            if not availableAt(inst.a, entryPred):
              continue
            if not availableAt(inst.b, entryPred):
              continue
            if not usesDominatedBy(inst.result, entryPred):
              continue
            removed[int(idx)] = true
            hoisted[int(inst.result)] = true
            fn.valDefBlock.data[int(inst.result)] = entryPred
            # Insert before the entry pred's terminator (or at end).
            let eb = addr fn.blocks.data[int(entryPred)]
            var at = eb.insts.len
            if at > 0 and isTerminatorOp(
                fn.insts.data[int(eb.insts.data[at - 1])].op):
              dec at
            eb.insts.ensureCap(eb.insts.len + 1)
            if at < eb.insts.len:
              # Shift terminator right by one slot.
              let tail = eb.insts.data[at]
              eb.insts.add(tail)
              eb.insts.data[at] = idx
            else:
              eb.insts.add(idx)
            movedAny = true
      if movedAny:
        # Filter hoisted insts out of their original blocks. (The
        # entry pred block also gained entries above; filtering by
        # the removed set uniformly rebuilds every loop block.)
        for bi in 0 ..< nb:
          if not inLoop[bi]:
            continue
          let b = addr fn.blocks.data[bi]
          var write = 0
          for i in 0 ..< b.insts.len:
            let idx = b.insts.data[i]
            if removed[int(idx)] and int32(bi) != entryPred:
              continue
            b.insts.data[write] = idx
            inc write
          b.insts.len = write
    dealloc(cast[pointer](inLoop))
    dealloc(cast[pointer](hoisted))
    dealloc(cast[pointer](removed))
    freeRawVec(headers)

proc hoistConstants(fn: var IrFunction) =
  ## Constants have no operands; materialize them once in the entry block so
  ## loop bodies do not re-store the same immediate spill every iteration.
  if fn.blocks.len <= 1:
    return
  var hoisted = initRawVec[int32]()
  for bi in 1 ..< fn.blocks.len:
    let b = addr fn.blocks.data[bi]
    var write = 0
    for i in 0 ..< b.insts.len:
      let idx = b.insts.data[i]
      let inst = fn.insts.data[int(idx)]
      if inst.op == ioConst and not hasFailingGuardConv(fn, inst.result):
        hoisted.add(idx)
      else:
        b.insts.data[write] = idx
        inc write
    b.insts.len = write
  if hoisted.len == 0:
    freeRawVec(hoisted)
    return
  let eb = addr fn.blocks.data[int(fn.entryBlock)]
  # Preserve entry slots at the front of the entry block.
  var prefix = 0
  while prefix < eb.insts.len:
    let idx = eb.insts.data[prefix]
    if fn.insts.data[int(idx)].op == ioEntrySlot:
      inc prefix
    else:
      break
  let restCount = eb.insts.len - prefix
  var rebuilt = initRawVec[int32]()
  rebuilt.ensureCap(eb.insts.len + hoisted.len)
  for i in 0 ..< prefix:
    rebuilt.add(eb.insts.data[i])
  for i in 0 ..< hoisted.len:
    rebuilt.add(hoisted.data[i])
  for i in 0 ..< restCount:
    rebuilt.add(eb.insts.data[prefix + i])
  for i in 0 ..< hoisted.len:
    let r = fn.insts.data[int(hoisted.data[i])].result
    if r >= 0:
      fn.valDefBlock.data[int(r)] = fn.entryBlock
      fn.valDefPc.data[int(r)] = 0
  freeRawVec(eb.insts)
  eb.insts = rebuilt
  freeRawVec(hoisted)

# --------------------------------------------------------------------------
# Entry point
# --------------------------------------------------------------------------

type
  SccCtx = object
    fn: ptr IrFunction
    adjOff: ptr UncheckedArray[int32]
    adjEdge: ptr UncheckedArray[int32]
    disc: ptr UncheckedArray[int32]
    low: ptr UncheckedArray[int32]
    compId: ptr UncheckedArray[int32]
    onStack: ptr UncheckedArray[bool]
    stack: ptr UncheckedArray[int32]
    stackLen: int
    timer: int32
    compCount: int32

proc tarjanVisit(ctx: var SccCtx, v: int32) =
  let fn = ctx.fn
  let vi = int(v)
  ctx.disc[vi] = ctx.timer
  ctx.low[vi] = ctx.timer
  inc ctx.timer
  ctx.stack[ctx.stackLen] = v
  inc ctx.stackLen
  ctx.onStack[vi] = true
  let start = int(ctx.adjOff[vi])
  let finish = int(ctx.adjOff[vi + 1])
  for ei in start ..< finish:
    let w = ctx.adjEdge[ei]
    if w < 0 or int(w) >= int(fn.numValues):
      continue
    let wi = int(w)
    if ctx.disc[wi] < 0:
      tarjanVisit(ctx, w)
      if ctx.low[vi] > ctx.low[wi]:
        ctx.low[vi] = ctx.low[wi]
    elif ctx.onStack[wi]:
      if ctx.low[vi] > ctx.disc[wi]:
        ctx.low[vi] = ctx.disc[wi]
  if ctx.low[vi] == ctx.disc[vi]:
    while true:
      let w = ctx.stack[ctx.stackLen - 1]
      dec ctx.stackLen
      ctx.onStack[int(w)] = false
      ctx.compId[int(w)] = ctx.compCount
      if w == v:
        break
    inc ctx.compCount

proc blockDominates(fn: ptr IrFunction, a, b: int32): bool =
  if a == b:
    return true
  if a == fn.entryBlock:
    return true
  var cur = b
  var steps = 0
  while cur >= 0 and cur != fn.entryBlock and steps < 4096:
    let id = fn.blocks.data[int(cur)].idom
    if id < 0 or id == cur:
      return false
    cur = id
    if cur == a:
      return true
    inc steps
  false

proc isKnownStringValue(fn: ptr IrFunction,
    defInst: ptr UncheckedArray[int32], v: int32, depth: int): bool =
  if v < 0 or v >= int32(fn.numValues) or depth > 16:
    return false
  let di = defInst[int(v)]
  if di < 0:
    return false
  let inst = fn.insts.data[int(di)]
  case inst.op
  of ioConst:
    let raw = fromBits(inst.imm)
    isCell(raw) and kindOfCell(raw) == cellString
  of ioStringConcat, ioStringIndex, ioBuilderFreeze:
    true
  of ioMove:
    isKnownStringValue(fn, defInst, inst.a, depth + 1)
  of ioPhi:
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    if cnt == 0:
      return false
    for k in 0 ..< cnt:
      if not isKnownStringValue(fn, defInst, fn.phiIns.data[off + k].value,
          depth + 1):
        return false
    true
  else:
    false

proc tryLowerStringBuilderComp(fn: var IrFunction,
    defInst: ptr UncheckedArray[int32], members: var RawVec[int32],
    inComp: ptr UncheckedArray[bool], nv0: int): bool =
  if fn.inlineCount > 0 or members.len == 0:
    return false
  var phiMembers = 0
  var concatMembers = 0
  var entryCount = 0
  var initVal: int32 = optNoValue
  var initPred: int32 = -1
  for mi in 0 ..< members.len:
    let m = members.data[mi]
    if m < 0 or int(m) >= nv0:
      return false
    let di = defInst[int(m)]
    if di < 0:
      return false
    let inst = fn.insts.data[int(di)]
    if inst.op == ioPhi:
      inc phiMembers
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        let pred = fn.phiIns.data[off + k].pred
        let val = fn.phiIns.data[off + k].value
        if val < 0 or int(val) >= nv0 or not inComp[int(val)]:
          inc entryCount
          initVal = val
          initPred = pred
    elif inst.op == ioStringConcat:
      inc concatMembers
    else:
      return false
  if phiMembers == 0 or concatMembers == 0 or entryCount != 1:
    return false
  if initVal < 0 or initPred < 0 or int(initPred) >= fn.blocks.len:
    return false
  if int(initVal) >= nv0 or
      fn.valType.data[int(initVal)] != uint8(otTagged) or
      not isKnownStringValue(addr fn, defInst, initVal, 0):
    return false
  for mi in 0 ..< members.len:
    let m = members.data[mi]
    let di = defInst[int(m)]
    let inst = fn.insts.data[int(di)]
    if fn.valConvHead.data[int(m)] != optNoValue or
        fn.valType.data[int(m)] != uint8(otTagged):
      return false
    if inst.op == ioStringConcat:
      if inst.a < 0 or int(inst.a) >= nv0 or not inComp[int(inst.a)]:
        return false
      if inst.b < 0 or int(inst.b) >= nv0:
        return false
      if inComp[int(inst.b)]:
        return false
  # Dominance and use validation.
  for mi in 0 ..< members.len:
    let m = members.data[mi]
    let blk = fn.valDefBlock.data[int(m)]
    if blk < 0 or int(blk) >= fn.blocks.len:
      return false
    if blk == initPred or not blockDominates(addr fn, initPred, blk):
      return false
  let nBlocks = fn.blocks.len
  for bi in 0 ..< nBlocks:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      let inst = fn.insts.data[int(idx)]
      if inst.op == ioPhi:
        let r = inst.result
        if r >= 0 and int(r) < nv0 and inComp[int(r)]:
          continue
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let v = fn.phiIns.data[off + k].value
          if v >= 0 and int(v) < nv0 and inComp[int(v)]:
            return false
        continue
      if inst.op == ioStringConcat and inst.result >= 0 and
          int(inst.result) < nv0 and inComp[int(inst.result)]:
        continue
      if inst.op == ioGetLength and inst.a >= 0 and int(inst.a) < nv0 and
          inComp[int(inst.a)]:
        if inst.b >= 0 and int(inst.b) < nv0 and inComp[int(inst.b)]:
          return false
        if int32(bi) == initPred or not blockDominates(addr fn, initPred,
            int32(bi)):
          return false
        continue
      var hasMember = false
      if inst.a >= 0 and int(inst.a) < nv0 and inComp[int(inst.a)]:
        hasMember = true
      if inst.b >= 0 and int(inst.b) < nv0 and inComp[int(inst.b)]:
        hasMember = true
      if inst.op == ioInlineGuard and inst.thisVal > 0 and
          int(inst.thisVal - 1) < nv0 and inComp[int(inst.thisVal - 1)]:
        hasMember = true
      if inst.op == ioCall or inst.op == ioHostCall or
          inst.op == ioInlineGuard or inst.op == ioNewArray or
          inst.op == ioBarrierDeopt or inst.op == ioExtensionCall:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let v = fn.callArgs.data[off + k]
          if v >= 0 and int(v) < nv0 and inComp[int(v)]:
            hasMember = true
      if hasMember:
        if int32(bi) == initPred or not blockDominates(addr fn, initPred,
            int32(bi)):
          return false
  # Check initPred block has a terminator.
  if fn.blocks.data[int(initPred)].insts.len <= 0:
    return false
  let termIdx = fn.blocks.data[int(initPred)].insts.data[
    fn.blocks.data[int(initPred)].insts.len - 1]
  if not isTerminatorOp(fn.insts.data[int(termIdx)].op):
    return false

  # Transform.
  let defPc = fn.blocks.data[int(initPred)].endPc
  let B = newValue(fn, otBuilder, initPred, defPc)
  var newLists = cast[ptr UncheckedArray[RawVec[int32]]](
    alloc0(max(nBlocks, 1) * sizeof(RawVec[int32])))
  if newLists == nil:
    return false
  for bi in 0 ..< nBlocks:
    var outVec = initRawVec[int32]()
    let b = fn.blocks.data[bi]
    let oldLen = b.insts.len
    for ii in 0 ..< oldLen:
      let idx = b.insts.data[ii]
      var inst = fn.insts.data[int(idx)]
      if inst.op == ioPhi:
        if inst.result >= 0 and int(inst.result) < nv0 and
            inComp[int(inst.result)]:
          var dead = fn.insts.data[int(idx)]
          dead.op = ioNop
          dead.result = optNoValue
          fn.insts.data[int(idx)] = dead
          dec fn.blocks.data[bi].phiCount
          continue
        outVec.add(idx)
        continue
      if inst.op == ioStringConcat and inst.result >= 0 and
          int(inst.result) < nv0 and inComp[int(inst.result)]:
        inst.op = ioBuilderAppend
        inst.a = B
        inst.result = optNoValue
        inst.aux = optNoValue
        inst.aux2 = 0
        inst.nextConv = optNoValue
        inst.flags = 0
        fn.insts.data[int(idx)] = inst
        outVec.add(idx)
        continue
      if inst.op == ioGetLength and inst.a >= 0 and int(inst.a) < nv0 and
          inComp[int(inst.a)]:
        inst.op = ioBuilderLength
        inst.a = B
        fn.insts.data[int(idx)] = inst
        outVec.add(idx)
        continue
      var hasMember = false
      if inst.a >= 0 and int(inst.a) < nv0 and inComp[int(inst.a)]:
        hasMember = true
      if inst.b >= 0 and int(inst.b) < nv0 and inComp[int(inst.b)]:
        hasMember = true
      if inst.op == ioInlineGuard and inst.thisVal > 0 and
          int(inst.thisVal - 1) < nv0 and inComp[int(inst.thisVal - 1)]:
        hasMember = true
      var argStart = -1
      var argCnt = 0
      if inst.op == ioCall or inst.op == ioHostCall or
          inst.op == ioInlineGuard or inst.op == ioNewArray or
          inst.op == ioBarrierDeopt or inst.op == ioExtensionCall:
        argStart = int(inst.aux)
        argCnt = int(inst.aux2)
        for k in 0 ..< argCnt:
          let v = fn.callArgs.data[argStart + k]
          if v >= 0 and int(v) < nv0 and inComp[int(v)]:
            hasMember = true
      if hasMember:
        let fpc = inst.pc
        let F = newValue(fn, otTagged, int32(bi), fpc)
        let freezeInst = IrInst(op: ioBuilderFreeze, result: F, a: B,
          b: optNoValue, imm: 0, pc: fpc, resumePc: fpc, syncSlot: -1,
          site: -1, aux: optNoValue, aux2: 0, nextConv: optNoValue,
          flags: 0)
        let fIdx = int32(fn.insts.len)
        fn.insts.add(freezeInst)
        outVec.add(fIdx)
        if inst.a >= 0 and int(inst.a) < nv0 and inComp[int(inst.a)]:
          inst.a = F
        if inst.b >= 0 and int(inst.b) < nv0 and inComp[int(inst.b)]:
          inst.b = F
        if argStart >= 0:
          for k in 0 ..< argCnt:
            let v = fn.callArgs.data[argStart + k]
            if v >= 0 and int(v) < nv0 and inComp[int(v)]:
              fn.callArgs.data[argStart + k] = F
        fn.insts.data[int(idx)] = inst
      outVec.add(idx)
    freeRawVec(fn.blocks.data[bi].insts)
    newLists[bi] = outVec
  for bi in 0 ..< nBlocks:
    fn.blocks.data[bi].insts = newLists[bi]
  dealloc(cast[pointer](newLists))

  let builderInst = IrInst(op: ioBuilderNew, result: B, a: initVal,
    b: optNoValue, imm: 0, pc: defPc, resumePc: defPc, syncSlot: -1,
    site: -1, aux: optNoValue, aux2: 0, nextConv: optNoValue, flags: 0)
  let builderIdx = int32(fn.insts.len)
  fn.insts.add(builderInst)
  var pb = addr fn.blocks.data[int(initPred)].insts
  let oldLen = pb[].len
  let term = pb[].data[oldLen - 1]
  pb[].add(term)
  pb[].data[oldLen] = term
  pb[].data[oldLen - 1] = builderIdx

  if fn.slotMap != nil:
    let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
    for i in 0 ..< total:
      let v = fn.slotMap[i]
      if v >= 0 and int(v) < nv0 and inComp[int(v)]:
        fn.slotMap[i] = B
  true

proc foldIsNumberBoxes(fn: var IrFunction) =
  ## ioIsNumber on a numeric box (ioBoxInt32/ioBoxDouble of a typed
  ## numeric value) or on a number const is compile-time known.
  ## Replace with a bool const; the emitter folds branches on it,
  ## leaving the extension/double fallback path unreachable.
  let nInsts = fn.insts.len
  let nVals = int(fn.numValues)
  let defOf = cast[ptr UncheckedArray[int32]](
    alloc0(max(nVals, 1) * sizeof(int32)))
  for v in 0 ..< nVals:
    defOf[v] = optNoValue
  for i in 0 ..< nInsts:
    let r = fn.insts.data[i].result
    if r >= 0 and r < nVals:
      defOf[int(r)] = int32(i)
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = int(b.insts.data[ii])
      var inst = fn.insts.data[idx]
      if inst.op != ioIsNumber or inst.a < 0 or inst.a >= nVals:
        continue
      let di = defOf[int(inst.a)]
      if di < 0:
        continue
      var folded = -1
      case fn.insts.data[int(di)].op
      of ioBoxInt32, ioBoxDouble:
        folded = 1
      of ioBoxBool:
        folded = 0
      of ioConst:
        folded = if isNumber(fromBits(fn.insts.data[int(di)].imm)): 1
                 else: 0
      else:
        discard
      if folded >= 0:
        inst.op = ioConst
        inst.a = optNoValue
        inst.b = optNoValue
        inst.imm = uint64(folded)
        fn.insts.data[idx] = inst
  dealloc(cast[pointer](defOf))

proc foldConstantBranches(fn: var IrFunction) =
  ## Fold branches on constant bool values (notably `ioIsNumber` of a
  ## typed numeric SSA value folded to true) and remove the now
  ## unreachable fallback blocks. Keeps phi incoming lists, predecessor
  ## lists, block ids/valDefBlock, and loop-header flags consistent for
  ## emission and OSR.
  let n0 = fn.blocks.len
  let nv = int(fn.numValues)
  if n0 <= 0 or nv <= 0 or fn.insts.len <= 0:
    return
  let defOf = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  if defOf == nil:
    return
  for v in 0 ..< nv:
    defOf[v] = -1'i32
  for i in 0 ..< fn.insts.len:
    let r = fn.insts.data[i].result
    if r >= 0 and int(r) < nv:
      defOf[int(r)] = int32(i)
  var folded = false
  for bi in 0 ..< n0:
    let b = addr fn.blocks.data[bi]
    if b.insts.len == 0 or b.succCount < 1:
      continue
    let lastIdx = int(b.insts.data[b.insts.len - 1])
    var inst = fn.insts.data[lastIdx]
    if inst.op notin {ioBranchFalse, ioBranchTrue}:
      continue
    let cond = inst.a
    if cond < 0 or int(cond) >= nv:
      continue
    if fn.valType.data[int(cond)] != uint8(otBool):
      continue
    let di = int(defOf[int(cond)])
    if di < 0 or di >= fn.insts.len:
      continue
    let cdef = fn.insts.data[di]
    if cdef.op != ioConst:
      continue
    let truthy = cdef.imm != 0'u64
    var taken: int32 = -1
    case inst.op
    of ioBranchFalse:
      if truthy:
        if b.succCount >= 2:
          taken = b.succ[1]
      else:
        taken = b.succ[0]
    of ioBranchTrue:
      if truthy:
        taken = b.succ[0]
      elif b.succCount >= 2:
        taken = b.succ[1]
    else:
      discard
    if taken < 0:
      continue
    inst.op = ioJump
    inst.a = optNoValue
    inst.b = optNoValue
    inst.aux = taken
    inst.imm = 0
    fn.insts.data[lastIdx] = inst
    b.succ[0] = taken
    b.succCount = 1
    b.succ[1] = -1
    folded = true
  dealloc(cast[pointer](defOf))
  if not folded:
    return
  let reach = cast[ptr UncheckedArray[bool]](
    alloc0(max(n0, 1) * sizeof(bool)))
  let remap = cast[ptr UncheckedArray[int32]](
    alloc0(max(n0, 1) * sizeof(int32)))
  if reach == nil or remap == nil:
    if reach != nil: dealloc(cast[pointer](reach))
    if remap != nil: dealloc(cast[pointer](remap))
    return
  var work = initRawVec[int32]()
  reach[0] = true
  work.add(0)
  while work.len > 0:
    let x = work.data[work.len - 1]
    work.len -= 1
    let b = fn.blocks.data[int(x)]
    for s in 0 ..< int(b.succCount):
      let y = b.succ[s]
      if y >= 0 and int(y) < n0 and not reach[int(y)]:
        reach[int(y)] = true
        work.add(y)
  freeRawVec(work)
  var newN = 0
  for i in 0 ..< n0:
    if reach[i]:
      remap[i] = int32(newN)
      inc newN
    else:
      remap[i] = -1
  let oldId = cast[ptr UncheckedArray[int32]](
    alloc0(max(newN, 1) * sizeof(int32)))
  var newBlocks = initRawVec[IrBlock]()
  if oldId != nil:
    for i in 0 ..< n0:
      if not reach[i]:
        continue
      let ni = int(remap[i])
      oldId[ni] = int32(i)
      var copy = fn.blocks.data[i]
      copy.insts = initRawVec[int32]()
      copy.preds = initRawVec[int32]()
      for k in 0 ..< fn.blocks.data[i].insts.len:
        copy.insts.add(fn.blocks.data[i].insts.data[k])
      copy.id = int32(ni)
      copy.idom = -1
      copy.rpoIdx = -1
      copy.succCount = 0
      copy.succ[0] = -1
      copy.succ[1] = -1
      newBlocks.add(copy)
    # Remap successor ids against the reachable set.
    for ni in 0 ..< newN:
      let oldB = fn.blocks.data[int(oldId[ni])]
      let dst = addr newBlocks.data[ni]
      var sc = 0
      for s in 0 ..< int(oldB.succCount):
        let t = oldB.succ[s]
        if t >= 0 and int(t) < n0 and remap[int(t)] >= 0:
          if sc >= 2: break
          dst.succ[sc] = remap[int(t)]
          inc sc
      dst.succCount = int32(sc)
    # Rebuild predecessor lists from the new edges.
    for ni in 0 ..< newN:
      let dst = newBlocks.data[ni]
      for s in 0 ..< int(dst.succCount):
        let t = int(dst.succ[s])
        if t >= 0 and t < newN:
          newBlocks.data[t].preds.add(int32(ni))
    # Compact phi incoming entries to surviving predecessor edges.
    var newPhiIns = initRawVec[PhiIncoming]()
    for ni in 0 ..< newN:
      let oldBi = int(oldId[ni])
      let copy = addr newBlocks.data[ni]
      for k in 0 ..< copy.insts.len:
        let idx = int(copy.insts.data[k])
        var inst = fn.insts.data[idx]
        if inst.op != ioPhi:
          continue
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        let newOff = newPhiIns.len
        var kept = 0
        for pi in 0 ..< cnt:
          if off + pi < 0 or off + pi >= fn.phiIns.len:
            continue
          let inc = fn.phiIns.data[off + pi]
          if inc.pred < 0 or int(inc.pred) >= n0 or
              remap[int(inc.pred)] < 0:
            continue
          let pb = fn.blocks.data[int(inc.pred)]
          var edgeLive = false
          for s in 0 ..< int(pb.succCount):
            if pb.succ[s] == int32(oldBi):
              edgeLive = true
              break
          if not edgeLive:
            continue
          newPhiIns.add(PhiIncoming(pred: remap[int(inc.pred)],
            value: inc.value))
          inc kept
        inst.aux = int32(newOff)
        inst.aux2 = int32(kept)
        fn.insts.data[idx] = inst
    for ni in 0 ..< newN:
      newBlocks.data[ni].isLoopHeader = false
    for ni in 0 ..< newN:
      let b = newBlocks.data[ni]
      for pi in 0 ..< b.preds.len:
        let p = b.preds.data[pi]
        if p >= 0 and int(p) < newN and
            newBlocks.data[int(p)].startPc > b.startPc:
          newBlocks.data[ni].isLoopHeader = true
    # Replace blocks; old blocks' RawVec storage is released here.
    for i in 0 ..< n0:
      freeRawVec(fn.blocks.data[i].insts)
      freeRawVec(fn.blocks.data[i].preds)
    freeRawVec(fn.blocks)
    fn.blocks = newBlocks
    fn.entryBlock = 0
    freeRawVec(fn.phiIns)
    fn.phiIns = newPhiIns
    for ni in 0 ..< newN:
      let b = fn.blocks.data[ni]
      for k in 0 ..< b.insts.len:
        var inst = fn.insts.data[int(b.insts.data[k])]
        if inst.op in {ioJump, ioBranchFalse, ioBranchTrue}:
          let oldT = int(inst.aux)
          if oldT >= 0 and oldT < n0 and remap[oldT] >= 0:
            inst.aux = remap[oldT]
            fn.insts.data[int(b.insts.data[k])] = inst
        if inst.result >= 0 and int(inst.result) < nv:
          fn.valDefBlock.data[int(inst.result)] = int32(ni)
  if oldId != nil:
    dealloc(cast[pointer](oldId))
  dealloc(cast[pointer](reach))
  dealloc(cast[pointer](remap))

proc collapseTrivialPhis(fn: var IrFunction) =
  ## Replace single-incoming phis of matching type with their incoming
  ## value when no conversion chain is attached to the phi result.
  ## Later DCE removes the now-dead phi instructions. Rewrites operands,
  ## phi edges, call arguments, and snapshot slot maps through aliases.
  let nv = int(fn.numValues)
  if nv <= 0:
    return
  let alias = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  if alias == nil:
    return
  for v in 0 ..< nv:
    alias[v] = int32(v)
  var changed = false
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for pi in 0 ..< int(b.phiCount):
      let phi = fn.insts.data[int(b.insts.data[pi])]
      if phi.op != ioPhi or phi.result < 0 or int(phi.result) >= nv:
        continue
      if phi.aux2 != 1:
        continue
      let off = int(phi.aux)
      if off < 0 or off >= fn.phiIns.len:
        continue
      let inc = fn.phiIns.data[off].value
      if inc < 0 or int(inc) >= nv:
        continue
      let res = int(phi.result)
      let src = foldResolve(alias, inc, nv)
      if src == int32(res) or src < 0 or int(src) >= nv:
        continue
      if fn.valType.data[res] != fn.valType.data[int(src)]:
        continue
      if fn.valConvHead.data[res] != optNoValue or
          fn.valConvTail.data[res] != optNoValue:
        continue
      # Avoid aliasing a value that still resolves back to the phi.
      if foldResolve(alias, src, nv) == int32(res):
        continue
      alias[res] = src
      changed = true
  if changed:
    for i in 0 ..< fn.insts.len:
      var inst = fn.insts.data[i]
      if inst.op == ioPhi:
        continue
      if inst.a >= 0:
        inst.a = foldResolve(alias, inst.a, nv)
      if inst.b >= 0:
        inst.b = foldResolve(alias, inst.b, nv)
      if inst.op == ioArraySet and inst.aux >= 0:
        inst.aux = foldResolve(alias, inst.aux, nv)
      if inst.op == ioDefineAccessor:
        if inst.aux >= 0:
          inst.aux = foldResolve(alias, inst.aux, nv)
        if inst.aux2 >= 0:
          inst.aux2 = foldResolve(alias, inst.aux2, nv)
      if inst.op == ioInlineGuard and inst.thisVal > 0:
        let tv = foldResolve(alias, inst.thisVal - 1, nv)
        if tv >= 0:
          inst.thisVal = tv + 1
      fn.insts.data[i] = inst
    for k in 0 ..< fn.phiIns.len:
      let v = fn.phiIns.data[k].value
      if v >= 0:
        fn.phiIns.data[k].value = foldResolve(alias, v, nv)
    for k in 0 ..< fn.callArgs.len:
      let v = fn.callArgs.data[k]
      if v >= 0:
        fn.callArgs.data[k] = foldResolve(alias, v, nv)
    if fn.slotMap != nil:
      let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
      for i in 0 ..< total:
        let v = fn.slotMap[i]
        if v >= 0:
          fn.slotMap[i] = foldResolve(alias, v, nv)
  dealloc(cast[pointer](alias))

proc bypassPhiIncomingOf(fn: ptr IrFunction, inst: IrInst,
    pred: int32): int32 =
  let off = int(inst.aux)
  let cnt = int(inst.aux2)
  for k in 0 ..< cnt:
    if off + k >= 0 and off + k < fn.phiIns.len and
        fn.phiIns.data[off + k].pred == pred:
      return fn.phiIns.data[off + k].value
  -1'i32

proc bypassTrivialBlocks(fn: var IrFunction) =
  ## Redirect edges around blocks holding only phis and a final ioJump:
  ## each predecessor flows directly into the successor, with successor
  ## phi incomings rewritten through the bypassed block's phis (one
  ## entry expansion per bypassed predecessor). This removes chains of
  ## phi-to-phi spill copies and empty jump blocks in merge-heavy loops
  ## (e.g. fizzbuzz's counter merge blocks). The bypassed block keeps
  ## its ioJump as dead code with no predecessors. Phi results must be
  ## used solely as successor phi incomings from this block, carry no
  ## conversion chain, and appear in no snapshot slot map.
  let nb = fn.blocks.len
  let nv = int(fn.numValues)
  if nb <= 2 or nv <= 0:
    return
  var progress = true
  while progress:
    progress = false
    for bi in 0 ..< nb:
      let b = fn.blocks.data[bi]
      if int32(bi) == fn.entryBlock or b.isLoopHeader:
        continue
      if b.insts.len != int(b.phiCount) + 1 or b.insts.len == 0:
        continue
      let jumpIdx = b.insts.data[b.insts.len - 1]
      let jumpInst = fn.insts.data[int(jumpIdx)]
      if jumpInst.op != ioJump:
        continue
      var shapeOk = true
      for j in 0 ..< int(b.phiCount):
        if fn.insts.data[int(b.insts.data[j])].op != ioPhi:
          shapeOk = false
          break
      if not shapeOk:
        continue
      let succId = jumpInst.aux
      if succId < 0 or int(succId) >= nb or succId == int32(bi):
        continue
      let succ = fn.blocks.data[int(succId)]
      if b.preds.len == 0:
        continue
      var predsOfB = initRawVec[int32]()
      for pi in 0 ..< b.preds.len:
        predsOfB.add(b.preds.data[pi])
      # A predecessor that already edges directly to the successor
      # would end up with both edges merged into the successor:
      # its branch emission then sees succCount == 1 (and phi edge
      # copies cannot distinguish the two edges by predecessor).
      # Decline the bypass for such blocks.
      var predDirectSucc = false
      block:
        let sp = fn.blocks.data[int(succId)].preds
        for pi in 0 ..< predsOfB.len:
          let p = predsOfB.data[pi]
          if p == succId:
            predDirectSucc = true
            break
          for qi in 0 ..< sp.len:
            if sp.data[qi] == p:
              predDirectSucc = true
              break
          if predDirectSucc:
            break
      if predDirectSucc:
        freeRawVec(predsOfB)
        continue
      # Validate bypass phi results.
      var bad = false
      for j in 0 ..< int(b.phiCount):
        let phi = fn.insts.data[int(b.insts.data[j])]
        let r = phi.result
        if r < 0 or int(r) >= nv or
            fn.valConvHead.data[int(r)] != optNoValue or
            fn.valConvTail.data[int(r)] != optNoValue or
            fn.valDefBlock.data[int(r)] != int32(bi):
          bad = true
          break
        # Every use must be a successor phi incoming from this block.
        for bj in 0 ..< nb:
          if bad:
            break
          if bj == bi:
            continue
          let bb = fn.blocks.data[bj]
          for uii in int(bb.phiCount) ..< bb.insts.len:
            let u = fn.insts.data[int(bb.insts.data[uii])]
            var usedHere = u.a == r or u.b == r
            if u.op == ioArraySet and u.aux == r:
              usedHere = true
            if u.op == ioDefineAccessor and (u.aux == r or u.aux2 == r):
              usedHere = true
            if u.op in {ioHostCall, ioCall, ioInlineGuard, ioNewArray,
                ioBarrierDeopt, ioExtensionCall}:
              let aOff = int(u.aux)
              let aCnt = int(u.aux2)
              for k in 0 ..< aCnt:
                if aOff + k >= 0 and aOff + k < fn.callArgs.len and
                    fn.callArgs.data[aOff + k] == r:
                  usedHere = true
                  break
            if u.op == ioInlineGuard and u.thisVal > 0 and
                u.thisVal - 1 == r:
              usedHere = true
            if usedHere:
              bad = true
              break
        if bad:
          break
        for bj in 0 ..< nb:
          if bad:
            break
          let bb = fn.blocks.data[bj]
          for pj in 0 ..< int(bb.phiCount):
            let pInst = fn.insts.data[int(bb.insts.data[pj])]
            let off = int(pInst.aux)
            let cnt = int(pInst.aux2)
            for k in 0 ..< cnt:
              if off + k >= 0 and off + k < fn.phiIns.len and
                  fn.phiIns.data[off + k].value == r and
                  not (int32(bj) == succId and
                    fn.phiIns.data[off + k].pred == int32(bi)):
                bad = true
                break
            if bad:
              break
        if bad:
          break
        if fn.slotMap != nil and fn.frameSize > 0:
          let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
          for i in 0 ..< total:
            if fn.slotMap[i] == r:
              bad = true
              break
        if bad:
          break
      if bad:
        freeRawVec(predsOfB)
        continue
      # Validate successor phi type agreement for expanded edges.
      for pj in 0 ..< int(succ.phiCount):
        if bad:
          break
        let sPhi = fn.insts.data[int(succ.insts.data[pj])]
        let off = int(sPhi.aux)
        let cnt = int(sPhi.aux2)
        for k in 0 ..< cnt:
          if off + k < 0 or off + k >= fn.phiIns.len:
            continue
          let e = fn.phiIns.data[off + k]
          if e.pred != int32(bi):
            continue
          var bPhiIdx = -1
          for j in 0 ..< int(b.phiCount):
            if fn.insts.data[int(b.insts.data[j])].result == e.value:
              bPhiIdx = j
              break
          if bPhiIdx < 0:
            continue
          let bPhi = fn.insts.data[int(b.insts.data[bPhiIdx])]
          for pi in 0 ..< predsOfB.len:
            let inc = bypassPhiIncomingOf(addr fn, bPhi, predsOfB.data[pi])
            if inc < 0 or int(inc) >= nv or
                fn.valType.data[int(inc)] !=
                  fn.valType.data[int(sPhi.result)]:
              bad = true
              break
          if bad:
            break
      if bad:
        freeRawVec(predsOfB)
        continue
      # Rebuild phiIns with successor entries expanded per predecessor.
      var newIns = initRawVec[PhiIncoming]()
      for bj in 0 ..< nb:
        let bb = fn.blocks.data[bj]
        for pj in 0 ..< int(bb.phiCount):
          let pIdx = bb.insts.data[pj]
          var pInst = fn.insts.data[int(pIdx)]
          let oldOff = int(pInst.aux)
          let oldCnt = int(pInst.aux2)
          pInst.aux = int32(newIns.len)
          var added = 0
          for k in 0 ..< oldCnt:
            if oldOff + k < 0 or oldOff + k >= fn.phiIns.len:
              continue
            let e = fn.phiIns.data[oldOff + k]
            if int32(bj) == succId and e.pred == int32(bi):
              var bPhi: IrInst
              var isBPhi = false
              for j in 0 ..< int(b.phiCount):
                let cand = fn.insts.data[int(b.insts.data[j])]
                if cand.result == e.value:
                  bPhi = cand
                  isBPhi = true
                  break
              for pi in 0 ..< predsOfB.len:
                let v = if isBPhi:
                  bypassPhiIncomingOf(addr fn, bPhi, predsOfB.data[pi]) else: e.value
                newIns.add(PhiIncoming(pred: predsOfB.data[pi], value: v))
                inc added
            else:
              newIns.add(e)
              inc added
          pInst.aux2 = int32(added)
          fn.insts.data[int(pIdx)] = pInst
          if int32(bj) == succId:
            # Subsequent phis of the successor still read old ranges
            # from fn.phiIns (not yet replaced), which is intact here.
            discard
      freeRawVec(fn.phiIns)
      fn.phiIns = newIns
      # Redirect predecessor edges to the successor.
      for pi in 0 ..< predsOfB.len:
        let p = predsOfB.data[pi]
        # Emission follows terminator aux targets, not succ arrays:
        # retarget taken/jump terminators from this block to succ.
        # (Branch fallthrough edges follow succ and need no rewrite.)
        let pb0 = fn.blocks.data[int(p)]
        if pb0.insts.len > 0:
          let tIdx = pb0.insts.data[pb0.insts.len - 1]
          var tInst = fn.insts.data[int(tIdx)]
          if tInst.op in {ioJump, ioBranchFalse, ioBranchTrue} and
              tInst.aux == int32(bi):
            tInst.aux = succId
            fn.insts.data[int(tIdx)] = tInst
        var pb = fn.blocks.data[int(p)]
        var dup = false
        for s in 0 ..< int(pb.succCount):
          if pb.succ[s] == succId:
            dup = true
            break
        if dup:
          var w = 0
          for s in 0 ..< int(pb.succCount):
            if pb.succ[s] != int32(bi):
              pb.succ[w] = pb.succ[s]
              inc w
          pb.succCount = int32(w)
        else:
          for s in 0 ..< int(pb.succCount):
            if pb.succ[s] == int32(bi):
              pb.succ[s] = succId
        fn.blocks.data[int(p)] = pb
      var sb = fn.blocks.data[int(succId)]
      var wi = 0
      for pi in 0 ..< sb.preds.len:
        if sb.preds.data[pi] != int32(bi):
          sb.preds.data[wi] = sb.preds.data[pi]
          inc wi
      sb.preds.len = wi
      for pi in 0 ..< predsOfB.len:
        let p = predsOfB.data[pi]
        var present = false
        for qi in 0 ..< sb.preds.len:
          if sb.preds.data[qi] == p:
            present = true
            break
        if not present:
          sb.preds.add(p)
      fn.blocks.data[int(succId)] = sb
      # Bypassed block keeps only its jump, no predecessors or phis.
      var bb = fn.blocks.data[bi]
      for j in 0 ..< int(bb.phiCount):
        let r = fn.insts.data[int(bb.insts.data[j])].result
        if r >= 0 and int(r) < nv:
          fn.valDefBlock.data[int(r)] = -1
      bb.insts.data[0] = jumpIdx
      bb.insts.len = 1
      bb.phiCount = 0
      bb.preds.len = 0
      fn.blocks.data[bi] = bb
      freeRawVec(predsOfB)
      progress = true
      break

proc domDominates(fn: ptr IrFunction, d, b: int32): bool =
  var x = b
  var steps = 0
  while x >= 0 and steps <= fn.blocks.len:
    if x == d:
      return true
    x = fn.blocks.data[int(x)].idom
    inc steps
  false

proc domNcd(fn: ptr IrFunction, a, b: int32): int32 =
  # Nearest common dominator (Cooper-Harvey-Kennedy intersect over
  # the precomputed idom/rpoIdx fields).
  var x = a
  var y = b
  var steps = 0
  while x != y and x >= 0 and y >= 0 and steps <= 2 * fn.blocks.len:
    while y >= 0 and
        fn.blocks.data[int(y)].rpoIdx > fn.blocks.data[int(x)].rpoIdx:
      y = fn.blocks.data[int(y)].idom
    while x >= 0 and
        fn.blocks.data[int(x)].rpoIdx > fn.blocks.data[int(y)].rpoIdx:
      x = fn.blocks.data[int(x)].idom
    inc steps
  if x == y: x else: -1

proc convOwnerBlock(fn: ptr IrFunction,
    defOf: ptr UncheckedArray[int32], nv: int, v0: int32): int32 =
  ## Definition block of the ultimate source behind a conversion
  ## chain owner (chases conversion defs to the plain SSA value).
  var v = v0
  var steps = 0
  while v >= 0 and v < nv and steps < 128:
    let di = defOf[int(v)]
    if di < 0:
      return -1
    let dop = fn.insts.data[int(di)].op
    if dop in {ioBoxInt32, ioBoxDouble, ioBoxBool, ioIntToDouble,
        ioIntToBool, ioToBool, ioGuardNumber, ioGuardBool,
        ioGuardInt32, ioGuardInt32D, ioBoxUInt32, ioUIntToDouble,
        ioUIntToInt32, ioIntToUInt32, ioGuardUInt32, ioGuardUInt32D}:
      v = fn.insts.data[int(di)].a
      inc steps
    else:
      break
  if v < 0 or v >= nv:
    return -1
  fn.valDefBlock.data[int(v)]

proc sinkConversions(fn: var IrFunction) =
  ## Sink non-failing conversions (boxes, int-to-double,
  ## truthiness) from their source definition block to the
  ## nearest common dominator of all use blocks. Chains emit at
  ## the definition block on every path through it; sinking
  ## avoids executing conversions on paths that never consume
  ## them (exit-only conversions of loop-header phis). Failing
  ## guards stay put: their deopt snapshots key to the def pc.
  if fn.slotMap == nil:
    return
  let nb = fn.blocks.len
  let nv = int(fn.numValues)
  if nb < 2 or nv < 1:
    return
  let words = (nb + 63) div 64
  let entryBlk = fn.entryBlock
  template cleanupSink(): untyped =
    dealloc(cast[pointer](defOf))
    dealloc(cast[pointer](convOf))
    dealloc(cast[pointer](convOwner))
    dealloc(cast[pointer](useMask))
    dealloc(cast[pointer](slotMask))
    dealloc(cast[pointer](slotBad))
    dealloc(cast[pointer](blockOfPc))
    dealloc(cast[pointer](convTarget))
  let defOf = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let convOf = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let convOwner = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let useMask = cast[ptr UncheckedArray[uint64]](
    alloc0(max(nv * words, 1) * sizeof(uint64)))
  let slotMask = cast[ptr UncheckedArray[uint64]](
    alloc0(max(nv * words, 1) * sizeof(uint64)))
  let slotBad = cast[ptr UncheckedArray[bool]](
    alloc0(max(nv, 1) * sizeof(bool)))
  let convTarget = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  for v in 0 ..< nv:
    defOf[v] = optNoValue
    convOf[v] = optNoValue
    convOwner[v] = optNoValue
    convTarget[v] = -1
  for i in 0 ..< fn.insts.len:
    let r = fn.insts.data[i].result
    if r >= 0 and r < nv:
      defOf[int(r)] = int32(i)
  # Index conversion insts by result; record chain owner value.
  for v in 0 ..< nv:
    var c = fn.valConvHead.data[v]
    while c != optNoValue:
      let res = fn.insts.data[int(c)].result
      if res >= 0 and res < nv:
        convOf[int(res)] = c
        convOwner[int(res)] = int32(v)
      c = fn.insts.data[int(c)].nextConv
  template markUse(v: int32, blk: int32) =
    if v >= 0 and v < nv and blk >= 0 and blk < nb:
      useMask[int(v) * words + (int(blk) shr 6)] =
        useMask[int(v) * words + (int(blk) shr 6)] or
        (1'u64 shl (int(blk) and 63))
  # Use blocks from block instructions (phi edges attribute the
  # use to the predecessor block).
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[ii])]
      if inst.op == ioPhi:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let inc = fn.phiIns.data[off + k]
          markUse(inc.value, inc.pred)
        continue
      markUse(inst.a, int32(bi))
      markUse(inst.b, int32(bi))
      if inst.op == ioArraySet:
        markUse(inst.aux, int32(bi))
      if inst.op == ioDefineAccessor and inst.aux2 >= 0:
        markUse(inst.aux2, int32(bi))
      if inst.op in {ioHostCall, ioCall, ioInlineGuard, ioNewArray,
          ioBarrierDeopt, ioExtensionCall}:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          if off + k >= 0 and off + k < fn.callArgs.len:
            markUse(fn.callArgs.data[off + k], int32(bi))
      if inst.op == ioInlineGuard and inst.thisVal > 0:
        markUse(inst.thisVal - 1, int32(bi))
  # Conversion operands are consumed at the chain owner block.
  for res in 0 ..< nv:
    let ci = convOf[res]
    if ci >= 0:
      let ob = convOwnerBlock(addr fn, defOf, nv, convOwner[res])
      if ob >= 0:
        markUse(fn.insts.data[int(ci)].a, ob)
  # Snapshot-slot references per value, by containing block.
  let npc = int(fn.instrCount) + 1
  let blockOfPc = cast[ptr UncheckedArray[int32]](
    alloc0(max(npc, 1) * sizeof(int32)))
  for i in 0 ..< npc:
    blockOfPc[i] = -1
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    var pc = int(b.startPc)
    while pc <= int(b.endPc) and pc < npc:
      if pc >= 0:
        blockOfPc[pc] = int32(bi)
      inc pc
  let frameSizeI = int(fn.frameSize)
  if frameSizeI > 0:
    for pc in 0 ..< npc:
      let rowBlk = blockOfPc[pc]
      for slot in 0 ..< frameSizeI:
        let v = fn.slotMap[pc * frameSizeI + slot]
        if v >= 0 and v < nv:
          if rowBlk < 0:
            slotBad[int(v)] = true
          else:
            slotMask[int(v) * words + (int(rowBlk) shr 6)] =
              slotMask[int(v) * words + (int(rowBlk) shr 6)] or
              (1'u64 shl (int(rowBlk) and 63))
  # Decide targets in ascending result order (operands precede
  # dependents, so segment order stays topological).
  for res in 0 ..< nv:
    let ci = convOf[res]
    if ci < 0:
      continue
    let cop = fn.insts.data[int(ci)].op
    if cop notin {ioBoxInt32, ioBoxDouble, ioBoxBool, ioIntToDouble,
        ioIntToBool, ioToBool, ioBoxUInt32, ioUIntToDouble,
        ioUIntToInt32, ioIntToUInt32}:
      continue
    let ownerBlk = convOwnerBlock(addr fn, defOf, nv, convOwner[res])
    if ownerBlk < 0:
      continue
    var dst: int32 = -1
    var haveUse = false
    for bi in 0 ..< nb:
      if (useMask[res * words + (bi shr 6)] and
          (1'u64 shl (bi and 63))) != 0:
        if not haveUse:
          dst = int32(bi)
          haveUse = true
        else:
          dst = domNcd(addr fn, dst, int32(bi))
          if dst < 0:
            break
    if not haveUse or dst < 0 or dst == ownerBlk or
        dst == entryBlk or slotBad[res]:
      continue
    # Snapshot references must lie in blocks dominated by dst
    # (dst executes before any snapshot reading the spill).
    var ok = true
    for bi in 0 ..< nb:
      if (slotMask[res * words + (bi shr 6)] and
          (1'u64 shl (bi and 63))) != 0 and
          not domDominates(addr fn, dst, int32(bi)):
        ok = false
        break
    if not ok:
      continue
    # Unlink from the owner chain.
    let ov = convOwner[res]
    var prev: int32 = optNoValue
    var c = fn.valConvHead.data[int(ov)]
    while c != optNoValue and c != ci:
      prev = c
      c = fn.insts.data[int(c)].nextConv
    if c != ci:
      continue
    let nxt = fn.insts.data[int(ci)].nextConv
    if prev == optNoValue:
      fn.valConvHead.data[int(ov)] = nxt
    else:
      fn.insts.data[int(prev)].nextConv = nxt
    if fn.valConvTail.data[int(ov)] == ci:
      fn.valConvTail.data[int(ov)] = prev
    fn.insts.data[int(ci)].nextConv = optNoValue
    convTarget[res] = dst
  # Insert sunk conversion segments after each block's phi prefix.
  for bi in 0 ..< fn.blocks.len:
    var seg = initRawVec[int32]()
    for res in 0 ..< nv:
      if convTarget[res] == int32(bi):
        seg.add(convOf[res])
    if seg.len == 0:
      freeRawVec(seg)
      continue
    var old = fn.blocks.data[bi].insts
    var merged = initRawVec[int32]()
    # Phis lead every block (the phiCount prefix is load-bearing
    # for edge emission); the segment follows them.
    let phiN = int(fn.blocks.data[bi].phiCount)
    for k in 0 ..< min(phiN, old.len):
      merged.add(old.data[k])
    for k in 0 ..< seg.len:
      merged.add(seg.data[k])
    for k in phiN ..< old.len:
      merged.add(old.data[k])
    freeRawVec(seg)
    freeRawVec(old)
    fn.blocks.data[bi].insts = merged
  cleanupSink()

proc lowerStringBuilders(fn: var IrFunction) =
  let nv = int(fn.numValues)
  if nv <= 0 or fn.inlineCount > 0:
    return
  let defInst = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let edgeCount = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  if defInst == nil or edgeCount == nil:
    if defInst != nil: dealloc(cast[pointer](defInst))
    if edgeCount != nil: dealloc(cast[pointer](edgeCount))
    return
  for i in 0 ..< nv:
    defInst[i] = -1
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let i = b.insts.data[ii]
      let inst = fn.insts.data[int(i)]
      if inst.result >= 0 and int(inst.result) < nv:
        defInst[int(inst.result)] = i
      if inst.op == ioPhi:
        if inst.result >= 0 and int(inst.result) < nv:
          edgeCount[int(inst.result)] += int32(inst.aux2)
      elif inst.op == ioStringConcat:
        if inst.result >= 0 and int(inst.result) < nv:
          if inst.a >= 0 and int(inst.a) < nv: inc edgeCount[int(inst.result)]
          if inst.b >= 0 and int(inst.b) < nv: inc edgeCount[int(inst.result)]
  var totalEdges: int32 = 0
  for i in 0 ..< nv:
    totalEdges += edgeCount[i]
  let adjOff = cast[ptr UncheckedArray[int32]](
    alloc0((nv + 1) * sizeof(int32)))
  let adjEdge = cast[ptr UncheckedArray[int32]](
    alloc0(max(totalEdges, 1) * sizeof(int32)))
  let disc = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let low = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let compId = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let onStack = cast[ptr UncheckedArray[bool]](
    alloc0(max(nv, 1) * sizeof(bool)))
  let stack = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  if adjOff == nil or adjEdge == nil or disc == nil or low == nil or
      compId == nil or onStack == nil or stack == nil:
    if defInst != nil: dealloc(cast[pointer](defInst))
    if edgeCount != nil: dealloc(cast[pointer](edgeCount))
    if adjOff != nil: dealloc(cast[pointer](adjOff))
    if adjEdge != nil: dealloc(cast[pointer](adjEdge))
    if disc != nil: dealloc(cast[pointer](disc))
    if low != nil: dealloc(cast[pointer](low))
    if compId != nil: dealloc(cast[pointer](compId))
    if onStack != nil: dealloc(cast[pointer](onStack))
    if stack != nil: dealloc(cast[pointer](stack))
    return
  var acc: int32 = 0
  for i in 0 ..< nv:
    adjOff[i] = acc
    acc += edgeCount[i]
  adjOff[nv] = acc
  for i in 0 ..< nv:
    edgeCount[i] = adjOff[i]
    disc[i] = -1
    compId[i] = -1
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[ii])]
      if inst.result < 0 or int(inst.result) >= nv:
        continue
      let ri = int(inst.result)
      if inst.op == ioPhi:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let v = fn.phiIns.data[off + k].value
          if v >= 0 and int(v) < nv:
            adjEdge[int(edgeCount[ri])] = v
            inc edgeCount[ri]
      elif inst.op == ioStringConcat:
        if inst.a >= 0 and int(inst.a) < nv:
          adjEdge[int(edgeCount[ri])] = inst.a
          inc edgeCount[ri]
        if inst.b >= 0 and int(inst.b) < nv:
          adjEdge[int(edgeCount[ri])] = inst.b
          inc edgeCount[ri]
  var ctx = SccCtx(fn: addr fn, adjOff: adjOff, adjEdge: adjEdge,
    disc: disc, low: low, compId: compId, onStack: onStack, stack: stack,
    stackLen: 0, timer: 0, compCount: 0)
  for v in 0 ..< nv:
    if disc[v] < 0:
      tarjanVisit(ctx, int32(v))
  let inComp = cast[ptr UncheckedArray[bool]](
    alloc0(max(nv, 1) * sizeof(bool)))
  var members = initRawVec[int32]()
  var transformed = 0
  if inComp != nil:
    for c in 0 ..< int(ctx.compCount):
      members.len = 0
      for v in 0 ..< nv:
        if compId[v] == int32(c):
          members.add(int32(v))
      if members.len < 2:
        continue
      var hasPhi = false
      var hasConcat = false
      for mi in 0 ..< members.len:
        let m = members.data[mi]
        let di = defInst[int(m)]
        if di < 0:
          continue
        let op = fn.insts.data[int(di)].op
        if op == ioPhi: hasPhi = true
        elif op == ioStringConcat: hasConcat = true
      if not hasPhi or not hasConcat:
        continue
      for mi in 0 ..< members.len:
        inComp[int(members.data[mi])] = true
      # Absorb alias phis whose incoming values are all builder members
      # (compound assignment can leave duplicate slot-sync phis outside
      # the accumulator SCC).
      var grew = true
      while grew:
        grew = false
        for bi in 0 ..< fn.blocks.len:
          let b = fn.blocks.data[bi]
          for ii in 0 ..< b.insts.len:
            let inst = fn.insts.data[int(b.insts.data[ii])]
            if inst.op != ioPhi:
              continue
            let r = inst.result
            if r < 0 or int(r) >= nv or inComp[int(r)]:
              continue
            let off = int(inst.aux)
            let cnt = int(inst.aux2)
            if cnt == 0:
              continue
            var allIn = true
            for k in 0 ..< cnt:
              let v = fn.phiIns.data[off + k].value
              if v < 0 or int(v) >= nv or not inComp[int(v)]:
                allIn = false
                break
            if allIn:
              inComp[int(r)] = true
              members.add(r)
              grew = true
      if tryLowerStringBuilderComp(fn, defInst, members, inComp, nv):
        inc transformed
      for mi in 0 ..< members.len:
        inComp[int(members.data[mi])] = false
    if transformed > 0:
      when defined(features.vancode.jitLog):
        stderr.writeLine("opt builders lowered cb=" & $fn.cb.id & " count=" &
          $transformed)
  if inComp != nil: dealloc(cast[pointer](inComp))
  freeRawVec(members)
  dealloc(cast[pointer](defInst))
  dealloc(cast[pointer](edgeCount))
  dealloc(cast[pointer](adjOff))
  dealloc(cast[pointer](adjEdge))
  dealloc(cast[pointer](disc))
  dealloc(cast[pointer](low))
  dealloc(cast[pointer](compId))
  dealloc(cast[pointer](onStack))
  dealloc(cast[pointer](stack))

proc defIdxOf(fn: var IrFunction, v: int32): int32 =
  ## Index of the instruction defining value `v` (linear scan; also
  ## finds conversion results, whose valDefBlock is -1).
  if v < 0:
    return -1
  for i in 0 ..< fn.insts.len:
    if fn.insts.data[i].result == v:
      return int32(i)
  -1

proc baseValueOf(fn: var IrFunction, v: int32): int32 =
  ## Map a typed version back to its source value through conversion
  ## chains (guards/boxes/int-to-double).
  var cur = v
  for _ in 0 ..< 64:
    if cur < 0:
      return -1
    let di = defIdxOf(fn, cur)
    if di < 0:
      return cur
    let inst = fn.insts.data[di]
    if inst.op in {ioGuardNumber, ioGuardBool, ioToBool, ioIntToDouble,
        ioIntToBool, ioGuardInt32, ioGuardInt32D, ioGuardUInt32,
        ioGuardUInt32D, ioUIntToDouble, ioUIntToInt32, ioIntToUInt32,
        ioBoxDouble, ioBoxBool, ioBoxInt32, ioBoxUInt32, ioMove}:
      cur = inst.a
    else:
      return cur
  cur

proc baseKeyOf(fn: var IrFunction,
    v: int32): tuple[kind: int32, imm: int64] =
  ## Identity key for an array base value: global reloads of the same
  ## slot share a key (kind 1/2); anything else keys by SSA value id
  ## (kind 0). Used to match an access base against the base whose
  ## length the loop condition reads.
  let b = baseValueOf(fn, v)
  if b < 0:
    return (-1'i32, 0'i64)
  let di = defIdxOf(fn, b)
  if di >= 0:
    let inst = fn.insts.data[di]
    if inst.op == ioLoadGlobal:
      return (1'i32, int64(inst.imm))
    if inst.op == ioLoadModuleGlobal:
      return (2'i32, int64(inst.imm))
  (0'i32, int64(b))

proc constIntInRange(fn: var IrFunction, v: int32): bool =
  ## True when `v` is a constant with an integral value in [0, 2^31).
  let di = defIdxOf(fn, v)
  if di < 0:
    return false
  let inst = fn.insts.data[di]
  if inst.op != ioConst:
    return false
  let t = fn.valType.data[int(v)]
  var f = 0.0
  if t == uint8(otInt32):
    f = float64(cast[int64](inst.imm))
  elif t == uint8(otDouble):
    f = cast[float64](inst.imm)
  elif t == uint8(otTagged):
    let vv = fromBits(inst.imm)
    if isInt32(vv):
      f = float64(asInt32(vv))
    elif isDouble(vv):
      f = asDouble(vv)
    else:
      return false
  else:
    return false
  f >= 0.0 and f <= 2147483647.0 and f == float64(int32(f))

proc stepIsNonNeg(fn: var IrFunction, phi: int32, v: int32): bool =
  ## True when `v` computes `phi + nonneg-const` (the addend forms a
  ## loop induction step can take after type materialization).
  let b = baseValueOf(fn, v)
  if b < 0:
    return false
  let di = defIdxOf(fn, b)
  if di < 0:
    return false
  let inst = fn.insts.data[di]
  if inst.op == ioIntToDouble:
    let ii = defIdxOf(fn, inst.a)
    if ii < 0:
      return false
    let inner = fn.insts.data[ii]
    if inner.op != ioAddI:
      return false
    return (baseValueOf(fn, inner.a) == phi and
        constIntInRange(fn, inner.b)) or
      (baseValueOf(fn, inner.b) == phi and
        constIntInRange(fn, inner.a))
  if inst.op in {ioAddD, ioAddI}:
    return (baseValueOf(fn, inst.a) == phi and
        constIntInRange(fn, inst.b)) or
      (baseValueOf(fn, inst.b) == phi and
        constIntInRange(fn, inst.a))
  false

proc isNonNegInductionPhi(fn: var IrFunction, phi: int32, phiDi: int32,
    loopBlocks: ptr UncheckedArray[bool]): bool =
  ## True when `phi` starts at a nonneg constant and every backedge
  ## adds a nonneg constant step, so the phi is always >= 0.
  let inst = fn.insts.data[phiDi]
  let off = int(inst.aux)
  let cnt = int(inst.aux2)
  var entryCount = 0
  var ok = true
  for k in 0 ..< cnt:
    let inc = fn.phiIns.data[off + k]
    if inc.pred < 0 or int(inc.pred) >= fn.blocks.len:
      return false
    if loopBlocks[int(inc.pred)]:
      if not stepIsNonNeg(fn, phi, inc.value):
        ok = false
    else:
      inc entryCount
      if not constIntInRange(fn, inc.value):
        ok = false
  ok and entryCount == 1

proc loopBlockSet(fn: var IrFunction,
    header: int32): ptr UncheckedArray[bool] =
  ## Blocks in the natural loop of `header` (backedge reachability).
  result = cast[ptr UncheckedArray[bool]](
    alloc0(max(fn.blocks.len, 1) * sizeof(bool)))
  if result == nil:
    return nil
  result[int(header)] = true
  var work = initRawVec[int32]()
  let hb = fn.blocks.data[int(header)]
  for pi in 0 ..< hb.preds.len:
    let p = hb.preds.data[pi]
    if fn.blocks.data[int(p)].startPc > hb.startPc and
        not result[int(p)]:
      result[int(p)] = true
      work.add(p)
  while work.len > 0:
    let b = work.data[work.len - 1]
    work.len -= 1
    let bb = fn.blocks.data[int(b)]
    for pi in 0 ..< bb.preds.len:
      let p = bb.preds.data[pi]
      if not result[int(p)]:
        result[int(p)] = true
        work.add(p)
  freeRawVec(work)

proc eliminateBoundsChecks(fn: var IrFunction) =
  ## Bounds-check elimination for `phi < ioGetLength(base)` loops:
  ## when a loop header compares a nonneg induction phi (const entry,
  ## const nonneg steps) strictly against the length of an invariant
  ## array base, and the loop body contains no call/property/string
  ## ops that could shrink or swap the array, array accesses in the
  ## body indexed by that phi are in bounds on every iteration.
  ## Length can only grow via remaining ops (array writes), never
  ## shrink, so the header snapshot stays valid. Kind and hole
  ## checks remain in emission; only the length compare is dropped.
  for hi32 in 0 ..< fn.blocks.len:
    let hi = int32(hi32)
    let hb = fn.blocks.data[hi32]
    if not hb.isLoopHeader:
      continue
    let loopBlocks = loopBlockSet(fn, hi)
    if loopBlocks == nil:
      continue
    block headerPass:
      var condVal = -1'i32
      var exitBlk = -1'i32
      for ii in 0 ..< hb.insts.len:
        let inst = fn.insts.data[hb.insts.data[ii]]
        if inst.op == ioBranchFalse:
          condVal = inst.a
          exitBlk = int32(inst.aux)
          break
      if condVal < 0 or exitBlk < 0 or int(exitBlk) >= fn.blocks.len:
        break headerPass
      if loopBlocks[int(exitBlk)]:
        break headerPass
      let condDi = defIdxOf(fn, condVal)
      if condDi < 0:
        break headerPass
      let cond = fn.insts.data[condDi]
      var idxVer = -1'i32
      var lenVer = -1'i32
      if cond.op in {ioLtD, ioLtI}:
        idxVer = cond.a
        lenVer = cond.b
      elif cond.op in {ioGtD, ioGtI}:
        idxVer = cond.b
        lenVer = cond.a
      else:
        break headerPass
      let lenBase = baseValueOf(fn, lenVer)
      if lenBase < 0:
        break headerPass
      let lenDi = defIdxOf(fn, lenBase)
      if lenDi < 0 or fn.insts.data[lenDi].op != ioGetLength:
        break headerPass
      if fn.valDefBlock.data[int(lenBase)] != hi:
        break headerPass
      let phi = baseValueOf(fn, idxVer)
      if phi < 0:
        break headerPass
      let phiDi = defIdxOf(fn, phi)
      if phiDi < 0 or fn.insts.data[phiDi].op != ioPhi:
        break headerPass
      if fn.valDefBlock.data[int(phi)] != hi:
        break headerPass
      if not isNonNegInductionPhi(fn, phi, phiDi, loopBlocks):
        break headerPass
      let baseKey = baseKeyOf(fn, fn.insts.data[lenDi].a)
      if baseKey.kind < 0:
        break headerPass
      var safe = true
      for bi in 0 ..< fn.blocks.len:
        if not loopBlocks[bi]:
          continue
        let b = fn.blocks.data[bi]
        for ii in 0 ..< b.insts.len:
          let inst = fn.insts.data[b.insts.data[ii]]
          let op = inst.op
          if op in {ioCall, ioHostCall, ioInlineGuard, ioPropGet,
              ioPropSet, ioDefineAccessor, ioExtensionCall,
              ioStringConcat, ioBarrierDeopt, ioThrow}:
            safe = false
            break
          # A same-slot global store could swap the array cell.
          if baseKey.kind == 1 and op == ioStoreGlobal and
              int64(inst.imm) == baseKey.imm:
            safe = false
            break
          if baseKey.kind == 2 and op == ioStoreModuleGlobal:
            safe = false
            break
        if not safe:
          break
      if not safe:
        break headerPass
      for bi in 0 ..< fn.blocks.len:
        if not loopBlocks[bi] or bi == hi32:
          continue
        let b = fn.blocks.data[bi]
        for ii in 0 ..< b.insts.len:
          let idx = b.insts.data[ii]
          var inst = fn.insts.data[idx]
          if inst.op in {ioArrayGet, ioArraySet} and
              baseKeyOf(fn, inst.a) == baseKey and
              baseValueOf(fn, inst.b) == phi:
            inst.flags = inst.flags or irFlagNoBoundsCheck
            fn.insts.data[idx] = inst
            when defined(features.vancode.jitLog):
              stderr.writeLine("opt bounds elim cb=" & $fn.cb.id &
                " pc=" & $inst.pc)
    dealloc(cast[pointer](loopBlocks))

## Translate `cb` to SSA IR (with feedback-driven guards/inlining); `ok=false` declines optimization.
proc buildOptimizedIr*(cb: CodeBlock, exec: JitExec = nil):
    tuple[ok: bool, fn: IrFunction] =
  var fn = IrFunction(cb: cb)
  fn.entryThisValue = -1
  result.ok = false
  if cb == nil or cb.unlinked == nil:
    return
  let instrCount = cb.unlinked.instrCount
  let frameSize = int(cb.unlinked.frameSize)
  if instrCount <= 0 or frameSize <= 0 or frameSize > 4096:
    return
  fn.instrCount = int32(instrCount)
  fn.frameSize = int32(frameSize)
  # Lexical handler depth per pc (structured push/pop pairs in program
  # order). Calls at depth > 0 become deopt barriers: a throw escaping a
  # callee must land in the catch block, which only Baseline implements.
  let handlerDepthAt = cast[ptr UncheckedArray[int32]](
    alloc0(max(instrCount, 1) * sizeof(int32)))
  if handlerDepthAt == nil:
    return
  block:
    var depth = 0'i32
    for i in 0 ..< instrCount:
      handlerDepthAt[i] = depth
      case cb.unlinked.instrs[i].op
      of opPushHandler:
        inc depth
      of opPopHandler:
        if depth > 0:
          dec depth
      else:
        discard

  let blockAtPc = cast[ptr UncheckedArray[int32]](
    alloc0(instrCount * sizeof(int32)))
  if blockAtPc == nil:
    return
  var df = initRawVec[uint64]()
  if not buildCfg(fn, blockAtPc, df):
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt ir cfg failed cb=" & $cb.id)
    dealloc(cast[pointer](blockAtPc))
    freeRawVec(df)
    freeIrFunction(fn)
    return
  if not placePhis(fn, df):
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt ir phi failed cb=" & $cb.id)
    dealloc(cast[pointer](blockAtPc))
    freeRawVec(df)
    freeIrFunction(fn)
    return
  freeRawVec(df)

  # Entry slot values at the start of the entry block.
  let entryBlk = fn.entryBlock
  fn.entrySlots = initRawVec[int32]()
  for slot in 0 ..< frameSize:
    let res = newValue(fn, otTagged, entryBlk, 0)
    fn.entrySlots.add(res)
    let idx = int32(fn.insts.len)
    fn.insts.add(IrInst(op: ioEntrySlot, result: res, a: optNoValue,
      b: optNoValue, imm: uint64(slot), pc: 0, resumePc: 0, syncSlot: -1,
      site: -1, aux: optNoValue, aux2: 0, nextConv: optNoValue, flags: 0))
    # Entry slot insts go before phis (entry has no phis) and before code.
    fn.blocks.data[entryBlk].insts.add(idx)
  # Move entry slot insts to the front of the entry block list.
  let entryCount = fn.blocks.data[entryBlk].insts.len
  if entryCount > frameSize:
    let tmp = cast[ptr UncheckedArray[int32]](
      alloc0(entryCount * sizeof(int32)))
    let insts = fn.blocks.data[entryBlk].insts.data
    # The newly appended entry slots are at the end; rotate them to front.
    for i in 0 ..< frameSize:
      tmp[i] = insts[entryCount - frameSize + i]
    for i in 0 ..< entryCount - frameSize:
      tmp[frameSize + i] = insts[i]
    for i in 0 ..< entryCount:
      insts[i] = tmp[i]
    dealloc(cast[pointer](tmp))
  # Single entry-value def for registered ckEntryThis custom
  # ops, inserted right after the entry slot insts at the front
  # of the entry block.
  fn.entryThisValue = newValue(fn, otTagged, entryBlk, 0)
  let thisIdx = int32(fn.insts.len)
  fn.insts.add(IrInst(op: ioEntryValue, result: fn.entryThisValue, a: optNoValue,
    b: optNoValue, imm: 0, pc: 0, resumePc: 0, syncSlot: -1,
    site: -1, aux: optNoValue, aux2: 0, nextConv: optNoValue, flags: 0))
  let eblk = addr fn.blocks.data[entryBlk]
  eblk.insts.add(thisIdx)
  var shiftI = int(eblk.insts.len) - 1
  while shiftI > frameSize:
    eblk.insts.data[shiftI] = eblk.insts.data[shiftI - 1]
    dec shiftI
  eblk.insts.data[frameSize] = thisIdx

  let currentDef = cast[ptr UncheckedArray[int32]](
    alloc0(frameSize * sizeof(int32)))
  for slot in 0 ..< frameSize:
    currentDef[slot] = fn.entrySlots.data[slot]
  let slotMap = cast[ptr UncheckedArray[int32]](
    alloc0((instrCount + 1) * frameSize * sizeof(int32)))
  if slotMap == nil:
    dealloc(cast[pointer](currentDef))
    dealloc(cast[pointer](blockAtPc))
    freeIrFunction(fn)
    return
  for i in 0 ..< (instrCount + 1) * frameSize:
    slotMap[i] = optNoValue
  var rc = RenameCtx(fn: addr fn, currentDef: currentDef,
    changes: initRawVec[tuple[slot: int32, old: int32]](),
    blockAtPc: blockAtPc, slotMap: slotMap, exec: exec, failed: false,
    handlerDepthAt: handlerDepthAt,
    # Number-op int promotion stays off for self-recursive
    # functions: promoting a tail accumulator (e.g. acc + n over
    # 200k tail calls) overflows int32 mid-loop, deopts to Baseline,
    # and Baseline's ordinary nested calls then grow the C stack
    # without bound (segfault). Non-tail self-recursion measured
    # worse with promotion even through the GPR fast-entry ABI
    # (overflow checks outweigh double-op savings). Typed int ops
    # (opAddInt32 etc.) still emit int ops directly, and the
    # GPR fast-entry ABI serves typed int self-calls.
    allowIntSpec: not hasSelfCallSite(cb))
  renameBlock(rc, fn.entryBlock)
  let failed = rc.failed
  dealloc(cast[pointer](handlerDepthAt))
  freeRawVec(rc.changes)
  dealloc(cast[pointer](currentDef))
  dealloc(cast[pointer](blockAtPc))
  if failed:
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt ir rename failed cb=" & $cb.id)
    dealloc(cast[pointer](slotMap))
    freeIrFunction(fn)
    return
  fn.slotMap = slotMap
  specializeIntCompares(fn)
  promoteLoopGlobals(fn)
  specializeFloorScales(fn)
  if not materializeTypes(fn):
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt ir materialize failed cb=" & $cb.id)
    freeIrFunction(fn)
    return
  forwardGlobalLoads(fn)
  foldConversionRoundtrips(fn)
  eliminateMoves(fn)
  pruneDeadCode(fn)
  hoistLoopGuardLoads(fn)
  foldIsNumberBoxes(fn)
  pruneDeadCode(fn)
  sinkConversions(fn)
  pruneDeadCode(fn)
  lowerStringBuilders(fn)
  pruneDeadCode(fn)
  eliminateCommonSubexpressions(fn)
  pruneDeadCode(fn)
  hoistLoopInvariants(fn)
  pruneDeadCode(fn)
  hoistConstants(fn)
  foldConstantBranches(fn)
  pruneDeadCode(fn)
  collapseTrivialPhis(fn)
  pruneDeadCode(fn)
  bypassTrivialBlocks(fn)
  pruneDeadCode(fn)
  eliminateBoundsChecks(fn)
  computeBlockLiveness(fn)
  result.ok = true
  result.fn = fn

when defined(features.vancode.jitLogVerbose):
  proc dumpIr*(fn: var IrFunction) =
    stderr.writeLine("opt ir: blocks=" & $fn.blocks.len &
      " insts=" & $fn.insts.len & " values=" & $fn.numValues &
      " inlined=" & $fn.inlineCount)
    for bi in 0 ..< fn.blocks.len:
      let b = fn.blocks.data[bi]
      stderr.writeLine("  block " & $bi & " pc=" & $b.startPc & ".." &
        $b.endPc & " succ=" & $b.succCount & " loopHeader=" &
        $b.isLoopHeader)
      for ii in 0 ..< b.insts.len:
        let inst = fn.insts.data[b.insts.data[ii]]
        var extra = ""
        if inst.op == ioCall or inst.op == ioHostCall:
          extra = " argc=" & $inst.aux2 & " args="
          let aoff = int(inst.aux)
          let acnt = int(inst.aux2)
          for k in 0 ..< acnt:
            extra &= $fn.callArgs.data[aoff + k] & ","
        elif inst.op == ioInlineGuard:
          extra = " bType=" & $fn.valType.data[int(inst.b)] &
            " aType=" & $fn.valType.data[int(inst.a)] & " flags=" &
            $inst.flags
        elif inst.op == ioPhi:
          extra = " slot=" & $inst.imm & " preds="
          let poff = int(inst.aux)
          let pcnt = int(inst.aux2)
          for k in 0 ..< pcnt:
            extra &= "(" & $fn.phiIns.data[poff + k].pred & ":" &
              $fn.phiIns.data[poff + k].value & ")"
        stderr.writeLine("    [" & $inst.op & "] r=" & $inst.result &
          " a=" & $inst.a & " b=" & $inst.b & " pc=" & $inst.pc &
          " resume=" & $inst.resumePc & " sync=" & $inst.syncSlot &
          " aux=" & $inst.aux & " imm=" & $inst.imm & extra)
    for v in 0 ..< fn.numValues:
      var c = fn.valConvHead.data[v]
      if c != optNoValue:
        var line = "    conv " & $v & ":"
        while c != optNoValue:
          let ci = fn.insts.data[int(c)]
          line &= " ->" & $ci.op & "(" & $ci.result & ",a=" & $ci.a & ")"
          c = ci.nextConv
        stderr.writeLine(line)
