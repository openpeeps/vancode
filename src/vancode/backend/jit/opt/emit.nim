## Optimizing-tier code generator for the typed SSA subset.
##
## Values live in unboxed native stack spills (one 8-byte slot per SSA
## value). Bytecode-level results are also boxed into the canonical frame
## slot, which keeps GC roots and deopt resume points exact. Guards exit to
## Baseline at the instruction's resume pc.

import dynasm
import ../../../abi/value
import ../../../abi/types
import ../../../abi/instr
import ../../heap
import ../../code
import ../../feedback
import ../layout
import ./deopt
import ./ir
import ./rawvec

const
  optTrueBitsU = uint64(trueBits)
  optFalseBitsU = uint64(falseBits)
  optNumberTagU = uint64(numberTag)
  optNotCellMaskU = uint64(notCellMask)
  optDoubleOffsetU = uint64(doubleEncodeOffset)
  optPureNaNBitsU = uint64(pureNaNBits)
  stringKindU = 1
  stringRopeFlagU = 2
  stringFlatFlagU = 4
  stringLatin1U = 1
  stringUtf16U = 2

type
  EmitResult* = object
    ## Outcome of `emitOptimized`: the executable buffer plus the
    ## metadata the runtime needs to enter/resume the code.
    ok*: bool
      ## Emission succeeded (false on unsupported arch/opcode).
    buf*: ExecutableBuffer
      ## Owned executable code buffer.
    osrOffsets*: ptr UncheckedArray[int32]
      ## Per-pc OSR entry offsets (native offsets by bytecode pc).
    snapBlock*: pointer
      ## Snapshot block backing deopt.
    rootBlock*: pointer
      ## Root block keeping captured values alive.
    fastEntryOffset*: int32
      ## Offset of the monomorphic fast entry in `buf`.
    instrCount*: int32
      ## Source instruction count emitted.

  EmitCtx = object
    a: Assembler
    fn: ptr IrFunction
    spillBytes: int
    phiTempBase: int
    hostArgBase: int
    hostOutBase: int
    callInfoBase: int
    callOutOff: int
    calleeFrameBase: int
    boxSrc: ptr UncheckedArray[int32]
    tailCall: ptr UncheckedArray[bool]
    deferBox: ptr UncheckedArray[bool]
    hasFastEntry: bool
    hasHandlers: bool
    catchPcAt: ptr UncheckedArray[int32]
      ## Per-bytecode-pc innermost enclosing catch pc (-1 = none),
      ## for throw-to-handler exits from calls at handler depth.
    catchSlotAt: ptr UncheckedArray[int32]
      ## Per-bytecode-pc catch frame slot for `catchPcAt`.
    fastModeOff: int
    fastBodyLbl: LabelName
    fastRestartLbl: LabelName
    fastEntryOffset: int32
    maxPhiCount: int
    maxHostArgc: int
    snapBase: pointer
    snapStride: int
    rootBase: pointer
    rootOffs: ptr UncheckedArray[int32]
    frameSize: int
    valReg: ptr UncheckedArray[int8]
    regOwner: array[16, int32]
    regAllocOn: bool
    blockAlloc: ptr UncheckedArray[bool]
      ## Per-block allocation gate: false for blocks containing a
      ## safepoint op (isSafepointOp, except ioInlineGuard), whose
      ## helper/host calls may clobber caller-saved xmm registers.
      ## Allocation is block-local, so call-free blocks of a
      ## function that has calls elsewhere still allocate.
      ## ioInlineGuard blocks keep allocation: the guard mismatch
      ## dynamic call spills/reloads allocated doubles around the
      ## call (see the inline pop section in block emission).
    crossBlock: ptr UncheckedArray[bool]
    emitBlock: ptr UncheckedArray[int32]
    phiReg: ptr UncheckedArray[int8]
      ## Pinned loop-phi registers (value -> xmm reg, -1 = none):
      ## header phis of otDouble type pinned for the whole loop
      ## body so loop-carried values stay in registers instead
      ## of round-tripping spills every iteration.
    pinVals: ptr UncheckedArray[int32]
      ## Pinned phi value ids (pinCount entries).
    pinRegs: ptr UncheckedArray[int8]
      ## Register per pinned phi.
    pinMask: ptr UncheckedArray[bool]
      ## pinCount x blockCount loop-membership mask.
    pinCount: int
    pinRegActive: array[16, bool]
      ## Registers reserved by pinned phis in the current block.
    defPos: ptr UncheckedArray[int32]
    lastUse: ptr UncheckedArray[int32]
    regFirst: int
    regCount: int
    curBlock: int32
    inlineStack: array[4, tuple[endPos: int32, guardIdx: int32,
        dynLbl: LabelName, doneLbl: LabelName]]
      ## Active inline guards, innermost last (nesting depth is
      ## bounded by optMaxInlineDepth; sequential inlines in one
      ## block push/pop in order). endPos is the block-local inst
      ## position just past the inlined body (guard.flags, recorded
      ## at translation time), where the dynamic-call fallback
      ## section for that guard is emitted.
    inlineDepth: int
    labelSeq: int
    failed: bool
    epiDefined: bool
      ## True once the shared epilogue label has been emitted; deopt
      ## jumps must go backward from then on (see emitDeopt).
    hasCallSites: bool
      ## True when the function has ioCall/ioHostCall/ioInlineGuard
      ## sites, whose helpers can bump feedbackVersion mid-activation
      ## (IC learns). Gates the loop-header version checks.
    compiledFeedbackVersion: uint32
      ## cb.feedbackVersion captured at emit time; loop-header checks
      ## compare against this (install stamps the same value into
      ## tier.optFeedbackVersion, and nothing executes during emit).

proc newLabel(ctx: var EmitCtx, prefix: string): LabelName =
  result = makeLabelName(prefix, ctx.labelSeq)
  inc ctx.labelSeq

proc blockLabel(blk: int32): LabelName {.inline.} =
  makeLabelName("ob", int(blk))

proc spillOff(v: int32): int {.inline.} = int(v) * 8

when defined(arm64):
  proc armLoadImm64X9(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x9, p0
      movk x9, p1, lsl, 16
      movk x9, p2, lsl, 32
      movk x9, p3, lsl, 48

  proc armLoadImm64X10(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x10, p0
      movk x10, p1, lsl, 16
      movk x10, p2, lsl, 32
      movk x10, p3, lsl, 48

  proc armLoadImm64X11(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x11, p0
      movk x11, p1, lsl, 16
      movk x11, p2, lsl, 32
      movk x11, p3, lsl, 48

  proc armLoadImm64X13(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x13, p0
      movk x13, p1, lsl, 16
      movk x13, p2, lsl, 32
      movk x13, p3, lsl, 48

  proc armLoadImm64X14(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x14, p0
      movk x14, p1, lsl, 16
      movk x14, p2, lsl, 32
      movk x14, p3, lsl, 48

  proc armLoadImm64X16(a: var Assembler, bits: uint64) =
    let u = bits
    let p0 = int(u and 0xFFFF'u64)
    let p1 = int((u shr 16) and 0xFFFF'u64)
    let p2 = int((u shr 32) and 0xFFFF'u64)
    let p3 = int((u shr 48) and 0xFFFF'u64)
    dynasm a:
      arch aarch64
      movz x16, p0
      movk x16, p1, lsl, 16
      movk x16, p2, lsl, 32
      movk x16, p3, lsl, 48

# --------------------------------------------------------------------------
# Dynamic register helpers (block-local double allocation)
# --------------------------------------------------------------------------

const
  optScratchCount = 3

when defined(amd64):
  proc x64MemOff(base: Register, off: int): MemOp {.inline.} =
    MemOp(hasBase: true, base: base, hasDisp: true, disp: int64(off))

  proc x64MovXmm(a: var Assembler, dst, src: int) =
    if dst != src:
      encSseRegReg(a, 0xF2'u8, 0x10'u8, Rx(dst), Rx(src))

  proc x64LoadSpillXmm(a: var Assembler, dst: int, off: int) =
    encSseRegMem(a, 0xF2'u8, 0x10'u8, Rx(dst), x64MemOff(rbp, off), true)

  proc x64StoreSpillXmm(a: var Assembler, src: int, off: int) =
    encSseMemReg(a, 0xF2'u8, 0x11'u8, x64MemOff(rbp, off), Rx(src), true)

  proc x64AluXmm(a: var Assembler, opcode: uint8, dst, src: int) =
    encSseRegReg(a, 0xF2'u8, opcode, Rx(dst), Rx(src))

  proc x64Roundsd(a: var Assembler, dst, src: int, mode: uint8) =
    let rex = 0x40'u8 or (if dst >= 8: 4'u8 else: 0'u8) or
      (if src >= 8: 1'u8 else: 0'u8)
    a.push(0x66'u8)
    a.push(rex)
    a.push(0x0F'u8)
    a.push(0x3A'u8)
    a.push(0x0B'u8)
    a.push(uint8(0xC0 or ((dst and 7) shl 3) or (src and 7)))
    a.push(mode)

elif defined(arm64):
  proc a64Word(a: var Assembler, w: uint32) {.inline.} =
    a.pushU32(w)

  proc armFmovRR(a: var Assembler, dst, src: int) =
    if dst != src:
      a64Word(a, 0x1E604000'u32 or (uint32(src and 31) shl 5) or
        uint32(dst and 31))

  proc armFmovDFromX(a: var Assembler, d, x: int) =
    a64Word(a, 0x9E670000'u32 or (uint32(x and 31) shl 5) or
      uint32(d and 31))

  proc armFmovXFromD(a: var Assembler, x, d: int) =
    a64Word(a, 0x9E660000'u32 or (uint32(d and 31) shl 5) or
      uint32(x and 31))

  proc armFArith(a: var Assembler, base: uint32, d, n, m: int) =
    a64Word(a, base or (uint32(m and 31) shl 16) or
      (uint32(n and 31) shl 5) or uint32(d and 31))

  proc armFUnary(a: var Assembler, base: uint32, d, n: int) =
    a64Word(a, base or (uint32(n and 31) shl 5) or uint32(d and 31))

  proc armFcmpRR(a: var Assembler, n, m: int) =
    a64Word(a, 0x1E602000'u32 or (uint32(m and 31) shl 16) or
      (uint32(n and 31) shl 5))

proc valRegOf(ctx: EmitCtx, v: int32): int {.inline.} =
  if v < 0 or v >= ctx.fn.numValues:
    return -1
  int(ctx.valReg[int(v)])

proc loadDoubleToReg(ctx: var EmitCtx, v: int32, dst: int) =
  let r = valRegOf(ctx, v)
  when defined(amd64):
    if r >= 0:
      x64MovXmm(ctx.a, dst, r)
    else:
      x64LoadSpillXmm(ctx.a, dst, spillOff(v))
  elif defined(arm64):
    if r >= 0:
      armFmovRR(ctx.a, dst, r)
    else:
      let off = spillOff(v)
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, off]
      armFmovDFromX(ctx.a, dst, 9)

proc storeDoubleFromReg(ctx: var EmitCtx, v: int32, src: int) =
  let r = valRegOf(ctx, v)
  when defined(amd64):
    if r >= 0:
      x64MovXmm(ctx.a, r, src)
    else:
      x64StoreSpillXmm(ctx.a, src, spillOff(v))
  elif defined(arm64):
    if r >= 0:
      armFmovRR(ctx.a, r, src)
    else:
      let off = spillOff(v)
      armFmovXFromD(ctx.a, 9, src)
      dynasm ctx.a:
        arch aarch64
        str x9, [x24, off]

proc loadDoubleBitsToReg(ctx: var EmitCtx, dst: int, bits: uint64) =
  let b = cast[int64](bits)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      movabs rax, b
    encMovqXmmGpr(ctx.a, Rx(dst), rax)
  elif defined(arm64):
    armLoadImm64X9(ctx.a, bits)
    armFmovDFromX(ctx.a, dst, 9)

proc purifyNanInReg(ctx: var EmitCtx, reg: int) =
  let nanBits = cast[int64](optPureNaNBitsU)
  when defined(amd64):
    let nanLbl = ctx.newLabel("pnN")
    let doneLbl = ctx.newLabel("pnD")
    encUcomisdRegReg(ctx.a, Rx(reg), Rx(reg))
    dynasm ctx.a:
      arch x64
      jp fwd(nanLbl)
      jmp fwd(doneLbl)
    ctx.a.localLabel(nanLbl)
    dynasm ctx.a:
      arch x64
      movabs rax, nanBits
    encMovqXmmGpr(ctx.a, Rx(reg), rax)
    ctx.a.localLabel(doneLbl)
  elif defined(arm64):
    let nanLbl = ctx.newLabel("pnN")
    let doneLbl = ctx.newLabel("pnD")
    armFcmpRR(ctx.a, reg, reg)
    dynasm ctx.a:
      arch aarch64
      b.vs fwd(nanLbl)
      b fwd(doneLbl)
    ctx.a.localLabel(nanLbl)
    armLoadImm64X9(ctx.a, optPureNaNBitsU)
    armFmovDFromX(ctx.a, reg, 9)
    ctx.a.localLabel(doneLbl)

proc loadTwoDoubles(ctx: var EmitCtx, a, b: int32) =
  let ra = valRegOf(ctx, a)
  let rb = valRegOf(ctx, b)
  when defined(amd64):
    if ra >= 0:
      x64MovXmm(ctx.a, 0, ra)
    else:
      x64LoadSpillXmm(ctx.a, 0, spillOff(a))
    if rb >= 0:
      x64MovXmm(ctx.a, 1, rb)
    else:
      x64LoadSpillXmm(ctx.a, 1, spillOff(b))
  elif defined(arm64):
    if ra >= 0:
      armFmovRR(ctx.a, 0, ra)
    else:
      let off = spillOff(a)
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, off]
      armFmovDFromX(ctx.a, 0, 9)
    if rb >= 0:
      armFmovRR(ctx.a, 1, rb)
    else:
      let off = spillOff(b)
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, off]
      armFmovDFromX(ctx.a, 1, 9)

proc clearBlockRegs(ctx: var EmitCtx) =
  for i in 0 ..< int(ctx.fn.numValues):
    ctx.valReg[i] = -1'i8
  for i in 0 ..< 16:
    ctx.regOwner[i] = optNoValue
    ctx.pinRegActive[i] = false

proc emitPinReloads(ctx: var EmitCtx, blkId: int32) =
  ## Reload pinned phi registers from their spills when this
  ## block follows an allocation-off predecessor (whose calls
  ## clobbered caller-saved registers). Edge copies from
  ## allocation-on predecessors already loaded the registers.
  if ctx.phiReg == nil or not ctx.regAllocOn or ctx.blockAlloc == nil or
      not ctx.blockAlloc[int(blkId)]:
    return
  let fn = ctx.fn
  let nb = int(fn.blocks.len)
  let preds = fn.blocks.data[int(blkId)].preds
  var needReload = false
  for pi in 0 ..< preds.len:
    if not ctx.blockAlloc[int(preds.data[int(pi)])]:
      needReload = true
      break
  if not needReload:
    return
  for pi in 0 ..< ctx.pinCount:
    if not ctx.pinMask[int(pi) * nb + int(blkId)]:
      continue
    let pv = ctx.pinVals[int(pi)]
    let enc = int(ctx.pinRegs[int(pi)])
    let off = spillOff(pv)
    if enc >= 0:
      when defined(amd64):
        x64LoadSpillXmm(ctx.a, enc, off)
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          ldr x9, [x24, off]
        armFmovDFromX(ctx.a, enc, 9)
    else:
      discard

proc prepareBlockRegs(ctx: var EmitCtx, blkId: int32) =
  clearBlockRegs(ctx)
  ctx.curBlock = blkId
  if not ctx.regAllocOn or ctx.blockAlloc == nil or
      not ctx.blockAlloc[int(blkId)]:
    return
  # Pinned loop phis active in this block hold their registers
  # for the whole block; spills stay synced at phi edges (and
  # deopt stores), so spill readers remain correct.
  if ctx.phiReg != nil:
    let nb = int(ctx.fn.blocks.len)
    for pi in 0 ..< ctx.pinCount:
      if ctx.pinMask[int(pi) * nb + int(blkId)]:
        let pv = ctx.pinVals[int(pi)]
        let preg = int(ctx.pinRegs[int(pi)])
        ctx.valReg[int(pv)] = int8(preg)
        ctx.regOwner[preg] = pv
        ctx.pinRegActive[preg] = true
  let fn = ctx.fn
  let nv = int(fn.numValues)
  let b = fn.blocks.data[int(blkId)]
  for i in 0 ..< nv:
    ctx.defPos[i] = -1
    ctx.lastUse[i] = -1
  var pos: int32 = 0

  template markUseVal(v: int32) =
    if v >= 0 and v < nv:
      if ctx.lastUse[int(v)] < pos:
        ctx.lastUse[int(v)] = pos

  template markDefVal(v: int32) =
    if v >= 0 and v < nv:
      ctx.defPos[int(v)] = pos

  template markOperandUses(v: int32) =
    # A converted operand also keeps its conversion sources live until
    # this position: deopt snapshots read the original value's spill,
    # which is only written while the value holds a register (or is
    # spilled at definition). Without this, a short-lived double whose
    # only use is a conversion feeding a deopting op (ioThrow, guards)
    # loses its register before the snapshot reads it.
    markUseVal(v)
    var cur = v
    var steps = 0
    while cur >= 0 and steps < 64:
      inc steps
      var di = -1
      for i in 0 ..< fn.insts.len:
        if fn.insts.data[i].result == cur:
          di = i
          break
      if di < 0:
        break
      let defInst = fn.insts.data[di]
      if defInst.op notin {ioGuardNumber, ioGuardBool, ioToBool,
          ioBoxDouble, ioBoxBool, ioGuardInt32, ioGuardInt32D,
          ioIntToDouble, ioBoxInt32, ioIntToBool}:
        break
      markUseVal(defInst.a)
      cur = defInst.a

  template markEventUses(idx: int32) =
    block:
      let evInst = fn.insts.data[int(idx)]
      markOperandUses(evInst.a)
      if evInst.op == ioInlineGuard or evInst.op == ioBarrierDeopt or
          evInst.op == ioExtensionCall:
        if evInst.op == ioInlineGuard and evInst.thisVal > 0:
          markOperandUses(evInst.thisVal - 1)
        let evOff = int(evInst.aux)
        let evCnt = int(evInst.aux2)
        for evK in 0 ..< evCnt:
          markOperandUses(fn.callArgs.data[evOff + evK])
      else:
        markOperandUses(evInst.b)
        if evInst.op == ioArraySet:
          markOperandUses(evInst.aux)
        if evInst.op == ioDefineAccessor:
          markOperandUses(evInst.aux)
          markOperandUses(evInst.aux2)
        if evInst.op == ioHostCall or evInst.op == ioNewArray:
          let evOff = int(evInst.aux)
          let evCnt = int(evInst.aux2)
          for evK in 0 ..< evCnt:
            markOperandUses(fn.callArgs.data[evOff + evK])

  var convStack = initRawVec[int32]()
  template processConvEvents(rootValue: int32) =
    if rootValue >= 0:
      convStack.len = 0
      let head = fn.valConvHead.data[int(rootValue)]
      if head != optNoValue:
        convStack.add(head)
      while convStack.len > 0:
        let c = convStack.data[convStack.len - 1]
        convStack.len -= 1
        let conv = fn.insts.data[int(c)]
        markUseVal(conv.a)
        markDefVal(conv.result)
        inc pos
        let nxt = conv.nextConv
        if nxt != optNoValue:
          convStack.add(nxt)
        if conv.result >= 0:
          let sub = fn.valConvHead.data[int(conv.result)]
          if sub != optNoValue:
            convStack.add(sub)
  # Phi conversion events at block start.
  for j in 0 ..< int(b.phiCount):
    let phi = fn.insts.data[int(b.insts.data[j])]
    processConvEvents(phi.result)
  # Instruction and conversion events.
  for ii in int(b.phiCount) ..< b.insts.len:
    let idx = b.insts.data[ii]
    let inst = fn.insts.data[int(idx)]
    markDefVal(inst.result)
    markEventUses(idx)
    inc pos
    processConvEvents(inst.result)
  freeRawVec(convStack)
  # NOTE: phi-edge incoming values are deliberately NOT marked
  # used here: unpinned edge copies read their spills, which
  # are only written at definition when the value stays
  # unallocated. Pinned-edge staging reads register-or-spill
  # per value, so it is correct either way.
  let totalPos = pos
  for p in 0 ..< int(totalPos):
    # Free registers whose last use has passed.
    for r in 0 ..< 16:
      if ctx.pinRegActive[r]:
        continue
      let owner = ctx.regOwner[r]
      if owner != optNoValue and ctx.lastUse[int(owner)] < int32(p):
        ctx.regOwner[r] = optNoValue
    # Allocate registers to values defined at this position.
    for v in 0 ..< nv:
      if ctx.defPos[v] != int32(p):
        continue
      if fn.valType.data[v] != uint8(otDouble):
        continue
      if ctx.crossBlock[v]:
        continue
      if ctx.emitBlock[v] != blkId:
        continue
      if ctx.lastUse[v] < int32(p):
        continue
      var picked = -1
      for r in ctx.regFirst ..< ctx.regFirst + ctx.regCount:
        if ctx.regOwner[r] == optNoValue:
          picked = r
          break
      if picked >= 0:
        ctx.valReg[v] = int8(picked)
        ctx.regOwner[picked] = int32(v)

proc emitDeopt(ctx: var EmitCtx, resumePc: int32,
    kind: uint8 = exitBadType) =
  # Materialize any block-local double registers into their spill slots so
  # the snapshot reader sees current values.
  for r in ctx.regFirst ..< ctx.regFirst + ctx.regCount:
    let owner = ctx.regOwner[r]
    if owner != optNoValue:
      let off = spillOff(owner)
      when defined(amd64):
        x64StoreSpillXmm(ctx.a, r, off)
      elif defined(arm64):
        armFmovXFromD(ctx.a, 9, r)
        dynasm ctx.a:
          arch aarch64
          str x9, [x24, off]
  let snapAddr = cast[int64](cast[int](ctx.snapBase) +
    int(resumePc) * ctx.snapStride)
  let fnAddr = cast[int64](cast[pointer](jitOptDeoptHelper))
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r15
        movabs rdx, snapAddr
        mov r8, rbp
        mov r9d, int32(kind)
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r15
        movabs rsi, snapAddr
        mov rdx, rbp
        mov ecx, int32(kind)
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov x0, x23
    armLoadImm64X10(ctx.a, cast[uint64](snapAddr))
    dynasm ctx.a:
      arch aarch64
      mov x1, x10
      mov x2, x24
      mov w3, int32(kind)
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
  # The epilogue label is defined after the blocks; deopt sites in
  # blocks jump forward to it, sites in the restart/OSR sections
  # (emitted after the epilogue) must jump backward -- a forward
  # reference there targets a nonexistent next definition.
  if ctx.epiDefined:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        jmp bwd("optEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        b bwd("optEpi")
  else:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        jmp fwd("optEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        b fwd("optEpi")

proc catchPcFor(ctx: EmitCtx, pc: int32): int32 {.inline.} =
  ## Innermost enclosing catch pc for a bytecode pc, or -1.
  if ctx.catchPcAt == nil or pc < 0 or int(pc) >= int(ctx.fn.instrCount):
    -1
  else:
    ctx.catchPcAt[int(pc)]

proc emitCatchDeopt(ctx: var EmitCtx, inst: IrInst) =
  ## Deliver a thrown value (already in the entry out slot) to the
  ## catch block enclosing `inst.pc`: spill block-local doubles like
  ## emitDeopt, then call the catch helper with this inst's snapshot
  ## (try-body slot state), which resumes Baseline at the catch pc
  ## with the catch slot set. Terminal (jumps to the epilogue with
  ## the resume status). Caller guarantees catchPcFor(inst.pc) >= 0.
  let catchPc = catchPcFor(ctx, inst.pc)
  let catchSlot = ctx.catchSlotAt[int(inst.pc)]
  for r in ctx.regFirst ..< ctx.regFirst + ctx.regCount:
    let owner = ctx.regOwner[r]
    if owner != optNoValue:
      let off = spillOff(owner)
      when defined(amd64):
        x64StoreSpillXmm(ctx.a, r, off)
      elif defined(arm64):
        armFmovXFromD(ctx.a, 9, r)
        dynasm ctx.a:
          arch aarch64
          str x9, [x24, off]
  # Snapshot at the throwing site (try-body state), resume at catch.
  let snapAddr = cast[int64](cast[int](ctx.snapBase) +
    int(inst.pc) * ctx.snapStride)
  let fnAddr = cast[int64](cast[pointer](jitOptDeoptCatchHelper))
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r15
        movabs rdx, snapAddr
        mov r8, rbp
        mov r9d, int32(exitThrowToHandler)
        mov dword [rsp + 32], catchSlot
        mov dword [rsp + 40], catchPc
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r15
        movabs rsi, snapAddr
        mov rdx, rbp
        mov ecx, int32(exitThrowToHandler)
        mov r8d, catchSlot
        mov r9d, catchPc
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov x0, x23
      mov w3, int32(exitThrowToHandler)
      mov w4, catchSlot
      mov w5, catchPc
    armLoadImm64X10(ctx.a, cast[uint64](snapAddr))
    dynasm ctx.a:
      arch aarch64
      mov x1, x10
      mov x2, x24
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
  if ctx.epiDefined:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        jmp bwd("optEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        b bwd("optEpi")
  else:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        jmp fwd("optEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        b fwd("optEpi")

proc emitVersionCheck(ctx: var EmitCtx, headerPc: int32) =
  ## Loop-header feedback-version check: when any helper bumped
  ## cb.feedbackVersion since this code was compiled (call/host IC
  ## learns routed through the dynamic helpers), exit to Baseline at
  ## the exact header pc instead of executing stale dynamic-only or
  ## old-shape code for the rest of the activation. Baseline has the
  ## learned ICs/profiles, and re-entry or OSR recompiles with them.
  ## Emitted after the header phi conversions, so the snapshot at
  ## headerPc (post-phi, pre-first-instruction) matches guard deopts
  ## at the first instruction. Terminal on mismatch (emitDeopt jumps
  ## to the epilogue); falls through when current.
  let ver = ctx.compiledFeedbackVersion
  let okLbl = ctx.newLabel("fvOk")
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov eax, [r12 + offCodeFeedbackVersion]
      mov ecx, int32(ver)
      cmp eax, ecx
      je fwd(okLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr w9, [x20, offCodeFeedbackVersion]
    armLoadImm64X10(ctx.a, cast[uint64](ver))
    dynasm ctx.a:
      arch aarch64
      cmp w9, w10
      b.eq fwd(okLbl)
  emitDeopt(ctx, headerPc, exitInvalidation)
  ctx.a.localLabel(okLbl)
  when defined(features.vancode.jitLog):
    if ctx.fn.cb != nil:
      stderr.writeLine("opt version check cb=" & $ctx.fn.cb.id &
        " pc=" & $headerPc & " ver=" & $ver)

proc emitOsrFail(a: var Assembler, failLbl: LabelName) =
  when defined(amd64):
    dynasm a:
      arch x64
      `xor` eax, eax
      jmp bwd("optEpi")
  elif defined(arm64):
    dynasm a:
      arch aarch64
      mov w0, 0
      b bwd("optEpi")

proc isSafepointOp(op: IrOp): bool =
  case op
  of ioGetLength, ioStringConcat, ioStringIndex, ioStringCharCodeAt,
      ioPropGet, ioPropSet, ioDefineAccessor, ioExtensionCall,
      ioTypeofGen, ioNewArray, ioNewObject,
      ioNewFunction, ioNewEnvScope, ioLoadCapture, ioStoreCapture,
      ioPushHandler, ioPopHandler,
      ioBuilderNew, ioBuilderAppend, ioBuilderFreeze,
      ioHostCall, ioCall, ioInlineGuard:
    true
  else:
    false

proc addInstUsesToSet(fn: ptr IrFunction, inst: IrInst, b: int,
    useSet: ptr UncheckedArray[uint64], words: int) =
  template setBit(v: int32) =
    if v >= 0 and int(v) < int(fn.numValues):
      let wi = b * words + (int(v) shr 6)
      useSet[wi] = useSet[wi] or (1'u64 shl (int(v) and 63))
  if inst.op == ioHostCall or inst.op == ioCall or
      inst.op == ioInlineGuard or inst.op == ioNewArray or
      inst.op == ioBarrierDeopt or inst.op == ioExtensionCall:
    if inst.op in {ioCall, ioInlineGuard, ioBarrierDeopt, ioHostCall}:
      setBit(inst.a)
    if inst.op in {ioCall, ioBarrierDeopt}:
      setBit(inst.b)
    if inst.op == ioInlineGuard and inst.thisVal > 0:
      setBit(inst.thisVal - 1)
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    for k in 0 ..< cnt:
      setBit(fn.callArgs.data[off + k])
  else:
    setBit(inst.a)
    setBit(inst.b)
    if inst.op == ioArraySet:
      setBit(inst.aux)
    if inst.op == ioDefineAccessor:
      setBit(inst.aux)
      setBit(inst.aux2)

proc addInstUsesToList(fn: ptr IrFunction, inst: IrInst,
    outList: var RawVec[int32]) =
  template addVal(v: int32) =
    if v >= 0 and int(v) < int(fn.numValues):
      outList.add(v)
  if inst.op == ioHostCall or inst.op == ioCall or
      inst.op == ioInlineGuard or inst.op == ioNewArray or
      inst.op == ioBarrierDeopt or inst.op == ioExtensionCall:
    if inst.op in {ioCall, ioInlineGuard, ioBarrierDeopt, ioHostCall}:
      addVal(inst.a)
    if inst.op in {ioCall, ioBarrierDeopt}:
      addVal(inst.b)
    if inst.op == ioInlineGuard and inst.thisVal > 0:
      addVal(inst.thisVal - 1)
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    for k in 0 ..< cnt:
      addVal(fn.callArgs.data[off + k])
  else:
    addVal(inst.a)
    addVal(inst.b)
    if inst.op == ioArraySet:
      addVal(inst.aux)
    if inst.op == ioDefineAccessor:
      addVal(inst.aux)
      addVal(inst.aux2)

proc addConvUseDef(fn: ptr IrFunction, value: int32, b: int,
    useSet, defSet: ptr UncheckedArray[uint64], words: int) =
  if value < 0 or int(value) >= int(fn.numValues):
    return
  var c = fn.valConvHead.data[int(value)]
  while c != optNoValue:
    let conv = fn.insts.data[int(c)]
    if conv.a >= 0 and int(conv.a) < int(fn.numValues):
      let wi = b * words + (int(conv.a) shr 6)
      useSet[wi] = useSet[wi] or (1'u64 shl (int(conv.a) and 63))
    if conv.result >= 0 and int(conv.result) < int(fn.numValues):
      let wi = b * words + (int(conv.result) shr 6)
      defSet[wi] = defSet[wi] or (1'u64 shl (int(conv.result) and 63))
      addConvUseDef(fn, conv.result, b, useSet, defSet, words)
    c = conv.nextConv

proc collectConvChain(fn: ptr IrFunction, value: int32,
    outList: var RawVec[int32]) =
  if value < 0 or int(value) >= int(fn.numValues):
    return
  var c = fn.valConvHead.data[int(value)]
  while c != optNoValue:
    let conv = fn.insts.data[int(c)]
    outList.add(c)
    if conv.result >= 0:
      collectConvChain(fn, conv.result, outList)
    c = conv.nextConv

proc collectExplicitSlots(fn: ptr IrFunction, inst: IrInst,
    vals, slots: var RawVec[int32]) =
  vals.len = 0
  slots.len = 0
  if (inst.flags and irFlagInlined) != 0:
    return
  if fn.cb == nil or fn.cb.unlinked == nil or inst.pc < 0 or
      inst.pc >= int32(fn.cb.unlinked.instrCount):
    return
  let bc = fn.cb.unlinked.instrs[int(inst.pc)]
  template addPair(v: int32, s: int32) =
    if v >= 0 and int(v) < int(fn.numValues) and s >= 0:
      vals.add(v)
      slots.add(s)
  case inst.op
  of ioGetLength:
    addPair(inst.a, bc.a)
  of ioStringConcat, ioStringIndex:
    addPair(inst.a, bc.a)
    addPair(inst.b, bc.b)
  of ioStringCharCodeAt:
    addPair(inst.a, bc.b)
    addPair(inst.b, bc.b + 1)
  of ioPropGet:
    addPair(inst.a, bc.a)
  of ioPropSet:
    addPair(inst.a, bc.a)
    addPair(inst.b, bc.dst)
  of ioDefineAccessor:
    addPair(inst.a, bc.a)
    addPair(inst.b, bc.b)
    addPair(inst.aux, bc.dst)
    if inst.aux2 >= 0:
      addPair(inst.aux2, int32(bc.imm))
  of ioExtensionCall:
    # Operand SSA values recorded in callArgs in [a?, b?, dst?,
    # imm-slot?] order; pair each present one with its slot.
    var ai = int(inst.aux)
    template pairOne(slotIdx: int32) =
      if slotIdx >= 0:
        addPair(fn.callArgs.data[ai], slotIdx)
        inc ai
    pairOne(bc.a)
    pairOne(bc.b)
    pairOne(bc.dst)
    if bc.imm >= 0 and bc.imm < int64(fn.frameSize):
      pairOne(int32(bc.imm))
  of ioNewFunction, ioLoadCapture:
    if inst.a >= 0:
      addPair(inst.a, bc.a)
  of ioStoreCapture:
    addPair(inst.a, bc.a)
    addPair(inst.b, bc.dst)
  of ioNewArray:
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    for k in 0 ..< cnt:
      addPair(fn.callArgs.data[off + k], bc.a + int32(k))
  of ioBuilderAppend:
    addPair(inst.a, bc.a)
    addPair(inst.b, bc.b)
  of ioBuilderLength:
    addPair(inst.a, bc.a)
  of ioHostCall:
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    for k in 0 ..< cnt:
      addPair(fn.callArgs.data[off + k], bc.b + int32(k))
  of ioCall, ioInlineGuard:
    addPair(inst.a, bc.a)
    if inst.op == ioCall and inst.b >= 0:
      addPair(inst.b, bc.b - 1)
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    for k in 0 ..< cnt:
      addPair(fn.callArgs.data[off + k], bc.b + int32(k))
  else:
    discard

proc defInstOf(fn: ptr IrFunction, v: int32): int32 =
  for i in 0 ..< fn.insts.len:
    if fn.insts.data[i].result == v:
      return int32(i)
  -1

proc fastArgIntSrc(fn: ptr IrFunction, v: int32): int32 =
  ## Raw otInt32 spill feeding fast-entry arg `v`: the value itself
  ## when otInt32-typed, else the source of its ioBoxInt32 conv.
  ## Returns -1 when the arg has neither a double box source nor an
  ## int source.
  if v < 0 or int(v) >= int(fn.numValues):
    return -1
  if fn.valType.data[int(v)] == uint8(otInt32):
    return v
  let di = defInstOf(fn, v)
  if di >= 0:
    let inst = fn.insts.data[int(di)]
    if inst.op == ioBoxInt32:
      return inst.a
  -1

proc buildSafepointRoots(fn: ptr IrFunction,
    offsOut: var ptr UncheckedArray[int32],
    baseOut: var pointer) =
  ## Compute live tagged SSA values across helper/call safepoints. The
  ## resulting metadata block stores [count, value ids...] lists referenced
  ## by per-instruction element offsets in offsOut.
  offsOut = nil
  baseOut = nil
  let n = fn.blocks.len
  let nv = int(fn.numValues)
  let ni = fn.insts.len
  if n <= 0 or nv <= 0 or ni <= 0:
    return
  let words = max((nv + 63) div 64, 1)
  let useSet = cast[ptr UncheckedArray[uint64]](
    alloc0(max(n * words, 1) * sizeof(uint64)))
  let defSet = cast[ptr UncheckedArray[uint64]](
    alloc0(max(n * words, 1) * sizeof(uint64)))
  let liveIn = cast[ptr UncheckedArray[uint64]](
    alloc0(max(n * words, 1) * sizeof(uint64)))
  let phiUse = cast[ptr UncheckedArray[uint64]](
    alloc0(max(n * words, 1) * sizeof(uint64)))
  if useSet == nil or defSet == nil or liveIn == nil or phiUse == nil:
    if useSet != nil: dealloc(cast[pointer](useSet))
    if defSet != nil: dealloc(cast[pointer](defSet))
    if liveIn != nil: dealloc(cast[pointer](liveIn))
    if phiUse != nil: dealloc(cast[pointer](phiUse))
    return

  template setBit(bs: ptr UncheckedArray[uint64], b, v: int) =
    let wi = b * words + (v shr 6)
    bs[wi] = bs[wi] or (1'u64 shl (v and 63))
  template hasBit(bs: ptr UncheckedArray[uint64], b, v: int): bool =
    (bs[b * words + (v shr 6)] and (1'u64 shl (v and 63))) != 0

  for bi in 0 ..< n:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      let inst = fn.insts.data[int(idx)]
      if inst.op == ioPhi:
        if inst.result >= 0 and int(inst.result) < nv:
          setBit(defSet, bi, int(inst.result))
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let pred = int(fn.phiIns.data[off + k].pred)
          let val = fn.phiIns.data[off + k].value
          if pred >= 0 and pred < n and val >= 0 and int(val) < nv:
            setBit(useSet, pred, int(val))
            setBit(phiUse, pred, int(val))
        addConvUseDef(fn, inst.result, bi, useSet, defSet, words)
        continue
      addInstUsesToSet(fn, inst, bi, useSet, words)
      if inst.result >= 0 and int(inst.result) < nv:
        setBit(defSet, bi, int(inst.result))
        addConvUseDef(fn, inst.result, bi, useSet, defSet, words)

  var changed = true
  while changed:
    changed = false
    for bi in 0 ..< n:
      let b = fn.blocks.data[bi]
      for w in 0 ..< words:
        var outv = 0'u64
        for si in 0 ..< int(b.succCount):
          let sb = int(b.succ[si])
          if sb >= 0 and sb < n:
            outv = outv or liveIn[sb * words + w]
        let newv = (useSet[bi * words + w] or outv) and
          not defSet[bi * words + w]
        if liveIn[bi * words + w] != newv:
          liveIn[bi * words + w] = newv
          changed = true

  let offs = cast[ptr UncheckedArray[int32]](
    alloc0(max(ni, 1) * sizeof(int32)))
  if offs == nil:
    dealloc(cast[pointer](useSet))
    dealloc(cast[pointer](defSet))
    dealloc(cast[pointer](liveIn))
    dealloc(cast[pointer](phiUse))
    return
  for i in 0 ..< ni:
    offs[i] = -1
  var meta = initRawVec[int32]()
  let live = cast[ptr UncheckedArray[uint64]](
    alloc0(max(words, 1) * sizeof(uint64)))
  let roots = cast[ptr UncheckedArray[uint64]](
    alloc0(max(words, 1) * sizeof(uint64)))
  if live == nil or roots == nil:
    if live != nil: dealloc(cast[pointer](live))
    if roots != nil: dealloc(cast[pointer](roots))
    freeRawVec(meta)
    dealloc(cast[pointer](offs))
    dealloc(cast[pointer](useSet))
    dealloc(cast[pointer](defSet))
    dealloc(cast[pointer](liveIn))
    dealloc(cast[pointer](phiUse))
    return
  var convList = initRawVec[int32]()
  var useList = initRawVec[int32]()
  var idList = initRawVec[int32]()
  var expVals = initRawVec[int32]()
  var expSlots = initRawVec[int32]()
  var mappedSlots = initRawVec[int32]()
  var mappedVals = initRawVec[int32]()
  var unmappedVals = initRawVec[int32]()
  let slotOf = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let defOp = cast[ptr UncheckedArray[uint16]](
    alloc0(max(nv, 1) * sizeof(uint16)))
  if slotOf == nil or defOp == nil:
    if slotOf != nil: dealloc(cast[pointer](slotOf))
    if defOp != nil: dealloc(cast[pointer](defOp))
    freeRawVec(convList)
    freeRawVec(useList)
    freeRawVec(idList)
    freeRawVec(expVals)
    freeRawVec(expSlots)
    freeRawVec(mappedSlots)
    freeRawVec(mappedVals)
    freeRawVec(unmappedVals)
    dealloc(cast[pointer](live))
    dealloc(cast[pointer](roots))
    dealloc(cast[pointer](useSet))
    dealloc(cast[pointer](defSet))
    dealloc(cast[pointer](liveIn))
    dealloc(cast[pointer](phiUse))
    return
  for i in 0 ..< fn.insts.len:
    let inst = fn.insts.data[i]
    if inst.result >= 0 and int(inst.result) < nv:
      defOp[int(inst.result)] = uint16(inst.op)
  for bi in 0 ..< n:
    let b = fn.blocks.data[bi]
    for w in 0 ..< words:
      var outv = 0'u64
      for si in 0 ..< int(b.succCount):
        let sb = int(b.succ[si])
        if sb >= 0 and sb < n:
          outv = outv or liveIn[sb * words + w]
      live[w] = outv or phiUse[bi * words + w]
    var ii = int(b.insts.len) - 1
    while ii >= int(b.phiCount):
      let idx = b.insts.data[ii]
      let inst = fn.insts.data[int(idx)]
      # Move backwards over the conversion chain emitted after this inst.
      if inst.result >= 0:
        convList.len = 0
        collectConvChain(fn, inst.result, convList)
        for k in countdown(convList.len - 1, 0):
          let conv = fn.insts.data[int(convList.data[k])]
          if conv.result >= 0 and conv.result < nv and
              hasBit(live, 0, int(conv.result)):
            live[int(conv.result) shr 6] =
              live[int(conv.result) shr 6] and
              not (1'u64 shl (int(conv.result) and 63))
            if conv.a >= 0 and int(conv.a) < nv:
              live[int(conv.a) shr 6] =
                live[int(conv.a) shr 6] or
                (1'u64 shl (int(conv.a) and 63))
      if isSafepointOp(inst.op):
        for w in 0 ..< words:
          roots[w] = live[w]
        if inst.result >= 0 and int(inst.result) < nv:
          roots[int(inst.result) shr 6] =
            roots[int(inst.result) shr 6] and
            not (1'u64 shl (int(inst.result) and 63))
        useList.len = 0
        addInstUsesToList(fn, inst, useList)
        for k in 0 ..< useList.len:
          let v = int(useList.data[k])
          roots[v shr 6] = roots[v shr 6] or (1'u64 shl (v and 63))
        for v in 0 ..< nv:
          slotOf[v] = -1
        collectExplicitSlots(fn, inst, expVals, expSlots)
        for k in 0 ..< expVals.len:
          slotOf[int(expVals.data[k])] = expSlots.data[k]
        let fs = int(fn.frameSize)
        let haveSlotMap = fn.slotMap != nil and inst.pc >= 0 and
            inst.pc < fn.instrCount
        mappedSlots.len = 0
        mappedVals.len = 0
        unmappedVals.len = 0
        for v in 0 ..< nv:
          if (roots[v shr 6] and (1'u64 shl (v and 63))) == 0:
            continue
          let vt = fn.valType.data[v]
          if vt != uint8(otTagged) and vt != uint8(otBuilder):
            continue
          if vt == uint8(otTagged):
            let dop = defOp[v]
            if dop == uint16(ioBoxDouble) or dop == uint16(ioBoxBool):
              continue
            if dop == uint16(ioConst) and not isCell(fromBits(fn.insts.data[
                int(defInstOf(fn, int32(v)))].imm)):
              continue
          var sl = slotOf[v]
          if sl < 0 and haveSlotMap:
            let row = int(inst.pc) * fs
            for s2 in 0 ..< fs:
              if fn.slotMap[row + s2] == int32(v):
                sl = int32(s2)
                break
          if sl >= 0:
            mappedSlots.add(sl)
            mappedVals.add(int32(v))
          else:
            unmappedVals.add(int32(v))
        if mappedVals.len > 0 or unmappedVals.len > 0:
          offs[int(idx)] = int32(meta.len)
          meta.add(int32(mappedVals.len))
          meta.add(int32(unmappedVals.len))
          for k in 0 ..< mappedVals.len:
            meta.add(mappedSlots.data[k])
            meta.add(mappedVals.data[k])
          for k in 0 ..< unmappedVals.len:
            meta.add(unmappedVals.data[k])
      # Step live backwards over the instruction itself.
      if inst.result >= 0 and int(inst.result) < nv:
        live[int(inst.result) shr 6] =
          live[int(inst.result) shr 6] and
          not (1'u64 shl (int(inst.result) and 63))
      useList.len = 0
      addInstUsesToList(fn, inst, useList)
      for k in 0 ..< useList.len:
        let v = int(useList.data[k])
        live[v shr 6] = live[v shr 6] or (1'u64 shl (v and 63))
      dec ii
  freeRawVec(convList)
  freeRawVec(useList)
  freeRawVec(idList)
  freeRawVec(expVals)
  freeRawVec(expSlots)
  freeRawVec(mappedSlots)
  freeRawVec(mappedVals)
  freeRawVec(unmappedVals)
  if slotOf != nil:
    dealloc(cast[pointer](slotOf))
  if defOp != nil:
    dealloc(cast[pointer](defOp))
  dealloc(cast[pointer](live))
  dealloc(cast[pointer](roots))
  dealloc(cast[pointer](useSet))
  dealloc(cast[pointer](defSet))
  dealloc(cast[pointer](liveIn))
  dealloc(cast[pointer](phiUse))
  offsOut = offs
  if meta.len > 0:
    let mem = alloc0(meta.len * sizeof(int32))
    if mem == nil:
      freeRawVec(meta)
      dealloc(cast[pointer](offs))
      offsOut = nil
      return
    let dst = cast[ptr UncheckedArray[int32]](mem)
    for i in 0 ..< meta.len:
      dst[i] = meta.data[i]
    baseOut = mem
  freeRawVec(meta)

proc rootPtrFor(ctx: EmitCtx, idx: int32): int64 =
  if ctx.rootBase == nil or ctx.rootOffs == nil or idx < 0 or
      idx >= int32(ctx.fn.insts.len):
    return 0
  let off = ctx.rootOffs[int(idx)]
  if off < 0:
    return 0
  cast[int64](cast[int](ctx.rootBase) + int(off) * sizeof(int32))

proc rootHeader(ctx: EmitCtx, idx: int32): ptr UncheckedArray[int32] {.inline.} =
  if ctx.rootBase == nil or ctx.rootOffs == nil or idx < 0 or
      idx >= int32(ctx.fn.insts.len):
    return nil
  let off = ctx.rootOffs[int(idx)]
  if off < 0:
    return nil
  cast[ptr UncheckedArray[int32]](
    cast[pointer](cast[int](ctx.rootBase) + int(off) * sizeof(int32)))

proc emitPushRoots(ctx: var EmitCtx, idx: int32) =
  let hdr = rootHeader(ctx, idx)
  if hdr == nil:
    return
  let mapped = int(hdr[0])
  let unmapped = int(hdr[1])
  for k in 0 ..< mapped:
    let slot = int(hdr[2 + k * 2])
    let vid = int(hdr[3 + k * 2])
    let slotOff = slot * 8
    let srcOff = spillOff(int32(vid))
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + srcOff]
        mov [rbx + slotOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, srcOff]
        str x9, [x19, slotOff]
  if unmapped == 0:
    return
  let rp = rootPtrFor(ctx, idx)
  let fnAddr = cast[int64](cast[pointer](jitOptPushRoots))
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r13
        mov rdx, rbp
        movabs r8, rp
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r13
        mov rsi, rbp
        movabs rdx, rp
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov x0, x21
      mov x1, x24
    armLoadImm64X10(ctx.a, cast[uint64](rp))
    dynasm ctx.a:
      arch aarch64
      mov x2, x10
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16

proc emitPopRoots(ctx: var EmitCtx, idx: int32) =
  let hdr = rootHeader(ctx, idx)
  if hdr == nil:
    return
  let unmapped = int(hdr[1])
  if unmapped == 0:
    return
  let rp = rootPtrFor(ctx, idx)
  let fnAddr = cast[int64](cast[pointer](jitOptPopRoots))
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r13
        movabs rdx, rp
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r13
        movabs rsi, rp
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov x0, x21
    armLoadImm64X10(ctx.a, cast[uint64](rp))
    dynasm ctx.a:
      arch aarch64
      mov x1, x10
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16

proc emitSyncSlot(ctx: var EmitCtx, slot: int32, value: int32,
    typ: uint8) =
  ## Frame slots are materialized lazily from deopt snapshots, so no eager
  ## per-instruction frame sync is emitted.
  discard
  discard slot
  discard value
  discard typ

proc emitCopySpill(ctx: var EmitCtx, src, dst: int32) =
  let so = spillOff(src)
  let doff = spillOff(dst)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + so]
      mov [rbp + doff], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, so]
      str x9, [x24, doff]

proc emitGuardNumber(ctx: var EmitCtx, inst: IrInst, osrMode: bool,
    failLbl: LabelName) =
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  let tr = if osrMode: -1 else: valRegOf(ctx, inst.result)
  when defined(amd64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("gnF")
    let intLbl = ctx.newLabel("gnI")
    let okLbl = ctx.newLabel("gnO")
    let doneLbl = ctx.newLabel("gnD")
    let offBits = cast[int64](optDoubleOffsetU)
    let nanBits = cast[int64](optPureNaNBitsU)
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + inOff]
      mov rcx, rax
      `shr` rcx, 49
      test ecx, ecx
      jz fwd(failLbl2)
      cmp ecx, 0x7fff
      je fwd(intLbl)
      movabs rdx, offBits
      sub rax, rdx
      movq xmm0, rax
      ucomisd xmm0, xmm0
      jnp fwd(okLbl)
      movabs rax, nanBits
      movq xmm0, rax
    ctx.a.localLabel(okLbl)
    dynasm ctx.a:
      arch x64
      movq rax, xmm0
    if tr >= 0:
      encMovqXmmGpr(ctx.a, Rx(tr), rax)
    else:
      dynasm ctx.a:
        arch x64
        mov [rbp + outOff], rax
    dynasm ctx.a:
      arch x64
      jmp fwd(doneLbl)
    ctx.a.localLabel(intLbl)
    dynasm ctx.a:
      arch x64
      `shl` rax, 32
      `sar` rax, 32
      cvtsi2sd xmm0, rax
      movq rax, xmm0
    if tr >= 0:
      encMovqXmmGpr(ctx.a, Rx(tr), rax)
    else:
      dynasm ctx.a:
        arch x64
        mov [rbp + outOff], rax
    dynasm ctx.a:
      arch x64
      jmp fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, inst.resumePc)
    ctx.a.localLabel(doneLbl)
  elif defined(arm64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("gnF")
    let intLbl = ctx.newLabel("gnI")
    let nanLbl = ctx.newLabel("gnN")
    let storeLbl = ctx.newLabel("gnS")
    let doneLbl = ctx.newLabel("gnD")
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, inOff]
      lsr x10, x9, 49
      cbz w10, fwd(failLbl2)
      movz w11, 0x7fff
      cmp w10, w11
      b.eq fwd(intLbl)
    armLoadImm64X11(ctx.a, optDoubleOffsetU)
    dynasm ctx.a:
      arch aarch64
      sub x9, x9, x11
      fmov d0, x9
      fcmp d0, d0
      b.vs fwd(nanLbl)
      fmov x9, d0
      b fwd(storeLbl)
    ctx.a.localLabel(nanLbl)
    armLoadImm64X9(ctx.a, optPureNaNBitsU)
    dynasm ctx.a:
      arch aarch64
      b fwd(storeLbl)
    ctx.a.localLabel(intLbl)
    dynasm ctx.a:
      arch aarch64
      lsl x9, x9, 32
      asr x9, x9, 32
      scvtf d0, x9
      fmov x9, d0
    ctx.a.localLabel(storeLbl)
    if tr >= 0:
      armFmovDFromX(ctx.a, tr, 9)
    else:
      dynasm ctx.a:
        arch aarch64
        str x9, [x24, outOff]
    dynasm ctx.a:
      arch aarch64
      b fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, inst.resumePc)
    ctx.a.localLabel(doneLbl)

proc emitGuardBool(ctx: var EmitCtx, inst: IrInst, osrMode: bool,
    failLbl: LabelName) =
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  when defined(amd64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("gbF")
    let doneLbl = ctx.newLabel("gbD")
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + inOff]
      mov rcx, rax
      `shr` rcx, 1
      cmp rcx, 3
      jne fwd(failLbl2)
      `and` eax, 1
      mov [rbp + outOff], rax
      jmp fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, inst.resumePc)
    ctx.a.localLabel(doneLbl)
  elif defined(arm64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("gbF")
    let doneLbl = ctx.newLabel("gbD")
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, inOff]
      lsr x10, x9, 1
      cmp x10, 3
      b.ne fwd(failLbl2)
      `and` x9, x9, 1
      str x9, [x24, outOff]
      b fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, inst.resumePc)
    ctx.a.localLabel(doneLbl)

proc emitToBool(ctx: var EmitCtx, inst: IrInst) =
  let fn = ctx.fn
  let inType = fn.valType.data[inst.a]
  if inType == uint8(otBool):
    emitCopySpill(ctx, inst.a, inst.result)
    return
  if inType == uint8(otTagged):
    # Tagged source: JS truthiness via helper (never deopts).
    let inOffT = spillOff(inst.a)
    let outOffT = spillOff(inst.result)
    let fnAddr = cast[int64](cast[pointer](jitOptToBool))
    when defined(amd64):
      let raT = valRegOf(ctx, inst.a)
      if raT >= 0:
        encMovqGprXmm(ctx.a, rax, Rx(raT))
      else:
        dynasm ctx.a:
          arch x64
          mov rax, [rbp + inOffT]
      when defined(windows):
        dynasm ctx.a:
          arch x64
          mov rcx, rax
          movabs rax, fnAddr
          call rax
      else:
        dynasm ctx.a:
          arch x64
          mov rdi, rax
          movabs rax, fnAddr
          call rax
      dynasm ctx.a:
        arch x64
        mov [rbp + outOffT], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x0, [x24, inOffT]
      armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
      dynasm ctx.a:
        arch aarch64
        blr x16
        str w0, [x24, outOffT]
    return
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  let ra = valRegOf(ctx, inst.a)
  when defined(amd64):
    let falseLbl = ctx.newLabel("tbF")
    let doneLbl = ctx.newLabel("tbD")
    if ra >= 0:
      encMovqGprXmm(ctx.a, rax, Rx(ra))
    else:
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + inOff]
    dynasm ctx.a:
      arch x64
      movq xmm0, rax
      ucomisd xmm0, xmm0
      jp fwd(falseLbl)
      `shl` rax, 1
      jz fwd(falseLbl)
      mov eax, 1
      jmp fwd(doneLbl)
    ctx.a.localLabel(falseLbl)
    dynasm ctx.a:
      arch x64
      `xor` eax, eax
    ctx.a.localLabel(doneLbl)
    dynasm ctx.a:
      arch x64
      mov [rbp + outOff], rax
  elif defined(arm64):
    let falseLbl = ctx.newLabel("tbF")
    let doneLbl = ctx.newLabel("tbD")
    if ra >= 0:
      armFmovXFromD(ctx.a, 9, ra)
    else:
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, inOff]
    dynasm ctx.a:
      arch aarch64
      fmov d0, x9
      fcmp d0, d0
      b.vs fwd(falseLbl)
      lsl x10, x9, 1
      cbz x10, fwd(falseLbl)
      mov w9, 1
      b fwd(doneLbl)
    ctx.a.localLabel(falseLbl)
    dynasm ctx.a:
      arch aarch64
      mov w9, 0
    ctx.a.localLabel(doneLbl)
    dynasm ctx.a:
      arch aarch64
      str x9, [x24, outOff]

proc emitBox(ctx: var EmitCtx, inst: IrInst) =
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  let ra = if inst.op == ioBoxDouble: valRegOf(ctx, inst.a) else: -1
  when defined(amd64):
    if ra >= 0:
      encMovqGprXmm(ctx.a, rax, Rx(ra))
    else:
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + inOff]
  if inst.op == ioBoxDouble:
    let offBits = cast[int64](optDoubleOffsetU)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        movabs rcx, offBits
        add rax, rcx
  elif inst.op == ioBoxInt32:
    let tagBits = cast[int64](optNumberTagU)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov ecx, eax
        movabs rax, tagBits
        `or` rax, rcx
  else:
    let fb = cast[int64](optFalseBitsU)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        add rax, fb
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov [rbp + outOff], rax
  elif defined(arm64):
    if ra >= 0:
      armFmovXFromD(ctx.a, 9, ra)
    else:
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, inOff]
    if inst.op == ioBoxDouble:
      armLoadImm64X10(ctx.a, optDoubleOffsetU)
      dynasm ctx.a:
        arch aarch64
        add x9, x9, x10
    elif inst.op == ioBoxInt32:
      dynasm ctx.a:
        arch aarch64
        mov w9, w9
      armLoadImm64X10(ctx.a, optNumberTagU)
      dynasm ctx.a:
        arch aarch64
        orr x9, x9, x10
    else:
      let fb = int(optFalseBitsU)
      dynasm ctx.a:
        arch aarch64
        add x9, x9, fb
    dynasm ctx.a:
      arch aarch64
      str x9, [x24, outOff]

proc emitGuardInt32(ctx: var EmitCtx, inst: IrInst, osrMode: bool,
    failLbl: LabelName) =
  ## Tagged number -> sign-extended int64 spill. Int32-tagged values
  ## take the fast path; integral double-tagged values decode and
  ## range-check (JS values are usually double-tagged, so rejecting
  ## them here would deopt-churn every int-specialized consumer).
  ## Anything else deopts / OSR-fails.
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  when defined(amd64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("giF")
    let doneLbl = ctx.newLabel("giD")
    let intLbl = ctx.newLabel("giI")
    let numTagBits = cast[int64](optNumberTagU)
    let offBits = cast[int64](optDoubleOffsetU)
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + inOff]
      mov rcx, rax
      `shr` rcx, 49
      cmp ecx, 0x7fff
      je fwd(intLbl)
      mov rcx, rax
      movabs rdx, numTagBits
      `and` rcx, rdx
      test rcx, rcx
      jz fwd(failLbl2)
      movabs rdx, offBits
      sub rax, rdx
      movq xmm0, rax
      cvttsd2si rax, xmm0
    # cvtsi2sd xmm1, rax (REX.W), manual: the dynasm DSL form is
    # rejected at encode time (dekCheckFailed at commit).
    ctx.a.push(0xF2'u8)
    ctx.a.push(0x48'u8)
    ctx.a.push(0x0F'u8)
    ctx.a.push(0x2A'u8)
    ctx.a.push(0xC8'u8)
    dynasm ctx.a:
      arch x64
      ucomisd xmm0, xmm1
      jp fwd(failLbl2)
      jne fwd(failLbl2)
      mov rcx, rax
      `shl` rcx, 32
      `sar` rcx, 32
      cmp rax, rcx
      jne fwd(failLbl2)
      mov [rbp + outOff], rax
      jmp fwd(doneLbl)
    ctx.a.localLabel(intLbl)
    dynasm ctx.a:
      arch x64
      `shl` rax, 32
      `sar` rax, 32
      mov [rbp + outOff], rax
      jmp fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, inst.resumePc, exitBadType)
    ctx.a.localLabel(doneLbl)
  elif defined(arm64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("giF")
    let doneLbl = ctx.newLabel("giD")
    let intLbl = ctx.newLabel("giI")
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, inOff]
      lsr x10, x9, 49
      movz w11, 0x7fff
      cmp w10, w11
      b.eq fwd(intLbl)
    armLoadImm64X11(ctx.a, optNumberTagU)
    dynasm ctx.a:
      arch aarch64
      tst x9, x11
      b.eq fwd(failLbl2)
    armLoadImm64X11(ctx.a, optDoubleOffsetU)
    dynasm ctx.a:
      arch aarch64
      sub x9, x9, x11
      fmov d0, x9
      fcvtzs x10, d0
      scvtf d1, x10
      fcmp d0, d1
      b.vs fwd(failLbl2)
      b.ne fwd(failLbl2)
      lsl x11, x10, 32
      asr x11, x11, 32
      cmp x10, x11
      b.ne fwd(failLbl2)
      str x10, [x24, outOff]
      b fwd(doneLbl)
    ctx.a.localLabel(intLbl)
    dynasm ctx.a:
      arch aarch64
      lsl x9, x9, 32
      asr x9, x9, 32
      str x9, [x24, outOff]
      b fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, int32(inst.resumePc), exitBadType)
    ctx.a.localLabel(doneLbl)

proc emitGuardInt32D(ctx: var EmitCtx, inst: IrInst, osrMode: bool,
    failLbl: LabelName) =
  ## Double spill -> sign-extended int64 spill; deopts unless the double
  ## is integral and inside int32 range (NaN deopts via unordered cmp).
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  when defined(amd64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("gdF")
    let doneLbl = ctx.newLabel("gdD")
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + inOff]
      movq xmm0, rax
      cvttsd2si rax, xmm0
      cvtsi2sd xmm1, rax
      ucomisd xmm0, xmm1
      jp fwd(failLbl2)
      jne fwd(failLbl2)
      mov rcx, rax
      `shl` rcx, 32
      `sar` rcx, 32
      cmp rax, rcx
      jne fwd(failLbl2)
      mov [rbp + outOff], rax
      jmp fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, inst.resumePc, exitBadType)
    ctx.a.localLabel(doneLbl)
  elif defined(arm64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("gdF")
    let doneLbl = ctx.newLabel("gdD")
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, inOff]
      fmov d0, x9
      fcvtzs x10, d0
      scvtf d1, x10
      fcmp d0, d1
      b.vs fwd(failLbl2)
      b.ne fwd(failLbl2)
      sxtw x11, w10
      cmp x10, x11
      b.ne fwd(failLbl2)
      str x10, [x24, outOff]
      b fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, inst.resumePc, exitBadType)
    ctx.a.localLabel(doneLbl)

proc emitIntToDouble(ctx: var EmitCtx, inst: IrInst) =
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  let tr = valRegOf(ctx, inst.result)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + inOff]
      cvtsi2sd xmm0, rax
      movq rax, xmm0
    if tr >= 0:
      encMovqXmmGpr(ctx.a, Rx(tr), rax)
    else:
      dynasm ctx.a:
        arch x64
        mov [rbp + outOff], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, inOff]
      scvtf d0, x9
      fmov x9, d0
    if tr >= 0:
      armFmovDFromX(ctx.a, tr, 9)
    else:
      dynasm ctx.a:
        arch aarch64
        str x9, [x24, outOff]

proc emitIntToBool(ctx: var EmitCtx, inst: IrInst) =
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  when defined(amd64):
    let falseLbl = ctx.newLabel("ibF")
    let doneLbl = ctx.newLabel("ibD")
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + inOff]
      test rax, rax
      jz fwd(falseLbl)
      mov eax, 1
      jmp fwd(doneLbl)
    ctx.a.localLabel(falseLbl)
    dynasm ctx.a:
      arch x64
      `xor` eax, eax
    ctx.a.localLabel(doneLbl)
    dynasm ctx.a:
      arch x64
      mov [rbp + outOff], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, inOff]
      cmp x9, 0
      cset w9, ne
      str x9, [x24, outOff]

proc emitConversion(ctx: var EmitCtx, idx: int32, osrMode: bool,
    failLbl: LabelName) =
  let inst = ctx.fn.insts.data[int(idx)]
  case inst.op
  of ioGuardNumber:
    emitGuardNumber(ctx, inst, osrMode, failLbl)
  of ioGuardBool:
    emitGuardBool(ctx, inst, osrMode, failLbl)
  of ioGuardInt32:
    emitGuardInt32(ctx, inst, osrMode, failLbl)
  of ioGuardInt32D:
    emitGuardInt32D(ctx, inst, osrMode, failLbl)
  of ioToBool:
    emitToBool(ctx, inst)
  of ioIntToBool:
    emitIntToBool(ctx, inst)
  of ioIntToDouble:
    emitIntToDouble(ctx, inst)
  of ioBoxDouble, ioBoxBool, ioBoxInt32:
    emitBox(ctx, inst)
  else:
    ctx.failed = true

proc emitConversionChain(ctx: var EmitCtx, value: int32, osrMode: bool,
    failLbl: LabelName) =
  if value < 0:
    return
  var c = ctx.fn.valConvHead.data[int(value)]
  while c != optNoValue:
    let conv = ctx.fn.insts.data[int(c)]
    let nxt = conv.nextConv
    if ctx.deferBox == nil or int(c) >= int(ctx.fn.insts.len) or
        not ctx.deferBox[int(c)]:
      emitConversion(ctx, c, osrMode, failLbl)
      if conv.result >= 0:
        emitConversionChain(ctx, conv.result, osrMode, failLbl)
    c = nxt

proc emitPhiEdgeCopies(ctx: var EmitCtx, fromBlk, toBlk: int32) =
  let fn = ctx.fn
  let tb = fn.blocks.data[int(toBlk)]
  if tb.phiCount == 0:
    return
  if ctx.phiReg != nil:
    var hasPinned = false
    for j in 0 ..< int(tb.phiCount):
      let phi0 = fn.insts.data[int(tb.insts.data[j])]
      if phi0.result >= 0 and ctx.phiReg[int(phi0.result)] >= 0:
        hasPinned = true
        break
    if hasPinned:
      # Stage every incoming value (register or spill) through
      # the phi temps (parallel-assignment safe), then assign:
      # pinned phis load their register plus spill sync so
      # snapshot/deopt readers keep seeing current values.
      for j in 0 ..< int(tb.phiCount):
        let phi = fn.insts.data[int(tb.insts.data[j])]
        let off = int(phi.aux)
        let cnt = int(phi.aux2)
        var val: int32 = optNoValue
        for k in 0 ..< cnt:
          if fn.phiIns.data[off + k].pred == fromBlk:
            val = fn.phiIns.data[off + k].value
            break
        if val < 0:
          ctx.failed = true
          return
        let tmpOff = ctx.phiTempBase + j * 8
        let srcReg = valRegOf(ctx, val)
        if srcReg >= 0:
          when defined(amd64):
            x64StoreSpillXmm(ctx.a, srcReg, tmpOff)
          elif defined(arm64):
            armFmovXFromD(ctx.a, 9, srcReg)
            dynasm ctx.a:
              arch aarch64
              str x9, [x24, tmpOff]
        else:
          let srcOff = spillOff(val)
          when defined(amd64):
            dynasm ctx.a:
              arch x64
              mov rax, [rbp + srcOff]
              mov [rbp + tmpOff], rax
          elif defined(arm64):
            dynasm ctx.a:
              arch aarch64
              ldr x9, [x24, srcOff]
              str x9, [x24, tmpOff]
      for j in 0 ..< int(tb.phiCount):
        let phi = fn.insts.data[int(tb.insts.data[j])]
        let dstOff = spillOff(phi.result)
        let tmpOff = ctx.phiTempBase + j * 8
        let preg = if phi.result >= 0:
          int(ctx.phiReg[int(phi.result)]) else: -1
        if preg >= 0:
          when defined(amd64):
            x64LoadSpillXmm(ctx.a, preg, tmpOff)
            x64StoreSpillXmm(ctx.a, preg, dstOff)
          elif defined(arm64):
            dynasm ctx.a:
              arch aarch64
              ldr x9, [x24, tmpOff]
            armFmovDFromX(ctx.a, preg, 9)
            dynasm ctx.a:
              arch aarch64
              str x9, [x24, dstOff]
        else:
          when defined(amd64):
            dynasm ctx.a:
              arch x64
              mov rax, [rbp + tmpOff]
              mov [rbp + dstOff], rax
          elif defined(arm64):
            dynasm ctx.a:
              arch aarch64
              ldr x9, [x24, tmpOff]
              str x9, [x24, dstOff]
      return
  # Check whether any incoming value aliases a target phi spill slot. If
  # not, direct copies are safe; otherwise stage through scratch slots so
  # parallel assignment semantics are preserved.
  var needsTemp = false
  for j in 0 ..< int(tb.phiCount):
    let phi = fn.insts.data[int(tb.insts.data[j])]
    let off = int(phi.aux)
    let cnt = int(phi.aux2)
    var val: int32 = optNoValue
    for k in 0 ..< cnt:
      if fn.phiIns.data[off + k].pred == fromBlk:
        val = fn.phiIns.data[off + k].value
        break
    if val < 0:
      ctx.failed = true
      return
    for k in 0 ..< int(tb.phiCount):
      let other = fn.insts.data[int(tb.insts.data[k])]
      if other.result == val:
        needsTemp = true
        break
    if needsTemp:
      break
  if not needsTemp:
    for j in 0 ..< int(tb.phiCount):
      let phi = fn.insts.data[int(tb.insts.data[j])]
      let off = int(phi.aux)
      let cnt = int(phi.aux2)
      var val: int32 = optNoValue
      for k in 0 ..< cnt:
        if fn.phiIns.data[off + k].pred == fromBlk:
          val = fn.phiIns.data[off + k].value
          break
      let srcOff = spillOff(val)
      let dstOff = spillOff(phi.result)
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          mov rax, [rbp + srcOff]
          mov [rbp + dstOff], rax
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          ldr x9, [x24, srcOff]
          str x9, [x24, dstOff]
    return
  for j in 0 ..< int(tb.phiCount):
    let phi = fn.insts.data[int(tb.insts.data[j])]
    let off = int(phi.aux)
    let cnt = int(phi.aux2)
    var val: int32 = optNoValue
    for k in 0 ..< cnt:
      if fn.phiIns.data[off + k].pred == fromBlk:
        val = fn.phiIns.data[off + k].value
        break
    if val < 0:
      ctx.failed = true
      return
    let srcOff = spillOff(val)
    let tmpOff = ctx.phiTempBase + j * 8
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + srcOff]
        mov [rbp + tmpOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, srcOff]
        str x9, [x24, tmpOff]
  for j in 0 ..< int(tb.phiCount):
    let phi = fn.insts.data[int(tb.insts.data[j])]
    let dstOff = spillOff(phi.result)
    let tmpOff = ctx.phiTempBase + j * 8
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + tmpOff]
        mov [rbp + dstOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, tmpOff]
        str x9, [x24, dstOff]

proc emitBoxValueToScratch(ctx: var EmitCtx, value: int32, scratchOff: int) =
  let typ = ctx.fn.valType.data[int(value)]
  let srcOff = spillOff(value)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + srcOff]
  if typ == uint8(otDouble):
    let offBits = cast[int64](optDoubleOffsetU)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        movabs rcx, offBits
        add rax, rcx
  elif typ == uint8(otBool):
    let fb = cast[int64](optFalseBitsU)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        add rax, fb
  elif typ == uint8(otInt32):
    let tagBits = cast[int64](optNumberTagU)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov ecx, eax
        movabs rax, tagBits
        `or` rax, rcx
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov [rbp + scratchOff], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, srcOff]
    if typ == uint8(otDouble):
      armLoadImm64X10(ctx.a, optDoubleOffsetU)
      dynasm ctx.a:
        arch aarch64
        add x9, x9, x10
    elif typ == uint8(otBool):
      let fb = int(optFalseBitsU)
      dynasm ctx.a:
        arch aarch64
        add x9, x9, fb
    elif typ == uint8(otInt32):
      dynasm ctx.a:
        arch aarch64
        mov w9, w9
      armLoadImm64X10(ctx.a, optNumberTagU)
      dynasm ctx.a:
        arch aarch64
        orr x9, x9, x10
    dynasm ctx.a:
      arch aarch64
      str x9, [x24, scratchOff]

proc emitBinaryDoubleOp(ctx: var EmitCtx, inst: IrInst) =
  let res = inst.result
  let tr = valRegOf(ctx, res)
  let t = if tr >= 0: tr else: 0
  let ra = valRegOf(ctx, inst.a)
  let rb = valRegOf(ctx, inst.b)
  when defined(amd64):
    let opcode =
      case inst.op
      of ioAddD: 0x58'u8
      of ioSubD: 0x5C'u8
      of ioMulD: 0x59'u8
      else: 0x5E'u8
    if t == 0:
      loadDoubleToReg(ctx, inst.a, 0)
      loadDoubleToReg(ctx, inst.b, 1)
      x64AluXmm(ctx.a, opcode, 0, 1)
      purifyNanInReg(ctx, 0)
      x64StoreSpillXmm(ctx.a, 0, spillOff(res))
    else:
      if t == ra:
        if rb >= 0:
          x64AluXmm(ctx.a, opcode, t, rb)
        else:
          loadDoubleToReg(ctx, inst.b, 1)
          x64AluXmm(ctx.a, opcode, t, 1)
      elif t == rb:
        if inst.op == ioAddD or inst.op == ioMulD:
          if ra >= 0:
            x64AluXmm(ctx.a, opcode, t, ra)
          else:
            loadDoubleToReg(ctx, inst.a, 1)
            x64AluXmm(ctx.a, opcode, t, 1)
        else:
          loadDoubleToReg(ctx, inst.a, 0)
          x64AluXmm(ctx.a, opcode, 0, t)
          x64MovXmm(ctx.a, t, 0)
      else:
        loadDoubleToReg(ctx, inst.a, t)
        if rb >= 0:
          x64AluXmm(ctx.a, opcode, t, rb)
        else:
          loadDoubleToReg(ctx, inst.b, 1)
          x64AluXmm(ctx.a, opcode, t, 1)
      purifyNanInReg(ctx, t)
  elif defined(arm64):
    let base =
      case inst.op
      of ioAddD: 0x1E602800'u32
      of ioSubD: 0x1E603800'u32
      of ioMulD: 0x1E600800'u32
      else: 0x1E601800'u32
    if t == 0:
      loadDoubleToReg(ctx, inst.a, 0)
      loadDoubleToReg(ctx, inst.b, 1)
      armFArith(ctx.a, base, 0, 0, 1)
      purifyNanInReg(ctx, 0)
      armFmovXFromD(ctx.a, 9, 0)
      let off = spillOff(res)
      dynasm ctx.a:
        arch aarch64
        str x9, [x24, off]
    else:
      if t == ra:
        if rb >= 0:
          armFArith(ctx.a, base, t, t, rb)
        else:
          loadDoubleToReg(ctx, inst.b, 1)
          armFArith(ctx.a, base, t, t, 1)
      elif t == rb:
        if inst.op == ioAddD or inst.op == ioMulD:
          if ra >= 0:
            armFArith(ctx.a, base, t, t, ra)
          else:
            loadDoubleToReg(ctx, inst.a, 1)
            armFArith(ctx.a, base, t, t, 1)
        else:
          loadDoubleToReg(ctx, inst.a, 0)
          armFArith(ctx.a, base, 0, 0, t)
          armFmovRR(ctx.a, t, 0)
      else:
        loadDoubleToReg(ctx, inst.a, t)
        if rb >= 0:
          armFArith(ctx.a, base, t, t, rb)
        else:
          loadDoubleToReg(ctx, inst.b, 1)
          armFArith(ctx.a, base, t, t, 1)
      purifyNanInReg(ctx, t)

proc emitModDouble(ctx: var EmitCtx, inst: IrInst) =
  let res = inst.result
  let tr = valRegOf(ctx, res)
  loadDoubleToReg(ctx, inst.a, 0)
  loadDoubleToReg(ctx, inst.b, 1)
  when defined(amd64):
    # Restore -0.0: the trunc formula yields +0.0 for exact
    # divisions; rax holds a's sign bit across the computation and
    # is ORed into a zero result (JS semantics, matches fmod).
    let signBit = cast[int64](0x8000000000000000'u64)
    let nzLbl = ctx.newLabel("modNz")
    dynasm ctx.a:
      arch x64
      movq rax, xmm0
      movabs rcx, signBit
      `and` rax, rcx
      movapd xmm2, xmm0
      divsd xmm2, xmm1
      roundsd xmm2, xmm2, 3
      mulsd xmm2, xmm1
      subsd xmm0, xmm2
      movq rcx, xmm0
      test rcx, rcx
      jnz fwd(nzLbl)
      `or` rcx, rax
      movq xmm0, rcx
    ctx.a.localLabel(nzLbl)
    purifyNanInReg(ctx, 0)
    if tr >= 0:
      x64MovXmm(ctx.a, tr, 0)
    else:
      x64StoreSpillXmm(ctx.a, 0, spillOff(res))
  elif defined(arm64):
    # Same -0.0 sign restore as x64 (x11 holds a's sign bit).
    let nzLbl = ctx.newLabel("modNz")
    dynasm ctx.a:
      arch aarch64
      fmov x11, d0
    armLoadImm64X10(ctx.a, 0x8000000000000000'u64)
    dynasm ctx.a:
      arch aarch64
      `and` x11, x11, x10
      fdiv d2, d0, d1
      frintz d2, d2
      fmul d2, d2, d1
      fsub d0, d0, d2
      fmov x9, d0
    armLoadImm64X10(ctx.a, 0x7fffffffffffffff'u64)
    dynasm ctx.a:
      arch aarch64
      `and` x10, x9, x10
      cbnz x10, fwd(nzLbl)
      orr x9, x9, x11
      fmov d0, x9
    ctx.a.localLabel(nzLbl)
    purifyNanInReg(ctx, 0)
    if tr >= 0:
      armFmovRR(ctx.a, tr, 0)
    else:
      armFmovXFromD(ctx.a, 9, 0)
      let off = spillOff(res)
      dynasm ctx.a:
        arch aarch64
        str x9, [x24, off]

proc emitBitwiseDoubleOp(ctx: var EmitCtx, inst: IrInst) =
  let res = inst.result
  let tr = valRegOf(ctx, res)
  let isUnary = inst.op == ioBitNot
  let failLbl = ctx.newLabel("bwF")
  let doneLbl = ctx.newLabel("bwD")
  loadDoubleToReg(ctx, inst.a, 0)
  if not isUnary:
    loadDoubleToReg(ctx, inst.b, 1)
  when defined(amd64):
    let minBits = cast[int64](0x8000000000000000'u64)
    dynasm ctx.a:
      arch x64
      cvttsd2si r8, xmm0
      movabs r11, minBits
      cmp r8, r11
      je fwd(failLbl)
    if not isUnary:
      dynasm ctx.a:
        arch x64
        cvttsd2si r9, xmm1
        cmp r9, r11
        je fwd(failLbl)
    if isUnary:
      dynasm ctx.a:
        arch x64
        mov eax, r8d
        `not` eax
        cvtsi2sd xmm0, eax
    else:
      case inst.op
      of ioBitAnd:
        dynasm ctx.a:
          arch x64
          mov eax, r8d
          `and` eax, r9d
          cvtsi2sd xmm0, eax
      of ioBitOr:
        dynasm ctx.a:
          arch x64
          mov eax, r8d
          `or` eax, r9d
          cvtsi2sd xmm0, eax
      of ioBitXor:
        dynasm ctx.a:
          arch x64
          mov eax, r8d
          `xor` eax, r9d
          cvtsi2sd xmm0, eax
      of ioShl:
        dynasm ctx.a:
          arch x64
          mov ecx, r9d
          `and` ecx, 31
          mov eax, r8d
          `shl` eax, cl
          cvtsi2sd xmm0, eax
      of ioShr:
        dynasm ctx.a:
          arch x64
          mov ecx, r9d
          `and` ecx, 31
          mov eax, r8d
          `sar` eax, cl
          cvtsi2sd xmm0, eax
      of ioUShr:
        dynasm ctx.a:
          arch x64
          mov ecx, r9d
          `and` ecx, 31
          mov eax, r8d
          `shr` eax, cl
          mov eax, eax
          cvtsi2sd xmm0, rax
      else:
        discard
    if tr >= 0:
      x64MovXmm(ctx.a, tr, 0)
    else:
      x64StoreSpillXmm(ctx.a, 0, spillOff(res))
    dynasm ctx.a:
      arch x64
      jmp fwd(doneLbl)
    ctx.a.localLabel(failLbl)
    emitDeopt(ctx, inst.pc, exitOverflow)
    ctx.a.localLabel(doneLbl)
  elif defined(arm64):
    armLoadImm64X9(ctx.a, 0x43E0000000000000'u64)
    dynasm ctx.a:
      arch aarch64
      fmov d2, x9
      fcmp d0, d2
      b.ge fwd(failLbl)
    if not isUnary:
      dynasm ctx.a:
        arch aarch64
        fcmp d1, d2
        b.ge fwd(failLbl)
    armLoadImm64X9(ctx.a, 0xC3E0000000000000'u64)
    dynasm ctx.a:
      arch aarch64
      fmov d2, x9
      fcmp d0, d2
      b.le fwd(failLbl)
    if not isUnary:
      dynasm ctx.a:
        arch aarch64
        fcmp d1, d2
        b.le fwd(failLbl)
    dynasm ctx.a:
      arch aarch64
      fcvtzs x8, d0
    if not isUnary:
      dynasm ctx.a:
        arch aarch64
        fcvtzs x9, d1
    if isUnary:
      dynasm ctx.a:
        arch aarch64
        mvn w10, w8
        sxtw x10, w10
        scvtf d0, x10
    else:
      case inst.op
      of ioBitAnd:
        dynasm ctx.a:
          arch aarch64
          `and` w10, w8, w9
          sxtw x10, w10
          scvtf d0, x10
      of ioBitOr:
        dynasm ctx.a:
          arch aarch64
          orr w10, w8, w9
          sxtw x10, w10
          scvtf d0, x10
      of ioBitXor:
        dynasm ctx.a:
          arch aarch64
          eor w10, w8, w9
          sxtw x10, w10
          scvtf d0, x10
      of ioShl:
        dynasm ctx.a:
          arch aarch64
          `and` w9, w9, 31
          lsl w10, w8, w9
          sxtw x10, w10
          scvtf d0, x10
      of ioShr:
        dynasm ctx.a:
          arch aarch64
          `and` w9, w9, 31
          asr w10, w8, w9
          sxtw x10, w10
          scvtf d0, x10
      of ioUShr:
        dynasm ctx.a:
          arch aarch64
          `and` w9, w9, 31
          lsr w10, w8, w9
          scvtf d0, x10
      else:
        discard
    if tr >= 0:
      armFmovRR(ctx.a, tr, 0)
    else:
      armFmovXFromD(ctx.a, 9, 0)
      let off = spillOff(res)
      dynasm ctx.a:
        arch aarch64
        str x9, [x24, off]
    dynasm ctx.a:
      arch aarch64
      b fwd(doneLbl)
    ctx.a.localLabel(failLbl)
    emitDeopt(ctx, inst.pc, exitOverflow)
    ctx.a.localLabel(doneLbl)

proc emitPopFrameHandlersCall(ctx: var EmitCtx)

proc emitDynamicCall(ctx: var EmitCtx, inst: IrInst, finishLbl: LabelName,
    idx: int32) =
  let fn = ctx.fn
  let argc = int(inst.aux2)
  let argOff = int(inst.aux)
  let infoBase = ctx.callInfoBase
  let argBase = ctx.hostArgBase
  let resOff = spillOff(inst.result)
  let calleeOff = spillOff(inst.a)
  let fnAddr = cast[int64](cast[pointer](jitOptCallDynamicHelper))
  let offTarget = infoBase + offCallInfoTarget
  let offCallee = infoBase + offCallInfoCallee
  let offArgs = infoBase + offCallInfoArgs
  let offArgc = infoBase + offCallInfoArgc
  let offOut = infoBase + offCallInfoOut
  let offThis = infoBase + offCallInfoThis
  let offHasThis = infoBase + offCallInfoHasThis
  let offSite = infoBase + offCallInfoSite
  # Caller context for IC learning in the dynamic helper;
  # receiver override from `ioCall.b`, or from an inline guard's
  # threaded `thisVal` (guard fakes carry their result id in `b`).
  let callerAddr = cast[int64](cast[int](fn.cb))
  let siteVal = int(inst.site)
  let recvVal = if inst.thisVal > 0: inst.thisVal - 1
    elif inst.op == ioCall and inst.b >= 0 and
        int(inst.b) < int(fn.numValues): inst.b
    else: -1'i32
  let hasThisVal = recvVal >= 0
  let thisOff = if hasThisVal: spillOff(recvVal) else: 0
  when defined(amd64):
    for j in 0 ..< argc:
      let v = fn.callArgs.data[argOff + j]
      let bs = if v >= 0 and int(v) < int(fn.numValues):
        ctx.boxSrc[int(v)] else: -1
      emitBoxValueToScratch(ctx, (if bs >= 0: bs else: v),
        argBase + j * 8)
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + calleeOff]
      mov [rbp + offCallee], rax
      lea rax, [rbp + argBase]
      mov [rbp + offArgs], rax
      mov dword [rbp + offArgc], argc
      mov qword [rbp + offOut], 0
      mov dword [rbp + offSite], siteVal
      mov dword [rbp + offHasThis], 0
      mov qword [rbp + offThis], 0
    if hasThisVal:
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + thisOff]
        mov [rbp + offThis], rax
        mov dword [rbp + offHasThis], 1
    dynasm ctx.a:
      arch x64
      movabs rax, callerAddr
      mov [rbp + offTarget], rax
    emitPushRoots(ctx, idx)
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r15
        lea rdx, [rbp + infoBase]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r15
        lea rsi, [rbp + infoBase]
        movabs rax, fnAddr
        call rax
    let statusOff = ctx.callOutOff
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
    let nonRetLbl = ctx.newLabel("dNR")
    let otherLbl = ctx.newLabel("dOT")
    dynasm ctx.a:
      arch x64
      cmp eax, runReturn
      jne fwd(nonRetLbl)
      mov rax, [rbp + offOut]
      mov [rbp + resOff], rax
      jmp fwd(finishLbl)
    ctx.a.localLabel(nonRetLbl)
    dynasm ctx.a:
      arch x64
      cmp eax, runUnhandledOp
      jne fwd(otherLbl)
    emitDeopt(ctx, inst.pc)
    ctx.a.localLabel(otherLbl)
    dynasm ctx.a:
      arch x64
      mov rdx, [rbp + offOut]
      mov rcx, [r15 + offEntryOut]
      mov [rcx], rdx
      mov dword [rbp + statusOff], eax
    if catchPcFor(ctx, inst.pc) >= 0:
      emitCatchDeopt(ctx, inst)
    else:
      if ctx.hasHandlers:
        emitPopFrameHandlersCall(ctx)
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + statusOff]
        jmp fwd("optEpi")
  elif defined(arm64):
    for j in 0 ..< argc:
      let v = fn.callArgs.data[argOff + j]
      let bs = if v >= 0 and int(v) < int(fn.numValues):
        ctx.boxSrc[int(v)] else: -1
      emitBoxValueToScratch(ctx, (if bs >= 0: bs else: v),
        argBase + j * 8)
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, calleeOff]
      str x9, [x24, offCallee]
      add x9, x24, argBase
      str x9, [x24, offArgs]
      mov w9, argc
      str w9, [x24, offArgc]
      mov x9, 0
      str x9, [x24, offOut]
      mov w9, siteVal
      str w9, [x24, offSite]
      mov w9, 0
      str w9, [x24, offHasThis]
      str x9, [x24, offThis]
      mov x0, x23
      add x1, x24, infoBase
    if hasThisVal:
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, thisOff]
        str x9, [x24, offThis]
        mov w9, 1
        str w9, [x24, offHasThis]
    armLoadImm64X9(ctx.a, cast[uint64](callerAddr))
    dynasm ctx.a:
      arch aarch64
      str x9, [x24, offTarget]
    emitPushRoots(ctx, idx)
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
    let statusOff = ctx.callOutOff
    dynasm ctx.a:
      arch aarch64
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
    let nonRetLbl = ctx.newLabel("dNR")
    let otherLbl = ctx.newLabel("dOT")
    dynasm ctx.a:
      arch aarch64
      cmp w0, runReturn
      b.ne fwd(nonRetLbl)
      ldr x9, [x24, offOut]
      str x9, [x24, resOff]
      b fwd(finishLbl)
    ctx.a.localLabel(nonRetLbl)
    dynasm ctx.a:
      arch aarch64
      cmp w0, runUnhandledOp
      b.ne fwd(otherLbl)
    emitDeopt(ctx, inst.pc)
    ctx.a.localLabel(otherLbl)
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, offOut]
      ldr x10, [x23, offEntryOut]
      str x9, [x10]
      str w0, [x24, statusOff]
    if catchPcFor(ctx, inst.pc) >= 0:
      emitCatchDeopt(ctx, inst)
    else:
      if ctx.hasHandlers:
        emitPopFrameHandlersCall(ctx)
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, statusOff]
        b fwd("optEpi")

proc emitSlowInfoOutPc(ctx: var EmitCtx, pc: int32, outOff: int) =
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov dword [rbp + ctx.callInfoBase + offSlowInfoPc], pc
      lea rax, [rbp + outOff]
      mov [rbp + ctx.callInfoBase + offSlowInfoOut], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov w9, pc
      str w9, [x24, ctx.callInfoBase + offSlowInfoPc]
      add x9, x24, outOff
      str x9, [x24, ctx.callInfoBase + offSlowInfoOut]

proc emitSlowInfoSpillRoots(ctx: var EmitCtx, idx: int32) =
  let rp = rootPtrFor(ctx, idx)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov [rbp + ctx.callInfoBase + offSlowInfoSpills], rbp
    if rp != 0:
      dynasm ctx.a:
        arch x64
        movabs rax, rp
        mov [rbp + ctx.callInfoBase + offSlowInfoRoots], rax
    else:
      dynasm ctx.a:
        arch x64
        mov qword [rbp + ctx.callInfoBase + offSlowInfoRoots], 0
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      str x24, [x24, ctx.callInfoBase + offSlowInfoSpills]
    if rp != 0:
      armLoadImm64X9(ctx.a, cast[uint64](rp))
      dynasm ctx.a:
        arch aarch64
        str x9, [x24, ctx.callInfoBase + offSlowInfoRoots]
    else:
      dynasm ctx.a:
        arch aarch64
        mov x9, 0
        str x9, [x24, ctx.callInfoBase + offSlowInfoRoots]

proc emitCallExecInfo(ctx: var EmitCtx, fnAddr: int64) =
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r13
        lea rdx, [rbp + ctx.callInfoBase]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r13
        lea rsi, [rbp + ctx.callInfoBase]
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov x0, x21
      add x1, x24, ctx.callInfoBase
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16

proc emitCallArgsInfo(ctx: var EmitCtx, fnAddr: int64) =
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r15
        lea rdx, [rbp + ctx.callInfoBase]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r15
        lea rsi, [rbp + ctx.callInfoBase]
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov x0, x23
      add x1, x24, ctx.callInfoBase
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16

proc emitCallArgsInfoRooted(ctx: var EmitCtx, idx: int32, fnAddr: int64) =
  ## Call an args/info helper while pushing the safepoint's live tagged
  ## roots, preserving the helper status across the pop call.
  let statusOff = ctx.callOutOff
  emitPushRoots(ctx, idx)
  emitCallArgsInfo(ctx, fnAddr)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      str w0, [x24, statusOff]
  emitPopRoots(ctx, idx)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]

proc emitIsNumberOp(ctx: var EmitCtx, inst: IrInst) =
  let srcOff = spillOff(inst.a)
  let resOff = spillOff(inst.result)
  let trueLbl = ctx.newLabel("isnT")
  let doneLbl = ctx.newLabel("isnD")
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + srcOff]
      movabs rcx, optNumberTagU
      test rax, rcx
      jnz fwd(trueLbl)
      mov qword [rbp + resOff], 0
      jmp fwd(doneLbl)
    ctx.a.localLabel(trueLbl)
    dynasm ctx.a:
      arch x64
      mov qword [rbp + resOff], 1
    ctx.a.localLabel(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, srcOff]
    armLoadImm64X10(ctx.a, optNumberTagU)
    dynasm ctx.a:
      arch aarch64
      tst x9, x10
      b.ne fwd(trueLbl)
      mov x9, 0
      str x9, [x24, resOff]
      b fwd(doneLbl)
    ctx.a.localLabel(trueLbl)
    dynasm ctx.a:
      arch aarch64
      mov x9, 1
      str x9, [x24, resOff]
    ctx.a.localLabel(doneLbl)

proc emitGetLengthOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let baseOff = spillOff(inst.a)
  let resOff = spillOff(inst.result)
  let outScratch = ctx.hostOutBase
  let strLbl = ctx.newLabel("glS")
  let arrLbl = ctx.newLabel("glA")
  let slowLbl = ctx.newLabel("glF")
  let deoptLbl = ctx.newLabel("glDp")
  let doneLbl = ctx.newLabel("glD")
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + baseOff]
      movabs r11, optNotCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, stringKindU
      je fwd(strLbl)
      cmp ecx, 2
      je fwd(arrLbl)
      jmp fwd(slowLbl)
    ctx.a.localLabel(strLbl)
    dynasm ctx.a:
      arch x64
      mov ecx, [rax + offStringLength]
      movabs rdx, optNumberTagU
      add rcx, rdx
      mov [rbp + resOff], rcx
      jmp fwd(doneLbl)
    ctx.a.localLabel(arrLbl)
    dynasm ctx.a:
      arch x64
      mov ecx, [rax + offArrayLength]
      movabs rdx, optNumberTagU
      add rcx, rdx
      mov [rbp + resOff], rcx
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, baseOff]
    armLoadImm64X10(ctx.a, optNotCellMaskU)
    dynasm ctx.a:
      arch aarch64
      tst x9, x10
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w10, [x9, offCellKind]
      cmp w10, stringKindU
      b.eq fwd(strLbl)
      cmp w10, 2
      b.eq fwd(arrLbl)
      b fwd(slowLbl)
    ctx.a.localLabel(strLbl)
    dynasm ctx.a:
      arch aarch64
      ldr w10, [x9, offStringLength]
    armLoadImm64X11(ctx.a, optNumberTagU)
    dynasm ctx.a:
      arch aarch64
      add x10, x10, x11
      str x10, [x24, resOff]
      b fwd(doneLbl)
    ctx.a.localLabel(arrLbl)
    dynasm ctx.a:
      arch aarch64
      ldr w10, [x9, offArrayLength]
    armLoadImm64X11(ctx.a, optNumberTagU)
    dynasm ctx.a:
      arch aarch64
      add x10, x10, x11
      str x10, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(slowLbl)
  if (inst.flags and irFlagInlined) != 0:
    emitDeopt(ctx, inst.pc)
  else:
    let bcIns = ctx.fn.cb.unlinked.instrs[int(inst.pc)]
    let bcAOff = int(bcIns.a) * 8
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + baseOff]
        mov [rbx + bcAOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, baseOff]
        str x9, [x19, bcAOff]
    emitSlowInfoOutPc(ctx, inst.pc, outScratch)
    emitCallArgsInfoRooted(ctx, idx, cast[int64](cast[pointer](jitOptExtensionFallback)))
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        test eax, eax
        jz fwd(deoptLbl)
        mov rax, [rbp + outScratch]
        mov [rbp + resOff], rax
        jmp fwd(doneLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        cbz w0, fwd(deoptLbl)
        ldr x9, [x24, outScratch]
        str x9, [x24, resOff]
        b fwd(doneLbl)
    ctx.a.localLabel(deoptLbl)
    emitDeopt(ctx, inst.pc)
  ctx.a.localLabel(doneLbl)

proc emitStringConcatOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let aOff = spillOff(inst.a)
  let bOff = spillOff(inst.b)
  let resOff = spillOff(inst.result)
  let outScratch = ctx.hostOutBase
  let slowLbl = ctx.newLabel("ccSlow")
  let extLbl = ctx.newLabel("ccExt")
  let copyALbl = ctx.newLabel("ccA")
  let copyBLbl = ctx.newLabel("ccB")
  let extDeoptLbl = ctx.newLabel("ccEDp")
  let slowDeoptLbl = ctx.newLabel("ccSDp")
  let doneLbl = ctx.newLabel("ccD")
  let offFreeRope = offRuntimeFreeLists + ropeCellClass * 8
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + aOff]
      mov rdx, [rbp + bOff]
      movabs r11, optNotCellMaskU
      test rax, r11
      jnz fwd(extLbl)
      test rax, rax
      jz fwd(extLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, stringKindU
      jne fwd(extLbl)
      test rdx, r11
      jnz fwd(extLbl)
      test rdx, rdx
      jz fwd(extLbl)
      movzx ecx, byte [rdx + offCellKind]
      cmp ecx, stringKindU
      jne fwd(extLbl)
      mov ecx, [rax + offStringLength]
      test ecx, ecx
      jz fwd(copyBLbl)
      mov esi, [rdx + offStringLength]
      test esi, esi
      jz fwd(copyALbl)
      mov r8d, ecx
      add r8d, esi
      jc fwd(slowLbl)
      mov r9, [r13 + offExecRt]
      mov r10, [r9 + offRuntimeHeapBytes]
      add r10, ropeCellSize
      cmp r10, [r9 + offRuntimeNextGcBytes]
      ja fwd(slowLbl)
      mov r11, [r9 + offFreeRope]
      test r11, r11
      jz fwd(slowLbl)
      mov rcx, [r11]
      mov [r9 + offFreeRope], rcx
      mov rcx, [r9 + offRuntimeAllocated]
      mov [r11], rcx
      mov [r9 + offRuntimeAllocated], r11
      mov [r9 + offRuntimeHeapBytes], r10
      mov dword [r11 + offCellSize], ropeCellSize
      mov byte [r11 + offCellKind], stringKindU
      mov byte [r11 + offCellMarked], 0
      mov word [r11 + offCellReserved], 0
      mov dword [r11 + offCellShapeId], 0
      mov [r11 + offStringLength], r8d
      mov dword [r11 + offStringHash], 0
      movzx ecx, byte [rax + offStringFlags]
      movzx esi, byte [rdx + offStringFlags]
      `and` ecx, esi
      `and` ecx, 1
      `or` ecx, stringRopeFlagU
      mov [r11 + offStringFlags], cl
      movzx ecx, byte [rax + offStringEncoding]
      movzx esi, byte [rdx + offStringEncoding]
      cmp ecx, stringUtf16U
      cmove esi, ecx
      mov [r11 + offStringEncoding], sil
      mov word [r11 + offStringReserved], 0
      mov [r11 + offStringPayload], rax
      mov [r11 + offStringPayload + 8], rdx
      mov [rbp + resOff], r11
      jmp fwd(doneLbl)
    ctx.a.localLabel(copyALbl)
    dynasm ctx.a:
      arch x64
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
    ctx.a.localLabel(copyBLbl)
    dynasm ctx.a:
      arch x64
      mov [rbp + resOff], rdx
      jmp fwd(doneLbl)
  elif defined(arm64):
    # ARM64 fast path mirrors x64.
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, aOff]
      ldr x10, [x24, bOff]
    armLoadImm64X11(ctx.a, optNotCellMaskU)
    dynasm ctx.a:
      arch aarch64
      tst x9, x11
      b.ne fwd(extLbl)
      cbz x9, fwd(extLbl)
      ldrb w12, [x9, offCellKind]
      cmp w12, stringKindU
      b.ne fwd(extLbl)
      tst x10, x11
      b.ne fwd(extLbl)
      cbz x10, fwd(extLbl)
      ldrb w12, [x10, offCellKind]
      cmp w12, stringKindU
      b.ne fwd(extLbl)
      ldr w13, [x9, offStringLength]
      cbz w13, fwd(copyBLbl)
      ldr w14, [x10, offStringLength]
      cbz w14, fwd(copyALbl)
      add w15, w13, w14
      cmp w15, w13
      b.lt fwd(slowLbl)
      ldr x12, [x21, offExecRt]
      ldr x13, [x12, offRuntimeHeapBytes]
      add x13, x13, ropeCellSize
      ldr x14, [x12, offRuntimeNextGcBytes]
      cmp x13, x14
      b.gt fwd(slowLbl)
      ldr x11, [x12, offFreeRope]
      cbz x11, fwd(slowLbl)
      ldr x14, [x11]
      str x14, [x12, offFreeRope]
      ldr x14, [x12, offRuntimeAllocated]
      str x14, [x11]
      str x11, [x12, offRuntimeAllocated]
      str x13, [x12, offRuntimeHeapBytes]
      mov w14, ropeCellSize
      str w14, [x11, offCellSize]
      mov w14, stringKindU
      strb w14, [x11, offCellKind]
      mov w14, 0
      strb w14, [x11, offCellMarked]
      str w14, [x11, offCellReserved]
      str w14, [x11, offCellShapeId]
      str w15, [x11, offStringLength]
      str w14, [x11, offStringHash]
      ldrb w13, [x9, offStringFlags]
      ldrb w14, [x10, offStringFlags]
      `and` w13, w13, w14
      `and` w13, w13, 1
      orr w13, w13, stringRopeFlagU
      strb w13, [x11, offStringFlags]
      ldrb w13, [x9, offStringEncoding]
      ldrb w14, [x10, offStringEncoding]
      cmp w13, stringUtf16U
      csel w14, w13, w14, eq
      strb w14, [x11, offStringEncoding]
      mov w14, 0
      str w14, [x11, offStringReserved]
      str x9, [x11, offStringPayload]
      str x10, [x11, offStringPayload + 8]
      str x11, [x24, resOff]
      b fwd(doneLbl)
    ctx.a.localLabel(copyALbl)
    dynasm ctx.a:
      arch aarch64
      str x9, [x24, resOff]
      b fwd(doneLbl)
    ctx.a.localLabel(copyBLbl)
    dynasm ctx.a:
      arch aarch64
      str x10, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(extLbl)
  if (inst.flags and irFlagInlined) != 0:
    emitDeopt(ctx, inst.pc)
  else:
    let bcIns = ctx.fn.cb.unlinked.instrs[int(inst.pc)]
    let bcAOff = int(bcIns.a) * 8
    let bcBOff = int(bcIns.b) * 8
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + aOff]
        mov [rbx + bcAOff], rax
        mov rax, [rbp + bOff]
        mov [rbx + bcBOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, aOff]
        str x9, [x19, bcAOff]
        ldr x9, [x24, bOff]
        str x9, [x19, bcBOff]
    emitSlowInfoOutPc(ctx, inst.pc, outScratch)
    emitCallArgsInfoRooted(ctx, idx, cast[int64](cast[pointer](jitOptExtensionFallback)))
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        test eax, eax
        jz fwd(extDeoptLbl)
        mov rax, [rbp + outScratch]
        mov [rbp + resOff], rax
        jmp fwd(doneLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        cbz w0, fwd(extDeoptLbl)
        ldr x9, [x24, outScratch]
        str x9, [x24, resOff]
        b fwd(doneLbl)
    ctx.a.localLabel(extDeoptLbl)
    emitDeopt(ctx, inst.pc)
  ctx.a.localLabel(slowLbl)
  if (inst.flags and irFlagInlined) != 0:
    emitDeopt(ctx, inst.pc)
  else:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, inst.a
        mov [rbp + ctx.callInfoBase + offSlowInfoA], rax
        mov rax, inst.b
        mov [rbp + ctx.callInfoBase + offSlowInfoB], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        mov x9, inst.a
        str x9, [x24, ctx.callInfoBase + offSlowInfoA]
        mov x9, inst.b
        str x9, [x24, ctx.callInfoBase + offSlowInfoB]
    emitSlowInfoSpillRoots(ctx, idx)
    emitSlowInfoOutPc(ctx, inst.pc, outScratch)
    let statusOff = ctx.callOutOff
    emitPushRoots(ctx, idx)
    emitCallExecInfo(ctx, cast[int64](cast[pointer](jitOptStringConcatSlow)))
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov dword [rbp + statusOff], eax
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + statusOff]
        test eax, eax
        jz fwd(slowDeoptLbl)
        mov rax, [rbp + outScratch]
        mov [rbp + resOff], rax
        jmp fwd(doneLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        str w0, [x24, statusOff]
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, statusOff]
        cbz w0, fwd(slowDeoptLbl)
        ldr x9, [x24, outScratch]
        str x9, [x24, resOff]
        b fwd(doneLbl)
    ctx.a.localLabel(slowDeoptLbl)
    emitDeopt(ctx, inst.pc)
  ctx.a.localLabel(doneLbl)

proc emitStringCharOp(ctx: var EmitCtx, idx: int32, inst: IrInst,
    wantCode: bool) =
  let baseOff = spillOff(inst.a)
  let idxOff = spillOff(inst.b)
  let resOff = spillOff(inst.result)
  let outScratch = ctx.hostOutBase
  let intIndex = ctx.fn.valType.data[int(inst.b)] == uint8(otInt32)
  let intResult = wantCode and inst.result >= 0 and
    ctx.fn.valType.data[int(inst.result)] == uint8(otInt32)
  let flatLbl = ctx.newLabel("scF")
  let intIdxLbl = ctx.newLabel("scI")
  let idxOkLbl = ctx.newLabel("scX")
  let utf16Lbl = ctx.newLabel("scU")
  let unitDoneLbl = ctx.newLabel("scN")
  let slowLbl = ctx.newLabel("scS")
  let deoptLbl = ctx.newLabel("scDp")
  let doneLbl = ctx.newLabel("scD")
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + baseOff]
      mov rdx, [rbp + idxOff]
    dynasm ctx.a:
      arch x64
      movabs r11, optNotCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
    dynasm ctx.a:
      arch x64
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, stringKindU
      jne fwd(slowLbl)
    dynasm ctx.a:
      arch x64
      movzx ecx, byte [rax + offStringFlags]
      mov esi, ecx
      `and` esi, stringRopeFlagU
      jz fwd(flatLbl)
      mov esi, ecx
      `and` esi, stringFlatFlagU
      jz fwd(slowLbl)
      mov rax, [rax + offStringPayload]
    ctx.a.localLabel(flatLbl)
    if intIndex:
      dynasm ctx.a:
        arch x64
        mov r8d, edx
        test r8d, r8d
        js fwd(slowLbl)
    else:
      dynasm ctx.a:
        arch x64
        mov rcx, rdx
        `shr` rcx, 49
        cmp ecx, 0x7fff
        je fwd(intIdxLbl)
        test ecx, ecx
        jz fwd(slowLbl)
        movabs r9, optDoubleOffsetU
        sub rdx, r9
        movq xmm0, rdx
        cvttsd2si r8, xmm0
        test r8, r8
        js fwd(slowLbl)
        cvtsi2sd xmm1, r8
        ucomisd xmm0, xmm1
        jp fwd(slowLbl)
        jne fwd(slowLbl)
        jmp fwd(idxOkLbl)
      ctx.a.localLabel(intIdxLbl)
      dynasm ctx.a:
        arch x64
        mov r8d, edx
        test r8d, r8d
        js fwd(slowLbl)
    ctx.a.localLabel(idxOkLbl)
    dynasm ctx.a:
      arch x64
      mov ecx, [rax + offStringLength]
      cmp r8, rcx
      jae fwd(slowLbl)
      cmp byte [rax + offStringEncoding], stringUtf16U
      je fwd(utf16Lbl)
      lea r10, [rax + offStringPayload]
      movzx r9d, byte [r10 + r8*1]
      jmp fwd(unitDoneLbl)
    ctx.a.localLabel(utf16Lbl)
    dynasm ctx.a:
      arch x64
      lea r10, [rax + offStringPayload]
      `shl` r8, 1
      movzx r9d, word [r10 + r8*1]
    ctx.a.localLabel(unitDoneLbl)
    if wantCode:
      if intResult:
        dynasm ctx.a:
          arch x64
          mov [rbp + resOff], r9
          jmp fwd(doneLbl)
      else:
        dynasm ctx.a:
          arch x64
          cvtsi2sd xmm0, r9d
          movq rax, xmm0
          movabs rcx, optDoubleOffsetU
          add rax, rcx
          mov [rbp + resOff], rax
          jmp fwd(doneLbl)
    else:
      dynasm ctx.a:
        arch x64
        cmp r9d, 255
        ja fwd(slowLbl)
        mov r10, [r13 + offExecRt]
        add r10, offRuntimeCharStrings
        `shl` r9, 3
        mov r11, [r10 + r9*1]
        test r11, r11
        jz fwd(slowLbl)
        mov [rbp + resOff], r11
        jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, baseOff]
      ldr x10, [x24, idxOff]
    armLoadImm64X11(ctx.a, optNotCellMaskU)
    dynasm ctx.a:
      arch aarch64
      tst x9, x11
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w12, [x9, offCellKind]
      cmp w12, stringKindU
      b.ne fwd(slowLbl)
      ldrb w12, [x9, offStringFlags]
      mov w13, stringRopeFlagU
      tst w12, w13
      b.eq fwd(flatLbl)
      mov w13, stringFlatFlagU
      tst w12, w13
      b.eq fwd(slowLbl)
      ldr x9, [x9, offStringPayload]
    ctx.a.localLabel(flatLbl)
    if intIndex:
      dynasm ctx.a:
        arch aarch64
        ldr w13, [x24, idxOff]
        cmp w13, 0
        b.lt fwd(slowLbl)
    else:
      dynasm ctx.a:
        arch aarch64
        lsr x11, x10, 49
        movz x12, 0x7fff
        cmp x11, x12
        b.eq fwd(intIdxLbl)
        cbz w11, fwd(slowLbl)
      armLoadImm64X11(ctx.a, optDoubleOffsetU)
      dynasm ctx.a:
        arch aarch64
        sub x10, x10, x11
        fmov d0, x10
        fcvtzs x13, d0
        cmp x13, 0
        b.lt fwd(slowLbl)
        scvtf d1, x13
        fcmp d0, d1
        b.vs fwd(slowLbl)
        b.ne fwd(slowLbl)
        b fwd(idxOkLbl)
      ctx.a.localLabel(intIdxLbl)
      dynasm ctx.a:
        arch aarch64
        ldr w13, [x24, idxOff]
        cmp w13, 0
        b.lt fwd(slowLbl)
    ctx.a.localLabel(idxOkLbl)
    dynasm ctx.a:
      arch aarch64
      ldr w12, [x9, offStringLength]
      cmp x13, x12
      b.ge fwd(slowLbl)
      ldrb w12, [x9, offStringEncoding]
      cmp w12, stringUtf16U
      b.eq fwd(utf16Lbl)
      add x11, x9, offStringPayload
      add x11, x11, x13
      ldrb w12, [x11]
      b fwd(unitDoneLbl)
    ctx.a.localLabel(utf16Lbl)
    dynasm ctx.a:
      arch aarch64
      add x11, x9, offStringPayload
      lsl x14, x13, 1
      add x11, x11, x14
      ldrb w12, [x11]
      ldrb w14, [x11, 1]
      lsl w14, w14, 8
      orr w12, w12, w14
    ctx.a.localLabel(unitDoneLbl)
    if wantCode:
      if intResult:
        dynasm ctx.a:
          arch aarch64
          str x12, [x24, resOff]
          b fwd(doneLbl)
      else:
        dynasm ctx.a:
          arch aarch64
          scvtf d0, w12
          fmov x9, d0
        armLoadImm64X10(ctx.a, optDoubleOffsetU)
        dynasm ctx.a:
          arch aarch64
          add x9, x9, x10
          str x9, [x24, resOff]
          b fwd(doneLbl)
    else:
      dynasm ctx.a:
        arch aarch64
        cmp w12, 255
        b.gt fwd(slowLbl)
        ldr x10, [x21, offExecRt]
        add x10, x10, offRuntimeCharStrings
        lsl x14, x12, 3
        add x10, x10, x14
        ldr x11, [x10]
        cbz x11, fwd(slowLbl)
        str x11, [x24, resOff]
        b fwd(doneLbl)
  ctx.a.localLabel(slowLbl)
  if intIndex or intResult:
    emitDeopt(ctx, inst.pc, exitBadIndexing)
  elif (inst.flags and irFlagInlined) != 0:
    emitDeopt(ctx, inst.pc, exitBadIndexing)
  else:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + baseOff]
        mov [rbp + ctx.callInfoBase + offSlowInfoA], rax
        mov rax, [rbp + idxOff]
        mov [rbp + ctx.callInfoBase + offSlowInfoB], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, baseOff]
        str x9, [x24, ctx.callInfoBase + offSlowInfoA]
        ldr x9, [x24, idxOff]
        str x9, [x24, ctx.callInfoBase + offSlowInfoB]
    emitSlowInfoSpillRoots(ctx, idx)
    emitSlowInfoOutPc(ctx, inst.pc, outScratch)
    let helper = if wantCode:
      cast[int64](cast[pointer](jitOptStringCharCodeAtSlow))
    else:
      cast[int64](cast[pointer](jitOptStringIndexSlow))
    let statusOff = ctx.callOutOff
    emitPushRoots(ctx, idx)
    emitCallExecInfo(ctx, helper)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov dword [rbp + statusOff], eax
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + statusOff]
        test eax, eax
        jz fwd(deoptLbl)
        mov rax, [rbp + outScratch]
        mov [rbp + resOff], rax
        jmp fwd(doneLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        str w0, [x24, statusOff]
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, statusOff]
        cbz w0, fwd(deoptLbl)
        ldr x9, [x24, outScratch]
        str x9, [x24, resOff]
        b fwd(doneLbl)
    ctx.a.localLabel(deoptLbl)
    emitDeopt(ctx, inst.pc, exitBadIndexing)
  ctx.a.localLabel(doneLbl)

proc emitArrayGetOp(ctx: var EmitCtx, inst: IrInst) =
  let baseOff = spillOff(inst.a)
  let idxOff = spillOff(inst.b)
  let resOff = spillOff(inst.result)
  let slowLbl = ctx.newLabel("agS")
  let intLbl = ctx.newLabel("agI")
  let idxOkLbl = ctx.newLabel("agX")
  let doneLbl = ctx.newLabel("agD")
  let noBounds = (inst.flags and irFlagNoBoundsCheck) != 0
  let intIndex = ctx.fn.valType.data[int(inst.b)] == uint8(otInt32)
  if intIndex:
    # Raw sign-extended int32 index spill: no tag dispatch or
    # double conversion. Bounds/sign checks elided when proven.
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + baseOff]
        mov rdx, [rbp + idxOff]
        movabs r11, optNotCellMaskU
        test rax, r11
        jnz fwd(slowLbl)
        test rax, rax
        jz fwd(slowLbl)
        movzx ecx, byte [rax + offCellKind]
        cmp ecx, 2
        jne fwd(slowLbl)
        mov ecx, edx
      if not noBounds:
        dynasm ctx.a:
          arch x64
          test ecx, ecx
          js fwd(slowLbl)
          cmp ecx, [rax + offArrayLength]
          jae fwd(slowLbl)
      dynasm ctx.a:
        arch x64
        mov rdx, [rax + offArrayElems]
        mov rdx, [rdx + rcx*8]
        test rdx, rdx
        jz fwd(slowLbl)
        mov [rbp + resOff], rdx
        jmp fwd(doneLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, baseOff]
        ldr x10, [x24, idxOff]
      armLoadImm64X11(ctx.a, optNotCellMaskU)
      dynasm ctx.a:
        arch aarch64
        tst x9, x11
        b.ne fwd(slowLbl)
        cbz x9, fwd(slowLbl)
        ldrb w12, [x9, offCellKind]
        cmp w12, 2
        b.ne fwd(slowLbl)
        mov w13, w10
      if not noBounds:
        dynasm ctx.a:
          arch aarch64
          cmp w13, 0
          b.lt fwd(slowLbl)
          ldr w12, [x9, offArrayLength]
          cmp w13, w12
          b.ge fwd(slowLbl)
      dynasm ctx.a:
        arch aarch64
        ldr x12, [x9, offArrayElems]
        lsl x13, x13, 3
        add x12, x12, x13
        ldr x12, [x12]
        cbz x12, fwd(slowLbl)
        str x12, [x24, resOff]
        b fwd(doneLbl)
    ctx.a.localLabel(slowLbl)
    emitDeopt(ctx, inst.pc, exitBadIndexing)
    ctx.a.localLabel(doneLbl)
    return
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + baseOff]
      mov rdx, [rbp + idxOff]
      movabs r11, optNotCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, 2
      jne fwd(slowLbl)
      mov rcx, rdx
      `shr` rcx, 49
      cmp ecx, 0x7fff
      je fwd(intLbl)
      test ecx, ecx
      jz fwd(slowLbl)
      movabs r11, optDoubleOffsetU
      sub rdx, r11
      movq xmm0, rdx
      cvttsd2si rcx, xmm0
    if noBounds:
      dynasm ctx.a:
        arch x64
        jmp fwd(idxOkLbl)
    else:
      dynasm ctx.a:
        arch x64
        test rcx, rcx
        js fwd(slowLbl)
        mov r8d, [rax + offArrayLength]
        cmp rcx, r8
        jae fwd(slowLbl)
        cvtsi2sd xmm1, rcx
        ucomisd xmm0, xmm1
        jp fwd(slowLbl)
        jne fwd(slowLbl)
        jmp fwd(idxOkLbl)
    ctx.a.localLabel(intLbl)
    dynasm ctx.a:
      arch x64
      mov ecx, edx
    if not noBounds:
      dynasm ctx.a:
        arch x64
        test ecx, ecx
        js fwd(slowLbl)
        cmp ecx, [rax + offArrayLength]
        jae fwd(slowLbl)
    ctx.a.localLabel(idxOkLbl)
    dynasm ctx.a:
      arch x64
      mov rdx, [rax + offArrayElems]
      mov rdx, [rdx + rcx*8]
      test rdx, rdx
      jz fwd(slowLbl)
      mov [rbp + resOff], rdx
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, baseOff]
      ldr x10, [x24, idxOff]
    armLoadImm64X11(ctx.a, optNotCellMaskU)
    dynasm ctx.a:
      arch aarch64
      tst x9, x11
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w12, [x9, offCellKind]
      cmp w12, 2
      b.ne fwd(slowLbl)
      lsr x12, x10, 49
      movz x13, 0x7fff
      cmp x12, x13
      b.eq fwd(intLbl)
      cbz w12, fwd(slowLbl)
    armLoadImm64X11(ctx.a, optDoubleOffsetU)
    dynasm ctx.a:
      arch aarch64
      sub x10, x10, x11
      fmov d0, x10
      fcvtzs x13, d0
    if noBounds:
      dynasm ctx.a:
        arch aarch64
        b fwd(idxOkLbl)
    else:
      dynasm ctx.a:
        arch aarch64
        cmp x13, 0
        b.lt fwd(slowLbl)
        ldr w12, [x9, offArrayLength]
        cmp x13, x12
        b.ge fwd(slowLbl)
        scvtf d1, x13
        fcmp d0, d1
        b.vs fwd(slowLbl)
        b.ne fwd(slowLbl)
        b fwd(idxOkLbl)
    ctx.a.localLabel(intLbl)
    dynasm ctx.a:
      arch aarch64
      mov w13, w10
    if not noBounds:
      dynasm ctx.a:
        arch aarch64
        cmp w13, 0
        b.lt fwd(slowLbl)
        ldr w12, [x9, offArrayLength]
        cmp w13, w12
        b.ge fwd(slowLbl)
    ctx.a.localLabel(idxOkLbl)
    dynasm ctx.a:
      arch aarch64
      ldr x12, [x9, offArrayElems]
      lsl x13, x13, 3
      add x12, x12, x13
      ldr x12, [x12]
      cbz x12, fwd(slowLbl)
      str x12, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(slowLbl)
  emitDeopt(ctx, inst.pc, exitBadIndexing)
  ctx.a.localLabel(doneLbl)

## Stores only over a non-empty existing element: writing a hole
## deopts so the extension can intercept (accessor setters at hole
## indices); dense stores keep the guard-free fast path.
proc emitArraySetOp(ctx: var EmitCtx, inst: IrInst) =
  let baseOff = spillOff(inst.a)
  let idxOff = spillOff(inst.b)
  let valOff = spillOff(inst.aux)
  let slowLbl = ctx.newLabel("asetS")
  let intLbl = ctx.newLabel("asetI")
  let idxOkLbl = ctx.newLabel("asetX")
  let doneLbl = ctx.newLabel("asetD")
  let noBounds = (inst.flags and irFlagNoBoundsCheck) != 0
  let intIndex = ctx.fn.valType.data[int(inst.b)] == uint8(otInt32)
  if intIndex:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + baseOff]
        mov rdx, [rbp + idxOff]
        movabs r11, optNotCellMaskU
        test rax, r11
        jnz fwd(slowLbl)
        test rax, rax
        jz fwd(slowLbl)
        movzx ecx, byte [rax + offCellKind]
        cmp ecx, 2
        jne fwd(slowLbl)
        mov ecx, edx
      if not noBounds:
        dynasm ctx.a:
          arch x64
          test ecx, ecx
          js fwd(slowLbl)
          cmp ecx, [rax + offArrayLength]
          jae fwd(slowLbl)
      dynasm ctx.a:
        arch x64
        mov rdx, [rax + offArrayElems]
        mov r8, [rdx + rcx*8]
        test r8, r8
        jz fwd(slowLbl)
        mov r8, [rbp + valOff]
        mov [rdx + rcx*8], r8
        jmp fwd(doneLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, baseOff]
        ldr x10, [x24, idxOff]
      armLoadImm64X11(ctx.a, optNotCellMaskU)
      dynasm ctx.a:
        arch aarch64
        tst x9, x11
        b.ne fwd(slowLbl)
        cbz x9, fwd(slowLbl)
        ldrb w12, [x9, offCellKind]
        cmp w12, 2
        b.ne fwd(slowLbl)
        mov w13, w10
      if not noBounds:
        dynasm ctx.a:
          arch aarch64
          cmp w13, 0
          b.lt fwd(slowLbl)
          ldr w12, [x9, offArrayLength]
          cmp w13, w12
          b.ge fwd(slowLbl)
      dynasm ctx.a:
        arch aarch64
        ldr x12, [x9, offArrayElems]
        ldr x14, [x24, valOff]
        lsl x13, x13, 3
        add x12, x12, x13
        ldr x13, [x12]
        cbz x13, fwd(slowLbl)
        str x14, [x12]
        b fwd(doneLbl)
    ctx.a.localLabel(slowLbl)
    emitDeopt(ctx, inst.pc, exitBadIndexing)
    ctx.a.localLabel(doneLbl)
    return
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + baseOff]
      mov rdx, [rbp + idxOff]
      movabs r11, optNotCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, 2
      jne fwd(slowLbl)
      mov rcx, rdx
      `shr` rcx, 49
      cmp ecx, 0x7fff
      je fwd(intLbl)
      test ecx, ecx
      jz fwd(slowLbl)
      movabs r11, optDoubleOffsetU
      sub rdx, r11
      movq xmm0, rdx
      cvttsd2si rcx, xmm0
    if noBounds:
      dynasm ctx.a:
        arch x64
        jmp fwd(idxOkLbl)
    else:
      dynasm ctx.a:
        arch x64
        test rcx, rcx
        js fwd(slowLbl)
        mov r8d, [rax + offArrayLength]
        cmp rcx, r8
        jae fwd(slowLbl)
        cvtsi2sd xmm1, rcx
        ucomisd xmm0, xmm1
        jp fwd(slowLbl)
        jne fwd(slowLbl)
        jmp fwd(idxOkLbl)
    ctx.a.localLabel(intLbl)
    dynasm ctx.a:
      arch x64
      mov ecx, edx
    if not noBounds:
      dynasm ctx.a:
        arch x64
        test ecx, ecx
        js fwd(slowLbl)
        cmp ecx, [rax + offArrayLength]
        jae fwd(slowLbl)
    ctx.a.localLabel(idxOkLbl)
    dynasm ctx.a:
      arch x64
      mov rdx, [rax + offArrayElems]
      mov r8, [rdx + rcx*8]
      test r8, r8
      jz fwd(slowLbl)
      mov r8, [rbp + valOff]
      mov [rdx + rcx*8], r8
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, baseOff]
      ldr x10, [x24, idxOff]
    armLoadImm64X11(ctx.a, optNotCellMaskU)
    dynasm ctx.a:
      arch aarch64
      tst x9, x11
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w12, [x9, offCellKind]
      cmp w12, 2
      b.ne fwd(slowLbl)
      lsr x12, x10, 49
      movz x13, 0x7fff
      cmp x12, x13
      b.eq fwd(intLbl)
      cbz w12, fwd(slowLbl)
    armLoadImm64X11(ctx.a, optDoubleOffsetU)
    dynasm ctx.a:
      arch aarch64
      sub x10, x10, x11
      fmov d0, x10
      fcvtzs x13, d0
    if noBounds:
      dynasm ctx.a:
        arch aarch64
        b fwd(idxOkLbl)
    else:
      dynasm ctx.a:
        arch aarch64
        cmp x13, 0
        b.lt fwd(slowLbl)
        ldr w12, [x9, offArrayLength]
        cmp x13, x12
        b.ge fwd(slowLbl)
        scvtf d1, x13
        fcmp d0, d1
        b.vs fwd(slowLbl)
        b.ne fwd(slowLbl)
        b fwd(idxOkLbl)
    ctx.a.localLabel(intLbl)
    dynasm ctx.a:
      arch aarch64
      mov w13, w10
    if not noBounds:
      dynasm ctx.a:
        arch aarch64
        cmp w13, 0
        b.lt fwd(slowLbl)
        ldr w12, [x9, offArrayLength]
        cmp w13, w12
        b.ge fwd(slowLbl)
    ctx.a.localLabel(idxOkLbl)
    dynasm ctx.a:
      arch aarch64
      ldr x12, [x9, offArrayElems]
      ldr x14, [x24, valOff]
      lsl x13, x13, 3
      add x12, x12, x13
      ldr x13, [x12]
      cbz x13, fwd(slowLbl)
      str x14, [x12]
      b fwd(doneLbl)
  ctx.a.localLabel(slowLbl)
  emitDeopt(ctx, inst.pc, exitBadIndexing)
  ctx.a.localLabel(doneLbl)

proc emitPopFrameHandlersCall(ctx: var EmitCtx) =
  ## Drop this frame's compiled-code handlers (shared stack with Baseline).
  let fnAddr = cast[int64](cast[pointer](jitPopFrameHandlersHelper))
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r13
        mov rdx, r12
        mov r8, r14
        `xor` r9d, r9d
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r13
        mov rsi, r12
        mov rdx, r14
        `xor` ecx, ecx
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov x0, x21
      mov x1, x20
      mov x2, x22
      mov w3, 0
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16

proc emitPushHandlerOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let catchSlot = int32(inst.aux)
  let catchPc = int32(inst.imm)
  let fnAddr = cast[int64](cast[pointer](jitPushHandlerHelper))
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r13
        mov rdx, r12
        mov r8, r14
        mov r9d, catchSlot
        mov dword [rsp + 32], catchPc
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r13
        mov rsi, r12
        mov rdx, r14
        mov ecx, catchSlot
        mov r8d, catchPc
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov x0, x21
      mov x1, x20
      mov x2, x22
      mov w3, catchSlot
      mov w4, catchPc
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
  emitPopRoots(ctx, idx)

proc emitPopHandlerOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  discard inst
  let fnAddr = cast[int64](cast[pointer](jitPopHandlerHelper))
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r13
        mov rdx, r12
        mov r8, r14
        `xor` r9d, r9d
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r13
        mov rsi, r12
        mov rdx, r14
        `xor` ecx, ecx
        movabs rax, fnAddr
        call rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov x0, x21
      mov x1, x20
      mov x2, x22
      mov w3, 0
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
  emitPopRoots(ctx, idx)

proc emitNewFunctionOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let resOff = spillOff(inst.result)
  let envOff = if inst.a >= 0: spillOff(inst.a) else: 0
  let useEnv = if inst.a >= 0: 1'i32 else: 0'i32
  let codeId = int32(inst.imm)
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let fnAddr = cast[int64](cast[pointer](jitOptNewFunction))
  let deoptLbl = ctx.newLabel("nfDp")
  let doneLbl = ctx.newLabel("nfD")
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, [r13 + offExecRt]
        mov edx, codeId
        mov r8, [rbp + envOff]
        mov r9, [r15 + offEntryCallee]
        mov dword [rsp + 32], useEnv
        lea rax, [rbp + outScratch]
        mov [rsp + 40], rax
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, [r13 + offExecRt]
        mov esi, codeId
        mov rdx, [rbp + envOff]
        mov rcx, [r15 + offEntryCallee]
        mov r8d, useEnv
        lea r9, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      mov rax, [rbp + outScratch]
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x0, [x21, offExecRt]
      mov w1, codeId
      ldr x2, [x24, envOff]
      ldr x3, [x23, offEntryCallee]
      mov w4, useEnv
      add x5, x24, outScratch
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      ldr x9, [x24, outScratch]
      str x9, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc, exitOther)
  ctx.a.localLabel(doneLbl)

proc emitNewEnvScopeOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let resOff = spillOff(inst.result)
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let fnAddr = cast[int64](cast[pointer](jitOptNewEnvScope))
  let deoptLbl = ctx.newLabel("neDp")
  let doneLbl = ctx.newLabel("neD")
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, [r13 + offExecRt]
        mov rdx, [r15 + offEntryCallee]
        lea r8, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, [r13 + offExecRt]
        mov rsi, [r15 + offEntryCallee]
        lea rdx, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      mov rax, [rbp + outScratch]
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x0, [x21, offExecRt]
      ldr x1, [x23, offEntryCallee]
      add x2, x24, outScratch
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      ldr x9, [x24, outScratch]
      str x9, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc, exitOther)
  ctx.a.localLabel(doneLbl)

proc emitLoadCaptureOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let envOff = spillOff(inst.a)
  let resOff = spillOff(inst.result)
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let keyId = int32(inst.imm)
  let fnAddr = cast[int64](cast[pointer](jitOptLoadCapture))
  let deoptLbl = ctx.newLabel("lcDp")
  let doneLbl = ctx.newLabel("lcD")
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, [r13 + offExecRt]
        mov rdx, [rbp + envOff]
        mov r8d, keyId
        lea r9, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, [r13 + offExecRt]
        mov rsi, [rbp + envOff]
        mov edx, keyId
        lea rcx, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      mov rax, [rbp + outScratch]
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x0, [x21, offExecRt]
      ldr x1, [x24, envOff]
      mov w2, keyId
      add x3, x24, outScratch
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      ldr x9, [x24, outScratch]
      str x9, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc, exitOther)
  ctx.a.localLabel(doneLbl)

proc emitStoreCaptureOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let envOff = spillOff(inst.a)
  let valOff = spillOff(inst.b)
  let statusOff = ctx.callOutOff
  let keyId = int32(inst.imm)
  let fnAddr = cast[int64](cast[pointer](jitOptStoreCapture))
  let deoptLbl = ctx.newLabel("scDp")
  let doneLbl = ctx.newLabel("scD")
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, [r13 + offExecRt]
        mov rdx, [rbp + envOff]
        mov r8d, keyId
        mov r9, [rbp + valOff]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, [r13 + offExecRt]
        mov rsi, [rbp + envOff]
        mov edx, keyId
        mov rcx, [rbp + valOff]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x0, [x21, offExecRt]
      ldr x1, [x24, envOff]
      mov w2, keyId
      ldr x3, [x24, valOff]
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc, exitOther)
  ctx.a.localLabel(doneLbl)

proc emitNewArrayOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let resOff = spillOff(inst.result)
  let argBase = ctx.hostArgBase
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let count = int32(inst.aux2)
  let argOff = int(inst.aux)
  let fnAddr = cast[int64](cast[pointer](jitOptNewArray))
  let deoptLbl = ctx.newLabel("naDp")
  let doneLbl = ctx.newLabel("naD")
  for j in 0 ..< int(count):
    let v = ctx.fn.callArgs.data[argOff + j]
    emitBoxValueToScratch(ctx, v, argBase + j * 8)
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, [r13 + offExecRt]
        lea rdx, [rbp + argBase]
        mov r8d, count
        lea r9, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, [r13 + offExecRt]
        lea rsi, [rbp + argBase]
        mov edx, count
        lea rcx, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      mov rax, [rbp + outScratch]
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x0, [x21, offExecRt]
      add x1, x24, argBase
      mov w2, count
      add x3, x24, outScratch
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      ldr x9, [x24, outScratch]
      str x9, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc, exitOther)
  ctx.a.localLabel(doneLbl)

proc emitNewObjectOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let resOff = spillOff(inst.result)
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let fnAddr = cast[int64](cast[pointer](jitOptNewObject))
  let deoptLbl = ctx.newLabel("noDp")
  let doneLbl = ctx.newLabel("noD")
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, [r13 + offExecRt]
        lea rdx, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, [r13 + offExecRt]
        lea rsi, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      mov rax, [rbp + outScratch]
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x0, [x21, offExecRt]
      add x1, x24, outScratch
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      ldr x9, [x24, outScratch]
      str x9, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc, exitOther)
  ctx.a.localLabel(doneLbl)

proc emitCompareGenOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  ## Generic compare (`ioCompareGen`): helper call mirroring VM core
  ## semantics; status 0 deopts (extension-decided compares), bool
  ## result lands as unboxed 0/1 like `ioEqD`.
  let aOff = spillOff(inst.a)
  let bOff = spillOff(inst.b)
  let resOff = spillOff(inst.result)
  let cmpKind = int32(inst.imm)
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let fnAddr = cast[int64](cast[pointer](jitOptCompareGen))
  let deoptLbl = ctx.newLabel("cgDp")
  let doneLbl = ctx.newLabel("cgDn")
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, [r13 + offExecRt]
        mov rdx, [rbp + aOff]
        mov r8, [rbp + bOff]
        mov r9d, cmpKind
        lea rax, [rbp + outScratch]
        mov [rsp + 32], rax
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, [r13 + offExecRt]
        mov rsi, [rbp + aOff]
        mov rdx, [rbp + bOff]
        mov ecx, cmpKind
        lea r8, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      mov rax, [rbp + outScratch]
      movabs rcx, optTrueBitsU
      cmp rax, rcx
      sete al
      movzx eax, al
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x0, [x21, offExecRt]
      ldr x1, [x24, aOff]
      ldr x2, [x24, bOff]
      mov w3, cmpKind
      add x4, x24, outScratch
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      ldr x9, [x24, outScratch]
    armLoadImm64X10(ctx.a, optTrueBitsU)
    dynasm ctx.a:
      arch aarch64
      cmp x9, x10
      cset w9, eq
      str x9, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc, exitBadType)
  ctx.a.localLabel(doneLbl)

proc emitExtensionCallOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  ## Generic extension-op call (`ioExtensionCall`): boxes operand
  ## values into the scratch frame at their bytecode slot indices
  ## (mirroring the translate-time recording order [a?, b?, dst?,
  ## imm-slot?]), runs the hook helper, copies the result slot back.
  ## Declined hooks deopt (exitOther); throws deliver to the
  ## enclosing catch when present, else propagate uncaught.
  if (inst.flags and irFlagInlined) != 0:
    # Translate declines inlined extension ops; belt-and-braces for
    # any other path that marks the flag: never box operands from
    # the wrong code block (inst.pc is a callee pc here).
    emitDeopt(ctx, inst.pc, exitOther)
    return
  let fn = ctx.fn
  let bc = fn.cb.unlinked.instrs[int(inst.pc)]
  let frameBase = ctx.calleeFrameBase
  let scratchSlots = frameBase + frameObjSize
  let frameSize = int(fn.frameSize)
  let resOff = if inst.result >= 0: spillOff(inst.result) else: 0
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let fnAddr = cast[int64](cast[pointer](jitOptExtensionCall))
  let deoptLbl = ctx.newLabel("extDp")
  let throwLbl = ctx.newLabel("extTh")
  let doneLbl = ctx.newLabel("extDn")
  when defined(amd64):
    let fNext = offFrameNext
    let fSlots = offFrameSlots
    dynasm ctx.a:
      arch x64
      lea rax, [rbp + frameBase]
      mov qword [rax + fNext], 0
      lea rcx, [rax + frameObjSize]
      mov [rax + fSlots], rcx
      mov rdx, frameSize
      mov [rax + offFrameCount], rdx
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      add x9, x24, frameBase
      mov x10, 0
      str x10, [x9, offFrameNext]
      add x11, x9, frameObjSize
      str x11, [x9, offFrameSlots]
      mov x10, frameSize
      str x10, [x9, offFrameCount]
  var argIdx = int(inst.aux)
  template boxOne(slotIdx: int32) =
    if slotIdx >= 0:
      let v = fn.callArgs.data[argIdx]
      inc argIdx
      if v >= 0:
        emitBoxValueToScratch(ctx, v, scratchSlots + int(slotIdx) * 8)
  boxOne(bc.a)
  boxOne(bc.b)
  boxOne(bc.dst)
  if bc.imm >= 0 and bc.imm < int64(fn.frameSize):
    boxOne(int32(bc.imm))
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r13
        mov rdx, r12
        lea r8, [rbp + frameBase]
        mov r9d, inst.pc
        mov rax, [r15 + offEntryThis]
        mov [rsp + 32], rax
        lea rax, [rbp + outScratch]
        mov [rsp + 40], rax
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r13
        mov rsi, r12
        lea rdx, [rbp + frameBase]
        mov ecx, inst.pc
        mov r8, [r15 + offEntryThis]
        lea r9, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      cmp eax, hostCallThrow
      je fwd(throwLbl)
    if inst.result >= 0:
      # Result arrives via the out slot (hook write-back), not the
      # scratch frame slot (which the hook never writes directly).
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + outScratch]
        mov [rbp + resOff], rax
    dynasm ctx.a:
      arch x64
      jmp fwd(doneLbl)
    ctx.a.localLabel(throwLbl)
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + outScratch]
      mov rcx, [r15 + offEntryOut]
      mov [rcx], rax
      mov dword [rbp + statusOff], runUncaughtThrow
    if catchPcFor(ctx, inst.pc) >= 0:
      emitCatchDeopt(ctx, inst)
    else:
      if ctx.hasHandlers:
        emitPopFrameHandlersCall(ctx)
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + statusOff]
        jmp fwd("optEpi")
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov x0, x21
      mov x1, x20
      add x2, x24, frameBase
      mov w3, inst.pc
      ldr x4, [x23, offEntryThis]
      add x5, x24, outScratch
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      cmp w0, hostCallThrow
      b.eq fwd(throwLbl)
    if inst.result >= 0:
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, outScratch]
        str x9, [x24, resOff]
    dynasm ctx.a:
      arch aarch64
      b fwd(doneLbl)
    ctx.a.localLabel(throwLbl)
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, outScratch]
      ldr x10, [x23, offEntryOut]
      str x9, [x10]
      mov w9, runUncaughtThrow
      str w9, [x24, statusOff]
    if catchPcFor(ctx, inst.pc) >= 0:
      emitCatchDeopt(ctx, inst)
    else:
      if ctx.hasHandlers:
        emitPopFrameHandlersCall(ctx)
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, statusOff]
        b fwd("optEpi")
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc, exitOther)
  ctx.a.localLabel(doneLbl)

proc emitNotGenOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  ## `ioNotGen`: tagged logical not via pure helper (no allocation,
  ## no rooting needed); result is a tagged bool in the spill.
  let aOff = spillOff(inst.a)
  let resOff = spillOff(inst.result)
  let outScratch = ctx.hostOutBase
  let fnAddr = cast[int64](cast[pointer](jitOptNot))
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, [rbp + aOff]
        lea rdx, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, [rbp + aOff]
        lea rsi, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + outScratch]
      mov [rbp + resOff], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x0, [x24, aOff]
      add x1, x24, outScratch
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      ldr x9, [x24, outScratch]
      str x9, [x24, resOff]

proc emitTypeofGenOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  ## `ioTypeofGen`: typeof via helper (allocates the result string
  ## cell): full snapshot roots across the call like prop-generic.
  let aOff = spillOff(inst.a)
  let resOff = spillOff(inst.result)
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let fnAddr = cast[int64](cast[pointer](jitOptTypeof))
  let deoptLbl = ctx.newLabel("tfDp")
  let doneLbl = ctx.newLabel("tfDn")
  emitPushRoots(ctx, idx)
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, [r13 + offExecRt]
        mov rdx, [rbp + aOff]
        lea r8, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, [r13 + offExecRt]
        mov rsi, [rbp + aOff]
        lea rdx, [rbp + outScratch]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      mov rax, [rbp + outScratch]
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x0, [x21, offExecRt]
      ldr x1, [x24, aOff]
      add x2, x24, outScratch
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      ldr x9, [x24, outScratch]
      str x9, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc, exitBadType)
  ctx.a.localLabel(doneLbl)

proc emitPropGetOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  if inst.aux < 0:
    let baseOff = spillOff(inst.a)
    let resOff = spillOff(inst.result)
    let outScratch = ctx.hostOutBase
    let statusOff = ctx.callOutOff
    let keyId = int32(inst.imm)
    let fnAddr = cast[int64](cast[pointer](jitOptPropGet))
    let deoptLbl = ctx.newLabel("pgDp")
    let doneLbl = ctx.newLabel("pgDn")
    let throwLbl = ctx.newLabel("pgTh")
    emitPushRoots(ctx, idx)
    when defined(amd64):
      when defined(windows):
        dynasm ctx.a:
          arch x64
          mov rcx, [r13 + offExecRt]
          mov rdx, [rbp + baseOff]
          mov r8d, keyId
          lea r9, [rbp + outScratch]
          movabs rax, fnAddr
          call rax
      else:
        dynasm ctx.a:
          arch x64
          mov rdi, [r13 + offExecRt]
          mov rsi, [rbp + baseOff]
          mov edx, keyId
          lea rcx, [rbp + outScratch]
          movabs rax, fnAddr
          call rax
      dynasm ctx.a:
        arch x64
        mov dword [rbp + statusOff], eax
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + statusOff]
        cmp eax, runUncaughtThrow
        je fwd(throwLbl)
        test eax, eax
        jz fwd(deoptLbl)
        mov rax, [rbp + outScratch]
        mov [rbp + resOff], rax
        jmp fwd(doneLbl)
      ctx.a.localLabel(throwLbl)
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + outScratch]
        mov rcx, [r15 + offEntryOut]
        mov [rcx], rax
        mov dword [rbp + statusOff], runUncaughtThrow
      if catchPcFor(ctx, inst.pc) >= 0:
        emitCatchDeopt(ctx, inst)
      else:
        if ctx.hasHandlers:
          emitPopFrameHandlersCall(ctx)
        dynasm ctx.a:
          arch x64
          mov eax, dword [rbp + statusOff]
          jmp fwd("optEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x0, [x21, offExecRt]
        ldr x1, [x24, baseOff]
        mov w2, keyId
        add x3, x24, outScratch
      armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
      dynasm ctx.a:
        arch aarch64
        blr x16
        str w0, [x24, statusOff]
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, statusOff]
        cmp w0, runUncaughtThrow
        b.eq fwd(throwLbl)
        cbz w0, fwd(deoptLbl)
        ldr x9, [x24, outScratch]
        str x9, [x24, resOff]
        b fwd(doneLbl)
      ctx.a.localLabel(throwLbl)
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, outScratch]
        ldr x10, [x23, offEntryOut]
        str x9, [x10]
        mov w9, runUncaughtThrow
        str w9, [x24, statusOff]
      if catchPcFor(ctx, inst.pc) >= 0:
        emitCatchDeopt(ctx, inst)
      else:
        if ctx.hasHandlers:
          emitPopFrameHandlersCall(ctx)
        dynasm ctx.a:
          arch aarch64
          ldr w0, [x24, statusOff]
          b fwd("optEpi")
    ctx.a.localLabel(deoptLbl)
    emitDeopt(ctx, inst.pc, exitBadCache)
    ctx.a.localLabel(doneLbl)
    return
  let baseOff = spillOff(inst.a)
  let resOff = spillOff(inst.result)
  let shapeId = int32(inst.imm)
  let slotOff = int32(inst.aux)
  let layoutId = int32(inst.aux2)
  let slowLbl = ctx.newLabel("pgS")
  let doneLbl = ctx.newLabel("pgD")
  let shapeOkLbl = ctx.newLabel("pgOk")
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + baseOff]
      movabs r11, optNotCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, 3
      jne fwd(slowLbl)
      mov edx, [rax + offCellShapeId]
      cmp edx, shapeId
    if layoutId != 0:
      dynasm ctx.a:
        arch x64
        je fwd(shapeOkLbl)
        mov rcx, [r13 + offExecRt]
        mov rcx, [rcx + offRuntimeShapes]
        mov rcx, [rcx + rdx*8]
        test rcx, rcx
        jz fwd(slowLbl)
        cmp dword [rcx + offShapeLayoutId], layoutId
        jne fwd(slowLbl)
      ctx.a.localLabel(shapeOkLbl)
    else:
      dynasm ctx.a:
        arch x64
        jne fwd(slowLbl)
    dynasm ctx.a:
      arch x64
      cmp [rax + offObjectSlotCount], slotOff
      jbe fwd(slowLbl)
      mov rdx, [rax + offObjectSlots]
      mov ecx, slotOff
      mov rdx, [rdx + rcx*8]
      mov [rbp + resOff], rdx
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, baseOff]
    armLoadImm64X10(ctx.a, optNotCellMaskU)
    dynasm ctx.a:
      arch aarch64
      tst x9, x10
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w11, [x9, offCellKind]
      cmp w11, 3
      b.ne fwd(slowLbl)
      ldr w11, [x9, offCellShapeId]
      mov w12, shapeId
      cmp w11, w12
    if layoutId != 0:
      dynasm ctx.a:
        arch aarch64
        b.eq fwd(shapeOkLbl)
        ldr x13, [x21, offExecRt]
        ldr x13, [x13, offRuntimeShapes]
        lsl x11, x11, 3
        add x13, x13, x11
        ldr x13, [x13]
        cbz x13, fwd(slowLbl)
        ldr w10, [x13, offShapeLayoutId]
        mov w12, layoutId
        cmp w10, w12
        b.ne fwd(slowLbl)
      ctx.a.localLabel(shapeOkLbl)
    else:
      dynasm ctx.a:
        arch aarch64
        b.ne fwd(slowLbl)
    dynasm ctx.a:
      arch aarch64
      mov w12, slotOff
      ldr w11, [x9, offObjectSlotCount]
      cmp w12, w11
      b.cs fwd(slowLbl)
      ldr x11, [x9, offObjectSlots]
      lsl x12, x12, 3
      add x11, x11, x12
      ldr x11, [x11]
      str x11, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(slowLbl)
  emitDeopt(ctx, inst.pc, exitBadCache)
  ctx.a.localLabel(doneLbl)

proc emitDefineAccessorOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  ## Generic helper call for `ioDefineAccessor` (no result): packs
  ## [keyValue, getter, setter] at the host-arg scratch base so the
  ## helper fits the 4-register Windows ABI, deopts on non-object /
  ## unresolvable key (Baseline/interpreter reproduces the error).
  let baseOff = spillOff(inst.a)
  let getterOff = spillOff(inst.b)
  let setterOff = spillOff(inst.aux)
  let keyOff = if inst.aux2 >= 0: spillOff(inst.aux2) else: 0
  let keyId = int32(inst.imm)
  let argBase = ctx.hostArgBase
  let statusOff = ctx.callOutOff
  let fnAddr = cast[int64](cast[pointer](jitOptDefineAccessor))
  let deoptLbl = ctx.newLabel("daDp")
  let doneLbl = ctx.newLabel("daDn")
  emitPushRoots(ctx, idx)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + keyOff]
      mov [rbp + argBase], rax
      mov rax, [rbp + getterOff]
      mov [rbp + argBase + 8], rax
      mov rax, [rbp + setterOff]
      mov [rbp + argBase + 16], rax
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, [r13 + offExecRt]
        mov rdx, [rbp + baseOff]
        mov r8d, keyId
        lea r9, [rbp + argBase]
        movabs rax, fnAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, [r13 + offExecRt]
        mov rsi, [rbp + baseOff]
        mov edx, keyId
        lea rcx, [rbp + argBase]
        movabs rax, fnAddr
        call rax
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, keyOff]
      str x9, [x24, argBase]
      ldr x9, [x24, getterOff]
      str x9, [x24, argBase + 8]
      ldr x9, [x24, setterOff]
      str x9, [x24, argBase + 16]
      ldr x0, [x21, offExecRt]
      ldr x1, [x24, baseOff]
      mov w2, keyId
      add x3, x24, argBase
    armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
    dynasm ctx.a:
      arch aarch64
      blr x16
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc, exitBadCache)
  ctx.a.localLabel(doneLbl)

proc emitPropSetOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  if inst.aux < 0:
    let baseOff = spillOff(inst.a)
    let valOff = spillOff(inst.b)
    let statusOff = ctx.callOutOff
    let keyId = int32(inst.imm)
    let fnAddr = cast[int64](cast[pointer](jitOptPropSet))
    let outScratch = ctx.hostOutBase
    let deoptLbl = ctx.newLabel("psetDp")
    let doneLbl = ctx.newLabel("psetDn")
    let throwLbl = ctx.newLabel("psetTh")
    emitPushRoots(ctx, idx)
    when defined(amd64):
      when defined(windows):
        dynasm ctx.a:
          arch x64
          mov rcx, [r13 + offExecRt]
          mov rdx, [rbp + baseOff]
          mov r8d, keyId
          mov r9, [rbp + valOff]
          lea rax, [rbp + outScratch]
          mov [rsp + 32], rax
          movabs rax, fnAddr
          call rax
      else:
        dynasm ctx.a:
          arch x64
          mov rdi, [r13 + offExecRt]
          mov rsi, [rbp + baseOff]
          mov edx, keyId
          mov rcx, [rbp + valOff]
          lea r8, [rbp + outScratch]
          movabs rax, fnAddr
          call rax
      dynasm ctx.a:
        arch x64
        mov dword [rbp + statusOff], eax
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + statusOff]
        cmp eax, runUncaughtThrow
        je fwd(throwLbl)
        test eax, eax
        jz fwd(deoptLbl)
        jmp fwd(doneLbl)
      ctx.a.localLabel(throwLbl)
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + outScratch]
        mov rcx, [r15 + offEntryOut]
        mov [rcx], rax
        mov dword [rbp + statusOff], runUncaughtThrow
      if catchPcFor(ctx, inst.pc) >= 0:
        emitCatchDeopt(ctx, inst)
      else:
        if ctx.hasHandlers:
          emitPopFrameHandlersCall(ctx)
        dynasm ctx.a:
          arch x64
          mov eax, dword [rbp + statusOff]
          jmp fwd("optEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x0, [x21, offExecRt]
        ldr x1, [x24, baseOff]
        mov w2, keyId
        ldr x3, [x24, valOff]
        add x4, x24, outScratch
      armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
      dynasm ctx.a:
        arch aarch64
        blr x16
        str w0, [x24, statusOff]
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, statusOff]
        cmp w0, runUncaughtThrow
        b.eq fwd(throwLbl)
        cbz w0, fwd(deoptLbl)
        b fwd(doneLbl)
      ctx.a.localLabel(throwLbl)
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, outScratch]
        ldr x10, [x23, offEntryOut]
        str x9, [x10]
        mov w9, runUncaughtThrow
        str w9, [x24, statusOff]
      if catchPcFor(ctx, inst.pc) >= 0:
        emitCatchDeopt(ctx, inst)
      else:
        if ctx.hasHandlers:
          emitPopFrameHandlersCall(ctx)
        dynasm ctx.a:
          arch aarch64
          ldr w0, [x24, statusOff]
          b fwd("optEpi")
    ctx.a.localLabel(deoptLbl)
    emitDeopt(ctx, inst.pc, exitBadCache)
    ctx.a.localLabel(doneLbl)
    return
  let baseOff = spillOff(inst.a)
  let valOff = spillOff(inst.b)
  let shapeId = int32(inst.imm)
  let slotOff = int32(inst.aux)
  let layoutId = int32(inst.aux2)
  let slowLbl = ctx.newLabel("psetS")
  let doneLbl = ctx.newLabel("psetD")
  let shapeOkLbl = ctx.newLabel("psetOk")
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + baseOff]
      movabs r11, optNotCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, 3
      jne fwd(slowLbl)
      mov edx, [rax + offCellShapeId]
      cmp edx, shapeId
    if layoutId != 0:
      dynasm ctx.a:
        arch x64
        je fwd(shapeOkLbl)
        mov rcx, [r13 + offExecRt]
        mov rcx, [rcx + offRuntimeShapes]
        mov rcx, [rcx + rdx*8]
        test rcx, rcx
        jz fwd(slowLbl)
        cmp dword [rcx + offShapeLayoutId], layoutId
        jne fwd(slowLbl)
      ctx.a.localLabel(shapeOkLbl)
    else:
      dynasm ctx.a:
        arch x64
        jne fwd(slowLbl)
    dynasm ctx.a:
      arch x64
      cmp [rax + offObjectSlotCount], slotOff
      jbe fwd(slowLbl)
      mov rdx, [rax + offObjectSlots]
      mov r10, [rbp + valOff]
      mov ecx, slotOff
      mov [rdx + rcx*8], r10
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, baseOff]
    armLoadImm64X10(ctx.a, optNotCellMaskU)
    dynasm ctx.a:
      arch aarch64
      tst x9, x10
      b.ne fwd(slowLbl)
      cbz x9, fwd(slowLbl)
      ldrb w11, [x9, offCellKind]
      cmp w11, 3
      b.ne fwd(slowLbl)
      ldr w11, [x9, offCellShapeId]
      mov w12, shapeId
      cmp w11, w12
    if layoutId != 0:
      dynasm ctx.a:
        arch aarch64
        b.eq fwd(shapeOkLbl)
        ldr x13, [x21, offExecRt]
        ldr x13, [x13, offRuntimeShapes]
        lsl x11, x11, 3
        add x13, x13, x11
        ldr x13, [x13]
        cbz x13, fwd(slowLbl)
        ldr w10, [x13, offShapeLayoutId]
        mov w12, layoutId
        cmp w10, w12
        b.ne fwd(slowLbl)
      ctx.a.localLabel(shapeOkLbl)
    else:
      dynasm ctx.a:
        arch aarch64
        b.ne fwd(slowLbl)
    dynasm ctx.a:
      arch aarch64
      mov w12, slotOff
      ldr w11, [x9, offObjectSlotCount]
      cmp w12, w11
      b.cs fwd(slowLbl)
      ldr x11, [x9, offObjectSlots]
      ldr x13, [x24, valOff]
      lsl x12, x12, 3
      add x11, x11, x12
      str x13, [x11]
      b fwd(doneLbl)
  ctx.a.localLabel(slowLbl)
  emitDeopt(ctx, inst.pc, exitBadCache)
  ctx.a.localLabel(doneLbl)

proc emitBuilderNewOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let initOff = spillOff(inst.a)
  let resOff = spillOff(inst.result)
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let deoptLbl = ctx.newLabel("bnDp")
  let doneLbl = ctx.newLabel("bnD")
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + initOff]
      mov [rbp + ctx.callInfoBase + offSlowInfoA], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, initOff]
      str x9, [x24, ctx.callInfoBase + offSlowInfoA]
  emitSlowInfoSpillRoots(ctx, idx)
  emitSlowInfoOutPc(ctx, inst.pc, outScratch)
  emitPushRoots(ctx, idx)
  emitCallExecInfo(ctx, cast[int64](cast[pointer](jitOptBuilderNew)))
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      mov rax, [rbp + outScratch]
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      ldr x9, [x24, outScratch]
      str x9, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc)
  ctx.a.localLabel(doneLbl)

proc emitBuilderAppendOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let bOff = spillOff(inst.a)
  let pOff = spillOff(inst.b)
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let slowLbl = ctx.newLabel("baSlow")
  let copyDoneLbl = ctx.newLabel("baCD")
  let copyLoopLbl = ctx.newLabel("baCL")
  let deoptLbl = ctx.newLabel("baDp")
  let doneLbl = ctx.newLabel("baD")
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + bOff]
      mov rdx, [rbp + pOff]
      movabs r11, optNotCellMaskU
      test rdx, r11
      jnz fwd(slowLbl)
      test rdx, rdx
      jz fwd(slowLbl)
      movzx ecx, byte [rdx + offCellKind]
      cmp ecx, stringKindU
      jne fwd(slowLbl)
      movzx ecx, byte [rdx + offStringFlags]
      mov esi, ecx
      `and` esi, stringRopeFlagU
      jnz fwd(slowLbl)
      cmp byte [rax + offBuilderEncoding], stringLatin1U
      jne fwd(slowLbl)
      cmp byte [rdx + offStringEncoding], stringLatin1U
      jne fwd(slowLbl)
      mov r8d, [rax + offBuilderLength]
      mov r9d, [rdx + offStringLength]
      mov r10d, [rax + offBuilderCapacity]
      mov ecx, r8d
      add ecx, r9d
      jc fwd(slowLbl)
      cmp ecx, r10d
      ja fwd(slowLbl)
      test r9d, r9d
      jz fwd(copyDoneLbl)
      mov rdi, [rax + offBuilderData]
      add rdi, r8
      lea rsi, [rdx + offStringPayload]
      mov ecx, r9d
    ctx.a.localLabel(copyLoopLbl)
    dynasm ctx.a:
      arch x64
      mov dl, byte [rsi]
      mov [rdi], dl
      inc rsi
      inc rdi
      dec rcx
      jnz bwd(copyLoopLbl)
    ctx.a.localLabel(copyDoneLbl)
    dynasm ctx.a:
      arch x64
      add r8d, r9d
      mov [rax + offBuilderLength], r8d
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, bOff]
      ldr x10, [x24, pOff]
    armLoadImm64X11(ctx.a, optNotCellMaskU)
    dynasm ctx.a:
      arch aarch64
      tst x10, x11
      b.ne fwd(slowLbl)
      cbz x10, fwd(slowLbl)
      ldrb w12, [x10, offCellKind]
      cmp w12, stringKindU
      b.ne fwd(slowLbl)
      ldrb w12, [x10, offStringFlags]
      mov w13, stringRopeFlagU
      tst w12, w13
      b.ne fwd(slowLbl)
      ldrb w12, [x9, offBuilderEncoding]
      cmp w12, stringLatin1U
      b.ne fwd(slowLbl)
      ldrb w12, [x10, offStringEncoding]
      cmp w12, stringLatin1U
      b.ne fwd(slowLbl)
      ldr w11, [x9, offBuilderLength]
      ldr w12, [x10, offStringLength]
      ldr w13, [x9, offBuilderCapacity]
      add x14, x11, x12
      cmp x14, x13
      b.gt fwd(slowLbl)
      cbz x12, fwd(copyDoneLbl)
      ldr x15, [x9, offBuilderData]
      add x15, x15, x11
      add x16, x10, offStringPayload
    ctx.a.localLabel(copyLoopLbl)
    dynasm ctx.a:
      arch aarch64
      ldrb w13, [x16]
      strb w13, [x15]
      add x15, x15, 1
      add x16, x16, 1
      subs x12, x12, 1
      b.ne bwd(copyLoopLbl)
    ctx.a.localLabel(copyDoneLbl)
    dynasm ctx.a:
      arch aarch64
      str w14, [x9, offBuilderLength]
      b fwd(doneLbl)
  ctx.a.localLabel(slowLbl)
  if (inst.flags and irFlagInlined) != 0:
    emitDeopt(ctx, inst.pc)
  else:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + bOff]
        mov [rbp + ctx.callInfoBase + offSlowInfoA], rax
        mov rax, [rbp + pOff]
        mov [rbp + ctx.callInfoBase + offSlowInfoB], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, bOff]
        str x9, [x24, ctx.callInfoBase + offSlowInfoA]
        ldr x9, [x24, pOff]
        str x9, [x24, ctx.callInfoBase + offSlowInfoB]
    emitSlowInfoSpillRoots(ctx, idx)
    emitSlowInfoOutPc(ctx, inst.pc, outScratch)
    emitPushRoots(ctx, idx)
    emitCallExecInfo(ctx, cast[int64](cast[pointer](jitOptBuilderAppend)))
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov dword [rbp + statusOff], eax
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + statusOff]
        test eax, eax
        jz fwd(deoptLbl)
        jmp fwd(doneLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        str w0, [x24, statusOff]
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, statusOff]
        cbz w0, fwd(deoptLbl)
        b fwd(doneLbl)
    ctx.a.localLabel(deoptLbl)
    emitDeopt(ctx, inst.pc)
  ctx.a.localLabel(doneLbl)

proc emitBuilderLengthOp(ctx: var EmitCtx, inst: IrInst) =
  let baseOff = spillOff(inst.a)
  let resOff = spillOff(inst.result)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + baseOff]
      mov ecx, [rax + offBuilderLength]
      movabs rdx, optNumberTagU
      add rcx, rdx
      mov [rbp + resOff], rcx
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, baseOff]
      ldr w10, [x9, offBuilderLength]
    armLoadImm64X11(ctx.a, optNumberTagU)
    dynasm ctx.a:
      arch aarch64
      add x10, x10, x11
      str x10, [x24, resOff]

proc emitBuilderFreezeOp(ctx: var EmitCtx, idx: int32, inst: IrInst) =
  let bOff = spillOff(inst.a)
  let resOff = spillOff(inst.result)
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let deoptLbl = ctx.newLabel("bfDp")
  let doneLbl = ctx.newLabel("bfD")
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + bOff]
      mov [rbp + ctx.callInfoBase + offSlowInfoA], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, bOff]
      str x9, [x24, ctx.callInfoBase + offSlowInfoA]
  emitSlowInfoSpillRoots(ctx, idx)
  emitSlowInfoOutPc(ctx, inst.pc, outScratch)
  emitPushRoots(ctx, idx)
  emitCallExecInfo(ctx, cast[int64](cast[pointer](jitOptBuilderFreeze)))
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov dword [rbp + statusOff], eax
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch x64
      mov eax, dword [rbp + statusOff]
      test eax, eax
      jz fwd(deoptLbl)
      mov rax, [rbp + outScratch]
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      str w0, [x24, statusOff]
    emitPopRoots(ctx, idx)
    dynasm ctx.a:
      arch aarch64
      ldr w0, [x24, statusOff]
      cbz w0, fwd(deoptLbl)
      ldr x9, [x24, outScratch]
      str x9, [x24, resOff]
      b fwd(doneLbl)
  ctx.a.localLabel(deoptLbl)
  emitDeopt(ctx, inst.pc)
  ctx.a.localLabel(doneLbl)

proc emitIntOp(ctx: var EmitCtx, inst: IrInst) =
  ## Unboxed int32 arithmetic/bitwise on sign-extended int64 spills.
  ## Add/Sub/Mul range-check int32 after the 64-bit op (operands are
  ## int32-range, so the 64-bit result is exact); out-of-range deopts
  ## with exitOverflow. Div/Mod also guard divisor zero and
  ## INT_MIN / -1. Shifts mask the count to 5 bits (JS semantics);
  ## Shl normalizes with sign-extension. UShr has no int form.
  let aOff = spillOff(inst.a)
  let resOff = spillOff(inst.result)
  when defined(amd64):
    let failLbl = ctx.newLabel("iF")
    let doneLbl = ctx.newLabel("iD")
    let divLbl = ctx.newLabel("iV")
    let intMin64 = cast[int64](0xffffffff80000000'u64)
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + aOff]
    if inst.op == ioBitNotI:
      dynasm ctx.a:
        arch x64
        `not` rax
        mov [rbp + resOff], rax
      return
    let bOff = spillOff(inst.b)
    dynasm ctx.a:
      arch x64
      mov rcx, [rbp + bOff]
    case inst.op
    of ioAddI:
      dynasm ctx.a:
        arch x64
        add rax, rcx
        mov rcx, rax
        `shl` rcx, 32
        `sar` rcx, 32
        cmp rax, rcx
        jne fwd(failLbl)
    of ioSubI:
      dynasm ctx.a:
        arch x64
        sub rax, rcx
        mov rcx, rax
        `shl` rcx, 32
        `sar` rcx, 32
        cmp rax, rcx
        jne fwd(failLbl)
    of ioMulI:
      # JS: 0 * negative = -0.0; int arithmetic yields +0. Deopt so
      # Baseline reproduces the exact double result.
      let mOk = ctx.newLabel("iMOk")
      let mANz = ctx.newLabel("iMA")
      dynasm ctx.a:
        arch x64
        test rax, rax
        jnz fwd(mANz)
        cmp rcx, 0
        jge fwd(mOk)
        jmp fwd(failLbl)
      ctx.a.localLabel(mANz)
      dynasm ctx.a:
        arch x64
        test rcx, rcx
        jnz fwd(mOk)
        cmp rax, 0
        jge fwd(mOk)
        jmp fwd(failLbl)
      ctx.a.localLabel(mOk)
      dynasm ctx.a:
        arch x64
        imul rax, rcx
        mov rcx, rax
        `shl` rcx, 32
        `sar` rcx, 32
        cmp rax, rcx
        jne fwd(failLbl)
    of ioDivI, ioModI:
      # Constant-divisor magic multiplication (x64): q_abs from
      # (ax * ceil(2^63/|d|)) >> 63 via mulhi/lolo reconstruction,
      # exact for all int32 dividends (verified exhaustively for
      # |d| <= 2000 plus int32 edges). Avoids idiv (~25 cycles)
      # on hot modulo loops. |d| == 1 handled directly.
      var constDiv = 0'i64
      var hasConstDiv = false
      block:
        var cBits: uint64 = 0
        if constValueOf(ctx.fn[], inst.b, cBits):
          constDiv = cast[int64](cBits)
          hasConstDiv = constDiv != 0 and
            constDiv >= int64(low(int32)) and
            constDiv <= int64(high(int32))
      if hasConstDiv and constDiv == 1:
        if inst.op == ioModI:
          let mdOk1 = ctx.newLabel("iMd1")
          dynasm ctx.a:
            arch x64
            test rax, rax
            jge fwd(mdOk1)
            jmp fwd(failLbl)
          ctx.a.localLabel(mdOk1)
          dynasm ctx.a:
            arch x64
            `xor` eax, eax
        # ioDivI by 1: rax already holds the quotient.
      elif hasConstDiv and constDiv == -1:
        if inst.op == ioDivI:
          dynasm ctx.a:
            arch x64
            movabs rdx, intMin64
            cmp rax, rdx
            je fwd(failLbl)
            neg rax
        else:
          let mdOk2 = ctx.newLabel("iMd2")
          dynasm ctx.a:
            arch x64
            test rax, rax
            jge fwd(mdOk2)
            jmp fwd(failLbl)
          ctx.a.localLabel(mdOk2)
          dynasm ctx.a:
            arch x64
            `xor` eax, eax
      elif hasConstDiv:
        let ad = uint64(if constDiv < 0: -constDiv else: constDiv)
        let magic = (9223372036854775808'u64 + ad - 1) div ad
        let mPos = ctx.newLabel("iMP")
        let mNeg = ctx.newLabel("iMN")
        let mRem = ctx.newLabel("iMR")
        dynasm ctx.a:
          arch x64
          mov r8, rax
          test rax, rax
          jns fwd(mPos)
          neg rax
        ctx.a.localLabel(mPos)
        dynasm ctx.a:
          arch x64
          mov r9, rax
          movabs rdx, magic
          mul rdx
          `shl` rdx, 1
          `shr` rax, 63
          `or` rax, rdx
        if inst.op == ioDivI:
          if constDiv < 0:
            dynasm ctx.a:
              arch x64
              test r8, r8
              js fwd(mNeg)
              neg rax
            ctx.a.localLabel(mNeg)
          else:
            dynasm ctx.a:
              arch x64
              test r8, r8
              jns fwd(mNeg)
              neg rax
            ctx.a.localLabel(mNeg)
        else:
          dynasm ctx.a:
            arch x64
            movabs rdx, ad
            imul rax, rdx
            sub r9, rax
            test r8, r8
            jns fwd(mRem)
            neg r9
            test r9, r9
            jnz fwd(mRem)
            jmp fwd(failLbl)
          ctx.a.localLabel(mRem)
          dynasm ctx.a:
            arch x64
            mov rax, r9
      else:
        dynasm ctx.a:
          arch x64
          test rcx, rcx
          jz fwd(failLbl)
          cmp rcx, -1
          jne fwd(divLbl)
          movabs rdx, intMin64
          cmp rax, rdx
          je fwd(failLbl)
        ctx.a.localLabel(divLbl)
        if inst.op == ioDivI:
          dynasm ctx.a:
            arch x64
            cqo
            idiv rcx
        else:
          # JS: negative % divisible = -0.0 when remainder is 0.
          let mdOk = ctx.newLabel("iMd")
          dynasm ctx.a:
            arch x64
            mov r8, rax
            cqo
            idiv rcx
            mov rax, rdx
            test rax, rax
            jnz fwd(mdOk)
            cmp r8, 0
            jge fwd(mdOk)
            jmp fwd(failLbl)
          ctx.a.localLabel(mdOk)
    of ioBitAndI:
      dynasm ctx.a:
        arch x64
        `and` rax, rcx
    of ioBitOrI:
      dynasm ctx.a:
        arch x64
        `or` rax, rcx
    of ioBitXorI:
      dynasm ctx.a:
        arch x64
        `xor` rax, rcx
    of ioShlI:
      dynasm ctx.a:
        arch x64
        `and` ecx, 31
        `shl` rax, cl
        `shl` rax, 32
        `sar` rax, 32
    of ioShrI:
      dynasm ctx.a:
        arch x64
        `and` ecx, 31
        sar rax, cl
    else:
      discard
    dynasm ctx.a:
      arch x64
      mov [rbp + resOff], rax
      jmp fwd(doneLbl)
    ctx.a.localLabel(failLbl)
    emitDeopt(ctx, inst.pc, exitOverflow)
    ctx.a.localLabel(doneLbl)
  elif defined(arm64):
    let failLbl = ctx.newLabel("iF")
    let doneLbl = ctx.newLabel("iD")
    let divLbl = ctx.newLabel("iV")
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, aOff]
    if inst.op == ioBitNotI:
      dynasm ctx.a:
        arch aarch64
        mvn x9, x9
        str x9, [x24, resOff]
      return
    let bOff = spillOff(inst.b)
    dynasm ctx.a:
      arch aarch64
      ldr x10, [x24, bOff]
    case inst.op
    of ioAddI:
      dynasm ctx.a:
        arch aarch64
        add x11, x9, x10
        sxtw x12, w11
        cmp x11, x12
        b.ne fwd(failLbl)
        str x11, [x24, resOff]
    of ioSubI:
      dynasm ctx.a:
        arch aarch64
        sub x11, x9, x10
        sxtw x12, w11
        cmp x11, x12
        b.ne fwd(failLbl)
        str x11, [x24, resOff]
    of ioMulI:
      # JS: 0 * negative = -0.0; see x64 path.
      let mOkA = ctx.newLabel("iMOk")
      let mANzA = ctx.newLabel("iMA")
      dynasm ctx.a:
        arch aarch64
        cbz x9, fwd(mANzA)
        cbnz x10, fwd(mOkA)
        cmp x9, 0
        b.ge fwd(mOkA)
        b fwd(failLbl)
      ctx.a.localLabel(mANzA)
      dynasm ctx.a:
        arch aarch64
        cmp x10, 0
        b.ge fwd(mOkA)
        b fwd(failLbl)
      ctx.a.localLabel(mOkA)
      dynasm ctx.a:
        arch aarch64
        mul x11, x9, x10
        sxtw x12, w11
        cmp x11, x12
        b.ne fwd(failLbl)
        str x11, [x24, resOff]
    of ioDivI, ioModI:
      dynasm ctx.a:
        arch aarch64
        cbz x10, fwd(failLbl)
        cmn x10, 1
        b.ne fwd(divLbl)
      armLoadImm64X13(ctx.a, 0xffffffff80000000'u64)
      dynasm ctx.a:
        arch aarch64
        cmp x9, x13
        b.eq fwd(failLbl)
      ctx.a.localLabel(divLbl)
      if inst.op == ioDivI:
        dynasm ctx.a:
          arch aarch64
          sdiv x11, x9, x10
          str x11, [x24, resOff]
      else:
        # JS: negative % divisible = -0.0 when remainder is 0.
        let mdOkA = ctx.newLabel("iMd")
        dynasm ctx.a:
          arch aarch64
          sdiv x11, x9, x10
          msub x11, x10, x11, x9
          cbnz x11, fwd(mdOkA)
          cmp x9, 0
          b.ge fwd(mdOkA)
          b fwd(failLbl)
        ctx.a.localLabel(mdOkA)
        dynasm ctx.a:
          arch aarch64
          str x11, [x24, resOff]
    of ioBitAndI:
      dynasm ctx.a:
        arch aarch64
        `and` x11, x9, x10
        str x11, [x24, resOff]
    of ioBitOrI:
      dynasm ctx.a:
        arch aarch64
        orr x11, x9, x10
        str x11, [x24, resOff]
    of ioBitXorI:
      dynasm ctx.a:
        arch aarch64
        eor x11, x9, x10
        str x11, [x24, resOff]
    of ioShlI:
      dynasm ctx.a:
        arch aarch64
        `and` w10, w10, 31
        lsl w11, w9, w10
        sxtw x11, w11
        str x11, [x24, resOff]
    of ioShrI:
      dynasm ctx.a:
        arch aarch64
        `and` w10, w10, 31
        asr w11, w9, w10
        str x11, [x24, resOff]
    else:
      discard
    dynasm ctx.a:
      arch aarch64
      b fwd(doneLbl)
    ctx.a.localLabel(failLbl)
    emitDeopt(ctx, inst.pc, exitOverflow)
    ctx.a.localLabel(doneLbl)

proc emitIntCompare(ctx: var EmitCtx, inst: IrInst) =
  let aOff = spillOff(inst.a)
  let bOff = spillOff(inst.b)
  let resOff = spillOff(inst.result)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + aOff]
    dynasm ctx.a:
      arch x64
      mov rcx, [rbp + bOff]
    dynasm ctx.a:
      arch x64
      `xor` edx, edx
      cmp rax, rcx
    case inst.op
    of ioEqI:
      dynasm ctx.a:
        arch x64
        sete dl
    of ioNeI:
      dynasm ctx.a:
        arch x64
        setne dl
    of ioLtI:
      dynasm ctx.a:
        arch x64
        setl dl
    of ioLeI:
      dynasm ctx.a:
        arch x64
        setle dl
    of ioGtI:
      dynasm ctx.a:
        arch x64
        setg dl
    else:
      dynasm ctx.a:
        arch x64
        setge dl
    dynasm ctx.a:
      arch x64
      mov [rbp + resOff], rdx
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, aOff]
      ldr x10, [x24, bOff]
      cmp x9, x10
    case inst.op
    of ioEqI:
      dynasm ctx.a:
        arch aarch64
        cset w9, eq
    of ioNeI:
      dynasm ctx.a:
        arch aarch64
        cset w9, ne
    of ioLtI:
      dynasm ctx.a:
        arch aarch64
        cset w9, lt
    of ioLeI:
      dynasm ctx.a:
        arch aarch64
        cset w9, le
    of ioGtI:
      dynasm ctx.a:
        arch aarch64
        cset w9, gt
    else:
      dynasm ctx.a:
        arch aarch64
        cset w9, ge
    dynasm ctx.a:
      arch aarch64
      str x9, [x24, resOff]

proc emitSingleInst(ctx: var EmitCtx, blkId: int32, idx: int32) =
  let fn = ctx.fn
  let inst = fn.insts.data[int(idx)]
  let res = inst.result
  let resOff = spillOff(res)
  case inst.op
  of ioNop:
    discard
  of ioEntrySlot:
    let slotOff = int(inst.imm) * 8
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbx + slotOff]
        mov [rbp + resOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x19, slotOff]
        str x9, [x24, resOff]
  of ioEntryValue:
    # Entry-value load (imm = CustomOpKind ordinal; ckEntryThis
    # today) from the entry-args block (r15 / x23 pinned by the
    # prologue); spill-only like ioEntrySlot (otTagged values
    # are never register-allocated).
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [r15 + offEntryThis]
        mov [rbp + resOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x23, offEntryThis]
        str x9, [x24, resOff]
  of ioConst:
    let tr = valRegOf(ctx, res)
    if tr >= 0:
      loadDoubleBitsToReg(ctx, tr, inst.imm)
    else:
      let bits = cast[int64](inst.imm)
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          movabs rax, bits
          mov [rbp + resOff], rax
      elif defined(arm64):
        armLoadImm64X9(ctx.a, inst.imm)
        dynasm ctx.a:
          arch aarch64
          str x9, [x24, resOff]
  of ioPhi:
    discard
  of ioMove:
    if fn.valType.data[int(res)] == uint8(otDouble):
      let tr = valRegOf(ctx, res)
      let t = if tr >= 0: tr else: 0
      loadDoubleToReg(ctx, inst.a, t)
      storeDoubleFromReg(ctx, res, t)
    else:
      emitCopySpill(ctx, inst.a, res)
  of ioGuardNumber:
    emitGuardNumber(ctx, inst, false, default(LabelName))
  of ioGuardBool:
    emitGuardBool(ctx, inst, false, default(LabelName))
  of ioToBool:
    emitToBool(ctx, inst)
  of ioIntToDouble:
    emitIntToDouble(ctx, inst)
  of ioIntToBool:
    emitIntToBool(ctx, inst)
  of ioBoxDouble, ioBoxBool, ioBoxInt32:
    if inst.op == ioBoxDouble and ctx.deferBox != nil and
        int(idx) < int(ctx.fn.insts.len) and ctx.deferBox[int(idx)]:
      discard
    else:
      emitBox(ctx, inst)
  of ioGuardValue:
    let inOff = spillOff(inst.a)
    let expected = cast[int64](inst.imm)
    let failLbl = ctx.newLabel("gvF")
    let doneLbl = ctx.newLabel("gvD")
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + inOff]
        movabs rcx, expected
        cmp rax, rcx
        jne fwd(failLbl)
        jmp fwd(doneLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, inOff]
      armLoadImm64X10(ctx.a, inst.imm)
      dynasm ctx.a:
        arch aarch64
        cmp x9, x10
        b.ne fwd(failLbl)
        b fwd(doneLbl)
    ctx.a.localLabel(failLbl)
    emitDeopt(ctx, inst.resumePc)
    ctx.a.localLabel(doneLbl)
  of ioInlineGuard:
    let inOff = spillOff(inst.a)
    let expected = cast[int64](inst.imm)
    let dynLbl = ctx.newLabel("iDyn")
    let doneLbl = ctx.newLabel("iDone")
    let b = fn.blocks.data[int(blkId)]
    # End position from the completing ioMove recorded at translation
    # time (fn.inlineEnds): block-local position just past that move
    # (guard.flags recorded during translation goes stale under
    # compaction, and a pc-scan cannot survive nesting: inner-body
    # insts carry the inner call pc, stopping the outer scan early).
    # Block order is authoritative: sunk conversions carry
    # materialize-time global indices above every translate-time
    # index, so an index-ordered scan breaks at a sunk inst sitting
    # ahead of the guard and never pops the inline stack (unknown
    # iDyn label at finalize). If the move itself was compacted
    # away, the last surviving inst at or below its index is the
    # right spot.
    var endPos = int32(b.insts.len)
    var foundEnd = false
    for e in 0 ..< fn.inlineEnds.len:
      let entry = fn.inlineEnds.data[e]
      if entry.guardIdx == idx:
        foundEnd = true
        endPos = 0
        for p in 0 ..< b.insts.len:
          if b.insts.data[p] == entry.moveIdx:
            endPos = int32(p + 1)
            break
          if b.insts.data[p] <= entry.moveIdx:
            endPos = int32(p + 1)
        break
    if not foundEnd:
      endPos = int32(b.insts.len)
      for p in 0 ..< b.insts.len:
        if b.insts.data[p] == idx:
          var q = p + 1
          while q < b.insts.len and
              fn.insts.data[int(b.insts.data[q])].pc == inst.pc:
            inc q
          endPos = int32(q)
          break
    if ctx.inlineDepth >= ctx.inlineStack.len:
      ctx.failed = true
      return
    ctx.inlineStack[ctx.inlineDepth] = (endPos, idx, dynLbl, doneLbl)
    inc ctx.inlineDepth
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + inOff]
        movabs rcx, expected
        cmp rax, rcx
        jne fwd(dynLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, inOff]
      armLoadImm64X10(ctx.a, inst.imm)
      dynasm ctx.a:
        arch aarch64
        cmp x9, x10
        b.ne fwd(dynLbl)
  of ioAddD, ioSubD, ioMulD, ioDivD:
    emitBinaryDoubleOp(ctx, inst)
  of ioModD:
    emitModDouble(ctx, inst)
  of ioBitAnd, ioBitOr, ioBitXor, ioShl, ioShr, ioUShr, ioBitNot:
    emitBitwiseDoubleOp(ctx, inst)
  of ioAddI, ioSubI, ioMulI, ioDivI, ioModI, ioBitAndI, ioBitOrI,
      ioBitXorI, ioShlI, ioShrI, ioBitNotI:
    emitIntOp(ctx, inst)
  of ioEqI, ioNeI, ioLtI, ioLeI, ioGtI, ioGeI:
    emitIntCompare(ctx, inst)
  of ioCompareGen:
    emitCompareGenOp(ctx, idx, inst)
  of ioEqD, ioNeD, ioLtD, ioLeD, ioGtD, ioGeD:
    loadTwoDoubles(ctx, inst.a, inst.b)
    when defined(amd64):
      let doneLbl = ctx.newLabel("cmD")
      dynasm ctx.a:
        arch x64
        mov eax, (if inst.op == ioNeD: 1 else: 0)
        ucomisd xmm0, xmm1
        jp fwd(doneLbl)
      case inst.op
      of ioEqD:
        dynasm ctx.a:
          arch x64
          sete al
      of ioNeD:
        dynasm ctx.a:
          arch x64
          setne al
      of ioLtD:
        dynasm ctx.a:
          arch x64
          setb al
      of ioLeD:
        dynasm ctx.a:
          arch x64
          setbe al
      of ioGtD:
        dynasm ctx.a:
          arch x64
          seta al
      else:
        dynasm ctx.a:
          arch x64
          setae al
      dynasm ctx.a:
        arch x64
        movzx eax, al
      ctx.a.localLabel(doneLbl)
      dynasm ctx.a:
        arch x64
        mov [rbp + resOff], rax
    elif defined(arm64):
      let falseLbl = ctx.newLabel("cmF")
      let doneLbl = ctx.newLabel("cmD")
      dynasm ctx.a:
        arch aarch64
        fcmp d0, d1
        b.vs fwd(falseLbl)
      case inst.op
      of ioEqD:
        dynasm ctx.a:
          arch aarch64
          cset w9, eq
      of ioNeD:
        dynasm ctx.a:
          arch aarch64
          cset w9, ne
      of ioLtD:
        dynasm ctx.a:
          arch aarch64
          cset w9, lt
      of ioLeD:
        dynasm ctx.a:
          arch aarch64
          cset w9, le
      of ioGtD:
        dynasm ctx.a:
          arch aarch64
          cset w9, gt
      else:
        dynasm ctx.a:
          arch aarch64
          cset w9, ge
      dynasm ctx.a:
        arch aarch64
        b fwd(doneLbl)
      ctx.a.localLabel(falseLbl)
      dynasm ctx.a:
        arch aarch64
        mov w9, (if inst.op == ioNeD: 1 else: 0)
      ctx.a.localLabel(doneLbl)
      dynasm ctx.a:
        arch aarch64
        str x9, [x24, resOff]
  of ioLoadGlobal:
    let slot = int32(inst.imm)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [r12 + offCodeModule]
        mov rax, [rax + offModuleGlobals]
        mov ecx, slot
        mov rax, [rax + rcx*8]
        mov [rbp + resOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x20, offCodeModule]
        ldr x9, [x9, offModuleGlobals]
        mov x10, slot
        ldr x9, [x9, x10, lsl, 3]
        str x9, [x24, resOff]
    emitSyncSlot(ctx, inst.syncSlot, res, uint8(otTagged))
  of ioStoreGlobal:
    let slot = int32(inst.imm)
    let srcOff = spillOff(inst.a)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + srcOff]
        mov rcx, [r12 + offCodeModule]
        mov rcx, [rcx + offModuleGlobals]
        mov edx, slot
        mov [rcx + rdx*8], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, srcOff]
        ldr x10, [x20, offCodeModule]
        ldr x10, [x10, offModuleGlobals]
        mov x11, slot
        str x9, [x10, x11, lsl, 3]
  of ioLoadModuleGlobal:
    let slot = int32(inst.imm)
    let modId = inst.aux
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov r8, [r13 + offExecRt]
        mov r8, [r8 + offRuntimeModules]
        mov eax, modId
        mov r8, [r8 + rax*8]
        mov r8, [r8 + offModuleGlobals]
        mov eax, slot
        mov rax, [r8 + rax*8]
        mov [rbp + resOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x21, offExecRt]
        ldr x9, [x9, offRuntimeModules]
        mov w10, modId
        ldr x9, [x9, x10, lsl, 3]
        ldr x9, [x9, offModuleGlobals]
        mov w10, slot
        ldr x9, [x9, x10, lsl, 3]
        str x9, [x24, resOff]
    emitSyncSlot(ctx, inst.syncSlot, res, uint8(otTagged))
  of ioStoreModuleGlobal:
    let slot = int32(inst.imm)
    let modId = inst.aux
    let srcOff = spillOff(inst.a)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov r8, [r13 + offExecRt]
        mov r8, [r8 + offRuntimeModules]
        mov eax, modId
        mov r8, [r8 + rax*8]
        mov r8, [r8 + offModuleGlobals]
        mov rax, [rbp + srcOff]
        mov ecx, slot
        mov [r8 + rcx*8], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x21, offExecRt]
        ldr x9, [x9, offRuntimeModules]
        mov w10, modId
        ldr x9, [x9, x10, lsl, 3]
        ldr x9, [x9, offModuleGlobals]
        ldr x11, [x24, srcOff]
        mov w10, slot
        str x11, [x9, x10, lsl, 3]
  of ioGetLength:
    emitGetLengthOp(ctx, idx, inst)
  of ioIsNumber:
    emitIsNumberOp(ctx, inst)
  of ioStringConcat:
    emitStringConcatOp(ctx, idx, inst)
  of ioStringIndex:
    emitStringCharOp(ctx, idx, inst, false)
  of ioStringCharCodeAt:
    emitStringCharOp(ctx, idx, inst, true)
  of ioArrayGet:
    emitArrayGetOp(ctx, inst)
  of ioArraySet:
    emitArraySetOp(ctx, inst)
  of ioPropGet:
    emitPropGetOp(ctx, idx, inst)
  of ioPropSet:
    emitPropSetOp(ctx, idx, inst)
  of ioDefineAccessor:
    emitDefineAccessorOp(ctx, idx, inst)
  of ioExtensionCall:
    emitExtensionCallOp(ctx, idx, inst)
  of ioNewArray:
    emitNewArrayOp(ctx, idx, inst)
  of ioNewObject:
    emitNewObjectOp(ctx, idx, inst)
  of ioNewFunction:
    emitNewFunctionOp(ctx, idx, inst)
  of ioNewEnvScope:
    emitNewEnvScopeOp(ctx, idx, inst)
  of ioLoadCapture:
    emitLoadCaptureOp(ctx, idx, inst)
  of ioStoreCapture:
    emitStoreCaptureOp(ctx, idx, inst)
  of ioPushHandler:
    emitPushHandlerOp(ctx, idx, inst)
  of ioPopHandler:
    emitPopHandlerOp(ctx, idx, inst)
  of ioThrow:
    emitDeopt(ctx, inst.pc, exitOther)
  of ioBarrierDeopt:
    # Planned handler-depth barriers are exempt from backoff;
    # extension-op barriers are failed specializations and count.
    emitDeopt(ctx, inst.pc,
      if (inst.flags and irFlagPlannedBarrier) != 0: exitBarrier
      else: exitOther)
  of ioBuilderNew:
    emitBuilderNewOp(ctx, idx, inst)
  of ioBuilderAppend:
    emitBuilderAppendOp(ctx, idx, inst)
  of ioBuilderLength:
    emitBuilderLengthOp(ctx, inst)
  of ioBuilderFreeze:
    emitBuilderFreezeOp(ctx, idx, inst)
  of ioHostCall:
    let argc = int(inst.aux2)
    let argOff = int(inst.aux)
    let argBase = ctx.hostArgBase
    let outScratch = ctx.hostOutBase
    let calleeOff = spillOff(inst.a)
    let siteOff = int32(int(inst.site) * siteFeedbackSize)
    let siteId = int32(inst.site)
    for j in 0 ..< argc:
      let v = fn.callArgs.data[argOff + j]
      emitBoxValueToScratch(ctx, v, argBase + j * 8)
    let dynHelper = cast[int64](cast[pointer](jitOptHostCallDynamic))
    let dynLbl = ctx.newLabel("hcDyn")
    let throwLbl = ctx.newLabel("hcTh")
    let failLbl = ctx.newLabel("hcF")
    let doneLbl = ctx.newLabel("hcD")
    let statusOff = ctx.callOutOff
    emitPushRoots(ctx, idx)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov r8, [r12 + offCodeFeedback]
        mov r9d, siteOff
        add r8, r9
        mov rax, [rbp + calleeOff]
        cmp rax, [r8 + offSiteFeedbackHostIcCallee]
        jne fwd(dynLbl)
        mov r10, [r8 + offSiteFeedbackHostIcFn]
        test r10, r10
        jz fwd(dynLbl)
        mov r11, [r8 + offSiteFeedbackHostIcCtx]
        mov rax, r10
      when defined(windows):
        dynasm ctx.a:
          arch x64
          mov rcx, r11
          mov rdx, [r13 + offExecRt]
          lea r8, [rbp + argBase]
          mov r9d, argc
          lea rax, [rbp + outScratch]
          mov [rsp + 32], rax
          mov rax, r10
          call rax
      else:
        dynasm ctx.a:
          arch x64
          mov rdi, r11
          mov rsi, [r13 + offExecRt]
          lea rdx, [rbp + argBase]
          mov ecx, argc
          lea r8, [rbp + outScratch]
          call rax
      dynasm ctx.a:
        arch x64
        mov dword [rbp + statusOff], eax
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + statusOff]
        test eax, eax
        jz fwd(failLbl)
        cmp eax, 2 # hostCallThrow: fast entry already threw; deliver
        je fwd(throwLbl) # to the enclosing catch when there is one
        mov rax, [rbp + outScratch]
        mov [rbp + resOff], rax
        jmp fwd(doneLbl)
      ctx.a.localLabel(dynLbl)
      when defined(windows):
        dynasm ctx.a:
          arch x64
          mov rcx, r13
          mov rdx, r12
          mov r8, [rbp + calleeOff]
          lea r9, [rbp + argBase]
          mov dword [rsp + 32], argc
          lea rax, [rbp + outScratch]
          mov [rsp + 40], rax
          mov dword [rsp + 48], siteId
          movabs rax, dynHelper
          call rax
      else:
        dynasm ctx.a:
          arch x64
          mov rdi, r13
          mov rsi, r12
          mov rdx, [rbp + calleeOff]
          lea rcx, [rbp + argBase]
          mov r8d, argc
          lea r9, [rbp + outScratch]
          mov dword [rsp], siteId
          movabs rax, dynHelper
          call rax
      dynasm ctx.a:
        arch x64
        mov dword [rbp + statusOff], eax
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + statusOff]
        test eax, eax
        jz fwd(failLbl)
        cmp eax, 2 # hostCallThrow: helper already ran the call, so
        je fwd(throwLbl) # propagate directly (no deopt re-execution)
        mov rax, [rbp + outScratch]
        mov [rbp + resOff], rax
        jmp fwd(doneLbl)
      ctx.a.localLabel(throwLbl)
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + outScratch]
        mov rcx, [r15 + offEntryOut]
        mov [rcx], rax
        mov dword [rbp + statusOff], runUncaughtThrow
      if catchPcFor(ctx, inst.pc) >= 0:
        emitCatchDeopt(ctx, inst)
      else:
        if ctx.hasHandlers:
          emitPopFrameHandlersCall(ctx)
        dynasm ctx.a:
          arch x64
          mov eax, dword [rbp + statusOff]
          jmp fwd("optEpi")
    elif defined(arm64):
      armLoadImm64X11(ctx.a, uint64(siteOff))
      dynasm ctx.a:
        arch aarch64
        ldr x10, [x20, offCodeFeedback]
        add x10, x10, x11
        ldr x12, [x24, calleeOff]
        ldr x13, [x10, offSiteFeedbackHostIcCallee]
        cmp x12, x13
        b.ne fwd(dynLbl)
        ldr x16, [x10, offSiteFeedbackHostIcFn]
        cbz x16, fwd(dynLbl)
        ldr x0, [x10, offSiteFeedbackHostIcCtx]
        ldr x1, [x21, offExecRt]
        add x2, x24, argBase
        mov w3, argc
        add x4, x24, outScratch
        blr x16
        str w0, [x24, statusOff]
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, statusOff]
        cbz w0, fwd(failLbl)
        cmp w0, 2 # hostCallThrow: fast entry already threw; deliver
        b.eq fwd(throwLbl) # to the enclosing catch when there is one
        ldr x9, [x24, outScratch]
        str x9, [x24, resOff]
        b fwd(doneLbl)
      ctx.a.localLabel(dynLbl)
      dynasm ctx.a:
        arch aarch64
        mov x0, x21
        mov x1, x20
        ldr x2, [x24, calleeOff]
        add x3, x24, argBase
        mov w4, argc
        add x5, x24, outScratch
        mov w6, siteId
      armLoadImm64X16(ctx.a, cast[uint64](dynHelper))
      dynasm ctx.a:
        arch aarch64
        blr x16
        str w0, [x24, statusOff]
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, statusOff]
        cbz w0, fwd(failLbl)
        cmp w0, 2 # hostCallThrow: helper already ran the call
        b.eq fwd(throwLbl)
        ldr x9, [x24, outScratch]
        str x9, [x24, resOff]
        b fwd(doneLbl)
      ctx.a.localLabel(throwLbl)
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, outScratch]
        ldr x10, [x23, offEntryOut]
        str x9, [x10]
        mov w9, runUncaughtThrow
        str w9, [x24, statusOff]
      if catchPcFor(ctx, inst.pc) >= 0:
        emitCatchDeopt(ctx, inst)
      else:
        if ctx.hasHandlers:
          emitPopFrameHandlersCall(ctx)
        dynasm ctx.a:
          arch aarch64
          ldr w0, [x24, statusOff]
          b fwd("optEpi")
    ctx.a.localLabel(failLbl)
    emitDeopt(ctx, inst.pc, exitOther)
    ctx.a.localLabel(doneLbl)
    emitSyncSlot(ctx, inst.syncSlot, res, uint8(otTagged))
  of ioCall:
    let argc = int(inst.aux2)
    let argOff = int(inst.aux)
    let infoBase = ctx.callInfoBase
    let outOff = ctx.callOutOff
    let frameOff = ctx.calleeFrameBase
    let targetIdx = int(inst.imm)
    if targetIdx < 0 or targetIdx >= fn.callTargets.len:
      ctx.failed = true
      return
    let target = fn.callTargets.data[targetIdx]
    if cast[pointer](target.cb) == nil:
      # Unlearned site: resolve through the dynamic helper every call
      # until it learns the IC and retires this code (feedback bump).
      let dynOnlyLbl = ctx.newLabel("cDynOnly")
      emitDynamicCall(ctx, inst, dynOnlyLbl, idx)
      ctx.a.localLabel(dynOnlyLbl)
      emitSyncSlot(ctx, inst.syncSlot, res, uint8(otTagged))
      return
    let targetCb = cast[CodeBlock](target.cb)
    if targetCb.unlinked == nil:
      ctx.failed = true
      return
    let frameSize = int(targetCb.unlinked.frameSize)
    let paramCount = int(targetCb.unlinked.paramCount)
    if argc > paramCount:
      # Extras beyond declared params live past the callee's
      # canonical frame (heap.fillCallArgs); the scratch frame
      # below has no room for them, so route through the dynamic
      # helper, which allocates a full frame. Keeps `arguments`
      # correct in the callee at a rare-path cost.
      let xtraLbl = ctx.newLabel("cXtra")
      emitDynamicCall(ctx, inst, xtraLbl, idx)
      ctx.a.localLabel(xtraLbl)
      emitSyncSlot(ctx, inst.syncSlot, res, uint8(otTagged))
      return
    let copyArgs = min(argc, paramCount)
    let targetAddr = cast[int64](cast[int](target.cb))
    let calleeBits = cast[int64](target.calleeBits)
    let isSelf = cast[pointer](targetCb) == cast[pointer](fn.cb)
    let calleeVal = inst.a
    let hasGuard = calleeVal >= 0 and int(calleeVal) < fn.numValues
    let hasThisEmit = inst.b >= 0 and int(inst.b) < int(fn.numValues)
    let thisOffEmit = if hasThisEmit: spillOff(inst.b) else: 0
    let calleeOff = if hasGuard: spillOff(calleeVal) else: 0
    let dynLbl = ctx.newLabel("cDyn")
    let finishLbl = ctx.newLabel("cFin")
    # Guard: cell-identity compare. (A code-id compare was
    # tried and reverted: it misdirected calls in concarne
    # dispatch-shaped tiered code under load while passing
    # isolated probes; identity hits remain the safe default.
    # Fast-entry self-calls additionally require identity
    # because their body reads the caller activation's env.)
    let identityGuard = true
    if hasGuard:
      if identityGuard:
        when defined(amd64):
          dynasm ctx.a:
            arch x64
            mov rax, [rbp + calleeOff]
            movabs rcx, calleeBits
            cmp rax, rcx
            jne fwd(dynLbl)
        elif defined(arm64):
          dynasm ctx.a:
            arch aarch64
            ldr x9, [x24, calleeOff]
          armLoadImm64X10(ctx.a, target.calleeBits)
          dynasm ctx.a:
            arch aarch64
            cmp x9, x10
            b.ne fwd(dynLbl)
      else:
        let cid = int32(targetCb.id)
        when defined(amd64):
          dynasm ctx.a:
            arch x64
            mov rax, [rbp + calleeOff]
            movabs rcx, optNotCellMaskU
            test rax, rcx
            jnz fwd(dynLbl)
            cmp dword [rax + offFunctionCodeId], cid
            jne fwd(dynLbl)
        elif defined(arm64):
          dynasm ctx.a:
            arch aarch64
            ldr x9, [x24, calleeOff]
          armLoadImm64X10(ctx.a, optNotCellMaskU)
          dynasm ctx.a:
            arch aarch64
            tst x9, x10
            b.ne fwd(dynLbl)
            ldr w9, [x9, offFunctionCodeId]
          armLoadImm64X10(ctx.a, uint64(targetCb.id))
          dynasm ctx.a:
            arch aarch64
            cmp w9, w10
            b.ne fwd(dynLbl)
    if ctx.hasFastEntry and isSelf:
      if not ctx.tailCall[int(idx)]:
        emitPushRoots(ctx, idx)
      for i in 0 ..< argc:
        let v = fn.callArgs.data[argOff + i]
        if v < 0 or int(v) >= fn.numValues:
          ctx.failed = true
          return
        let src = ctx.boxSrc[int(v)]
        let intSrc = if src >= 0: -1'i32 else: fastArgIntSrc(fn, v)
        if src >= 0:
          loadDoubleToReg(ctx, src, i)
        elif intSrc >= 0:
          # Int32 arg: convert spill to the double fast-entry ABI.
          let off = spillOff(intSrc)
          when defined(amd64):
            dynasm ctx.a:
              arch x64
              mov rax, [rbp + off]
            # cvtsi2sd xmm_i, rax (REX.W); encoded manually because
            # the dynasm DSL form is rejected at encode time
            # (dekCheckFailed at commit).
            ctx.a.push(0xF2'u8)
            ctx.a.push(0x48'u8 or (if i >= 8: 4'u8 else: 0'u8))
            ctx.a.push(0x0F'u8)
            ctx.a.push(0x2A'u8)
            ctx.a.push(uint8(0xC0 or ((i and 7) shl 3)))
          elif defined(arm64):
            dynasm ctx.a:
              arch aarch64
              ldr x9, [x24, off]
              scvtf d0, x9
            armFmovRR(ctx.a, i, 0)
        else:
          ctx.failed = true
          return
      if ctx.tailCall[int(idx)]:
        when defined(amd64):
          dynasm ctx.a:
            arch x64
            jmp fwd(ctx.fastRestartLbl)
        elif defined(arm64):
          dynasm ctx.a:
            arch aarch64
            b fwd(ctx.fastRestartLbl)
      else:
        let okLbl = ctx.newLabel("fcO")
        let statusOff = ctx.callInfoBase + offEntryPc
        let dblScratch = ctx.callOutOff
        let fastFailLbl =
          if hasGuard: dynLbl
          else: ctx.newLabel("fcF")
        when defined(amd64):
          dynasm ctx.a:
            arch x64
            mov rax, [r12 + offCodeOptCode]
            test rax, rax
            jz fwd(fastFailLbl)
            mov rax, [rax + offJitCodeFastEntry]
            test rax, rax
            jz fwd(fastFailLbl)
            call rax
            movq [rbp + dblScratch], xmm0
            mov dword [rbp + statusOff], eax
          emitPopRoots(ctx, idx)
          dynasm ctx.a:
            arch x64
            mov eax, dword [rbp + statusOff]
            test eax, eax
            jz fwd(okLbl)
          emitDeopt(ctx, inst.pc)
          ctx.a.localLabel(okLbl)
          let dOff = cast[int64](optDoubleOffsetU)
          dynasm ctx.a:
            arch x64
            mov rax, [rbp + dblScratch]
            movabs rcx, dOff
            add rax, rcx
            mov [rbp + resOff], rax
        elif defined(arm64):
          dynasm ctx.a:
            arch aarch64
            ldr x13, [x20, offCodeOptCode]
            cbz x13, fwd(fastFailLbl)
            ldr x13, [x13, offJitCodeFastEntry]
            cbz x13, fwd(fastFailLbl)
            blr x13
            fmov x9, d0
            str x9, [x24, dblScratch]
            str w0, [x24, statusOff]
          emitPopRoots(ctx, idx)
          dynasm ctx.a:
            arch aarch64
            ldr w0, [x24, statusOff]
            cbz w0, fwd(okLbl)
          emitDeopt(ctx, inst.pc)
          ctx.a.localLabel(okLbl)
          dynasm ctx.a:
            arch aarch64
            ldr x9, [x24, dblScratch]
          armLoadImm64X10(ctx.a, optDoubleOffsetU)
          dynasm ctx.a:
            arch aarch64
            add x9, x9, x10
            str x9, [x24, resOff]
        if hasGuard:
          when defined(amd64):
            dynasm ctx.a:
              arch x64
              jmp fwd(finishLbl)
          elif defined(arm64):
            dynasm ctx.a:
              arch aarch64
              b fwd(finishLbl)
        else:
          ctx.a.localLabel(fastFailLbl)
          emitDynamicCall(ctx, inst, finishLbl, idx)
          ctx.a.localLabel(finishLbl)
      if hasGuard:
        ctx.a.localLabel(dynLbl)
        emitDynamicCall(ctx, inst, finishLbl, idx)
        ctx.a.localLabel(finishLbl)
      return
    if hasGuard and not isSelf:
      let targetOkLbl = ctx.newLabel("cTO")
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          movabs rsi, targetAddr
          mov rdx, [rsi + offCodeOptCode]
          test rdx, rdx
          jnz fwd(targetOkLbl)
          mov rdx, [rsi + offCodeJitCode]
          test rdx, rdx
          jz fwd(dynLbl)
        ctx.a.localLabel(targetOkLbl)
      elif defined(arm64):
        armLoadImm64X14(ctx.a, cast[uint64](targetAddr))
        dynasm ctx.a:
          arch aarch64
          ldr x13, [x14, offCodeOptCode]
          cbnz x13, fwd(targetOkLbl)
          ldr x13, [x14, offCodeJitCode]
          cbz x13, fwd(dynLbl)
        ctx.a.localLabel(targetOkLbl)
    let offExec = infoBase + offEntryExec
    let offCb = infoBase + offEntryCb
    let offFrame = infoBase + offEntryFrame
    let offPc = infoBase + offEntryPc
    let offCallee = infoBase + offEntryCallee
    let offThis = infoBase + offEntryThis
    let offOutPtr = infoBase + offEntryOut
    when defined(amd64):
      let fNext = offFrameNext
      let fSlots = offFrameSlots
      let fCount = offFrameCount
      let fObjSize = frameObjSize
      dynasm ctx.a:
        arch x64
        lea rax, [rbp + frameOff]
        mov qword [rax + fNext], 0
        lea rcx, [rax + fObjSize]
        mov [rax + fSlots], rcx
        mov rdx, frameSize
        mov [rax + fCount], rdx
      for i in 0 ..< frameSize:
        let slotDisp = i * 8
        dynasm ctx.a:
          arch x64
          mov qword [rcx + slotDisp], 0
      for i in 0 ..< copyArgs:
        let v = fn.callArgs.data[argOff + i]
        let srcOff = spillOff(v)
        let slotDisp = i * 8
        dynasm ctx.a:
          arch x64
          mov rdx, [rbp + srcOff]
          mov [rcx + slotDisp], rdx
      dynasm ctx.a:
        arch x64
        mov r8, [r13 + offExecRt]
        mov rdx, [r8 + offRuntimeFrames]
        mov [rax + fNext], rdx
        mov [r8 + offRuntimeFrames], rax
        mov edx, [r8 + offRuntimeFrameCount]
        inc edx
        mov [r8 + offRuntimeFrameCount], edx
        mov [rbp + offExec], r13
        movabs rdx, targetAddr
        mov [rbp + offCb], rdx
        mov [rbp + offFrame], rax
        mov qword [rbp + offPc], 0
      if hasGuard:
        dynasm ctx.a:
          arch x64
          mov rdx, [rbp + calleeOff]
          mov [rbp + offCallee], rdx
      else:
        dynasm ctx.a:
          arch x64
          movabs rdx, calleeBits
          mov [rbp + offCallee], rdx
      if hasThisEmit:
        dynasm ctx.a:
          arch x64
          mov rdx, [rbp + thisOffEmit]
          mov [rbp + offThis], rdx
      else:
        dynasm ctx.a:
          arch x64
          mov rdx, [r15 + offEntryThis]
          mov [rbp + offThis], rdx
      dynasm ctx.a:
        arch x64
        lea rdx, [rbp + outOff]
        mov [rbp + offOutPtr], rdx
        mov qword [rbp + outOff], 0
        # The callee frame was linked above; say so (the deopt
        # helper reads frameLinked, and this scratch byte is stale
        # from prior info-block use otherwise). Also record argc
        # for synthesized contexts (`arguments`).
        mov byte [rbp + infoBase + offEntryFrameLinked], 1
        mov dword [rbp + infoBase + offEntryArgc], argc
      emitPushRoots(ctx, idx)
      if isSelf:
        let haveOptLbl = ctx.newLabel("cSO")
        let haveLbl = ctx.newLabel("cSE")
        dynasm ctx.a:
          arch x64
          mov rdx, [r12 + offCodeOptCode]
          test rdx, rdx
          jz fwd(haveOptLbl)
          mov rdx, [rdx + offJitCodeEntry]
          jmp fwd(haveLbl)
        ctx.a.localLabel(haveOptLbl)
        dynasm ctx.a:
          arch x64
          mov rdx, [r12 + offCodeJitCode]
          mov rdx, [rdx + offJitCodeEntry]
        ctx.a.localLabel(haveLbl)
        dynasm ctx.a:
          arch x64
          mov rax, rdx
      else:
        let haveOptLbl = ctx.newLabel("cHO")
        let haveLbl = ctx.newLabel("cHE")
        dynasm ctx.a:
          arch x64
          movabs rsi, targetAddr
          mov rdx, [rsi + offCodeOptCode]
          test rdx, rdx
          jz fwd(haveOptLbl)
          mov rdx, [rdx + offJitCodeEntry]
          jmp fwd(haveLbl)
        ctx.a.localLabel(haveOptLbl)
        dynasm ctx.a:
          arch x64
          mov rdx, [rsi + offCodeJitCode]
          mov rdx, [rdx + offJitCodeEntry]
        ctx.a.localLabel(haveLbl)
        dynasm ctx.a:
          arch x64
          mov rax, rdx
      when defined(windows):
        dynasm ctx.a:
          arch x64
          lea rcx, [rbp + infoBase]
          call rax
      else:
        dynasm ctx.a:
          arch x64
          lea rdi, [rbp + infoBase]
          call rax
      dynasm ctx.a:
        arch x64
        mov dword [rbp + infoBase + offEntryPc], eax
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + infoBase + offEntryPc]
      let nonRetLbl = ctx.newLabel("cNR")
      let doneLbl = ctx.newLabel("cDN")
      dynasm ctx.a:
        arch x64
        mov r8, [r13 + offExecRt]
        lea rdx, [rbp + frameOff]
        mov rcx, [rdx + fNext]
        mov [r8 + offRuntimeFrames], rcx
        mov ecx, [r8 + offRuntimeFrameCount]
        dec ecx
        mov [r8 + offRuntimeFrameCount], ecx
        cmp eax, runReturn
        jne fwd(nonRetLbl)
        mov rdx, [rbp + outOff]
        mov [rbp + resOff], rdx
        jmp fwd(doneLbl)
      ctx.a.localLabel(nonRetLbl)
      dynasm ctx.a:
        arch x64
        mov rdx, [rbp + outOff]
        mov rcx, [r15 + offEntryOut]
        mov [rcx], rdx
        mov dword [rbp + infoBase + offEntryPc], eax
      if catchPcFor(ctx, inst.pc) >= 0:
        emitCatchDeopt(ctx, inst)
      else:
        if ctx.hasHandlers:
          emitPopFrameHandlersCall(ctx)
        dynasm ctx.a:
          arch x64
          mov eax, dword [rbp + infoBase + offEntryPc]
          jmp fwd("optEpi")
      ctx.a.localLabel(doneLbl)
    elif defined(arm64):
      let fNext = offFrameNext
      let fSlots = offFrameSlots
      let fCount = offFrameCount
      let fObjSize = frameObjSize
      dynasm ctx.a:
        arch aarch64
        add x9, x24, frameOff
        mov x10, 0
        str x10, [x9, fNext]
        add x11, x9, fObjSize
        str x11, [x9, fSlots]
        mov x10, frameSize
        str x10, [x9, fCount]
      for i in 0 ..< frameSize:
        let slotDisp = i * 8
        dynasm ctx.a:
          arch aarch64
          mov x10, 0
          str x10, [x11, slotDisp]
      for i in 0 ..< copyArgs:
        let v = fn.callArgs.data[argOff + i]
        let srcOff = spillOff(v)
        let slotDisp = i * 8
        dynasm ctx.a:
          arch aarch64
          ldr x10, [x24, srcOff]
          str x10, [x11, slotDisp]
      dynasm ctx.a:
        arch aarch64
        ldr x12, [x21, offExecRt]
        ldr x13, [x12, offRuntimeFrames]
        str x13, [x9, fNext]
        str x9, [x12, offRuntimeFrames]
        ldr w13, [x12, offRuntimeFrameCount]
        add w13, w13, 1
        str w13, [x12, offRuntimeFrameCount]
        str x21, [x24, offExec]
      armLoadImm64X13(ctx.a, cast[uint64](targetAddr))
      dynasm ctx.a:
        arch aarch64
        str x13, [x24, offCb]
        str x9, [x24, offFrame]
        mov w13, 0
        str w13, [x24, offPc]
      if hasGuard:
        dynasm ctx.a:
          arch aarch64
          ldr x13, [x24, calleeOff]
          str x13, [x24, offCallee]
      else:
        armLoadImm64X13(ctx.a, cast[uint64](calleeBits))
        dynasm ctx.a:
          arch aarch64
          str x13, [x24, offCallee]
      if hasThisEmit:
        dynasm ctx.a:
          arch aarch64
          ldr x13, [x24, thisOffEmit]
          str x13, [x24, offThis]
      else:
        dynasm ctx.a:
          arch aarch64
          ldr x13, [x23, offEntryThis]
          str x13, [x24, offThis]
      dynasm ctx.a:
        arch aarch64
        add x13, x24, outOff
        str x13, [x24, offOutPtr]
        mov x13, 0
        str x13, [x24, outOff]
        # Frame linked above; record frameLinked + argc (see x64).
        mov w13, 1
        strb w13, [x24, infoBase + offEntryFrameLinked]
        mov w13, argc
        str w13, [x24, infoBase + offEntryArgc]
      emitPushRoots(ctx, idx)
      if isSelf:
        let haveOptLbl = ctx.newLabel("cSO")
        let haveLbl = ctx.newLabel("cSE")
        dynasm ctx.a:
          arch aarch64
          ldr x13, [x20, offCodeOptCode]
          cbnz x13, fwd(haveOptLbl)
          ldr x13, [x20, offCodeJitCode]
          ldr x13, [x13, offJitCodeEntry]
          b fwd(haveLbl)
        ctx.a.localLabel(haveOptLbl)
        dynasm ctx.a:
          arch aarch64
          ldr x13, [x13, offJitCodeEntry]
        ctx.a.localLabel(haveLbl)
      else:
        let haveOptLbl = ctx.newLabel("cHO")
        let haveLbl = ctx.newLabel("cHE")
        armLoadImm64X14(ctx.a, cast[uint64](targetAddr))
        dynasm ctx.a:
          arch aarch64
          ldr x13, [x14, offCodeOptCode]
          cbnz x13, fwd(haveOptLbl)
          ldr x13, [x14, offCodeJitCode]
          ldr x13, [x13, offJitCodeEntry]
          b fwd(haveLbl)
        ctx.a.localLabel(haveOptLbl)
        dynasm ctx.a:
          arch aarch64
          ldr x13, [x13, offJitCodeEntry]
        ctx.a.localLabel(haveLbl)
      let nonRetLbl = ctx.newLabel("cNR")
      let doneLbl = ctx.newLabel("cDN")
      dynasm ctx.a:
        arch aarch64
        add x0, x24, infoBase
        blr x13
        str w0, [x24, infoBase + offEntryPc]
      emitPopRoots(ctx, idx)
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, infoBase + offEntryPc]
        add x9, x24, frameOff
        ldr x12, [x21, offExecRt]
        ldr x10, [x9, fNext]
        str x10, [x12, offRuntimeFrames]
        ldr w10, [x12, offRuntimeFrameCount]
        sub w10, w10, 1
        str w10, [x12, offRuntimeFrameCount]
        cmp w0, runReturn
        b.ne fwd(nonRetLbl)
        ldr x9, [x24, outOff]
        str x9, [x24, resOff]
        b fwd(doneLbl)
      ctx.a.localLabel(nonRetLbl)
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, outOff]
        ldr x10, [x23, offEntryOut]
        str x9, [x10]
        str w0, [x24, infoBase + offEntryPc]
      if catchPcFor(ctx, inst.pc) >= 0:
        emitCatchDeopt(ctx, inst)
      else:
        if ctx.hasHandlers:
          emitPopFrameHandlersCall(ctx)
        dynasm ctx.a:
          arch aarch64
          ldr w0, [x24, infoBase + offEntryPc]
          b fwd("optEpi")
      ctx.a.localLabel(doneLbl)
    if hasGuard:
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          jmp fwd(finishLbl)
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          b fwd(finishLbl)
      ctx.a.localLabel(dynLbl)
      emitDynamicCall(ctx, inst, finishLbl, idx)
      ctx.a.localLabel(finishLbl)
  of ioNegD:
    let tr = valRegOf(ctx, res)
    let t = if tr >= 0: tr else: 0
    loadDoubleToReg(ctx, inst.a, t)
    when defined(amd64):
      let signMask = cast[int64](0x8000000000000000'u64)
      encMovqGprXmm(ctx.a, rax, Rx(t))
      dynasm ctx.a:
        arch x64
        movabs rcx, signMask
        `xor` rax, rcx
      encMovqXmmGpr(ctx.a, Rx(t), rax)
      if tr < 0:
        x64StoreSpillXmm(ctx.a, 0, resOff)
    elif defined(arm64):
      armFmovXFromD(ctx.a, 9, t)
      armLoadImm64X10(ctx.a, 0x8000000000000000'u64)
      dynasm ctx.a:
        arch aarch64
        eor x9, x9, x10
      armFmovDFromX(ctx.a, t, 9)
      if tr < 0:
        dynasm ctx.a:
          arch aarch64
          str d0, [x24, resOff]
  of ioNotGen:
    emitNotGenOp(ctx, idx, inst)
  of ioTypeofGen:
    emitTypeofGenOp(ctx, idx, inst)
  of ioIntrinsicFloor, ioIntrinsicCeil, ioIntrinsicAbs, ioIntrinsicSqrt,
      ioIntrinsicRound, ioIntrinsicTrunc:
    let tr = valRegOf(ctx, res)
    let t = if tr >= 0: tr else: 0
    loadDoubleToReg(ctx, inst.a, t)
    when defined(amd64):
      case inst.op
      of ioIntrinsicFloor:
        x64Roundsd(ctx.a, t, t, 1'u8)
      of ioIntrinsicCeil:
        x64Roundsd(ctx.a, t, t, 2'u8)
      of ioIntrinsicTrunc:
        x64Roundsd(ctx.a, t, t, 3'u8)
      of ioIntrinsicRound:
        # Half away from zero (C `round`): round-to-nearest-even on
        # |x| in scratch xmm1, bump exact ties (diff 0.5) away in
        # xmm2, then restore the sign bit from the operand in t.
        # Scratch xmm1/xmm2 are free (allocated double regs start
        # at regFirst = 3).
        let skipLbl = ctx.newLabel("rndS")
        let halfBits = cast[int64](0x3FE0000000000000'u64)
        let oneBits = cast[int64](0x3FF0000000000000'u64)
        let absMask = 0x7fffffffffffffff'i64
        let signMask = cast[int64](0x8000000000000000'u64)
        x64MovXmm(ctx.a, 1, t)
        encMovqGprXmm(ctx.a, rax, Rx(1))
        dynasm ctx.a:
          arch x64
          movabs rcx, absMask
          `and` rax, rcx
        encMovqXmmGpr(ctx.a, Rx(1), rax)
        x64MovXmm(ctx.a, 2, 1)
        x64Roundsd(ctx.a, 1, 1, 0'u8)
        x64AluXmm(ctx.a, 0x5C'u8, 2, 1)
        dynasm ctx.a:
          arch x64
          movabs rax, halfBits
          movq xmm0, rax
          ucomisd xmm2, xmm0
          jne fwd(skipLbl)
          movabs rax, oneBits
          movq xmm0, rax
          addsd xmm1, xmm0
        ctx.a.localLabel(skipLbl)
        encMovqGprXmm(ctx.a, rax, Rx(1))
        encMovqGprXmm(ctx.a, rcx, Rx(t))
        dynasm ctx.a:
          arch x64
          movabs rdx, signMask
          `and` rcx, rdx
          movabs rdx, absMask
          `and` rax, rdx
          `or` rax, rcx
        encMovqXmmGpr(ctx.a, Rx(t), rax)
      of ioIntrinsicSqrt:
        encSseRegReg(ctx.a, 0xF2'u8, 0x51'u8, Rx(t), Rx(t))
      else:
        let maskBits = 0x7fffffffffffffff'i64
        encMovqGprXmm(ctx.a, rax, Rx(t))
        dynasm ctx.a:
          arch x64
          movabs rcx, maskBits
          `and` rax, rcx
        encMovqXmmGpr(ctx.a, Rx(t), rax)
      if inst.op != ioIntrinsicAbs:
        purifyNanInReg(ctx, t)
      if tr < 0:
        x64StoreSpillXmm(ctx.a, 0, resOff)
    elif defined(arm64):
      case inst.op
      of ioIntrinsicFloor:
        armFUnary(ctx.a, 0x1E654000'u32, t, t)
      of ioIntrinsicCeil:
        armFUnary(ctx.a, 0x1E64C000'u32, t, t)
      of ioIntrinsicTrunc:
        armFUnary(ctx.a, 0x1E65C000'u32, t, t)
      of ioIntrinsicRound:
        armFUnary(ctx.a, 0x1E664000'u32, t, t)
      of ioIntrinsicSqrt:
        armFUnary(ctx.a, 0x1E61C000'u32, t, t)
      else:
        armFmovXFromD(ctx.a, 9, t)
        dynasm ctx.a:
          arch aarch64
          lsl x9, x9, 1
          lsr x9, x9, 1
        armFmovDFromX(ctx.a, t, 9)
      if inst.op != ioIntrinsicAbs:
        purifyNanInReg(ctx, t)
      if tr < 0:
        armFmovXFromD(ctx.a, 9, 0)
        dynasm ctx.a:
          arch aarch64
          str x9, [x24, resOff]
  of ioReturn:
    let inOff = spillOff(inst.a)
    var src: int32 = -1
    if inst.a >= 0 and inst.a < fn.numValues:
      src = ctx.boxSrc[int(inst.a)]
    if ctx.hasFastEntry:
      let normalLbl = ctx.newLabel("rtN")
      let fmOff = ctx.fastModeOff
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          cmp qword [rbp + fmOff], 0
          je fwd(normalLbl)
        if src >= 0:
          loadDoubleToReg(ctx, src, 0)
          dynasm ctx.a:
            arch x64
            `xor` eax, eax
            jmp fwd("optEpi")
        else:
          let intLbl = ctx.newLabel("rfI")
          let okLbl = ctx.newLabel("rfO")
          let failLbl = ctx.newLabel("rfF")
          let offBits = cast[int64](optDoubleOffsetU)
          let nanBits = cast[int64](optPureNaNBitsU)
          dynasm ctx.a:
            arch x64
            mov rax, [rbp + inOff]
            mov rcx, rax
            `shr` rcx, 49
            test ecx, ecx
            jz fwd(failLbl)
            cmp ecx, 0x7fff
            je fwd(intLbl)
            movabs rdx, offBits
            sub rax, rdx
            movq xmm0, rax
            ucomisd xmm0, xmm0
            jnp fwd(okLbl)
            movabs rax, nanBits
            movq xmm0, rax
          ctx.a.localLabel(okLbl)
          dynasm ctx.a:
            arch x64
            `xor` eax, eax
            jmp fwd("optEpi")
          ctx.a.localLabel(intLbl)
          dynasm ctx.a:
            arch x64
            `shl` rax, 32
            `sar` rax, 32
            cvtsi2sd xmm0, rax
            `xor` eax, eax
            jmp fwd("optEpi")
          ctx.a.localLabel(failLbl)
          dynasm ctx.a:
            arch x64
            mov eax, 1
            jmp fwd("optEpi")
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          ldr x9, [x24, fmOff]
          cbz x9, fwd(normalLbl)
        if src >= 0:
          loadDoubleToReg(ctx, src, 0)
          dynasm ctx.a:
            arch aarch64
            mov w0, 0
            b fwd("optEpi")
        else:
          let intLbl = ctx.newLabel("rfI")
          let nanLbl = ctx.newLabel("rfN")
          let okLbl = ctx.newLabel("rfO")
          let failLbl = ctx.newLabel("rfF")
          dynasm ctx.a:
            arch aarch64
            ldr x9, [x24, inOff]
            lsr x10, x9, 49
            cbz w10, fwd(failLbl)
            movz w11, 0x7fff
            cmp w10, w11
            b.eq fwd(intLbl)
          armLoadImm64X11(ctx.a, optDoubleOffsetU)
          dynasm ctx.a:
            arch aarch64
            sub x9, x9, x11
            fmov d0, x9
            fcmp d0, d0
            b.vs fwd(nanLbl)
            b fwd(okLbl)
          ctx.a.localLabel(nanLbl)
          armLoadImm64X9(ctx.a, optPureNaNBitsU)
          dynasm ctx.a:
            arch aarch64
            fmov d0, x9
            b fwd(okLbl)
          ctx.a.localLabel(intLbl)
          dynasm ctx.a:
            arch aarch64
            lsl x9, x9, 32
            asr x9, x9, 32
            scvtf d0, x9
          ctx.a.localLabel(okLbl)
          dynasm ctx.a:
            arch aarch64
            mov w0, 0
            b fwd("optEpi")
          ctx.a.localLabel(failLbl)
          dynasm ctx.a:
            arch aarch64
            mov w0, 1
            b fwd("optEpi")
      ctx.a.localLabel(normalLbl)
    when defined(amd64):
      if src >= 0:
        # Deferred box for a fast-entry return: box the source double
        # on demand for the regular entry path.
        loadDoubleToReg(ctx, src, 0)
        encMovqGprXmm(ctx.a, rax, Rx(0))
        dynasm ctx.a:
          arch x64
          movabs rcx, cast[int64](optDoubleOffsetU)
          add rax, rcx
          mov rcx, [r15 + offEntryOut]
          mov [rcx], rax
      else:
        dynasm ctx.a:
          arch x64
          mov rax, [rbp + inOff]
          mov rcx, [r15 + offEntryOut]
          mov [rcx], rax
      if ctx.hasHandlers:
        emitPopFrameHandlersCall(ctx)
      dynasm ctx.a:
        arch x64
        mov eax, runReturn
        jmp fwd("optEpi")
    elif defined(arm64):
      if src >= 0:
        loadDoubleToReg(ctx, src, 0)
        armFmovXFromD(ctx.a, 9, 0)
      else:
        dynasm ctx.a:
          arch aarch64
          ldr x9, [x24, inOff]
      if src >= 0:
        armLoadImm64X10(ctx.a, optDoubleOffsetU)
        dynasm ctx.a:
          arch aarch64
          add x9, x9, x10
      dynasm ctx.a:
        arch aarch64
        ldr x10, [x23, offEntryOut]
        str x9, [x10]
      if ctx.hasHandlers:
        emitPopFrameHandlersCall(ctx)
      dynasm ctx.a:
        arch aarch64
        mov w0, runReturn
        b fwd("optEpi")
  of ioReturnEmpty:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rcx, [r15 + offEntryOut]
        mov qword [rcx], 0
      if ctx.hasHandlers:
        emitPopFrameHandlersCall(ctx)
      dynasm ctx.a:
        arch x64
        mov eax, runReturn
        jmp fwd("optEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x10, [x23, offEntryOut]
        mov x9, 0
        str x9, [x10]
      if ctx.hasHandlers:
        emitPopFrameHandlersCall(ctx)
      dynasm ctx.a:
        arch aarch64
        mov w0, runReturn
        b fwd("optEpi")
  of ioHalt:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rcx, [r15 + offEntryOut]
        mov qword [rcx], 0
        mov eax, runDone
        jmp fwd("optEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x10, [x23, offEntryOut]
        mov x9, 0
        str x9, [x10]
        mov w0, runDone
        b fwd("optEpi")
  of ioJump:
    let target = int32(inst.aux)
    emitPhiEdgeCopies(ctx, blkId, target)
    let lbl = blockLabel(target)
    when defined(amd64):
      if target > blkId:
        dynasm ctx.a:
          arch x64
          jmp fwd(lbl)
      else:
        dynasm ctx.a:
          arch x64
          jmp bwd(lbl)
    elif defined(arm64):
      if target > blkId:
        dynasm ctx.a:
          arch aarch64
          b fwd(lbl)
      else:
        dynasm ctx.a:
          arch aarch64
          b bwd(lbl)
  of ioBranchFalse, ioBranchTrue:
    let condOff = spillOff(inst.a)
    let target = int32(inst.aux)
    let blk = fn.blocks.data[int(blkId)]
    if blk.succCount < 2:
      ctx.failed = true
      return
    let fallBlk = if blk.succ[0] == target: blk.succ[1] else: blk.succ[0]
    block:
      # Branch on a compile-time bool const (e.g. isNumber folded
      # on a numeric box): emit only the taken edge.
      let defIdx = defInstOf(fn, inst.a)
      var constCond = -1
      if defIdx >= 0 and
          fn.valType.data[int(inst.a)] == uint8(otBool):
        let defInst = fn.insts.data[int(defIdx)]
        if defInst.op == ioConst:
          constCond = if defInst.imm == 0: 0 else: 1
      if constCond >= 0:
        let taken = (constCond == 1) == (inst.op == ioBranchTrue)
        let dstBlk = if taken: target else: fallBlk
        emitPhiEdgeCopies(ctx, blkId, dstBlk)
        let dstLbl = blockLabel(dstBlk)
        when defined(amd64):
          if dstBlk > blkId:
            dynasm ctx.a:
              arch x64
              jmp fwd(dstLbl)
          else:
            dynasm ctx.a:
              arch x64
              jmp bwd(dstLbl)
        elif defined(arm64):
          if dstBlk > blkId:
            dynasm ctx.a:
              arch aarch64
              b fwd(dstLbl)
          else:
            dynasm ctx.a:
              arch aarch64
              b bwd(dstLbl)
        return
    let takenLbl = ctx.newLabel("brT")
    # Fusion: int compare immediately before this branch (same
    # block, no conversion chain) leaves its flags live through
    # the sete/store; branch on them directly instead of
    # reloading the materialized bool. Entry block excluded:
    # deferred entry conversion chains may intervene there.
    var fusedOp = ioNop
    if blkId != fn.entryBlock and inst.a >= 0 and
        inst.a < fn.numValues:
      var pos = -1
      for ii in 0 ..< blk.insts.len:
        if blk.insts.data[ii] == idx:
          pos = ii
          break
      if pos > 0:
        let prev = fn.insts.data[int(blk.insts.data[pos - 1])]
        if prev.op in {ioEqI, ioNeI, ioLtI, ioLeI, ioGtI, ioGeI} and
            prev.result == inst.a and
            fn.valConvHead.data[int(prev.result)] == optNoValue:
          fusedOp = prev.op
    if fusedOp != ioNop:
      let branchTrue = inst.op == ioBranchTrue
      when defined(amd64):
        case fusedOp
        of ioEqI:
          if branchTrue:
            dynasm ctx.a:
              arch x64
              je fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch x64
              jne fwd(takenLbl)
        of ioNeI:
          if branchTrue:
            dynasm ctx.a:
              arch x64
              jne fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch x64
              je fwd(takenLbl)
        of ioLtI:
          if branchTrue:
            dynasm ctx.a:
              arch x64
              jl fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch x64
              jge fwd(takenLbl)
        of ioLeI:
          if branchTrue:
            dynasm ctx.a:
              arch x64
              jle fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch x64
              jg fwd(takenLbl)
        of ioGtI:
          if branchTrue:
            dynasm ctx.a:
              arch x64
              jg fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch x64
              jle fwd(takenLbl)
        else:
          if branchTrue:
            dynasm ctx.a:
              arch x64
              jge fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch x64
              jl fwd(takenLbl)
      elif defined(arm64):
        case fusedOp
        of ioEqI:
          if branchTrue:
            dynasm ctx.a:
              arch aarch64
              b.eq fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch aarch64
              b.ne fwd(takenLbl)
        of ioNeI:
          if branchTrue:
            dynasm ctx.a:
              arch aarch64
              b.ne fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch aarch64
              b.eq fwd(takenLbl)
        of ioLtI:
          if branchTrue:
            dynasm ctx.a:
              arch aarch64
              b.lt fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch aarch64
              b.ge fwd(takenLbl)
        of ioLeI:
          if branchTrue:
            dynasm ctx.a:
              arch aarch64
              b.le fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch aarch64
              b.gt fwd(takenLbl)
        of ioGtI:
          if branchTrue:
            dynasm ctx.a:
              arch aarch64
              b.gt fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch aarch64
              b.le fwd(takenLbl)
        else:
          if branchTrue:
            dynasm ctx.a:
              arch aarch64
              b.ge fwd(takenLbl)
          else:
            dynasm ctx.a:
              arch aarch64
              b.lt fwd(takenLbl)
    else:
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          mov rax, [rbp + condOff]
          test rax, rax
        if inst.op == ioBranchFalse:
          dynasm ctx.a:
            arch x64
            jz fwd(takenLbl)
        else:
          dynasm ctx.a:
            arch x64
            jnz fwd(takenLbl)
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          ldr x9, [x24, condOff]
        if inst.op == ioBranchFalse:
          dynasm ctx.a:
            arch aarch64
            cbz x9, fwd(takenLbl)
        else:
          dynasm ctx.a:
            arch aarch64
            cbnz x9, fwd(takenLbl)
    emitPhiEdgeCopies(ctx, blkId, fallBlk)
    let fallLbl = blockLabel(fallBlk)
    when defined(amd64):
      if fallBlk > blkId:
        dynasm ctx.a:
          arch x64
          jmp fwd(fallLbl)
      else:
        dynasm ctx.a:
          arch x64
          jmp bwd(fallLbl)
    elif defined(arm64):
      if fallBlk > blkId:
        dynasm ctx.a:
          arch aarch64
          b fwd(fallLbl)
      else:
        dynasm ctx.a:
          arch aarch64
          b bwd(fallLbl)
    ctx.a.localLabel(takenLbl)
    emitPhiEdgeCopies(ctx, blkId, target)
    let targetLbl = blockLabel(target)
    when defined(amd64):
      if target > blkId:
        dynasm ctx.a:
          arch x64
          jmp fwd(targetLbl)
      else:
        dynasm ctx.a:
          arch x64
          jmp bwd(targetLbl)
    elif defined(arm64):
      if target > blkId:
        dynasm ctx.a:
          arch aarch64
          b fwd(targetLbl)
      else:
        dynasm ctx.a:
          arch aarch64
          b bwd(targetLbl)
  else:
    ctx.failed = true

proc emitInstWithConvs(ctx: var EmitCtx, blkId: int32, idx: int32) =
  let inst = ctx.fn.insts.data[int(idx)]
  emitSingleInst(ctx, blkId, idx)
  if ctx.failed:
    return
  if inst.result >= 0:
    emitConversionChain(ctx, inst.result, false, default(LabelName))

# --------------------------------------------------------------------------
# OSR entry stubs
# --------------------------------------------------------------------------

proc findConvBase(fn: ptr IrFunction, convValue: int32,
    ownerBlock: var int32): int32 =
  ## Map a conversion result value to the value whose conversion chain
  ## owns it, and to the block where that chain is emitted.
  result = optNoValue
  ownerBlock = -1
  let nv = int(fn.numValues)
  for v in 0 ..< nv:
    var c = fn.valConvHead.data[v]
    while c != optNoValue:
      if fn.insts.data[int(c)].result == convValue:
        result = int32(v)
        var cur = int32(v)
        var ob = fn.valDefBlock.data[int(cur)]
        var steps = 0
        while ob < 0 and steps < 16:
          var parent: int32 = optNoValue
          for pv in 0 ..< nv:
            var pc = fn.valConvHead.data[pv]
            while pc != optNoValue:
              if fn.insts.data[int(pc)].result == cur:
                parent = int32(pv)
                break
              pc = fn.insts.data[int(pc)].nextConv
            if parent >= 0:
              break
          if parent < 0:
            break
          cur = parent
          ob = fn.valDefBlock.data[int(cur)]
          inc steps
        ownerBlock = ob
        return
      c = fn.insts.data[int(c)].nextConv
  return optNoValue

proc computeLoopBlocks(fn: ptr IrFunction, header: int32,
    inLoop: ptr UncheckedArray[bool]) =
  let n = fn.blocks.len
  for i in 0 ..< n:
    inLoop[i] = false
  inLoop[int(header)] = true
  var work = initRawVec[int32]()
  for pi in 0 ..< fn.blocks.data[int(header)].preds.len:
    let p = fn.blocks.data[int(header)].preds.data[pi]
    if fn.blocks.data[int(p)].startPc > fn.blocks.data[int(header)].startPc:
      if not inLoop[int(p)]:
        inLoop[int(p)] = true
        work.add(p)
  while work.len > 0:
    let b = work.data[work.len - 1]
    work.len -= 1
    for pi in 0 ..< fn.blocks.data[int(b)].preds.len:
      let p = fn.blocks.data[int(b)].preds.data[pi]
      if not inLoop[int(p)]:
        inLoop[int(p)] = true
        work.add(p)
  freeRawVec(work)

proc computeOsrLiveIn(fn: ptr IrFunction, header: int32,
    liveInOut: ptr UncheckedArray[bool]) =
  let n = fn.blocks.len
  let nv = int(fn.numValues)
  let words = max((nv + 63) div 64, 1)
  let useSet = cast[ptr UncheckedArray[uint64]](
    alloc0(max(n * words, 1) * sizeof(uint64)))
  let defSet = cast[ptr UncheckedArray[uint64]](
    alloc0(max(n * words, 1) * sizeof(uint64)))
  let live = cast[ptr UncheckedArray[uint64]](
    alloc0(max(n * words, 1) * sizeof(uint64)))
  for v in 0 ..< nv:
    liveInOut[v] = false
  if useSet == nil or defSet == nil or live == nil:
    if useSet != nil: dealloc(cast[pointer](useSet))
    if defSet != nil: dealloc(cast[pointer](defSet))
    if live != nil: dealloc(cast[pointer](live))
    return

  template setBit(bs: ptr UncheckedArray[uint64], b, v: int) =
    let wi = b * words + (v shr 6)
    bs[wi] = bs[wi] or (1'u64 shl (v and 63))
  template hasBit(bs: ptr UncheckedArray[uint64], b, v: int): bool =
    (bs[b * words + (v shr 6)] and (1'u64 shl (v and 63))) != 0

  var convStack = initRawVec[int32]()
  template processConvs(b: int, root: int32) =
    if root >= 0 and int(root) < nv:
      convStack.len = 0
      let head = fn.valConvHead.data[int(root)]
      if head != optNoValue:
        convStack.add(head)
      while convStack.len > 0:
        let c = convStack.data[convStack.len - 1]
        convStack.len -= 1
        let conv = fn.insts.data[int(c)]
        if conv.a >= 0 and int(conv.a) < nv:
          setBit(useSet, b, int(conv.a))
        if conv.result >= 0 and int(conv.result) < nv:
          setBit(defSet, b, int(conv.result))
          let sub = fn.valConvHead.data[int(conv.result)]
          if sub != optNoValue:
            convStack.add(sub)
        let nxt = conv.nextConv
        if nxt != optNoValue:
          convStack.add(nxt)

  for bi in 0 ..< n:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[ii])]
      if inst.op == ioPhi:
        if inst.result >= 0 and int(inst.result) < nv:
          setBit(defSet, bi, int(inst.result))
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let pred = int(fn.phiIns.data[off + k].pred)
          let val = fn.phiIns.data[off + k].value
          if pred >= 0 and pred < n and val >= 0 and int(val) < nv:
            setBit(useSet, pred, int(val))
        processConvs(bi, inst.result)
        continue
      if inst.op == ioHostCall or inst.op == ioCall or
          inst.op == ioInlineGuard or inst.op == ioNewArray or
          inst.op == ioBarrierDeopt or inst.op == ioExtensionCall:
        if inst.op in {ioCall, ioInlineGuard, ioBarrierDeopt, ioHostCall} and
            inst.a >= 0 and int(inst.a) < nv:
          setBit(useSet, bi, int(inst.a))
        if inst.op in {ioCall, ioBarrierDeopt} and
            inst.b >= 0 and int(inst.b) < nv:
          setBit(useSet, bi, int(inst.b))
        if inst.op == ioInlineGuard and inst.thisVal > 0 and
            int(inst.thisVal - 1) < nv:
          setBit(useSet, bi, int(inst.thisVal - 1))
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let v = fn.callArgs.data[off + k]
          if v >= 0 and int(v) < nv:
            setBit(useSet, bi, int(v))
      else:
        if inst.a >= 0 and int(inst.a) < nv:
          setBit(useSet, bi, int(inst.a))
        if inst.b >= 0 and int(inst.b) < nv:
          setBit(useSet, bi, int(inst.b))
        # ioArraySet carries its value operand in `aux`.
        if inst.op == ioArraySet and inst.aux >= 0 and int(inst.aux) < nv:
          setBit(useSet, bi, int(inst.aux))
        if inst.op == ioDefineAccessor:
          if inst.aux >= 0 and int(inst.aux) < nv:
            setBit(useSet, bi, int(inst.aux))
          if inst.aux2 >= 0 and int(inst.aux2) < nv:
            setBit(useSet, bi, int(inst.aux2))
      if inst.result >= 0 and int(inst.result) < nv:
        setBit(defSet, bi, int(inst.result))
        processConvs(bi, inst.result)
  freeRawVec(convStack)
  # Constant and entry-slot snapshot values must be materialized at OSR
  # entry when a deopt snapshot inside the loop references them.
  if fn.slotMap != nil and fn.frameSize > 0 and fn.liveVal.len > 0:
    let snapKeep = cast[ptr UncheckedArray[bool]](
      alloc0(max(nv, 1) * sizeof(bool)))
    if snapKeep != nil:
      for bi in 0 ..< n:
        let b = fn.blocks.data[bi]
        for ii in 0 ..< b.insts.len:
          let inst = fn.insts.data[int(b.insts.data[ii])]
          if inst.result >= 0 and int(inst.result) < nv and
              inst.op in {ioConst, ioEntrySlot, ioEntryValue}:
            snapKeep[int(inst.result)] = true
      let npc = int(fn.instrCount) + 1
      let blockOfPc = cast[ptr UncheckedArray[int32]](
        alloc0(max(npc, 1) * sizeof(int32)))
      if blockOfPc != nil:
        for i in 0 ..< npc:
          blockOfPc[i] = -1
        for bi in 0 ..< n:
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
            let v = fn.slotMap[pc * fs + slot]
            if v >= 0 and int(v) < nv and int(v) < fn.liveVal.len and
                fn.liveVal.data[int(v)] != 0'u8 and snapKeep[int(v)]:
              setBit(useSet, blk, int(v))
        dealloc(cast[pointer](blockOfPc))
      dealloc(cast[pointer](snapKeep))
  var changed = true
  while changed:
    changed = false
    for bi in 0 ..< n:
      let b = fn.blocks.data[bi]
      for w in 0 ..< words:
        var outv = 0'u64
        for si in 0 ..< int(b.succCount):
          let sb = int(b.succ[si])
          if sb >= 0 and sb < n:
            outv = outv or live[sb * words + w]
        let newv = (useSet[bi * words + w] or outv) and
          not defSet[bi * words + w]
        if live[bi * words + w] != newv:
          live[bi * words + w] = newv
          changed = true
  for v in 0 ..< nv:
    liveInOut[v] = hasBit(live, int(header), v)
  dealloc(cast[pointer](useSet))
  dealloc(cast[pointer](defSet))
  dealloc(cast[pointer](live))

proc findSlotForValue(fn: ptr IrFunction, headerPc: int32, v: int32): int =
  if fn.slotMap == nil:
    return -1
  let fs = int(fn.frameSize)
  let row = int(headerPc) * fs
  for s in 0 ..< fs:
    if fn.slotMap[row + s] == v:
      return s
  -1

proc emitOsrFrameToValue(ctx: var EmitCtx, slot: int, valueId: int32,
    typ: uint8, failLbl: LabelName) =
  let slotOff = slot * 8
  let outOff = spillOff(valueId)
  if typ == uint8(otTagged):
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbx + slotOff]
        mov [rbp + outOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x19, slotOff]
        str x9, [x24, outOff]
  else:
    let tmpOff = ctx.hostOutBase
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbx + slotOff]
        mov [rbp + tmpOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x19, slotOff]
        str x9, [x24, tmpOff]
    let scratchId = int32(tmpOff div 8)
    if typ == uint8(otDouble):
      var gi = IrInst(op: ioGuardNumber, result: valueId, a: scratchId,
        pc: 0, resumePc: 0)
      emitGuardNumber(ctx, gi, true, failLbl)
    elif typ == uint8(otInt32):
      var gi = IrInst(op: ioGuardInt32, result: valueId, a: scratchId,
        pc: 0, resumePc: 0)
      emitGuardInt32(ctx, gi, true, failLbl)
    else:
      var gi = IrInst(op: ioGuardBool, result: valueId, a: scratchId,
        pc: 0, resumePc: 0)
      emitGuardBool(ctx, gi, true, failLbl)

proc osrMaterializable(fn: ptr IrFunction, v: int32,
    inLoop: ptr UncheckedArray[bool], headerPc: int32,
    isPhi: ptr UncheckedArray[bool]): bool =
  if v < 0:
    return true
  if isPhi[int(v)]:
    return true
  let db = fn.valDefBlock.data[int(v)]
  if db >= 0:
    if inLoop[int(db)]:
      return true
    let b = fn.blocks.data[int(db)]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      if fn.insts.data[int(idx)].result == v:
        let op = fn.insts.data[int(idx)].op
        if op == ioConst or op == ioEntrySlot or op == ioEntryValue:
          return true
        break
    return findSlotForValue(fn, headerPc, v) >= 0
  var owner: int32 = -1
  let base = findConvBase(fn, v, owner)
  if base < 0:
    return false
  if owner >= 0 and inLoop[int(owner)]:
    return true
  osrMaterializable(fn, base, inLoop, headerPc, isPhi)

proc emitOsrMaterialize(ctx: var EmitCtx, fn: ptr IrFunction, v: int32,
    inLoop, materialized, isPhi: ptr UncheckedArray[bool],
    headerPc: int32, failLbl: LabelName): bool =
  if v < 0:
    return true
  if isPhi[int(v)]:
    if materialized[int(v)]:
      return true
    # On-demand phi materialization. The stub's phi loop only covers
    # phis in the OSR live-in set, but a conversion result can be
    # live-in while its base phi is not (liveness tracks the conv
    # result as defined in the phi's block). Conversion-base
    # recursion reaches the phi here; materialize it from its slot
    # instead of assuming it was already done.
    var phiFound = false
    for i in 0 ..< fn.insts.len:
      let cand = fn.insts.data[i]
      if cand.op == ioPhi and cand.result == v:
        emitOsrFrameToValue(ctx, int(cand.imm), v,
          fn.valType.data[int(v)], failLbl)
        phiFound = true
        break
    if not phiFound:
      return false
    materialized[int(v)] = true
    return true
  if materialized[int(v)]:
    return true
  let db0 = fn.valDefBlock.data[int(v)]
  if db0 >= 0 and inLoop[int(db0)]:
    return true
  materialized[int(v)] = true
  let db = fn.valDefBlock.data[int(v)]
  if db >= 0:
    let b = fn.blocks.data[int(db)]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      if fn.insts.data[int(idx)].result != v:
        continue
      let inst = fn.insts.data[int(idx)]
      if inst.op == ioConst:
        let bits = cast[int64](inst.imm)
        let outOff = spillOff(v)
        when defined(amd64):
          dynasm ctx.a:
            arch x64
            movabs rax, bits
            mov [rbp + outOff], rax
        elif defined(arm64):
          armLoadImm64X9(ctx.a, inst.imm)
          dynasm ctx.a:
            arch aarch64
            str x9, [x24, outOff]
        return true
      elif inst.op == ioEntrySlot:
        emitOsrFrameToValue(ctx, int(inst.imm), v, uint8(otTagged), failLbl)
        return true
      elif inst.op == ioEntryValue:
        # Receiver from the entry-args block pinned in r15 / x23
        # (OSR stubs are entered from Baseline code, which keeps
        # that register intact for the whole activation).
        let outOff = spillOff(v)
        when defined(amd64):
          dynasm ctx.a:
            arch x64
            mov rax, [r15 + offEntryThis]
            mov [rbp + outOff], rax
        elif defined(arm64):
          dynasm ctx.a:
            arch aarch64
            ldr x9, [x23, offEntryThis]
            str x9, [x24, outOff]
        return true
      else:
        let slot = findSlotForValue(fn, headerPc, v)
        if slot < 0:
          return false
        emitOsrFrameToValue(ctx, slot, v, fn.valType.data[int(v)], failLbl)
        return true
    return false
  # Conversion value: materialize base first, then run the conversion.
  var owner: int32 = -1
  let base = findConvBase(fn, v, owner)
  if base < 0:
    return false
  if not emitOsrMaterialize(ctx, fn, base, inLoop, materialized, isPhi,
      headerPc, failLbl):
    return false
  var convIdx: int32 = optNoValue
  var c = fn.valConvHead.data[int(base)]
  while c != optNoValue:
    if fn.insts.data[int(c)].result == v:
      convIdx = c
      break
    c = fn.insts.data[int(c)].nextConv
  if convIdx == optNoValue:
    return false
  emitConversion(ctx, convIdx, true, failLbl)
  true

proc emitOsrStub(ctx: var EmitCtx, header: int32, offsets: ptr UncheckedArray[int32]) =
  let fn = ctx.fn
  let hb = fn.blocks.data[int(header)]
  let headerPc = hb.startPc
  let failLbl = ctx.newLabel("osrF")
  var inLoop = cast[ptr UncheckedArray[bool]](
    alloc0(fn.blocks.len * sizeof(bool)))
  computeLoopBlocks(fn, header, inLoop)
  let materialized = cast[ptr UncheckedArray[bool]](
    alloc0(fn.numValues * sizeof(bool)))
  let liveIn = cast[ptr UncheckedArray[bool]](
    alloc0(fn.numValues * sizeof(bool)))
  let isPhi = cast[ptr UncheckedArray[bool]](
    alloc0(fn.numValues * sizeof(bool)))
  var unsupported = false

  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for j in 0 ..< int(b.phiCount):
      let phi = fn.insts.data[int(b.insts.data[j])]
      if phi.result >= 0:
        isPhi[int(phi.result)] = true
  computeOsrLiveIn(fn, header, liveIn)
  when defined(features.vancode.jitLog):
    # Slice-1 validation: the general block liveness (which also
    # counts snapshot slotMap uses) must be a superset of the
    # OSR-specific live-in set at every loop header.
    if fn.liveWords > 0:
      var osrOnly = 0
      var genOnly = 0
      for v in 0 ..< fn.numValues:
        let gen = liveInHas(fn[], header, int32(v))
        if liveIn[v] and not gen:
          inc osrOnly
        elif gen and not liveIn[v]:
          inc genOnly
      if osrOnly > 0 or genOnly > 0:
        stderr.writeLine("opt liveness header=" & $header &
          " osrOnly=" & $osrOnly & " generalOnly=" & $genOnly)

  for v in 0 ..< fn.numValues:
    if liveIn[v] and not isPhi[v] and
        not osrMaterializable(fn, int32(v), inLoop, headerPc, isPhi):
      when defined(features.vancode.jitLog):
        stderr.writeLine("osr unsupported block=" & $header & " v=" & $v &
          " defBlock=" & $fn.valDefBlock.data[v] & " isPhi=" &
          $isPhi[v])
      unsupported = true
      break
  if unsupported:
    dealloc(cast[pointer](inLoop))
    dealloc(cast[pointer](materialized))
    dealloc(cast[pointer](liveIn))
    dealloc(cast[pointer](isPhi))
    return

  when defined(features.vancode.jitLog):
    stderr.writeLine("osr stub emit block=" & $header & " pc=" & $headerPc &
      " phis=" & $hb.phiCount)
  offsets[int(headerPc)] = int32(ctx.a.offset())
  # Initialize header phis and any live-in phi values (outer loop state)
  # from their canonical frame slots.
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for j in 0 ..< int(b.phiCount):
      let phi = fn.insts.data[int(b.insts.data[j])]
      if phi.result < 0:
        continue
      if bi != int(header) and not liveIn[int(phi.result)]:
        continue
      let slot = int(phi.imm)
      let typ = fn.valType.data[int(phi.result)]
      emitOsrFrameToValue(ctx, slot, phi.result, typ, failLbl)
      materialized[int(phi.result)] = true

  # Emit live-in materialization.
  for v in 0 ..< fn.numValues:
    if liveIn[v] and not materialized[v] and
        not emitOsrMaterialize(ctx, fn, int32(v), inLoop, materialized,
          isPhi, headerPc, failLbl):
      ctx.failed = true
      break
  if not ctx.failed and ctx.phiReg != nil:
    # Pinned phi registers are not initialized by spill
    # materialization; reload materialized pinned phis.
    for v in 0 ..< fn.numValues:
      let preg = int(ctx.phiReg[int(v)])
      if preg >= 0 and materialized[int(v)]:
        let off = spillOff(int32(v))
        when defined(amd64):
          x64LoadSpillXmm(ctx.a, preg, off)
        elif defined(arm64):
          dynasm ctx.a:
            arch aarch64
            ldr x9, [x24, off]
          armFmovDFromX(ctx.a, preg, 9)
  if not ctx.failed:
    let lbl = blockLabel(header)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        jmp bwd(lbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        b bwd(lbl)
  ctx.a.localLabel(failLbl)
  emitOsrFail(ctx.a, failLbl)
  dealloc(cast[pointer](inLoop))
  dealloc(cast[pointer](materialized))
  dealloc(cast[pointer](liveIn))
  dealloc(cast[pointer](isPhi))

# --------------------------------------------------------------------------
# Function emission
# --------------------------------------------------------------------------

proc markSnapshotUsedPcs(fn: ptr IrFunction, used: ptr UncheckedArray[bool],
    value: int32) =
  if value < 0:
    return
  var c = fn.valConvHead.data[int(value)]
  while c != optNoValue:
    let conv = fn.insts.data[int(c)]
    if (conv.op == ioGuardNumber or conv.op == ioGuardBool or
        conv.op == ioGuardInt32 or conv.op == ioGuardInt32D) and
        conv.resumePc >= 0 and conv.resumePc <= int32(fn.instrCount):
      used[int(conv.resumePc)] = true
    if conv.result >= 0:
      markSnapshotUsedPcs(fn, used, conv.result)
    c = conv.nextConv

proc markConvDefs(fn: ptr IrFunction, bi: int32,
    emitBlock: ptr UncheckedArray[int32], value: int32) =
  if value < 0:
    return
  var c = fn.valConvHead.data[int(value)]
  while c != optNoValue:
    let conv = fn.insts.data[int(c)]
    if conv.result >= 0:
      emitBlock[int(conv.result)] = bi
      markConvDefs(fn, bi, emitBlock, conv.result)
    c = conv.nextConv

proc markConvUses(fn: ptr IrFunction, bi: int32,
    emitBlock: ptr UncheckedArray[int32],
    crossBlock: ptr UncheckedArray[bool], value: int32) =
  if value < 0:
    return
  var c = fn.valConvHead.data[int(value)]
  while c != optNoValue:
    let conv = fn.insts.data[int(c)]
    # Conversion emitters read the source spill directly, so a conv
    # source must never be register-resident (its spill would be
    # stale). Force spill residency for every conv source.
    if conv.a >= 0 and emitBlock[int(conv.a)] >= 0:
      crossBlock[int(conv.a)] = true
    if conv.result >= 0:
      markConvUses(fn, bi, emitBlock, crossBlock, conv.result)
    c = conv.nextConv

proc analyzeRegisterAllocation(fn: ptr IrFunction,
    emitBlock: ptr UncheckedArray[int32],
    crossBlock: ptr UncheckedArray[bool],
    blockAlloc: ptr UncheckedArray[bool]): bool =
  let nv = int(fn.numValues)
  for v in 0 ..< nv:
    emitBlock[v] = -1
    crossBlock[v] = false
  # Per-block allocation gate: blocks containing a safepoint/call op
  # stay spill-only (their helper/host calls may clobber the
  # caller-saved xmm pool); every other block allocates block-local
  # doubles even when the function has calls in other blocks.
  for bi in 0 ..< fn.blocks.len:
    blockAlloc[int(bi)] = true
  # First pass: definition block for every value and phi/edge constraints.
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      let inst = fn.insts.data[int(idx)]
      if isSafepointOp(inst.op) and inst.op != ioInlineGuard:
        blockAlloc[int(bi)] = false
      if inst.result >= 0:
        emitBlock[int(inst.result)] = int32(bi)
        if inst.op == ioPhi:
          crossBlock[int(inst.result)] = true
          let off = int(inst.aux)
          let cnt = int(inst.aux2)
          for k in 0 ..< cnt:
            let v = fn.phiIns.data[off + k].value
            if v >= 0:
              crossBlock[int(v)] = true
        markConvDefs(fn, int32(bi), emitBlock, inst.result)
  # Second pass: mark values used outside their defining block.
  # (Cross-block values stay spill-resident in every block, so a
  # call in another block can never observe a stale spill.)
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      let inst = fn.insts.data[int(idx)]
      if inst.op != ioPhi:
        # Sunk conversions live in block lists (not chains); their
        # emitters read the source spill directly, so force spill
        # residency exactly like markConvUses does for chains.
        if inst.op in {ioBoxDouble, ioBoxBool, ioBoxInt32,
            ioIntToDouble, ioIntToBool, ioToBool} and inst.a >= 0 and
            emitBlock[int(inst.a)] >= 0:
          crossBlock[int(inst.a)] = true
        if inst.a >= 0 and emitBlock[int(inst.a)] >= 0 and
            emitBlock[int(inst.a)] != int32(bi):
          crossBlock[int(inst.a)] = true
        if inst.b >= 0 and emitBlock[int(inst.b)] >= 0 and
            emitBlock[int(inst.b)] != int32(bi):
          crossBlock[int(inst.b)] = true
        if inst.op == ioHostCall or inst.op == ioCall or
            inst.op == ioNewArray or inst.op == ioBarrierDeopt or
            inst.op == ioExtensionCall:
          let off = int(inst.aux)
          let cnt = int(inst.aux2)
          for k in 0 ..< cnt:
            let v = fn.callArgs.data[off + k]
            if v >= 0 and emitBlock[int(v)] >= 0 and
                emitBlock[int(v)] != int32(bi):
              crossBlock[int(v)] = true
      if inst.result >= 0:
        markConvUses(fn, int32(bi), emitBlock, crossBlock, inst.result)
  true

proc markDeferredBoxes(fn: var IrFunction,
    deferBox: ptr UncheckedArray[bool]) =
  ## Mark ioBoxDouble conversions whose result is used solely as a
  ## call argument of an eligible fast-entry self-call or as the return
  ## value. Fast entry and fast return read the unboxed source directly;
  ## the dynamic-call fallback and regular return box the source on
  ## demand, so the eager tagged spill is dead on the hot path.
  let ni = fn.insts.len
  let nv = int(fn.numValues)
  for i in 0 ..< ni:
    deferBox[i] = false
  if nv <= 0 or ni <= 0:
    return
  let normal = cast[ptr UncheckedArray[uint32]](
    alloc0(max(nv, 1) * sizeof(uint32)))
  let allowed = cast[ptr UncheckedArray[bool]](
    alloc0(max(nv, 1) * sizeof(bool)))
  if normal == nil or allowed == nil:
    if normal != nil: dealloc(cast[pointer](normal))
    if allowed != nil: dealloc(cast[pointer](allowed))
    return
  template addNormal(v: int32) =
    if v >= 0 and int(v) < nv:
      inc normal[int(v)]
  template addAllowed(v: int32) =
    if v >= 0 and int(v) < nv:
      allowed[int(v)] = true
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[ii])]
      case inst.op
      of ioPhi:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          addNormal(fn.phiIns.data[off + k].value)
      of ioCall:
        addNormal(inst.a)
        addNormal(inst.b)
        let ti = int(inst.imm)
        let isSelf = ti >= 0 and ti < fn.callTargets.len and
          cast[pointer](fn.callTargets.data[ti].cb) == cast[pointer](fn.cb)
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          let v = fn.callArgs.data[off + k]
          if isSelf: addAllowed(v) else: addNormal(v)
      of ioReturn:
        addAllowed(inst.a)
      of ioHostCall, ioInlineGuard, ioNewArray, ioBarrierDeopt,
          ioExtensionCall:
        addNormal(inst.a)
        addNormal(inst.b)
        if inst.op == ioInlineGuard and inst.thisVal > 0:
          addNormal(inst.thisVal - 1)
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          addNormal(fn.callArgs.data[off + k])
      else:
        addNormal(inst.a)
        addNormal(inst.b)
        if inst.op == ioArraySet:
          addNormal(inst.aux)
        if inst.op == ioDefineAccessor:
          addNormal(inst.aux)
          addNormal(inst.aux2)
  # Unsunk conversion chains are emitted directly from their owner's
  # definition; their operands are uses too.
  for v in 0 ..< nv:
    var c = fn.valConvHead.data[v]
    var steps = 0
    while c != optNoValue and steps < 64:
      inc steps
      let conv = fn.insts.data[int(c)]
      addNormal(conv.a)
      c = conv.nextConv
  for i in 0 ..< ni:
    let inst = fn.insts.data[i]
    if inst.op == ioBoxDouble and inst.result >= 0 and
        int(inst.result) < nv:
      let r = int(inst.result)
      if allowed[r] and normal[r] == 0'u32:
        deferBox[i] = true
  dealloc(cast[pointer](normal))
  dealloc(cast[pointer](allowed))

proc analyzeFastEntry(fn: ptr IrFunction, boxSrc: ptr UncheckedArray[int32],
    tailCall: ptr UncheckedArray[bool]): bool =
  let nv = int(fn.numValues)
  let ni = fn.insts.len
  for i in 0 ..< nv:
    boxSrc[i] = -1
  for i in 0 ..< ni:
    tailCall[i] = false
  for i in 0 ..< ni:
    let inst = fn.insts.data[i]
    if inst.op == ioBoxDouble and inst.result >= 0:
      boxSrc[int(inst.result)] = inst.a
  if fn.cb == nil or fn.cb.unlinked == nil:
    return false
  let paramCount = int(fn.cb.unlinked.paramCount)
  if paramCount <= 0 or paramCount > 4 or paramCount > int(fn.frameSize):
    return false
  var hasSelfCall = false
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      let inst = fn.insts.data[int(idx)]
      case inst.op
      of ioGetLength, ioIsNumber, ioStringConcat, ioStringIndex,
          ioStringCharCodeAt,
          ioArrayGet, ioArraySet, ioPropGet, ioPropSet, ioDefineAccessor,
          ioCompareGen, ioExtensionCall, ioTypeofGen, ioNewArray,
          ioNewObject, ioNewFunction, ioNewEnvScope, ioLoadCapture,
          ioStoreCapture, ioPushHandler, ioPopHandler, ioThrow,
          ioBarrierDeopt, ioBuilderNew, ioBuilderAppend, ioBuilderLength,
          ioBuilderFreeze,
          ioHostCall, ioStoreGlobal, ioReturnEmpty, ioHalt, ioInlineGuard:
        return false
      of ioCall:
        let ti = int(inst.imm)
        if ti < 0 or ti >= fn.callTargets.len:
          return false
        if inst.b >= 0:
          return false
        let target = fn.callTargets.data[ti]
        if cast[pointer](target.cb) != cast[pointer](fn.cb):
          return false
        hasSelfCall = true
        let argc = int(inst.aux2)
        if argc != paramCount:
          return false
        let argOff = int(inst.aux)
        for k in 0 ..< argc:
          let v = fn.callArgs.data[argOff + k]
          if v < 0 or v >= nv:
            return false
          if boxSrc[int(v)] < 0 and fastArgIntSrc(fn, v) < 0:
            return false
      of ioReturn:
        if inst.a < 0 or inst.a >= nv:
          return false
      else:
        discard
  if not hasSelfCall:
    return false
  for slot in 0 ..< paramCount:
    if slot >= fn.entrySlots.len:
      return false
    let ev = fn.entrySlots.data[slot]
    var found = false
    var c = fn.valConvHead.data[int(ev)]
    while c != optNoValue:
      let conv = fn.insts.data[int(c)]
      if conv.op == ioGuardNumber and conv.result >= 0 and
          int(conv.result) < fn.liveVal.len and
          fn.liveVal.data[int(conv.result)] != 0'u8:
        found = true
        break
      c = conv.nextConv
    if not found:
      return false
  # Mark self tail calls: ioCall immediately followed by ioReturn of its result.
  let defInst = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  for i in 0 ..< nv:
    defInst[i] = -1
  for i in 0 ..< ni:
    let r = fn.insts.data[i].result
    if r >= 0 and r < nv:
      defInst[int(r)] = int32(i)
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len - 1:
      let callIdx = b.insts.data[ii]
      let nextIdx = b.insts.data[ii + 1]
      let callInst = fn.insts.data[int(callIdx)]
      let nextInst = fn.insts.data[int(nextIdx)]
      if callInst.op != ioCall:
        continue
      if nextInst.op == ioReturn:
        if nextInst.a < 0 or nextInst.a >= nv:
          continue
        if nextInst.a == callInst.result:
          tailCall[int(callIdx)] = true
          continue
        let dsrc = boxSrc[int(nextInst.a)]
        if dsrc < 0:
          continue
        let di = defInst[int(dsrc)]
        if di >= 0 and fn.insts.data[int(di)].op == ioGuardNumber and
            fn.insts.data[int(di)].a == callInst.result:
          tailCall[int(callIdx)] = true
      elif nextInst.op == ioJump:
        let tb = fn.blocks.data[int(nextInst.aux)]
        if tb.phiCount == 1 and tb.insts.len == 2:
          let phi = fn.insts.data[int(tb.insts.data[0])]
          let ret = fn.insts.data[int(tb.insts.data[1])]
          if ret.op == ioReturn and ret.a == phi.result:
            let off = int(phi.aux)
            let cnt = int(phi.aux2)
            for k in 0 ..< cnt:
              if fn.phiIns.data[off + k].pred == int32(bi) and
                  fn.phiIns.data[off + k].value == callInst.result:
                tailCall[int(callIdx)] = true
                break
  dealloc(cast[pointer](defInst))
  true

proc emitFastEntryConvChain(ctx: var EmitCtx, value: int32, slot: int,
    skipTopGuard: bool) =
  if value < 0:
    return
  var c = ctx.fn.valConvHead.data[int(value)]
  while c != optNoValue:
    let conv = ctx.fn.insts.data[int(c)]
    if skipTopGuard and conv.op == ioGuardNumber:
      let outOff = spillOff(conv.result)
      when defined(amd64):
        encMovqGprXmm(ctx.a, rax, Rx(slot))
        dynasm ctx.a:
          arch x64
          mov [rbp + outOff], rax
      elif defined(arm64):
        armFmovXFromD(ctx.a, 9, slot)
        dynasm ctx.a:
          arch aarch64
          str x9, [x24, outOff]
      if conv.result >= 0:
        emitFastEntryConvChain(ctx, conv.result, slot, false)
    else:
      emitConversion(ctx, c, false, default(LabelName))
      if conv.result >= 0:
        emitFastEntryConvChain(ctx, conv.result, slot, false)
    c = conv.nextConv

## Emit native code for a translated IR function (amd64/arm64; declines elsewhere).
proc emitOptimized*(fn: var IrFunction): EmitResult =
  result.ok = false
  result.buf = ExecutableBuffer(mem: nil, mappedSize: 0, length: 0)
  result.osrOffsets = nil
  result.rootBlock = nil
  result.fastEntryOffset = -1
  result.instrCount = fn.instrCount
  when not defined(amd64) and not defined(arm64):
    return

  var maxPhi = 0
  var maxHostArgc = 0
  var maxCallArgc = 0
  for bi in 0 ..< fn.blocks.len:
    if int(fn.blocks.data[bi].phiCount) > maxPhi:
      maxPhi = int(fn.blocks.data[bi].phiCount)
  for i in 0 ..< fn.insts.len:
    let inst = fn.insts.data[i]
    if (inst.op == ioHostCall or inst.op == ioNewArray) and
        int(inst.aux2) > maxHostArgc:
      maxHostArgc = int(inst.aux2)
    elif inst.op == ioCall and int(inst.aux2) > maxCallArgc:
      maxCallArgc = int(inst.aux2)
  # ioDefineAccessor packs three operands in the host-arg scratch.
  let maxScratchArgc = max(max(maxHostArgc, maxCallArgc), 3)
  let numValues = int(fn.numValues)
  let callInfoSize = (max(sizeof(OptCallInfo), sizeof(JitEntryArgs)) + 7) and not 7
  let hostOutBaseInit = numValues * 8 + maxPhi * 8 + maxScratchArgc * 8
  let callInfoBaseInit = hostOutBaseInit + 8
  let callOutOffInit = callInfoBaseInit + callInfoSize
  var maxCalleeFrame = 0
  for i in 0 ..< fn.insts.len:
    let inst = fn.insts.data[i]
    if inst.op == ioExtensionCall:
      # Scratch frame must hold this function's full frame.
      let bytes = frameObjSize + int(fn.frameSize) * valueSize
      if bytes > maxCalleeFrame:
        maxCalleeFrame = bytes
    if inst.op == ioCall:
      let ti = int(inst.imm)
      if ti >= 0 and ti < fn.callTargets.len:
        let cb = cast[CodeBlock](fn.callTargets.data[ti].cb)
        if cb != nil and cb.unlinked != nil:
          let bytes = frameObjSize + int(cb.unlinked.frameSize) * valueSize
          if bytes > maxCalleeFrame:
            maxCalleeFrame = bytes
  let fastModeOffInit = callOutOffInit + 8
  var calleeFrameBaseInit = fastModeOffInit + 8
  calleeFrameBaseInit = (calleeFrameBaseInit + 15) and not 15
  let calleeFrameBytes = (max(maxCalleeFrame, 16) + 15) and not 15
  var ctx = EmitCtx(
    fn: addr fn,
    spillBytes: numValues * 8,
    phiTempBase: numValues * 8,
    hostArgBase: numValues * 8 + maxPhi * 8,
    hostOutBase: hostOutBaseInit,
    callInfoBase: callInfoBaseInit,
    callOutOff: callOutOffInit,
    calleeFrameBase: calleeFrameBaseInit,
    fastModeOff: fastModeOffInit,
    fastBodyLbl: makeLabelName("fBody", 0),
    fastRestartLbl: makeLabelName("fRest", 0),
    maxPhiCount: maxPhi,
    maxHostArgc: maxScratchArgc,
    rootBase: nil,
    rootOffs: nil,
    labelSeq: 0,
    failed: false)
  let boxSrcArr = cast[ptr UncheckedArray[int32]](
    alloc0(max(numValues, 1) * sizeof(int32)))
  let tailCallArr = cast[ptr UncheckedArray[bool]](
    alloc0(max(fn.insts.len, 1) * sizeof(bool)))
  let deferBoxArr = cast[ptr UncheckedArray[bool]](
    alloc0(max(fn.insts.len, 1) * sizeof(bool)))
  if boxSrcArr == nil or tailCallArr == nil or deferBoxArr == nil:
    if boxSrcArr != nil: dealloc(cast[pointer](boxSrcArr))
    if tailCallArr != nil: dealloc(cast[pointer](tailCallArr))
    if deferBoxArr != nil: dealloc(cast[pointer](deferBoxArr))
    return
  ctx.boxSrc = boxSrcArr
  ctx.tailCall = tailCallArr
  ctx.deferBox = deferBoxArr
  ctx.hasFastEntry = analyzeFastEntry(addr fn, boxSrcArr, tailCallArr)
  if ctx.hasFastEntry:
    markDeferredBoxes(fn, deferBoxArr)
  for i in 0 ..< fn.insts.len:
    let scanOp = fn.insts.data[i].op
    if scanOp == ioPushHandler:
      ctx.hasHandlers = true
    elif scanOp in {ioCall, ioHostCall, ioInlineGuard}:
      ctx.hasCallSites = true
  if ctx.hasHandlers and fn.cb != nil and fn.cb.unlinked != nil:
    # Innermost enclosing handler per bytecode pc (structured
    # push/pop scan), for throw-to-handler exits. Allocation
    # failure declines the whole emission (safe Baseline fallback).
    let ic = int(fn.cb.unlinked.instrCount)
    let pcArr = cast[ptr UncheckedArray[int32]](
      alloc0(max(ic, 1) * sizeof(int32)))
    let slotArr = cast[ptr UncheckedArray[int32]](
      alloc0(max(ic, 1) * sizeof(int32)))
    if pcArr == nil or slotArr == nil:
      if pcArr != nil: dealloc(cast[pointer](pcArr))
      if slotArr != nil: dealloc(cast[pointer](slotArr))
      dealloc(cast[pointer](boxSrcArr))
      dealloc(cast[pointer](tailCallArr))
      dealloc(cast[pointer](deferBoxArr))
      return
    var stackPc = initRawVec[int32]()
    var stackSlot = initRawVec[int32]()
    for pc in 0 ..< ic:
      if stackPc.len > 0:
        pcArr[pc] = stackPc.data[stackPc.len - 1]
        slotArr[pc] = stackSlot.data[stackSlot.len - 1]
      else:
        pcArr[pc] = -1
        slotArr[pc] = -1
      case fn.cb.unlinked.instrs[pc].op
      of opPushHandler:
        stackPc.add(fn.cb.unlinked.instrs[pc].imm.int32)
        stackSlot.add(fn.cb.unlinked.instrs[pc].a)
      of opPopHandler:
        if stackPc.len > 0:
          stackPc.len = stackPc.len - 1
          stackSlot.len = stackSlot.len - 1
      else:
        discard
    freeRawVec(stackPc)
    freeRawVec(stackSlot)
    ctx.catchPcAt = pcArr
    ctx.catchSlotAt = slotArr
  if fn.cb != nil:
    ctx.compiledFeedbackVersion = fn.cb.feedbackVersion
  when defined(features.vancode.jitLog):
    stderr.writeLine("opt fastEntry cb=" & $fn.cb.id & " enabled=" &
      $ctx.hasFastEntry)
  ctx.frameSize = int(fn.frameSize)
  let nvAlloc = int(fn.numValues)
  let emitBlockArr = cast[ptr UncheckedArray[int32]](
    alloc0(max(nvAlloc, 1) * sizeof(int32)))
  let crossBlockArr = cast[ptr UncheckedArray[bool]](
    alloc0(max(nvAlloc, 1) * sizeof(bool)))
  let valRegArr = cast[ptr UncheckedArray[int8]](
    alloc0(max(nvAlloc, 1) * sizeof(int8)))
  let defPosArr = cast[ptr UncheckedArray[int32]](
    alloc0(max(nvAlloc, 1) * sizeof(int32)))
  let lastUseArr = cast[ptr UncheckedArray[int32]](
    alloc0(max(nvAlloc, 1) * sizeof(int32)))
  let blockAllocArr = cast[ptr UncheckedArray[bool]](
    alloc0(max(int(fn.blocks.len), 1) * sizeof(bool)))
  let phiRegArr = cast[ptr UncheckedArray[int8]](
    alloc0(max(nvAlloc, 1) * sizeof(int8)))
  if emitBlockArr == nil or crossBlockArr == nil or valRegArr == nil or
      defPosArr == nil or lastUseArr == nil or blockAllocArr == nil or
      phiRegArr == nil:
    if emitBlockArr != nil: dealloc(cast[pointer](emitBlockArr))
    if crossBlockArr != nil: dealloc(cast[pointer](crossBlockArr))
    if valRegArr != nil: dealloc(cast[pointer](valRegArr))
    if defPosArr != nil: dealloc(cast[pointer](defPosArr))
    if lastUseArr != nil: dealloc(cast[pointer](lastUseArr))
    if blockAllocArr != nil: dealloc(cast[pointer](blockAllocArr))
    if phiRegArr != nil: dealloc(cast[pointer](phiRegArr))
    return
  for i in 0 ..< nvAlloc:
    valRegArr[i] = -1'i8
    defPosArr[i] = -1
    lastUseArr[i] = -1
    phiRegArr[i] = -1'i8
  ctx.regFirst = 3
  when defined(amd64):
    when defined(windows):
      ctx.regCount = 3
    else:
      ctx.regCount = 13
  else:
    ctx.regCount = 13
  ctx.valReg = valRegArr
  ctx.emitBlock = emitBlockArr
  ctx.crossBlock = crossBlockArr
  ctx.blockAlloc = blockAllocArr
  ctx.defPos = defPosArr
  ctx.lastUse = lastUseArr
  ctx.phiReg = phiRegArr
  for i in 0 ..< 16:
    ctx.regOwner[i] = optNoValue
  ctx.regAllocOn = analyzeRegisterAllocation(addr fn, emitBlockArr,
    crossBlockArr, blockAllocArr)
  # Pin otDouble loop-header phis to registers for their whole
  # loop (outermost headers first by ascending startPc; pool
  # keeps two registers free for block-local allocation).
  if ctx.regAllocOn and ctx.regCount >= 3:
    let maxPins = ctx.regCount - 2
    let nBlocks = int(fn.blocks.len)
    var headers = initRawVec[int32]()
    for bi in 0 ..< nBlocks:
      if fn.blocks.data[int(bi)].isLoopHeader:
        headers.add(int32(bi))
    for hi in 1 ..< headers.len:
      var hj = hi
      while hj > 0 and fn.blocks.data[int(headers.data[hj - 1])].startPc >
          fn.blocks.data[int(headers.data[hj])].startPc:
        swap(headers.data[hj - 1], headers.data[hj])
        dec hj
    let inLoopTmp = cast[ptr UncheckedArray[bool]](
      alloc0(max(nBlocks, 1) * sizeof(bool)))
    let pinValsMem = alloc0(max(maxPins, 1) * sizeof(int32))
    let pinRegsMem = alloc0(max(maxPins, 1) * sizeof(int8))
    let pinMaskMem = alloc0(max(maxPins * max(nBlocks, 1) *
      sizeof(bool), 1))
    if inLoopTmp != nil and pinValsMem != nil and pinRegsMem != nil and
        pinMaskMem != nil:
      ctx.pinVals = cast[ptr UncheckedArray[int32]](pinValsMem)
      ctx.pinRegs = cast[ptr UncheckedArray[int8]](pinRegsMem)
      ctx.pinMask = cast[ptr UncheckedArray[bool]](pinMaskMem)
      for hi in 0 ..< headers.len:
        if ctx.pinCount >= maxPins:
          break
        let hb = headers.data[int(hi)]
        computeLoopBlocks(addr fn, hb, inLoopTmp)
        # Allocation-off (safepoint) member blocks read spills
        # only; pinned registers reload at allocation-on block
        # entries that follow them (emitPinReloads).
        let hblk = fn.blocks.data[int(hb)]
        for j in 0 ..< int(hblk.phiCount):
          if ctx.pinCount >= maxPins:
            break
          let phi = fn.insts.data[int(hblk.insts.data[j])]
          let v = phi.result
          if v < 0 or fn.valType.data[int(v)] != uint8(otDouble):
            continue
          let preg = int8(ctx.regFirst + ctx.pinCount)
          phiRegArr[int(v)] = preg
          ctx.pinVals[int(ctx.pinCount)] = v
          ctx.pinRegs[int(ctx.pinCount)] = preg
          for bi2 in 0 ..< nBlocks:
            ctx.pinMask[int(ctx.pinCount) * nBlocks + int(bi2)] =
              inLoopTmp[int(bi2)]
          inc ctx.pinCount
    else:
      if pinValsMem != nil: dealloc(pinValsMem)
      if pinRegsMem != nil: dealloc(pinRegsMem)
      if pinMaskMem != nil: dealloc(pinMaskMem)
    if inLoopTmp != nil:
      dealloc(cast[pointer](inLoopTmp))
    freeRawVec(headers)
  when defined(features.vancode.jitLog):
    var allocBlocks = 0
    for bi in 0 ..< fn.blocks.len:
      if blockAllocArr[int(bi)]:
        inc allocBlocks
    stderr.writeLine("opt regalloc cb=" & $fn.cb.id & " blocks=" &
      $allocBlocks & "/" & $fn.blocks.len)
  var rootBase: pointer = nil
  var rootOffs: ptr UncheckedArray[int32] = nil
  buildSafepointRoots(addr fn, rootOffs, rootBase)
  ctx.rootBase = rootBase
  ctx.rootOffs = rootOffs
  # Build compact deopt snapshots (one descriptor per bytecode pc).
  let instrCountI = int(fn.instrCount)
  let stride = sizeof(SnapshotHeader) + int(fn.frameSize) *
    sizeof(SnapshotEntry)
  let snapMem = alloc0(max((instrCountI + 1) * stride, 1))
  if snapMem == nil:
    return
  zeroMem(snapMem, max((instrCountI + 1) * stride, 1))
  let used = cast[ptr UncheckedArray[bool]](
    alloc0(max(instrCountI + 1, 1) * sizeof(bool)))
  let valIsEntry = cast[ptr UncheckedArray[bool]](
    alloc0(max(int(fn.numValues), 1) * sizeof(bool)))
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    if ctx.hasCallSites and bi != 0 and b.isLoopHeader and
        b.startPc >= 0 and int(b.startPc) <= instrCountI:
      # Loop-header version checks deopt with the post-phi snapshot
      # at the block start pc; build it even if no guard marks it.
      used[int(b.startPc)] = true
    for ii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[ii])]
      if inst.op == ioEntrySlot and inst.result >= 0:
        valIsEntry[int(inst.result)] = true
      if inst.op == ioGuardValue and inst.resumePc >= 0 and
          inst.resumePc <= instrCountI:
        used[int(inst.resumePc)] = true
      if inst.op == ioHostCall and inst.pc >= 0 and inst.pc <= instrCountI:
        used[int(inst.pc)] = true
      if inst.op in {ioCall, ioInlineGuard} and inst.pc >= 0 and
          inst.pc <= instrCountI:
        used[int(inst.pc)] = true
      if inst.op in {ioGetLength, ioStringConcat, ioStringIndex,
          ioStringCharCodeAt, ioArrayGet, ioArraySet, ioPropGet, ioPropSet,
          ioDefineAccessor, ioExtensionCall,
          ioNewArray, ioNewObject, ioNewFunction, ioNewEnvScope,
          ioLoadCapture, ioStoreCapture, ioThrow, ioBarrierDeopt,
          ioBuilderNew, ioBuilderAppend,
          ioBuilderFreeze} and inst.pc >= 0 and inst.pc <= instrCountI:
        used[int(inst.pc)] = true
      if inst.op in {ioBitAnd, ioBitOr, ioBitXor, ioShl, ioShr, ioUShr,
          ioBitNot, ioAddI, ioSubI, ioMulI, ioDivI, ioModI, ioBitAndI,
          ioBitOrI, ioBitXorI, ioShlI, ioShrI, ioBitNotI,
          ioCompareGen} and
          inst.pc >= 0 and inst.pc <= instrCountI:
        used[int(inst.pc)] = true
      if inst.result >= 0:
        markSnapshotUsedPcs(addr fn, used, inst.result)
  for pc in 0 ..< min(instrCountI + 1, int(fn.instrCount)):
    if not used[pc]:
      continue
    let hdrPtr = cast[ptr SnapshotHeader](
      cast[pointer](cast[int](snapMem) + pc * stride))
    hdrPtr.resumePc = int32(pc)
    hdrPtr.slotCount = int32(fn.frameSize)
    let entries = cast[ptr UncheckedArray[SnapshotEntry]](
      cast[pointer](cast[int](snapMem) + pc * stride +
        sizeof(SnapshotHeader)))
    for slot in 0 ..< int(fn.frameSize):
      var e = SnapshotEntry(slot: int32(slot), value: -1, kind: 4'u8)
      let v = fn.slotMap[pc * int(fn.frameSize) + slot]
      if v >= 0 and v < int(fn.numValues):
        if int(v) < fn.liveVal.len and fn.liveVal.data[int(v)] != 0'u8:
          e.value = v
          let t = fn.valType.data[int(v)]
          if t == uint8(otDouble):
            e.kind = 2'u8
          elif t == uint8(otBool):
            e.kind = 3'u8
          elif t == uint8(otBuilder):
            e.kind = 5'u8
          elif t == uint8(otInt32):
            e.kind = 6'u8
          else:
            e.kind = 1'u8
      entries[slot] = e
  dealloc(cast[pointer](used))
  dealloc(cast[pointer](valIsEntry))
  ctx.snapBase = snapMem
  ctx.snapStride = stride

  let scratchBytes = (maxPhi + maxScratchArgc + 1) * 8 + callInfoSize + 16 +
    (calleeFrameBaseInit - fastModeOffInit - 8) + calleeFrameBytes
  let baseBytes = ctx.spillBytes + scratchBytes
  var shadow = 0
  when defined(amd64):
    when defined(windows):
      shadow = 32
  var totalBytes = shadow + baseBytes
  when defined(amd64):
    let rem = totalBytes mod 16
    let want = 8
    if rem != want:
      totalBytes += (want - rem + 16) mod 16
  else:
    let rem = totalBytes mod 16
    if rem != 0:
      totalBytes += 16 - rem

  ctx.a = initAssembler(
    when defined(amd64): akX64 else: akAarch64)
  let entryLbl = blockLabel(0)

  # Prologue.
  let fmOff = ctx.fastModeOff
  when defined(amd64):
    when defined(windows):
      dynasm ctx.a:
        arch x64
        push rbp
        mov rbp, rsp
        push rbx
        push r12
        push r13
        push r14
        push r15
        sub rsp, totalBytes
        lea rbp, [rsp + 32]
        mov r15, rcx
    else:
      dynasm ctx.a:
        arch x64
        push rbp
        mov rbp, rsp
        push rbx
        push r12
        push r13
        push r14
        push r15
        sub rsp, totalBytes
        mov rbp, rsp
        mov r15, rdi
    dynasm ctx.a:
      arch x64
      mov r13, [r15 + offEntryExec]
      mov r12, [r15 + offEntryCb]
      mov r14, [r15 + offEntryFrame]
      mov rbx, [r14 + offFrameSlots]
      mov qword [rbp + fmOff], 0
      mov eax, [r15 + offEntryPc]
      test eax, eax
      jz fwd(entryLbl)
      mov rcx, [r12 + offCodeOptCode]
      mov rcx, [rcx + offJitCodePcTable]
      mov rax, [rcx + rax*8]
      jmp rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      stp x29, x30, [sp, -80], pre
      mov x29, sp
      stp x19, x20, [sp, 16]
      stp x21, x22, [sp, 32]
      stp x23, x24, [sp, 48]
      sub sp, sp, totalBytes
      mov x24, sp
      mov x23, x0
      ldr x21, [x23, offEntryExec]
      ldr x20, [x23, offEntryCb]
      ldr x22, [x23, offEntryFrame]
      ldr x19, [x22, offFrameSlots]
      mov x9, 0
      str x9, [x24, fmOff]
      ldr w9, [x23, offEntryPc]
      cbz w9, fwd(entryLbl)
      ldr x10, [x20, offCodeOptCode]
      ldr x10, [x10, offJitCodePcTable]
      ldr x10, [x10, x9, lsl, 3]
      br x10

  # Blocks.
  var fastBodyEmitted = false
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    let blkId = int32(bi)
    prepareBlockRegs(ctx, blkId)
    ctx.a.localLabel(blockLabel(blkId))
    emitPinReloads(ctx, blkId)
    for j in 0 ..< int(b.phiCount):
      let phi = fn.insts.data[int(b.insts.data[j])]
      emitConversionChain(ctx, phi.result, false, default(LabelName))
      if ctx.failed:
        break
    if ctx.failed:
      break
    if ctx.hasCallSites and blkId != 0 and b.isLoopHeader:
      # Entry (block 0) needs no check: jitEnterHook already retired
      # stale code via activeOptimizingCode, and pc-0 loop headers
      # have no post-phi snapshot (their slotMap row is entry state).
      emitVersionCheck(ctx, b.startPc)
      if ctx.failed:
        break
    var pendingEntryChains = initRawVec[int32]()
    for ii in int(b.phiCount) ..< b.insts.len:
      let curInst = fn.insts.data[int(b.insts.data[ii])]
      if curInst.op == ioEntrySlot and curInst.result >= 0:
        # Entry-slot conversion chains are deferred until every
        # entry load in this block has executed: all entry slots
        # share snapshot pc 0, so a guard failing on an earlier
        # entry value would otherwise deopt with later entry
        # spills still unwritten (stale stack words materialized
        # into frame slots).
        emitSingleInst(ctx, blkId, b.insts.data[ii])
        if ctx.failed:
          break
        pendingEntryChains.add(curInst.result)
        continue
      if pendingEntryChains.len > 0:
        for pend in 0 ..< pendingEntryChains.len:
          emitConversionChain(ctx, pendingEntryChains.data[pend], false,
            default(LabelName))
          if ctx.failed:
            break
        pendingEntryChains.len = 0
        if ctx.failed:
          break
      if blkId == 0 and ctx.hasFastEntry and not fastBodyEmitted:
        ctx.a.localLabel(ctx.fastBodyLbl)
        fastBodyEmitted = true
      emitInstWithConvs(ctx, blkId, b.insts.data[ii])
      if ctx.failed:
        break
      while ctx.inlineDepth > 0 and
          ii + 1 == int(ctx.inlineStack[ctx.inlineDepth - 1].endPos):
        let top = ctx.inlineStack[ctx.inlineDepth - 1]
        dec ctx.inlineDepth
        when defined(amd64):
          dynasm ctx.a:
            arch x64
            jmp fwd(top.doneLbl)
        elif defined(arm64):
          dynasm ctx.a:
            arch aarch64
            b fwd(top.doneLbl)
        ctx.a.localLabel(top.dynLbl)
        let guard = fn.insts.data[int(top.guardIdx)]
        var fake = guard
        fake.result = guard.b
        let convLbl = ctx.newLabel("iCnv")
        # The dynamic helper and the callee it invokes clobber
        # caller-saved xmm registers, including block-local
        # allocated doubles live across the call. Spill them before
        # the call and reload the pre-guard values after it (values
        # defined by the conversion chain below keep their fresh
        # register writes and are not reloaded from spill).
        for v in 0 ..< int(fn.numValues):
          let vr = valRegOf(ctx, int32(v))
          if vr >= 0 and fn.valType.data[v] == uint8(otDouble):
            let off = spillOff(int32(v))
            when defined(amd64):
              x64StoreSpillXmm(ctx.a, vr, off)
            elif defined(arm64):
              armFmovXFromD(ctx.a, 9, vr)
              dynasm ctx.a:
                arch aarch64
                str x9, [x24, off]
        emitDynamicCall(ctx, fake, convLbl, top.guardIdx)
        ctx.a.localLabel(convLbl)
        emitConversionChain(ctx, guard.b, false, default(LabelName))
        for v in 0 ..< int(fn.numValues):
          let vr = valRegOf(ctx, int32(v))
          if vr >= 0 and fn.valType.data[v] == uint8(otDouble):
            let defIdx = defInstOf(addr fn, int32(v))
            if defIdx >= 0 and defIdx < top.guardIdx:
              let off = spillOff(int32(v))
              when defined(amd64):
                x64LoadSpillXmm(ctx.a, vr, off)
              elif defined(arm64):
                dynasm ctx.a:
                  arch aarch64
                  ldr x9, [x24, off]
                armFmovDFromX(ctx.a, vr, 9)
        ctx.a.localLabel(top.doneLbl)
    if pendingEntryChains.len > 0:
      for pend in 0 ..< pendingEntryChains.len:
        emitConversionChain(ctx, pendingEntryChains.data[pend], false,
          default(LabelName))
      pendingEntryChains.len = 0
    freeRawVec(pendingEntryChains)
    if ctx.failed:
      break

  if ctx.hasFastEntry and not fastBodyEmitted:
    ctx.failed = true
  if not ctx.failed:
    # Shared epilogue.
    ctx.a.localLabel("optEpi")
    ctx.epiDefined = true
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rsp, rbp
        add rsp, totalBytes - shadow
        pop r15
        pop r14
        pop r13
        pop r12
        pop rbx
        pop rbp
        ret
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        add sp, sp, totalBytes
        ldp x23, x24, [sp, 48]
        ldp x21, x22, [sp, 32]
        ldp x19, x20, [sp, 16]
        ldp x29, x30, [sp], 80
        ret()

    # Fast self-recursive entry with unboxed double args in xmm0..3/d0..3.
    if ctx.hasFastEntry and not ctx.failed:
      ctx.fastEntryOffset = int32(ctx.a.offset())
      let fmOff = ctx.fastModeOff
      let frameOff = ctx.calleeFrameBase
      let infoBase = ctx.callInfoBase
      let outOff = ctx.callOutOff
      let frameSize = int(fn.frameSize)
      let paramCount = int(fn.cb.unlinked.paramCount)
      let entrySlots = fn.entrySlots
      when defined(amd64):
        when defined(windows):
          dynasm ctx.a:
            arch x64
            push rbp
            mov rbp, rsp
            push rbx
            push r12
            push r13
            push r14
            push r15
            sub rsp, totalBytes
            lea rbp, [rsp + 32]
        else:
          dynasm ctx.a:
            arch x64
            push rbp
            mov rbp, rsp
            push rbx
            push r12
            push r13
            push r14
            push r15
            sub rsp, totalBytes
            mov rbp, rsp
        let fNext = offFrameNext
        let fSlots = offFrameSlots
        let fCount = offFrameCount
        let fObjSize = frameObjSize
        let offExec = offEntryExec
        let offCb = offEntryCb
        let offFrame = offEntryFrame
        let offPc = offEntryPc
        let offCallee = offEntryCallee
        let offThis = offEntryThis
        let offOutPtr = offEntryOut
        let offLinked = offEntryFrameLinked
        dynasm ctx.a:
          arch x64
          lea r14, [rbp + frameOff]
          lea rbx, [r14 + fObjSize]
          mov qword [r14 + fNext], 0
          mov [r14 + fSlots], rbx
          mov rdx, frameSize
          mov [r14 + fCount], rdx
          lea r15, [rbp + infoBase]
          mov [r15 + offExec], r13
          mov [r15 + offCb], r12
          mov [r15 + offFrame], r14
          mov qword [r15 + offPc], 0
          mov qword [r15 + offCallee], 0
          mov qword [r15 + offThis], 0
          lea rax, [rbp + outOff]
          mov [r15 + offOutPtr], rax
          mov qword [r15 + offLinked], 0
          mov qword [rbp + outOff], 0
          mov qword [rbp + fmOff], 1
          jmp fwd(ctx.fastRestartLbl)
      elif defined(arm64):
        let fNext = offFrameNext
        let fSlots = offFrameSlots
        let fCount = offFrameCount
        let fObjSize = frameObjSize
        let offExec = offEntryExec
        let offCb = offEntryCb
        let offFrame = offEntryFrame
        let offPc = offEntryPc
        let offCallee = offEntryCallee
        let offThis = offEntryThis
        let offOutPtr = offEntryOut
        let offLinked = offEntryFrameLinked
        dynasm ctx.a:
          arch aarch64
          stp x29, x30, [sp, -80], pre
          mov x29, sp
          stp x19, x20, [sp, 16]
          stp x21, x22, [sp, 32]
          stp x23, x24, [sp, 48]
          sub sp, sp, totalBytes
          mov x24, sp
          add x22, x24, frameOff
          add x19, x22, fObjSize
          mov x9, 0
          str x9, [x22, fNext]
          str x19, [x22, fSlots]
          mov x9, frameSize
          str x9, [x22, fCount]
          add x23, x24, infoBase
          str x21, [x23, offExec]
          str x20, [x23, offCb]
          str x22, [x23, offFrame]
          mov x9, 0
          str x9, [x23, offPc]
          str x9, [x23, offCallee]
          str x9, [x23, offThis]
          add x10, x24, outOff
          str x10, [x23, offOutPtr]
          str x9, [x23, offLinked]
          str x9, [x24, outOff]
          mov x9, 1
          str x9, [x24, fmOff]
          b fwd(ctx.fastRestartLbl)
      # Shared restart path for fast entry and self tail calls.
      ctx.a.localLabel(ctx.fastRestartLbl)
      when defined(amd64):
        let dOff = cast[int64](optDoubleOffsetU)
        dynasm ctx.a:
          arch x64
          mov qword [rbp + spillOff(entrySlots.data[0])], 0
        for slot in 1 ..< frameSize:
          let off = spillOff(entrySlots.data[slot])
          dynasm ctx.a:
            arch x64
            mov qword [rbp + off], 0
        for i in 0 ..< paramCount:
          let off = spillOff(entrySlots.data[i])
          encMovqGprXmm(ctx.a, rax, Rx(i))
          dynasm ctx.a:
            arch x64
            movabs rcx, dOff
            add rax, rcx
            mov [rbp + off], rax
        for slot in 0 ..< frameSize:
          emitFastEntryConvChain(ctx, entrySlots.data[slot], slot,
            slot < paramCount)
        dynasm ctx.a:
          arch x64
          jmp bwd(ctx.fastBodyLbl)
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          mov x9, 0
        for slot in 0 ..< frameSize:
          let off = spillOff(entrySlots.data[slot])
          dynasm ctx.a:
            arch aarch64
            str x9, [x24, off]
        for i in 0 ..< paramCount:
          let off = spillOff(entrySlots.data[i])
          armFmovXFromD(ctx.a, 9, i)
          armLoadImm64X10(ctx.a, optDoubleOffsetU)
          dynasm ctx.a:
            arch aarch64
            add x9, x9, x10
            str x9, [x24, off]
        for slot in 0 ..< frameSize:
          emitFastEntryConvChain(ctx, entrySlots.data[slot], slot,
            slot < paramCount)
        dynasm ctx.a:
          arch aarch64
          b bwd(ctx.fastBodyLbl)
      result.fastEntryOffset = ctx.fastEntryOffset

    # OSR stubs for loop headers (pc > 0). They use spill locations only.
    clearBlockRegs(ctx)
    let osrOffsets = cast[ptr UncheckedArray[int32]](
      alloc0(int(fn.instrCount) * sizeof(int32)))
    if osrOffsets == nil:
      ctx.failed = true
    else:
      for i in 0 ..< int(fn.instrCount):
        osrOffsets[i] = -1
      osrOffsets[0] = 0
      for bi in 1 ..< fn.blocks.len:
        let b = fn.blocks.data[bi]
        if b.isLoopHeader and b.startPc > 0:
          emitOsrStub(ctx, int32(bi), osrOffsets)
          if ctx.failed:
            break
      if ctx.failed:
        dealloc(cast[pointer](osrOffsets))
      else:
        result.osrOffsets = osrOffsets

  dealloc(cast[pointer](emitBlockArr))
  dealloc(cast[pointer](crossBlockArr))
  dealloc(cast[pointer](blockAllocArr))
  dealloc(cast[pointer](valRegArr))
  dealloc(cast[pointer](defPosArr))
  dealloc(cast[pointer](lastUseArr))
  dealloc(cast[pointer](phiRegArr))
  if ctx.pinVals != nil:
    dealloc(cast[pointer](ctx.pinVals))
  if ctx.pinRegs != nil:
    dealloc(cast[pointer](ctx.pinRegs))
  if ctx.pinMask != nil:
    dealloc(cast[pointer](ctx.pinMask))
  dealloc(cast[pointer](boxSrcArr))
  dealloc(cast[pointer](tailCallArr))
  dealloc(cast[pointer](deferBoxArr))
  if ctx.catchPcAt != nil:
    dealloc(cast[pointer](ctx.catchPcAt))
  if ctx.catchSlotAt != nil:
    dealloc(cast[pointer](ctx.catchSlotAt))
  if rootOffs != nil:
    dealloc(cast[pointer](rootOffs))
    rootOffs = nil
  if ctx.failed:
    ctx.a.destroy()
    dealloc(ctx.snapBase)
    if rootBase != nil:
      dealloc(rootBase)
    return
  var buf = ctx.a.finalize()
  result.buf = buf
  result.snapBlock = ctx.snapBase
  result.rootBlock = rootBase
  result.ok = true
