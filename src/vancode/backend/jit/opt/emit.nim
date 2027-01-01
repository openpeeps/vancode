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
import ../entry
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
    fastEntryAbi*: int32
      ## Fast-entry ABI version (0 = xmm double, 1 = GPR int).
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
    chaseEntryOff: int
      ## Scratch qword: cached verified fast-entry pointer for
      ## the same-block chase cache (see ioCall emission). Zero
      ## means invalid; dynamic-call returns zero it.
    chaseBitsOff: int
      ## Scratch qword: cached expected callee bits for the
      ## identity guard. The bits are immutable for a compiled
      ## code object, so the cache survives calls; it resets per
      ## block only because a block can be entered (OSR, branch)
      ## without executing the filling site.
    chaseBitsVal: uint64
    chaseBitsReady: bool
    fastChaseSlot: int32
      ## Global slot of the emission-time chase cache (-1 = none);
      ## reset at every block boundary and after intervening calls.
    fastChaseReady: bool
      ## Emission-time flag: an earlier site in this block filled
      ## the chase cache and nothing invalidating intervened.
    calleeFrameBase: int
    boxSrc: ptr UncheckedArray[int32]
    tailCall: ptr UncheckedArray[bool]
    deferBox: ptr UncheckedArray[bool]
    hasFastEntry: bool
    fastAbi: int32
      ## Fast-entry ABI version (0 = xmm double, 1 = GPR int);
      ## set by analyzeFastEntry, compared at self-call sites.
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
    blockSeg: ptr UncheckedArray[bool]
      ## Segment-allocation blocks: allocation runs in blocks with
      ## safepoint clobbers (any isSafepointOp except ioInlineGuard),
      ## but only values whose live range does not cross a clobber
      ## may take registers; allocated registers are synced to
      ## spills before each clobber (emitSegPreSpill).
    clobberPos: ptr UncheckedArray[int32]
      ## Per-instruction clobber event position within the block
      ## currently being prepared (-1 = not a clobber).
    guardEventPos: ptr UncheckedArray[int32]
      ## Per-instruction event position of ioInlineGuard insts
      ## within the block currently being prepared (-1 = not a
      ## guard); the inline dynamic-fallback snapshot keys off it.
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
        dynLbl: LabelName, doneLbl: LabelName,
        preVals: array[24, int32], preRegs: array[24, int32],
        preCount: int32]]
      ## Active inline guards, innermost last (nesting depth is
      ## bounded by optMaxInlineDepth; sequential inlines in one
      ## block push/pop in order). endPos is the block-local inst
      ## position just past the inlined body (guard.flags, recorded
      ## at translation time), where the dynamic-call fallback
      ## section for that guard is emitted.
    inlineDepth: int
    fusedAppendIdx: int32
      ## Block-local instruction index of an ioBuilderAppend already
      ## emitted fused with its preceding ioStringIndex (skip when
      ## the emission loop reaches it); -1 outside that window.
    fusedModEqIdx: int32
      ## Instruction index of an ioEqI/ioNeI already fused into the
      ## preceding ioModI emission (modEqZeroFusedAt); that compare
      ## emits nothing and the branch consumes its flags. -1 when
      ## no fusion is pending.
    skipMulResult: int32
      ## Result of a pow2 mul/div whose emission was skipped because
      ## its only use is a fused ioGuardInt32D (mulPow2SkipOk); the
      ## guard's fail path recomputes it for the snapshot spill.
      ## -1 when no skip is pending.
    skipMulOp: IrOp
    skipMulA: int32
    skipMulB: int32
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

var spillMapTls {.threadvar.}: ptr UncheckedArray[int32]
var spillMapSizeTls {.threadvar.}: int
var snapUsedTls {.threadvar.}: ptr UncheckedArray[bool]
var snapUsedFnTls {.threadvar.}: pointer
var snapUsedLenTls {.threadvar.}: int
  ## Lazily computed snapshot-used pc set for the compile in
  ## progress (see snapUsedSet); cleared at emitOptimized entry
  ## and exit like the spill map above.

proc snapUsedSet(fn: ptr IrFunction): ptr UncheckedArray[bool]
  ## Phi-coalescing spill-slot remap for the compile in progress
  ## (value id -> slot owner id), nil for identity layout. Set at
  ## snapshot build time in emitFunction, cleared before return;
  ## compilation is synchronous per thread.

proc spillOff(v: int32): int {.inline.} =
  if v >= 0 and spillMapTls != nil and int(v) < spillMapSizeTls:
    int(spillMapTls[int(v)]) * 8
  else:
    int(v) * 8

proc spillInterferes(fn: ptr IrFunction, a, b: int32): bool =
  ## Block-granular live-range overlap via liveIn/liveOut sets
  ## (which include snapshot slotMap uses): true when some block
  ## has both values live at entry or exit.
  for bi in 0 ..< fn.blocks.len:
    let bb = int32(bi)
    if (liveInHas(fn[], bb, a) or liveOutHas(fn[], bb, a)) and
        (liveInHas(fn[], bb, b) or liveOutHas(fn[], bb, b)):
      return true
  false

proc computeSpillCoalesce(fn: ptr IrFunction): ptr UncheckedArray[int32] =
  ## Phi spill-slot coalescing: merge a phi result's spill slot
  ## with an incoming value's slot when the whole equivalence
  ## classes are pairwise interference-free (block-level liveness,
  ## same type required). Phi edge copies between coalesced slots
  ## become no-ops. Loop-header otDouble phis (pin-eligible) and
  ## otBuilder values are excluded. Returns nil (identity layout)
  ## when liveness is unavailable or the function is too large.
  if fn.liveWords <= 0:
    return nil
  when defined(features.vancode.jitLog):
    if fn.cb != nil:
      stderr.writeLine("opt coalesce cb=" & $fn.cb.id)
  let nv = int(fn.numValues)
  let nb = fn.blocks.len
  if nv <= 0 or nv > 4000 or nb > 400:
    return nil
  let classOf = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  if classOf == nil:
    return nil
  for i in 0 ..< nv:
    classOf[int(i)] = int32(i)
  var mergedAny = false
  for bi in 0 ..< nb:
    let blk = fn.blocks.data[bi]
    for pj in 0 ..< int(blk.phiCount):
      let phi = fn.insts.data[int(blk.insts.data[pj])]
      let pres = phi.result
      if pres < 0 or int(pres) >= nv:
        continue
      let pt = fn.valType.data[int(pres)]
      if pt == uint8(otBuilder):
        continue
      if blk.isLoopHeader and pt == uint8(otDouble):
        continue
      let off = int(phi.aux)
      let cnt = int(phi.aux2)
      for k in 0 ..< cnt:
        if off + k < 0 or off + k >= fn.phiIns.len:
          continue
        let v = fn.phiIns.data[off + k].value
        if v < 0 or int(v) >= nv or v == pres:
          continue
        if fn.valType.data[int(v)] != pt:
          continue
        if classOf[int(v)] == classOf[int(pres)]:
          continue
        var bad = false
        for u in 0 ..< nv:
          if bad:
            break
          let cu = classOf[int(u)]
          if cu == classOf[int(pres)] and u != int(pres) and
              spillInterferes(fn, int32(u), v):
            bad = true
          elif cu == classOf[int(v)] and
              spillInterferes(fn, int32(u), pres):
            bad = true
        if bad:
          continue
        # Intra-block ordering the block-granular check cannot see.
        # (R1) A class member live into the phi block (through-live:
        # e.g. an entry-edge invariant reused on every loop entry
        # from outside the phi's loop) must not share its slot:
        # classmates defined in the phi block overwrite the slot
        # between its definition and its next use. (R2) A member
        # defined in the phi block must not clobber a classmate
        # (or the phi itself) that is still live out of the block.
        let rootV0 = classOf[int(v)]
        let rootP0 = classOf[int(pres)]
        for u in 0 ..< nv:
          if bad:
            break
          let cu = classOf[int(u)]
          if cu != rootV0 and cu != rootP0:
            continue
          if int32(u) == pres:
            continue
          if liveInHas(fn[], int32(bi), int32(u)):
            bad = true
          if not bad and fn.valDefBlock.data[int(u)] == int32(bi):
            for w in 0 ..< nv:
              let cw = classOf[int(w)]
              if (cw == rootV0 or cw == rootP0) and
                  int32(w) != int32(u) and
                  liveOutHas(fn[], int32(bi), int32(w)):
                bad = true
                break
        if bad:
          continue
        let rootV = classOf[int(v)]
        let rootP = classOf[int(pres)]
        when defined(features.vancode.jitLogVerbose):
          stderr.writeLine("opt coalesce merge phi=" & $pres &
            " in=" & $v & " root=" & $rootP)
        for u in 0 ..< nv:
          if classOf[int(u)] == rootV:
            classOf[int(u)] = rootP
        mergedAny = true
  if not mergedAny:
    dealloc(cast[pointer](classOf))
    return nil
  result = classOf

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

  proc x64AluXmmMem(a: var Assembler, opcode: uint8, dst, off: int) =
    ## dst = dst <op> qword [rbp + off] (spill base is rbp).
    let rex = 0x40'u8 or (if dst >= 8: 4'u8 else: 0'u8)
    a.push(0xF2'u8)
    a.push(rex)
    a.push(0x0F'u8)
    a.push(opcode)
    a.push(uint8(0x80 or ((dst and 7) shl 3) or 0x05))
    let d = cast[uint32](int32(off))
    a.push(uint8(d and 0xFF'u32))
    a.push(uint8((d shr 8) and 0xFF'u32))
    a.push(uint8((d shr 16) and 0xFF'u32))
    a.push(uint8((d shr 24) and 0xFF'u32))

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

  proc armAsrImm(a: var Assembler, d, n, imm: int) =
    ## ASR (immediate) 64-bit: SBFM with imms=63.
    a64Word(a, 0x9340FC00'u32 or (uint32(imm and 63) shl 16) or
      (uint32(n and 31) shl 5) or uint32(d and 31))

  proc armLslImm(a: var Assembler, d, n, imm: int) =
    ## LSL (immediate) 64-bit: UBFM with immr=-imm, imms=63-imm.
    a64Word(a, 0xD3400000'u32 or
      (uint32((-imm) and 63) shl 16) or
      (uint32((63 - imm) and 63) shl 10) or
      (uint32(n and 31) shl 5) or uint32(d and 31))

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

proc isSafepointOp(op: IrOp): bool
proc liveValueUseCount(fn: var IrFunction, v: int32): int32

proc emitSegPreSpill(ctx: var EmitCtx, blkId: int32, idx: int32) =
  ## Segment mode: sync every allocated otDouble register defined
  ## before this clobber (any safepoint op except ioInlineGuard)
  ## to its spill, so the
  ## call's spill-reading paths (generic arg copy, host/dynamic
  ## boxing, root push) and deopt snapshots at the call pc observe
  ## current values. No reload follows: segment-local values are
  ## dead after the clobber and crossing values were never allocated.
  if ctx.blockSeg == nil or ctx.clobberPos == nil or
      not ctx.blockSeg[int(blkId)]:
    return
  let cp = ctx.clobberPos[int(idx)]
  if cp < 0:
    return
  let fn = ctx.fn
  for v in 0 ..< int(fn.numValues):
    let vr = valRegOf(ctx, int32(v))
    if vr >= 0 and fn.valType.data[v] == uint8(otDouble) and
        ctx.defPos[v] >= 0 and ctx.defPos[v] < cp:
      let off = spillOff(int32(v))
      when defined(amd64):
        x64StoreSpillXmm(ctx.a, vr, off)
      elif defined(arm64):
        armFmovXFromD(ctx.a, 9, vr)
        dynasm ctx.a:
          arch aarch64
          str x9, [x24, off]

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
          ioGuardUInt32, ioGuardUInt32D, ioUIntToDouble, ioUIntToInt32,
          ioIntToUInt32, ioBoxUInt32,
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
        if evInst.op == ioCall or evInst.op == ioHostCall or
            evInst.op == ioNewArray:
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
  if ctx.clobberPos != nil:
    for ii in int(b.phiCount) ..< b.insts.len:
      ctx.clobberPos[int(b.insts.data[ii])] = -1
  if ctx.guardEventPos != nil:
    for ii in int(b.phiCount) ..< b.insts.len:
      ctx.guardEventPos[int(b.insts.data[ii])] = -1
  # Instruction and conversion events.
  for ii in int(b.phiCount) ..< b.insts.len:
    let idx = b.insts.data[ii]
    let inst = fn.insts.data[int(idx)]
    markDefVal(inst.result)
    markEventUses(idx)
    if ctx.clobberPos != nil and isSafepointOp(inst.op) and
        inst.op != ioInlineGuard:
      ctx.clobberPos[int(idx)] = pos
    if ctx.guardEventPos != nil and inst.op == ioInlineGuard:
      ctx.guardEventPos[int(idx)] = pos
    inc pos
    processConvEvents(inst.result)
  freeRawVec(convStack)
  # NOTE: phi-edge incoming values are deliberately NOT marked
  # used here: unpinned edge copies read their spills, which
  # are only written at definition when the value stays
  # unallocated. Pinned-edge staging reads register-or-spill
  # per value, so it is correct either way.
  let totalPos = pos
  let segMode = ctx.blockSeg != nil and ctx.blockSeg[int(blkId)]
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
      if segMode:
        # Segment restriction: no value whose live range crosses a
        # clobber (or is defined by one) takes a register; a value
        # used at the clobber itself is segment-local and allowed.
        # Direct otDouble ioCall args stay unallocated (the generic
        # copy path reads arg spills); boxed/deferred args read
        # their source register instead.
        var segBad = false
        if ctx.clobberPos != nil:
          for ii in int(b.phiCount) ..< b.insts.len:
            let cp = ctx.clobberPos[int(b.insts.data[ii])]
            if cp >= 0 and ctx.defPos[v] <= cp and
                (ctx.lastUse[v] > cp or ctx.defPos[v] == cp):
              segBad = true
              break
        if not segBad and (ctx.boxSrc == nil or ctx.boxSrc[v] < 0):
          for ii in int(b.phiCount) ..< b.insts.len:
            let cInst = fn.insts.data[int(b.insts.data[ii])]
            if cInst.op != ioCall:
              continue
            let aOff = int(cInst.aux)
            let aCnt = int(cInst.aux2)
            for k in 0 ..< aCnt:
              if aOff + k >= 0 and aOff + k < fn.callArgs.len and
                  fn.callArgs.data[aOff + k] == int32(v):
                segBad = true
                break
            if segBad:
              break
        if segBad:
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
  ## In fast self-entry mode a deopt cannot resume this activation:
  ## the fast caller has no canonical frame materialized and re-executes
  ## the pure call in Baseline on a nonzero status. Return status 1
  ## through the epilogue instead of calling the deopt helper.
  var fastLbl = default(LabelName)
  if ctx.hasFastEntry:
    fastLbl = ctx.newLabel("dFast")
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        cmp qword [rbp + ctx.fastModeOff], 0
        jne fwd(fastLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, ctx.fastModeOff]
        cbnz x9, fwd(fastLbl)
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
  if ctx.hasFastEntry:
    ctx.a.localLabel(fastLbl)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov eax, 1
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        mov w0, 1
    if ctx.epiDefined:
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          jmp bwd("optFEpi")
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          b bwd("optFEpi")
    else:
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          jmp fwd("optFEpi")
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          b fwd("optFEpi")

proc emitFastStatusReturn(ctx: var EmitCtx) =
  ## Return status 1 from a fast self-entry activation: the fast-entry
  ## caller deopts at its call pc and re-executes the pure call.
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov eax, 1
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      mov w0, 1
  if ctx.epiDefined:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        jmp bwd("optFEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        b bwd("optFEpi")
  else:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        jmp fwd("optFEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        b fwd("optFEpi")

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
    # Two-slice immediate loads: dynasm AArch64 `mov` requires a
    # single 16-bit slice, and catchSlot may be sign-bit encoded.
    let csU = uint32(catchSlot)
    let csLo = int(csU and 0xFFFF'u32)
    let csHi = int((csU shr 16) and 0xFFFF'u32)
    let cpU = uint32(catchPc)
    let cpLo = int(cpU and 0xFFFF'u32)
    let cpHi = int((cpU shr 16) and 0xFFFF'u32)
    dynasm ctx.a:
      arch aarch64
      mov x0, x23
      mov w3, int32(exitThrowToHandler)
      movz w9, csLo
      movk w9, csHi, lsl, 16
      mov w4, w9
      movz w5, cpLo
      movk w5, cpHi, lsl, 16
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
      ioTypeofGen, ioCompareGen, ioNotGen, ioNewArray, ioNewObject,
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
    let doneLbl = ctx.newLabel("gnD")
    let offBits = cast[int64](optDoubleOffsetU)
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
        mov eax, eax
        mov [rbp + outOffT], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x0, [x24, inOffT]
      armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
      # Full-width store of the zero-extended cint result: branch
      # consumers load the spill as x9 and cbz the whole register,
      # so a 32-bit store would leak stale high bits into the test.
      dynasm ctx.a:
        arch aarch64
        blr x16
        mov w0, w0
        str x0, [x24, outOffT]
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
  if inst.op == ioBoxUInt32:
    # Zero-extended uint32 spill -> tagged double (exact, < 2^32).
    let offBits = cast[int64](optDoubleOffsetU)
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + inOff]
        cvtsi2sd xmm0, rax
        movq rax, xmm0
        movabs rcx, offBits
        add rax, rcx
        mov [rbp + outOff], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, inOff]
        scvtf d0, x9
        fmov x9, d0
      armLoadImm64X10(ctx.a, optDoubleOffsetU)
      dynasm ctx.a:
        arch aarch64
        add x9, x9, x10
        str x9, [x24, outOff]
    return
  if inst.op == ioBoxDouble:
    ## Raw internal doubles may carry noncanonical NaN payloads; purify
    ## only at boxing boundaries.
    let ra = valRegOf(ctx, inst.a)
    let offBits = cast[int64](optDoubleOffsetU)
    when defined(amd64):
      if ra >= 0:
        x64MovXmm(ctx.a, 0, ra)
      else:
        x64LoadSpillXmm(ctx.a, 0, inOff)
      purifyNanInReg(ctx, 0)
      dynasm ctx.a:
        arch x64
        movq rax, xmm0
        movabs rcx, offBits
        add rax, rcx
        mov [rbp + outOff], rax
    elif defined(arm64):
      if ra >= 0:
        armFmovRR(ctx.a, 0, ra)
      else:
        dynasm ctx.a:
          arch aarch64
          ldr x9, [x24, inOff]
        armFmovDFromX(ctx.a, 0, 9)
      purifyNanInReg(ctx, 0)
      armFmovXFromD(ctx.a, 9, 0)
      armLoadImm64X10(ctx.a, optDoubleOffsetU)
      dynasm ctx.a:
        arch aarch64
        add x9, x9, x10
        str x9, [x24, outOff]
    return
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + inOff]
  if inst.op == ioBoxInt32:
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
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, inOff]
    if inst.op == ioBoxInt32:
      dynasm ctx.a:
        arch aarch64
        mov w9, w9
      armLoadImm64X10(ctx.a, optNumberTagU)
      dynasm ctx.a:
        arch aarch64
        `orr` x9, x9, x10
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

proc pow2ConstExpE(fn: ptr IrFunction, v: int32): int32 =
  ## Emit-time twin of pow2ConstExp (ir.nim) using defInstOf chases:
  ## constValueOf relies on valDefBlock, which CFG rebuilds leave
  ## stale for hoisted constants by emission time.
  var cur = v
  for steps in 0 ..< 16:
    let di = defInstOf(fn, cur)
    if di < 0:
      return int32.high
    let inst = fn.insts.data[int(di)]
    if inst.op == ioMove and inst.a >= 0:
      cur = inst.a
      continue
    if inst.op != ioConst:
      return int32.high
    let vv = fromBits(inst.imm)
    if isDouble(vv):
      # By emission time double constants carry raw float64 bits
      # in imm (materializeTypes rewrites the tagged pool encoding);
      # read them directly instead of through the tagged accessor.
      let db = inst.imm
      if (db and 0x8000000000000000'u64) != 0:
        return int32.high
      if (db and 0x000FFFFFFFFFFFFF'u64) != 0:
        return int32.high
      let e = int32((db shr 52) and 0x7FF'u64) - 1023
      if e < -30 or e > 30:
        return int32.high
      return e
    let v64 = cast[int64](inst.imm)
    if v64 == int64(int32(v64)):
      let n = int32(v64)
      if n <= 0 or (n and (n - 1)) != 0:
        return int32.high
      var e: int32 = 0
      var m = n
      while m > 1:
        m = m shr 1
        inc e
      return e
    return int32.high
  int32.high

proc pow2MulIntSrc(fn: ptr IrFunction, v: int32): tuple[k: int32, src: int32] =
  ## If v (through moves) is a multiply/divide by 2^-k of
  ## ioIntToDouble(s) with s otInt32-typed, returns (k, s); else
  ## (-1, -1). Used to fuse ioGuardInt32D checks on scaled values:
  ## integrality of s * 2^-k is (s >> k) << k == s, and the int32
  ## range check is implied by s being int32.
  result = (-1'i32, -1'i32)
  var cur = v
  var md = -1
  for steps in 0 ..< 8:
    md = defInstOf(fn, cur)
    if md < 0:
      return
    let d = fn.insts.data[int(md)]
    if d.op == ioMove and d.a >= 0:
      cur = d.a
      continue
    break
  if md < 0:
    return
  let mul = fn.insts.data[int(md)]
  if mul.op notin {ioMulD, ioDivD}:
    return
  var intSide: int32 = optNoValue
  var fk: int32 = -1
  if mul.op == ioMulD:
    let ea = pow2ConstExpE(fn, mul.a)
    let eb = pow2ConstExpE(fn, mul.b)
    if ea != int32.high and ea < 0:
      fk = -ea
      intSide = mul.b
    elif eb != int32.high and eb < 0:
      fk = -eb
      intSide = mul.a
    else:
      return
  else:
    let eb = pow2ConstExpE(fn, mul.b)
    if eb == int32.high or eb <= 0:
      return
    fk = eb
    intSide = mul.a
  var cur2 = intSide
  for steps in 0 ..< 8:
    let d2 = defInstOf(fn, cur2)
    if d2 < 0:
      return
    let di2 = fn.insts.data[int(d2)]
    if di2.op == ioMove and di2.a >= 0:
      cur2 = di2.a
      continue
    if di2.op == ioIntToDouble and di2.a >= 0 and
        int(di2.a) < int(fn.numValues) and
        fn.valType.data[int(di2.a)] == uint8(otInt32):
      return (fk, di2.a)
    return
  return

proc emitGuardInt32D(ctx: var EmitCtx, inst: IrInst, osrMode: bool,
    failLbl: LabelName) =
  ## Double spill -> sign-extended int64 spill; deopts unless the double
  ## is integral and inside int32 range (NaN deopts via unordered cmp).
  if not osrMode:
    let (fk, srcVal) = pow2MulIntSrc(ctx.fn, inst.a)
    if fk > 0 and srcVal >= 0:
      # Fused path: the source is s * 2^-k for int32 s, so the
      # guarded result is s >> k when (s >> k) << k == s (exact
      # divisibility); anything else deopts like the generic guard.
      # The multiply's own spill stays written by its emission.
      let sOff = spillOff(srcVal)
      let outOff2 = spillOff(inst.result)
      let failLbl2 = ctx.newLabel("gdF")
      let doneLbl = ctx.newLabel("gdD")
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          mov rax, [rbp + sOff]
          mov rcx, rax
          sar rcx, fk
          mov rdx, rcx
          `shl` rdx, fk
          cmp rdx, rax
          jne fwd(failLbl2)
          mov [rbp + outOff2], rcx
          jmp fwd(doneLbl)
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          ldr x9, [x24, sOff]
        armAsrImm(ctx.a, 10, 9, fk)
        armLslImm(ctx.a, 11, 10, fk)
        dynasm ctx.a:
          arch aarch64
          cmp x11, x9
          b.ne fwd(failLbl2)
          str x10, [x24, outOff2]
          b fwd(doneLbl)
      ctx.a.localLabel(failLbl2)
      if ctx.skipMulResult == inst.a and ctx.skipMulA >= 0:
        # Cold recompute of the skipped multiply so the deopt
        # snapshot reads the correct double spill.
        let mulOff = spillOff(ctx.skipMulResult)
        loadDoubleToReg(ctx, ctx.skipMulA, 0)
        loadDoubleToReg(ctx, ctx.skipMulB, 1)
        when defined(amd64):
          if ctx.skipMulOp == ioMulD:
            dynasm ctx.a:
              arch x64
              mulsd xmm0, xmm1
          else:
            dynasm ctx.a:
              arch x64
              divsd xmm0, xmm1
          x64StoreSpillXmm(ctx.a, 0, mulOff)
        elif defined(arm64):
          if ctx.skipMulOp == ioMulD:
            dynasm ctx.a:
              arch aarch64
              fmul d0, d0, d1
          else:
            dynasm ctx.a:
              arch aarch64
              fdiv d0, d0, d1
          armFmovXFromD(ctx.a, 9, 0)
          dynasm ctx.a:
            arch aarch64
            str x9, [x24, mulOff]
      ctx.skipMulResult = -1
      emitDeopt(ctx, inst.resumePc, exitBadType)
      ctx.a.localLabel(doneLbl)
      when defined(features.vancode.jitLog):
        stderr.writeLine("opt guardpow2 fused k=" & $fk & " src=" & $srcVal)
      return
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

proc emitGuardUInt32(ctx: var EmitCtx, inst: IrInst, osrMode: bool,
    failLbl: LabelName) =
  ## Tagged number -> zero-extended uint32 spill. Int32-tagged
  ## values take the fast path (zero-extend the low word);
  ## integral double-tagged values decode and range-check
  ## [0, 2^32). Anything else deopts / OSR-fails.
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  when defined(amd64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("guF")
    let doneLbl = ctx.newLabel("guD")
    let intLbl = ctx.newLabel("guI")
    let numTagBits = cast[int64](optNumberTagU)
    let offBits = cast[int64](optDoubleOffsetU)
    let limBits = cast[int64](4294967295'u64)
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
      cvtsi2sd xmm1, rax
      ucomisd xmm0, xmm1
      jp fwd(failLbl2)
      jne fwd(failLbl2)
      test rax, rax
      js fwd(failLbl2)
      movabs rcx, limBits
      cmp rax, rcx
      jg fwd(failLbl2)
      mov [rbp + outOff], rax
      jmp fwd(doneLbl)
    ctx.a.localLabel(intLbl)
    dynasm ctx.a:
      arch x64
      mov eax, eax
      mov [rbp + outOff], rax
      jmp fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, inst.resumePc, exitBadType)
    ctx.a.localLabel(doneLbl)
  elif defined(arm64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("guF")
    let doneLbl = ctx.newLabel("guD")
    let intLbl = ctx.newLabel("guI")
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
      cmp x10, 0
      b.lt fwd(failLbl2)
    armLoadImm64X11(ctx.a, 4294967295'u64)
    dynasm ctx.a:
      arch aarch64
      cmp x10, x11
      b.gt fwd(failLbl2)
      str x10, [x24, outOff]
      b fwd(doneLbl)
    ctx.a.localLabel(intLbl)
    dynasm ctx.a:
      arch aarch64
      mov w9, w9
      str x9, [x24, outOff]
      b fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, int32(inst.resumePc), exitBadType)
    ctx.a.localLabel(doneLbl)

proc emitGuardUInt32D(ctx: var EmitCtx, inst: IrInst, osrMode: bool,
    failLbl: LabelName) =
  ## Double spill -> zero-extended uint32 spill; deopts unless the
  ## double is integral and inside [0, 2^32).
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  when defined(amd64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("gudF")
    let doneLbl = ctx.newLabel("gudD")
    let limBits = cast[int64](4294967295'u64)
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + inOff]
      movq xmm0, rax
      cvttsd2si rax, xmm0
      cvtsi2sd xmm1, rax
      ucomisd xmm0, xmm1
      jp fwd(failLbl2)
      jne fwd(failLbl2)
      test rax, rax
      js fwd(failLbl2)
      movabs rcx, limBits
      cmp rax, rcx
      jg fwd(failLbl2)
      mov [rbp + outOff], rax
      jmp fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, inst.resumePc, exitBadType)
    ctx.a.localLabel(doneLbl)
  elif defined(arm64):
    let failLbl2 = if osrMode: failLbl else: ctx.newLabel("gudF")
    let doneLbl = ctx.newLabel("gudD")
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, inOff]
      fmov d0, x9
      fcvtzs x10, d0
      scvtf d1, x10
      fcmp d0, d1
      b.vs fwd(failLbl2)
      b.ne fwd(failLbl2)
      cmp x10, 0
      b.lt fwd(failLbl2)
    armLoadImm64X11(ctx.a, 4294967295'u64)
    dynasm ctx.a:
      arch aarch64
      cmp x10, x11
      b.gt fwd(failLbl2)
      str x10, [x24, outOff]
      b fwd(doneLbl)
    if not osrMode:
      ctx.a.localLabel(failLbl2)
      emitDeopt(ctx, inst.resumePc, exitBadType)
    ctx.a.localLabel(doneLbl)

proc emitUShrI(ctx: var EmitCtx, inst: IrInst) =
  ## Unsigned 32-bit logical shift right (count masked to 5 bits);
  ## result zero-extended in the spill.
  let aOff = spillOff(inst.a)
  let bOff = spillOff(inst.b)
  let resOff = spillOff(inst.result)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov eax, [rbp + aOff]
      mov ecx, [rbp + bOff]
      `and` ecx, 31
      `shr` eax, cl
      mov [rbp + resOff], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr w9, [x24, aOff]
      ldr w10, [x24, bOff]
      `and` w10, w10, 31
      lsr w11, w9, w10
      str x11, [x24, resOff]

proc emitUIntToInt32(ctx: var EmitCtx, inst: IrInst) =
  ## Zero-extended uint32 -> sign-extended int32 spill.
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov eax, [rbp + inOff]
      `shl` rax, 32
      `sar` rax, 32
      mov [rbp + outOff], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr w9, [x24, inOff]
      sxtw x9, w9
      str x9, [x24, outOff]

proc emitIntToUInt32(ctx: var EmitCtx, inst: IrInst) =
  ## Int32 bits -> zero-extended uint32 spill (32-bit load zeroes
  ## the upper half).
  let inOff = spillOff(inst.a)
  let outOff = spillOff(inst.result)
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov eax, [rbp + inOff]
      mov [rbp + outOff], rax
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr w9, [x24, inOff]
      str x9, [x24, outOff]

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
  of ioGuardUInt32:
    emitGuardUInt32(ctx, inst, osrMode, failLbl)
  of ioGuardUInt32D:
    emitGuardUInt32D(ctx, inst, osrMode, failLbl)
  of ioUIntToInt32:
    emitUIntToInt32(ctx, inst)
  of ioIntToUInt32:
    emitIntToUInt32(ctx, inst)
  of ioToBool:
    emitToBool(ctx, inst)
  of ioIntToBool:
    emitIntToBool(ctx, inst)
  of ioIntToDouble, ioUIntToDouble:
    emitIntToDouble(ctx, inst)
  of ioBoxDouble, ioBoxBool, ioBoxInt32, ioBoxUInt32:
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

proc phiUsedOnlyByReturns(fn: var IrFunction, v: int32): bool
proc emitReturnBody(ctx: var EmitCtx, val: int32)

proc emitPhiEdgeCopies(ctx: var EmitCtx, fromBlk, toBlk: int32) =
  let fn = ctx.fn
  let tb = fn.blocks.data[int(toBlk)]
  if tb.phiCount == 0:
    return
  # Dead blocks (no predecessors, e.g. bypassed trivial blocks whose
  # jump remains as dead code) never execute; their outgoing edge has
  # no phi entries by construction, so skip copies entirely.
  if fromBlk != fn.entryBlock and
      fn.blocks.data[int(fromBlk)].preds.len == 0:
    return
  # Return-edge inlining: a block holding only a return phi and its
  # ioReturn (phi used solely by that return, no conversion chain, not
  # pinned, not a loop header) can return the edge incoming value
  # directly, skipping the phi spill copy and the block jump. The phi
  # block itself is still emitted for OSR entries, which fall through
  # the phi into the same return reading the materialized spill.
  if int(tb.phiCount) == 1 and int(tb.insts.len) == 2 and
      not tb.isLoopHeader:
    let phi = fn.insts.data[int(tb.insts.data[0])]
    let ret = fn.insts.data[int(tb.insts.data[1])]
    if phi.op == ioPhi and ret.op == ioReturn and ret.a == phi.result and
        phi.result >= 0 and int(phi.result) < int(fn.numValues) and
        fn.valConvHead.data[int(phi.result)] == optNoValue and
        (ctx.phiReg == nil or ctx.phiReg[int(phi.result)] < 0) and
        phiUsedOnlyByReturns(fn[], phi.result):
      let off = int(phi.aux)
      let cnt = int(phi.aux2)
      var found = false
      for k in 0 ..< cnt:
        if off + k < fn.phiIns.len and
            fn.phiIns.data[off + k].pred == fromBlk:
          found = true
          let val = fn.phiIns.data[off + k].value
          if val >= 0 and int(val) < int(fn.numValues):
            emitReturnBody(ctx, val)
          else:
            ctx.failed = true
          break
      if not found:
        ctx.failed = true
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
          when defined(features.vancode.jitLog):
            stderr.writeLine("opt emit fail phiedge from=" & $fromBlk &
              " to=" & $toBlk)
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
      if k == j:
        continue
      let other = fn.insts.data[int(tb.insts.data[k])]
      if other.result == val:
        needsTemp = true
        break
      # Coalesced slots: another phi's incoming sharing this phi's
      # slot (cross-phi alias) still needs staging; the self-pair
      # (this phi's own incoming in its slot) is a no-op copy.
      let off2 = int(other.aux)
      let cnt2 = int(other.aux2)
      var val2: int32 = optNoValue
      for q in 0 ..< cnt2:
        if fn.phiIns.data[off2 + q].pred == fromBlk:
          val2 = fn.phiIns.data[off2 + q].value
          break
      if val2 >= 0 and spillOff(val2) == spillOff(phi.result):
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
      if srcOff == dstOff:
        continue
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
  if typ == uint8(otDouble):
    let offBits = cast[int64](optDoubleOffsetU)
    when defined(amd64):
      loadDoubleToReg(ctx, value, 0)
      purifyNanInReg(ctx, 0)
      dynasm ctx.a:
        arch x64
        movq rax, xmm0
        movabs rcx, offBits
        add rax, rcx
        mov [rbp + scratchOff], rax
    elif defined(arm64):
      loadDoubleToReg(ctx, value, 0)
      purifyNanInReg(ctx, 0)
      armFmovXFromD(ctx.a, 9, 0)
      armLoadImm64X10(ctx.a, optDoubleOffsetU)
      dynasm ctx.a:
        arch aarch64
        add x9, x9, x10
        str x9, [x24, scratchOff]
    return
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + srcOff]
  if typ == uint8(otBool):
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
    if typ == uint8(otBool):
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
        `orr` x9, x9, x10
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
      if rb >= 0:
        loadDoubleToReg(ctx, inst.b, 1)
        x64AluXmm(ctx.a, opcode, 0, 1)
      else:
        x64AluXmmMem(ctx.a, opcode, 0, spillOff(inst.b))
      x64StoreSpillXmm(ctx.a, 0, spillOff(res))
    else:
      if t == ra:
        if rb >= 0:
          x64AluXmm(ctx.a, opcode, t, rb)
        else:
          x64AluXmmMem(ctx.a, opcode, t, spillOff(inst.b))
      elif t == rb:
        if inst.op == ioAddD or inst.op == ioMulD:
          if ra >= 0:
            x64AluXmm(ctx.a, opcode, t, ra)
          else:
            x64AluXmmMem(ctx.a, opcode, t, spillOff(inst.a))
        else:
          loadDoubleToReg(ctx, inst.a, 0)
          x64AluXmm(ctx.a, opcode, 0, t)
          x64MovXmm(ctx.a, t, 0)
      else:
        loadDoubleToReg(ctx, inst.a, t)
        if rb >= 0:
          x64AluXmm(ctx.a, opcode, t, rb)
        else:
          x64AluXmmMem(ctx.a, opcode, t, spillOff(inst.b))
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
    # Argument registers must be set after emitPushRoots: its slow
    # path calls jitOptPushRoots with x0/x1 loaded, clobbering them
    # (the amd64 emitter sets rdi/rsi after the push for the same
    # reason). Setting them first fed the helper a stale exec/spill
    # base pair on ARM64 whenever unmapped roots existed.
    dynasm ctx.a:
      arch aarch64
      mov x0, x23
      add x1, x24, infoBase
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
    let csU = uint32(catchSlot)
    let csLo = int(csU and 0xFFFF'u32)
    let csHi = int((csU shr 16) and 0xFFFF'u32)
    let cpU = uint32(catchPc)
    let cpLo = int(cpU and 0xFFFF'u32)
    let cpHi = int((cpU shr 16) and 0xFFFF'u32)
    dynasm ctx.a:
      arch aarch64
      mov x0, x21
      mov x1, x20
      mov x2, x22
      movz w9, csLo
      movk w9, csHi, lsl, 16
      mov w3, w9
      movz w4, cpLo
      movk w4, cpHi, lsl, 16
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

proc emitBuilderAppendIndexOp(ctx: var EmitCtx, appendIdx: int32,
    indexInst, appendInst: IrInst) =
  ## Fused ioStringIndex + ioBuilderAppend: append str[idx] without
  ## materializing the single-character string cell. Fast path needs
  ## an otInt32 index, a flat latin1 string in bounds, a latin1
  ## builder with spare capacity; everything else goes to the
  ## jitOptBuilderAppendIndex helper (which redoes the indexing
  ## semantics, including OOB -> undefined -> deopt).
  let bOff = spillOff(appendInst.a)
  let strOff = spillOff(indexInst.a)
  let idxOff = spillOff(indexInst.b)
  let idxScratch = ctx.hostArgBase
  let outScratch = ctx.hostOutBase
  let statusOff = ctx.callOutOff
  let slowLbl = ctx.newLabel("baiS")
  let flatLbl = ctx.newLabel("baiF")
  let deoptLbl = ctx.newLabel("baiDp")
  let doneLbl = ctx.newLabel("baiD")
  when defined(amd64):
    dynasm ctx.a:
      arch x64
      mov rax, [rbp + strOff]
      mov edx, [rbp + idxOff]
      movabs r11, optNotCellMaskU
      test rax, r11
      jnz fwd(slowLbl)
      test rax, rax
      jz fwd(slowLbl)
      movzx ecx, byte [rax + offCellKind]
      cmp ecx, stringKindU
      jne fwd(slowLbl)
      movzx ecx, byte [rax + offStringFlags]
      mov esi, ecx
      `and` esi, stringRopeFlagU
      jz fwd(flatLbl)
      mov esi, ecx
      `and` esi, stringFlatFlagU
      jz fwd(slowLbl)
      mov rax, [rax + offStringPayload]
    ctx.a.localLabel(flatLbl)
    dynasm ctx.a:
      arch x64
      mov r8d, edx
      test r8d, r8d
      js fwd(slowLbl)
      mov ecx, [rax + offStringLength]
      cmp r8, rcx
      jae fwd(slowLbl)
      cmp byte [rax + offStringEncoding], stringUtf16U
      je fwd(slowLbl)
      lea r10, [rax + offStringPayload]
      movzx r9d, byte [r10 + r8*1]
      mov rcx, [rbp + bOff]
      cmp byte [rcx + offBuilderEncoding], stringLatin1U
      jne fwd(slowLbl)
      mov r11d, [rcx + offBuilderLength]
      cmp r11d, [rcx + offBuilderCapacity]
      jae fwd(slowLbl)
      mov rdi, [rcx + offBuilderData]
      add rdi, r11
      mov [rdi], r9b
      inc r11d
      mov [rcx + offBuilderLength], r11d
      jmp fwd(doneLbl)
  elif defined(arm64):
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, strOff]
      ldr w13, [x24, idxOff]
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
    dynasm ctx.a:
      arch aarch64
      cmp w13, 0
      b.lt fwd(slowLbl)
      ldr w12, [x9, offStringLength]
      cmp x13, x12
      b.ge fwd(slowLbl)
      ldrb w12, [x9, offStringEncoding]
      cmp w12, stringUtf16U
      b.eq fwd(slowLbl)
      add x11, x9, offStringPayload
      add x11, x11, x13
      ldrb w12, [x11]
      ldr x14, [x24, bOff]
      ldrb w15, [x14, offBuilderEncoding]
      cmp w15, stringLatin1U
      b.ne fwd(slowLbl)
      ldr w15, [x14, offBuilderLength]
      ldr w16, [x14, offBuilderCapacity]
      cmp w15, w16
      b.ge fwd(slowLbl)
      ldr x16, [x14, offBuilderData]
      add x16, x16, x15
      strb w12, [x16]
      add w15, w15, 1
      str w15, [x14, offBuilderLength]
      b fwd(doneLbl)
  ctx.a.localLabel(slowLbl)
  if (appendInst.flags and irFlagInlined) != 0:
    emitDeopt(ctx, appendInst.pc)
  else:
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + bOff]
        mov [rbp + ctx.callInfoBase + offSlowInfoA], rax
        mov rax, [rbp + strOff]
        mov [rbp + ctx.callInfoBase + offSlowInfoB], rax
        mov rax, [rbp + idxOff]
        mov ecx, eax
        movabs rax, optNumberTagU
        `or` rax, rcx
        mov [rbp + idxScratch], rax
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, bOff]
        str x9, [x24, ctx.callInfoBase + offSlowInfoA]
        ldr x9, [x24, strOff]
        str x9, [x24, ctx.callInfoBase + offSlowInfoB]
        ldr x9, [x24, idxOff]
      armLoadImm64X10(ctx.a, optNumberTagU)
      dynasm ctx.a:
        arch aarch64
        `orr` x9, x9, x10
        str x9, [x24, idxScratch]
    emitSlowInfoSpillRoots(ctx, appendIdx)
    emitSlowInfoOutPc(ctx, appendInst.pc, outScratch)
    # No emitPushRoots: the fused piece SSA spill is never written;
    # the helper roots builder and base itself.
    let fnAddr = cast[int64](cast[pointer](jitOptBuilderAppendIndex))
    when defined(amd64):
      when defined(windows):
        dynasm ctx.a:
          arch x64
          mov rcx, r13
          lea rdx, [rbp + ctx.callInfoBase]
          lea r8, [rbp + idxScratch]
          movabs rax, fnAddr
          call rax
      else:
        dynasm ctx.a:
          arch x64
          mov rdi, r13
          lea rsi, [rbp + ctx.callInfoBase]
          lea rdx, [rbp + idxScratch]
          movabs rax, fnAddr
          call rax
      dynasm ctx.a:
        arch x64
        mov dword [rbp + statusOff], eax
      dynasm ctx.a:
        arch x64
        mov eax, dword [rbp + statusOff]
        test eax, eax
        jz fwd(deoptLbl)
        jmp fwd(doneLbl)
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        mov x0, x21
        add x1, x24, ctx.callInfoBase
        add x2, x24, idxScratch
      armLoadImm64X16(ctx.a, cast[uint64](fnAddr))
      dynasm ctx.a:
        arch aarch64
        blr x16
        str w0, [x24, statusOff]
      dynasm ctx.a:
        arch aarch64
        ldr w0, [x24, statusOff]
        cbz w0, fwd(deoptLbl)
        b fwd(doneLbl)
    ctx.a.localLabel(deoptLbl)
    emitDeopt(ctx, appendInst.pc)
  ctx.a.localLabel(doneLbl)

proc tryEmitFusedAppend(ctx: var EmitCtx, blkId: int32,
    idx: int32): bool =
  ## Peephole: ioStringIndex with a sole use by the immediately
  ## following ioBuilderAppend fuses into one append-by-index
  ## emission (see emitBuilderAppendIndexOp). Returns true when the
  ## pair was emitted (append marked consumed).
  let fn = ctx.fn
  let inst = fn.insts.data[int(idx)]
  if inst.op != ioStringIndex or inst.result < 0 or
      ctx.inlineDepth != 0:
    return false
  if int(inst.b) < 0 or int(inst.b) >= int(fn.numValues) or
      fn.valType.data[int(inst.b)] != uint8(otInt32):
    return false
  if fn.valConvHead.data[int(inst.result)] != optNoValue:
    return false
  if liveValueUseCount(fn[], inst.result) != 1:
    return false
  let b = fn.blocks.data[int(blkId)]
  var pos = -1
  for ii in 0 ..< b.insts.len:
    if b.insts.data[ii] == idx:
      pos = ii
      break
  if pos < 0 or pos + 1 >= b.insts.len:
    return false
  let nextIdx = b.insts.data[pos + 1]
  let nxt = fn.insts.data[int(nextIdx)]
  if nxt.op != ioBuilderAppend or nxt.b != inst.result:
    return false
  emitBuilderAppendIndexOp(ctx, nextIdx, inst, nxt)
  if ctx.failed:
    return true
  ctx.fusedAppendIdx = nextIdx
  true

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

proc constInt32ValE(fn: ptr IrFunction, v: int32): tuple[ok: bool, val: int32] =
  ## Emit-time int32 constant chase via defInstOf (valDefBlock can be
  ## stale for hoisted constants; see pow2ConstExpE).
  var cur = v
  for steps in 0 ..< 16:
    let di = defInstOf(fn, cur)
    if di < 0:
      return (false, 0)
    let inst = fn.insts.data[int(di)]
    if inst.op == ioMove and inst.a >= 0:
      cur = inst.a
      continue
    if inst.op == ioConst:
      # Int32 constants carry raw sign-extended payloads in imm by
      # emission time (tagged only at translate time).
      let v64 = cast[int64](inst.imm)
      if v64 == int64(int32(v64)):
        return (true, int32(v64))
    return (false, 0)
  (false, 0)

proc nonnegIntValue(fn: ptr IrFunction, v: int32,
    state: ptr UncheckedArray[int8], depth: int32): bool =
  ## True when otInt32 value `v` is provably >= 0 on every path:
  ## nonnegative int32 constants, moves, and phis whose incomings
  ## are nonnegative constants/values or addI(self, const >= 0)
  ## self-steps (greatest fixpoint through backedges).
  if v < 0 or int(v) >= int(fn.numValues) or depth > 64:
    return false
  if fn.valType.data[int(v)] != uint8(otInt32):
    return false
  case state[int(v)]
  of 2: return true
  of 3: return false
  of 1: return true
  else: discard
  let di = defInstOf(fn, v)
  if di < 0:
    state[int(v)] = 3
    return false
  let inst = fn.insts.data[int(di)]
  state[int(v)] = 1
  var ok = false
  case inst.op
  of ioConst:
    let (cok4, cval4) = constInt32ValE(fn, v)
    ok = cok4 and cval4 >= 0
  of ioMove:
    ok = nonnegIntValue(fn, inst.a, state, depth + 1)
  of ioPhi:
    ok = true
    let off = int(inst.aux)
    let cnt = int(inst.aux2)
    if cnt <= 0:
      ok = false
    else:
      for k in 0 ..< cnt:
        let iv = fn.phiIns.data[off + k].value
        if iv < 0 or int(iv) >= int(fn.numValues):
          ok = false
          break
        let (cok5, cval5) = constInt32ValE(fn, iv)
        if cok5:
          if cval5 < 0:
            ok = false
            break
          continue
        let di2 = defInstOf(fn, iv)
        if di2 >= 0:
          let in2 = fn.insts.data[int(di2)]
          if in2.op == ioAddI and in2.a == v:
            let (cok6, cval6) = constInt32ValE(fn, in2.b)
            if cok6 and cval6 >= 0:
              continue
        if not nonnegIntValue(fn, iv, state, depth + 1):
          ok = false
          break
  else:
    ok = false
  state[int(v)] = (if ok: 2'i8 else: 3'i8)
  ok

proc dividendNonneg(fn: ptr IrFunction, v: int32): bool =
  ## Allocation wrapper for nonnegIntValue (compile-time only).
  if v < 0 or int(v) >= int(fn.numValues):
    return false
  let state = cast[ptr UncheckedArray[int8]](
    alloc0(max(int(fn.numValues), 1) * sizeof(int8)))
  if state == nil:
    return false
  result = nonnegIntValue(fn, v, state, 0)
  dealloc(cast[pointer](state))

proc magic32For(ad: uint64): tuple[ok: bool, m: uint32, s: int32] =
  ## 32-bit magic for unsigned division by ad (ad >= 2): smallest
  ## shift s with M = ceil(2^(32+s)/ad) < 2^32 and error numerator
  ## e = M*ad - 2^(32+s) <= 2^s, which makes mulhi(u, M) >> s exact
  ## for all u <= 2^31 (error < 1/(2ad), fraction < 1 - 1/(2ad)).
  ## Returns ok=false when no such (M, s) exists below s=31.
  result = (false, 0'u32, 0'i32)
  if ad < 2:
    return
  for s in 0 ..< 31:
    let msb = 1'u64 shl uint(32 + s)
    let m = (msb + ad - 1) div ad
    if m >= 0x100000000'u64:
      continue
    let e = m * ad - msb
    if e <= (1'u64 shl uint(s)):
      return (true, uint32(m), int32(s))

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
    # Inc/dec peephole: add/subtract of constant 1 needs only a
    # boundary compare instead of the shift-pair range check
    # (both operands are int32-range by invariant, so the result
    # stays sign-extended unless it crosses the boundary).
    var incDec: int32 = 0
    if inst.op in {ioAddI, ioSubI}:
      let (cok2, cval2) = constInt32ValE(ctx.fn, inst.b)
      if cok2 and (cval2 == 1 or cval2 == -1):
        incDec = (if (inst.op == ioAddI) == (cval2 == 1): 1'i32 else: -1'i32)
    if incDec == 0:
      dynasm ctx.a:
        arch x64
        mov rcx, [rbp + bOff]
    case inst.op
    of ioAddI:
      if incDec == 1:
        dynasm ctx.a:
          arch x64
          cmp rax, 2147483647
          je fwd(failLbl)
          inc rax
      elif incDec == -1:
        dynasm ctx.a:
          arch x64
          cmp rax, -2147483648
          je fwd(failLbl)
          dec rax
      else:
        dynasm ctx.a:
          arch x64
          add rax, rcx
          mov rcx, rax
          `shl` rcx, 32
          `sar` rcx, 32
          cmp rax, rcx
          jne fwd(failLbl)
    of ioSubI:
      if incDec == 1:
        dynasm ctx.a:
          arch x64
          cmp rax, 2147483647
          je fwd(failLbl)
          inc rax
      elif incDec == -1:
        dynasm ctx.a:
          arch x64
          cmp rax, -2147483648
          je fwd(failLbl)
          dec rax
      else:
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
        let nnMod = inst.op == ioModI and dividendNonneg(ctx.fn, inst.a)
        let (m32ok, m32, s32) = magic32For(ad)
        if m32ok and nnMod:
          # 32-bit magic, nonnegative dividend.
          dynasm ctx.a:
            arch x64
            mov eax, eax
            mov r9d, eax
            mov ecx, m32
            mul ecx
            mov eax, edx
          if s32 > 0:
            dynasm ctx.a:
              arch x64
              `shr` eax, s32
          dynasm ctx.a:
            arch x64
            movabs rdx, ad
            imul rax, rdx
            sub r9, rax
            mov rax, r9
        elif nnMod:
          # Dividend provably >= 0: skip abs and sign fixup (and
          # the negative-zero remainder exit cannot trigger).
          dynasm ctx.a:
            arch x64
            mov r9, rax
            movabs rdx, magic
            mul rdx
            `shl` rdx, 1
            `shr` rax, 63
            `or` rax, rdx
            movabs rdx, ad
            imul rax, rdx
            sub r9, rax
            mov rax, r9
        else:
          if m32ok:
            dynasm ctx.a:
              arch x64
              mov r8, rax
              mov eax, eax
              test eax, eax
              jns fwd(mPos)
              neg eax
            ctx.a.localLabel(mPos)
            dynasm ctx.a:
              arch x64
              mov r9d, eax
              mov ecx, m32
              mul ecx
              mov eax, edx
            if s32 > 0:
              dynasm ctx.a:
                arch x64
                `shr` eax, s32
          else:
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
    var incDecA: int32 = 0
    if inst.op in {ioAddI, ioSubI}:
      let (cok3, cval3) = constInt32ValE(ctx.fn, inst.b)
      if cok3 and (cval3 == 1 or cval3 == -1):
        incDecA = (if (inst.op == ioAddI) == (cval3 == 1): 1'i32 else: -1'i32)
    if incDecA == 0:
      dynasm ctx.a:
        arch aarch64
        ldr x10, [x24, bOff]
    case inst.op
    of ioAddI:
      if incDecA == 1:
        armLoadImm64X13(ctx.a, 2147483647'u64)
        dynasm ctx.a:
          arch aarch64
          cmp x9, x13
          b.eq fwd(failLbl)
          add x11, x9, 1
          str x11, [x24, resOff]
      elif incDecA == -1:
        armLoadImm64X13(ctx.a, 0xffffffff80000000'u64)
        dynasm ctx.a:
          arch aarch64
          cmp x9, x13
          b.eq fwd(failLbl)
          sub x11, x9, 1
          str x11, [x24, resOff]
      else:
        dynasm ctx.a:
          arch aarch64
          add x11, x9, x10
          sxtw x12, w11
          cmp x11, x12
          b.ne fwd(failLbl)
          str x11, [x24, resOff]
    of ioSubI:
      if incDecA == 1:
        armLoadImm64X13(ctx.a, 2147483647'u64)
        dynasm ctx.a:
          arch aarch64
          cmp x9, x13
          b.eq fwd(failLbl)
          add x11, x9, 1
          str x11, [x24, resOff]
      elif incDecA == -1:
        armLoadImm64X13(ctx.a, 0xffffffff80000000'u64)
        dynasm ctx.a:
          arch aarch64
          cmp x9, x13
          b.eq fwd(failLbl)
          sub x11, x9, 1
          str x11, [x24, resOff]
      else:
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

proc emitIntCompare(ctx: var EmitCtx, inst: IrInst, fused: bool = false) =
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
    if not fused:
      dynasm ctx.a:
        arch x64
        `xor` edx, edx
    dynasm ctx.a:
      arch x64
      cmp rax, rcx
    if fused:
      return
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
    if fused:
      return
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

proc doubleCmpResultOnlyBranched(fn: ptr IrFunction, v: int32): bool =
  ## Whether double-compare result `v` is consumed solely by one branch
  ## and never materialized into a frame slot snapshot, so its compare
  ## emission may skip the set/store and leave the flags live.
  if v < 0 or int(v) >= int(fn.numValues):
    return false
  if fn.valConvHead.data[int(v)] != optNoValue:
    return false
  if liveValueUseCount(fn[], v) != 1:
    return false
  if fn.slotMap != nil and fn.frameSize > 0 and
      int(v) < fn.liveVal.len and fn.liveVal.data[int(v)] != 0'u8:
    # Snapshot rows are only built for snapshot-used pcs (guards,
    # calls, extension/barrier ops); a slotMap appearance at any
    # other pc never reaches a snapshot, so fusion stays safe.
    var hit = false
    let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
    for i in 0 ..< total:
      if fn.slotMap[i] == v:
        hit = true
        break
    if hit:
      let used = snapUsedSet(fn)
      let fs = int(fn.frameSize)
      let npc = min(int(fn.instrCount) + 1, snapUsedLenTls)
      for pc in 0 ..< npc:
        if used[pc]:
          for s in 0 ..< fs:
            if fn.slotMap[pc * fs + s] == v:
              return false
  true

proc inlineSkipsCmp(fn: ptr IrFunction, cmpIdx, branchIdx: int32): bool =
  ## True when the compare at `cmpIdx` sits inside an inlined body
  ## whose guard fallback jumps past the completing move to a
  ## branch at `branchIdx`: the fallback never executes the
  ## compare, so its flags are not live for a fused branch (the
  ## folded target value arrives via the fixup replay instead).
  for e in 0 ..< fn.inlineEnds.len:
    let en = fn.inlineEnds.data[e]
    if en.guardIdx < cmpIdx and cmpIdx < en.moveIdx and
        branchIdx > en.moveIdx:
      return true
  false

proc doubleCmpFusedAt(fn: ptr IrFunction, blkId: int32, pos: int,
    idx: int32): bool =
  ## Whether the double compare at block position `pos` can fuse with
  ## the branch immediately following it: no conversion emission, no
  ## inline-boundary jump, and no deferred entry-slot load intervenes
  ## between the compare's flag-setting instruction and the branch.
  let b = fn.blocks.data[int(blkId)]
  if pos < 0 or pos + 1 >= b.insts.len:
    return false
  let cmpInst = fn.insts.data[int(idx)]
  if cmpInst.op notin {ioEqD, ioNeD, ioLtD, ioLeD, ioGtD, ioGeD}:
    return false
  let nxt = fn.insts.data[int(b.insts.data[pos + 1])]
  if nxt.op notin {ioBranchFalse, ioBranchTrue}:
    return false
  if nxt.a != cmpInst.result:
    return false
  if not doubleCmpResultOnlyBranched(fn, cmpInst.result):
    return false
  if inlineSkipsCmp(fn, idx, b.insts.data[pos + 1]):
    return false
  for e in 0 ..< fn.inlineEnds.len:
    if fn.inlineEnds.data[e].moveIdx == idx:
      return false
  for q in pos + 1 ..< b.insts.len:
    if fn.insts.data[int(b.insts.data[q])].op == ioEntrySlot:
      return false
  true

proc intCmpFusedAt(fn: ptr IrFunction, blkId: int32, pos: int,
    idx: int32): bool =
  ## Int twin of doubleCmpFusedAt: whether the int compare at block
  ## position `pos` can skip its set/store and leave the flags live
  ## for the branch immediately following it. The branch side
  ## already consumes the flags (see the fusedOp path in branch
  ## emission); conditions mirror it exactly (non-entry block, no
  ## conversion chain) plus the double twin's sole-branch-use and
  ## snapshot-absence checks.
  let b = fn.blocks.data[int(blkId)]
  if blkId == fn.entryBlock or pos < 0 or pos + 1 >= b.insts.len:
    return false
  let cmpInst = fn.insts.data[int(idx)]
  if cmpInst.op notin {ioEqI, ioNeI, ioLtI, ioLeI, ioGtI, ioGeI}:
    return false
  let nxt = fn.insts.data[int(b.insts.data[pos + 1])]
  if nxt.op notin {ioBranchFalse, ioBranchTrue}:
    return false
  if nxt.a != cmpInst.result:
    return false
  if not doubleCmpResultOnlyBranched(fn, cmpInst.result):
    return false
  if inlineSkipsCmp(fn, idx, b.insts.data[pos + 1]):
    return false
  for e in 0 ..< fn.inlineEnds.len:
    if fn.inlineEnds.data[e].moveIdx == idx:
      return false
  for q in pos + 1 ..< b.insts.len:
    if fn.insts.data[int(b.insts.data[q])].op == ioEntrySlot:
      return false
  true

proc emitReturnBody(ctx: var EmitCtx, val: int32) =
  ## Emit the ioReturn exit sequence for SSA value `val` (shared by the
  ## ioReturn case and return-edge inlining in emitPhiEdgeCopies).
  let fn = ctx.fn
  let inOff = spillOff(val)
  var src: int32 = -1
  if val >= 0 and val < fn.numValues:
    if fn.valType.data[int(val)] == uint8(otDouble):
      src = val
    else:
      src = ctx.boxSrc[int(val)]
  # GPR int ABI return: otInt32 value (or ioBoxInt32 result) travels
  # in the int result register instead of xmm0.
  var abiIntRet = false
  var abiBoxIntRet = false
  if ctx.fastAbi == 1 and val >= 0 and int(val) < int(fn.numValues):
    if fn.valType.data[int(val)] == uint8(otInt32):
      abiIntRet = true
    else:
      let diR = defInstOf(fn, val)
      if diR >= 0 and fn.insts.data[int(diR)].op == ioBoxInt32:
        abiIntRet = true
        abiBoxIntRet = true
  if ctx.hasFastEntry:
    let normalLbl = ctx.newLabel("rtN")
    let fmOff = ctx.fastModeOff
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        cmp qword [rbp + fmOff], 0
        je fwd(normalLbl)
      if abiIntRet:
        if abiBoxIntRet:
          dynasm ctx.a:
            arch x64
            mov rax, [rbp + inOff]
            `shl` rax, 32
            `sar` rax, 32
            mov r10, rax
        else:
          dynasm ctx.a:
            arch x64
            mov r10, [rbp + inOff]
        dynasm ctx.a:
          arch x64
          `xor` eax, eax
          jmp fwd("optFEpi")
      elif src >= 0:
        loadDoubleToReg(ctx, src, 0)
        dynasm ctx.a:
          arch x64
          `xor` eax, eax
          jmp fwd("optFEpi")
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
          jmp fwd("optFEpi")
        ctx.a.localLabel(intLbl)
        dynasm ctx.a:
          arch x64
          `shl` rax, 32
          `sar` rax, 32
          cvtsi2sd xmm0, rax
          `xor` eax, eax
          jmp fwd("optFEpi")
        ctx.a.localLabel(failLbl)
        dynasm ctx.a:
          arch x64
          mov eax, 1
          jmp fwd("optFEpi")
    elif defined(arm64):
      dynasm ctx.a:
        arch aarch64
        ldr x9, [x24, fmOff]
        cbz x9, fwd(normalLbl)
      if abiIntRet:
        if abiBoxIntRet:
          dynasm ctx.a:
            arch aarch64
            ldr x9, [x24, inOff]
            sxtw x16, w9
        else:
          dynasm ctx.a:
            arch aarch64
            ldr x16, [x24, inOff]
        dynasm ctx.a:
          arch aarch64
          mov w0, 0
          b fwd("optFEpi")
      elif src >= 0:
        loadDoubleToReg(ctx, src, 0)
        dynasm ctx.a:
          arch aarch64
          mov w0, 0
          b fwd("optFEpi")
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
          b fwd("optFEpi")
        ctx.a.localLabel(failLbl)
        dynasm ctx.a:
          arch aarch64
          mov w0, 1
          b fwd("optFEpi")
    ctx.a.localLabel(normalLbl)
  when defined(amd64):
    if src >= 0:
      # Deferred box for a fast-entry return: box the source double
      # on demand for the regular entry path.
      loadDoubleToReg(ctx, src, 0)
      purifyNanInReg(ctx, 0)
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
      purifyNanInReg(ctx, 0)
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

proc mulPow2SkipOk(ctx: EmitCtx, blkId: int32, idx: int32,
    inst: IrInst): bool =
  ## Whether computing `inst` (mul/div by 2^-k of an otInt32-sourced
  ## double) can be skipped entirely: its only use is a fused
  ## ioGuardInt32D conversion (pow2MulIntSrc), no snapshot row
  ## outside the guard's resume pc (or later rows in this block,
  ## whose remaining instructions cannot deopt) reads its spill,
  ## and the guard fail path recomputes it cold for the snapshot.
  let fn = ctx.fn
  if inst.result < 0 or int(inst.result) >= int(fn.numValues):
    return false
  let (fk, srcVal) = pow2MulIntSrc(fn, inst.result)
  if fk <= 0 or srcVal < 0:
    return false
  var guardResume: int32 = -1
  var c = fn.valConvHead.data[int(inst.result)]
  var steps = 0
  while c != optNoValue and steps < 64:
    inc steps
    let ci = fn.insts.data[int(c)]
    if ci.op == ioGuardInt32D and ci.a == inst.result:
      guardResume = ci.resumePc
      break
    c = ci.nextConv
  if guardResume < 0:
    return false
  if liveValueUseCount(fn[], inst.result) != 1:
    return false
  let b = fn.blocks.data[int(blkId)]
  var pos = -1
  for ii in 0 ..< b.insts.len:
    if b.insts.data[ii] == idx:
      pos = ii
      break
  if pos < 0:
    return false
  for ii in pos + 1 ..< b.insts.len:
    let o = fn.insts.data[int(b.insts.data[ii])].op
    if o notin {ioJump, ioBranchFalse, ioBranchTrue, ioMove}:
      return false
  if fn.slotMap != nil and fn.frameSize > 0:
    let fs = int(fn.frameSize)
    let total = (int(fn.instrCount) + 1) * fs
    for i in 0 ..< total:
      if fn.slotMap[i] == inst.result:
        let pc = i div fs
        if int32(pc) == guardResume:
          continue
        if pc < int(b.startPc) or pc > int(b.endPc) or
            int32(pc) < guardResume:
          return false
  true

proc modEqZeroFusedAt(ctx: EmitCtx, blkId: int32, idx: int32,
    inst: IrInst): tuple[ok: bool, d: int32, eqIdx: int32] =
  ## Whether ioModI at (blkId, idx) fuses with the following
  ## ioEqI/ioNeI against constant zero and its branch: the fused
  ## emission computes the quotient and remainder in one sequence,
  ## stores both spills, and leaves EQ flags for the branch (a % d
  ## == 0 needs no -0.0 deopt: zero compares equal either way).
  ## Requires the branch to end the block, right after the compare.
  result = (false, 0'i32, -1'i32)
  let fn = ctx.fn
  if inst.op != ioModI or inst.result < 0:
    return
  let (dok, dval) = constInt32ValE(fn, inst.b)
  if not dok or dval == 0 or dval == 1 or dval == -1:
    return
  let b = fn.blocks.data[int(blkId)]
  var pos = -1
  for ii in 0 ..< b.insts.len:
    if b.insts.data[ii] == idx:
      pos = ii
      break
  if pos < 0 or pos + 2 != b.insts.len - 1:
    return
  let eqIdx = b.insts.data[pos + 1]
  let eq = fn.insts.data[int(eqIdx)]
  if eq.op notin {ioEqI, ioNeI}:
    return
  var zeroSide = optNoValue
  if eq.a == inst.result:
    zeroSide = eq.b
  elif eq.b == inst.result:
    zeroSide = eq.a
  else:
    return
  let (zok, zval) = constInt32ValE(fn, zeroSide)
  if not zok or zval != 0:
    return
  if liveValueUseCount(fn[], inst.result) != 1:
    return
  result = (true, dval, eqIdx)

proc emitModEqZeroFused(ctx: var EmitCtx, inst: IrInst, dval: int32,
    eqRes: int32, isEq: bool) =
  ## Fused ioModI + compare-against-zero: compute |q| by the same
  ## magic sequence as emitIntOp (amd64) or sdiv (arm64), derive the
  ## signed remainder and the equality bool, store both spills (so
  ## snapshot rows stay correct), and leave EQ flags from a final
  ## compare against zero for the branch. The generic mod path's
  ## negative-zero-remainder deopt is unneeded here: a zero
  ## remainder compares equal regardless of sign, and the int32
  ## remainder value materializes as plain 0.
  let aOff = spillOff(inst.a)
  let modResOff = spillOff(inst.result)
  let eqResOff = spillOff(eqRes)
  when defined(amd64):
    let ad = uint64(if dval < 0: -int64(dval) else: int64(dval))
    let magic = (9223372036854775808'u64 + ad - 1) div ad
    let mPos = ctx.newLabel("mFZ")
    let nnFused = dividendNonneg(ctx.fn, inst.a)
    let (m32ok, m32, s32) = magic32For(ad)
    if m32ok:
      if nnFused:
        dynasm ctx.a:
          arch x64
          mov eax, [rbp + aOff]
          mov r9d, eax
          mov ecx, m32
          mul ecx
          mov eax, edx
        if s32 > 0:
          dynasm ctx.a:
            arch x64
            `shr` eax, s32
      else:
        dynasm ctx.a:
          arch x64
          mov rax, [rbp + aOff]
          mov r8, rax
          mov eax, eax
          test eax, eax
          jns fwd(mPos)
          neg eax
        ctx.a.localLabel(mPos)
        dynasm ctx.a:
          arch x64
          mov r9d, eax
          mov ecx, m32
          mul ecx
          mov eax, edx
        if s32 > 0:
          dynasm ctx.a:
            arch x64
            `shr` eax, s32
      dynasm ctx.a:
        arch x64
        movabs rdx, ad
        imul rax, rdx
        mov rcx, r9
        `xor` edx, edx
        sub rcx, rax
    else:
      dynasm ctx.a:
        arch x64
        mov rax, [rbp + aOff]
      if not nnFused:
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
        movabs rdx, ad
        imul rax, rdx
        mov rcx, r9
        `xor` edx, edx
        sub rcx, rax
    if isEq:
      dynasm ctx.a:
        arch x64
        sete dl
    else:
      dynasm ctx.a:
        arch x64
        setne dl
    if nnFused:
      dynasm ctx.a:
        arch x64
        cmp rcx, 0
        mov [rbp + modResOff], rcx
        mov [rbp + eqResOff], rdx
    else:
      dynasm ctx.a:
        arch x64
        mov rax, rcx
        neg rax
        test r8, r8
        cmovl rcx, rax
        cmp rcx, 0
        mov [rbp + modResOff], rcx
        mov [rbp + eqResOff], rdx
  elif defined(arm64):
    let bOff = spillOff(inst.b)
    dynasm ctx.a:
      arch aarch64
      ldr x9, [x24, aOff]
      ldr x10, [x24, bOff]
      sdiv x11, x9, x10
      msub x11, x10, x11, x9
      cmp x11, 0
    if isEq:
      dynasm ctx.a:
        arch aarch64
        cset w12, eq
    else:
      dynasm ctx.a:
        arch aarch64
        cset w12, ne
    dynasm ctx.a:
      arch aarch64
      str x11, [x24, modResOff]
      str x12, [x24, eqResOff]

proc entryParamIsInt(fn: ptr IrFunction, slot: int): bool =
  ## True when entry slot `slot`'s chain head is a live
  ## ioGuardInt32 (int-kind parameter under the fast-entry ABI).
  if slot < 0 or slot >= fn.entrySlots.len:
    return false
  let ev = fn.entrySlots.data[slot]
  if ev < 0 or int(ev) >= int(fn.numValues):
    return false
  let h = fn.valConvHead.data[int(ev)]
  if h == optNoValue or int(h) >= fn.insts.len:
    return false
  let hc = fn.insts.data[int(h)]
  hc.op == ioGuardInt32 and hc.result >= 0 and
    int(hc.result) < fn.liveVal.len and
    fn.liveVal.data[int(hc.result)] != 0'u8

proc emitLoadIntArgReg(ctx: var EmitCtx, ord: int32, off: int) =
  ## Load int fast-arg ordinal `ord` (0..3) from spill offset.
  when defined(amd64):
    case ord
    of 0:
      dynasm ctx.a:
        arch x64
        mov r8, [rbp + off]
    of 1:
      dynasm ctx.a:
        arch x64
        mov r9, [rbp + off]
    of 2:
      dynasm ctx.a:
        arch x64
        mov r10, [rbp + off]
    of 3:
      dynasm ctx.a:
        arch x64
        mov r11, [rbp + off]
    else:
      ctx.failed = true
  elif defined(arm64):
    case ord
    of 0:
      dynasm ctx.a:
        arch aarch64
        ldr x12, [x24, off]
    of 1:
      dynasm ctx.a:
        arch aarch64
        ldr x13, [x24, off]
    of 2:
      dynasm ctx.a:
        arch aarch64
        ldr x14, [x24, off]
    of 3:
      dynasm ctx.a:
        arch aarch64
        ldr x15, [x24, off]
    else:
      ctx.failed = true

proc emitStoreIntArgReg(ctx: var EmitCtx, ord: int32, off: int) =
  ## Store int fast-arg ordinal `ord` (0..3) to spill offset.
  when defined(amd64):
    case ord
    of 0:
      dynasm ctx.a:
        arch x64
        mov [rbp + off], r8
    of 1:
      dynasm ctx.a:
        arch x64
        mov [rbp + off], r9
    of 2:
      dynasm ctx.a:
        arch x64
        mov [rbp + off], r10
    of 3:
      dynasm ctx.a:
        arch x64
        mov [rbp + off], r11
    else:
      ctx.failed = true
  elif defined(arm64):
    case ord
    of 0:
      dynasm ctx.a:
        arch aarch64
        str x12, [x24, off]
    of 1:
      dynasm ctx.a:
        arch aarch64
        str x13, [x24, off]
    of 2:
      dynasm ctx.a:
        arch aarch64
        str x14, [x24, off]
    of 3:
      dynasm ctx.a:
        arch aarch64
        str x15, [x24, off]
    else:
      ctx.failed = true

proc emitSingleInst(ctx: var EmitCtx, blkId: int32, idx: int32) =
  let fn = ctx.fn
  let inst = fn.insts.data[int(idx)]
  let res = inst.result
  let resOff = spillOff(res)
  # Ops that can run other code or store globals invalidate the
  # same-block fast-entry chase cache (ioCall resets/refills its
  # own cache inside its case below).
  if inst.op in {ioHostCall, ioInlineGuard, ioStoreGlobal,
      ioExtensionCall, ioPropSet, ioStoreCapture, ioNewFunction,
      ioNewEnvScope, ioDefineAccessor, ioThrow}:
    ctx.fastChaseReady = false
    ctx.fastChaseSlot = -1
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
    # are never register-allocated). Skipped entirely when the
    # value is dead (no live use, conversion chain, or snapshot).
    var deadEntryVal = false
    if res >= 0 and int(res) < int(fn.numValues) and
        fn.valConvHead.data[int(res)] == optNoValue and
        liveValueUseCount(fn[], res) == 0:
      deadEntryVal = true
      if fn.slotMap != nil and fn.frameSize > 0:
        let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
        for i in 0 ..< total:
          if fn.slotMap[i] == res:
            deadEntryVal = false
            break
    if deadEntryVal:
      discard
    else:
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
  of ioIntToDouble, ioUIntToDouble:
    emitIntToDouble(ctx, inst)
  of ioIntToBool:
    emitIntToBool(ctx, inst)
  of ioUIntToInt32:
    emitUIntToInt32(ctx, inst)
  of ioIntToUInt32:
    emitIntToUInt32(ctx, inst)
  of ioUShrI:
    emitUShrI(ctx, inst)
  of ioBoxDouble, ioBoxBool, ioBoxInt32, ioBoxUInt32:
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
    # Snapshot the allocated doubles live across this guard. The
    # dynamic fallback spills and reloads exactly this set:
    # classifying by global inst index instead misjudges inlined-body
    # values (callee insts predate the guard), letting stale body temps
    # clobber live registers or shared coalesced spill slots on the
    # mismatch path. Membership keys off the block's event positions
    # (prepareBlockRegs): defined before the guard's event and last
    # used at or after it (or live out of the block). Pinned loop
    # phis active in this block ride along even though their defPos
    # is -1 here (defined in the header block): they hold registers
    # across the whole loop, and the dynamic call clobbers the
    # volatile ones.
    var preVals: array[24, int32]
    var preRegs: array[24, int32]
    var preCount: int32 = 0
    let guardEventPos = if ctx.guardEventPos != nil:
        ctx.guardEventPos[int(idx)] else: -1
    if guardEventPos >= 0 and ctx.defPos != nil and ctx.lastUse != nil:
      let nb = int(fn.blocks.len)
      for v in 0 ..< int(fn.numValues):
        let vr = valRegOf(ctx, int32(v))
        if vr < 0 or fn.valType.data[v] != uint8(otDouble):
          continue
        var pinned = false
        if ctx.pinMask != nil and int(blkId) >= 0 and int(blkId) < nb:
          for pi in 0 ..< ctx.pinCount:
            if ctx.pinVals[int(pi)] == int32(v) and
                ctx.pinMask[int(pi) * nb + int(blkId)]:
              pinned = true
              break
        let defPos = ctx.defPos[v]
        if not pinned and (defPos < 0 or defPos >= guardEventPos):
          continue
        if not liveOutHas(fn[], blkId, int32(v)) and
            ctx.lastUse[v] < guardEventPos:
          continue
        if preCount < 24:
          preVals[int(preCount)] = int32(v)
          preRegs[int(preCount)] = int32(vr)
          inc preCount
    ctx.inlineStack[ctx.inlineDepth] =
      (endPos, idx, dynLbl, doneLbl, preVals, preRegs, preCount)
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
    if inst.op in {ioMulD, ioDivD} and
        mulPow2SkipOk(ctx, blkId, idx, inst):
      # Skipped: the fused ioGuardInt32D conversion recomputes this
      # multiply cold on its fail path for the snapshot spill.
      ctx.skipMulResult = inst.result
      ctx.skipMulOp = inst.op
      ctx.skipMulA = inst.a
      ctx.skipMulB = inst.b
    else:
      emitBinaryDoubleOp(ctx, inst)
  of ioModD:
    emitModDouble(ctx, inst)
  of ioBitAnd, ioBitOr, ioBitXor, ioShl, ioShr, ioUShr, ioBitNot:
    emitBitwiseDoubleOp(ctx, inst)
  of ioAddI, ioSubI, ioMulI, ioDivI, ioModI, ioBitAndI, ioBitOrI,
      ioBitXorI, ioShlI, ioShrI, ioBitNotI:
    if inst.op == ioModI:
      let (fok, fd, feq) = modEqZeroFusedAt(ctx, blkId, idx, inst)
      if fok:
        let eqInst = fn.insts.data[int(feq)]
        emitModEqZeroFused(ctx, inst, fd, eqInst.result,
          eqInst.op == ioEqI)
        ctx.fusedModEqIdx = feq
        when defined(features.vancode.jitLog):
          stderr.writeLine("opt modeq fused d=" & $fd & " blk=" & $blkId)
      else:
        emitIntOp(ctx, inst)
    else:
      emitIntOp(ctx, inst)
  of ioEqI, ioNeI, ioLtI, ioLeI, ioGtI, ioGeI:
    if idx == ctx.fusedModEqIdx:
      # Compare already fused into the preceding ioModI emission;
      # its flags are live for the branch.
      ctx.fusedModEqIdx = -1
      return
    # Fused with the following branch: leave the compare flags live
    # for the branch emission (no set/store of the bool result).
    var fusedCmp = false
    block:
      let b = fn.blocks.data[int(blkId)]
      var pos = -1
      for ii in 0 ..< b.insts.len:
        if b.insts.data[ii] == idx:
          pos = ii
          break
      if pos >= 0:
        fusedCmp = intCmpFusedAt(fn, blkId, pos, idx)
    emitIntCompare(ctx, inst, fusedCmp)
  of ioCompareGen:
    emitCompareGenOp(ctx, idx, inst)
  of ioEqD, ioNeD, ioLtD, ioLeD, ioGtD, ioGeD:
    # Fused with the following branch: leave the compare flags live
    # for the branch emission (no set/store of the bool result).
    var fusedCmp = false
    block:
      let b = fn.blocks.data[int(blkId)]
      var pos = -1
      for ii in 0 ..< b.insts.len:
        if b.insts.data[ii] == idx:
          pos = ii
          break
      if pos >= 0:
        fusedCmp = doubleCmpFusedAt(fn, blkId, pos, idx)
    loadTwoDoubles(ctx, inst.a, inst.b)
    if fusedCmp:
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          ucomisd xmm0, xmm1
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          fcmp d0, d1
    elif defined(amd64):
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
    # Any call invalidates the chase cache; a qualifying self call
    # below refills it for later sites in this block. Save first so
    # this site can still consume the earlier fill.
    let chaseReadySaved = ctx.fastChaseReady
    let chaseSlotSaved = ctx.fastChaseSlot
    ctx.fastChaseReady = false
    ctx.fastChaseSlot = -1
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
    let unboxedResult = ctx.hasFastEntry and isSelf and
      not ctx.tailCall[int(idx)] and res >= 0 and
      int(res) < int(fn.numValues) and
      fn.valType.data[int(res)] in {uint8(otDouble), uint8(otInt32)}
    let calleeVal = inst.a
    let hasGuard = calleeVal >= 0 and int(calleeVal) < fn.numValues
    var chaseSlot: int32 = -1
    if hasGuard:
      let cdChase = defInstOf(fn, calleeVal)
      if cdChase >= 0 and
          fn.insts.data[int(cdChase)].op == ioLoadGlobal:
        chaseSlot = int32(fn.insts.data[int(cdChase)].imm)
    let chaseHit = ctx.hasFastEntry and isSelf and
      not ctx.tailCall[int(idx)] and chaseReadySaved and
      chaseSlot >= 0 and chaseSlot == chaseSlotSaved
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
        let bitsHit = ctx.chaseBitsReady and
          ctx.chaseBitsVal == cast[uint64](calleeBits)
        when defined(amd64):
          if bitsHit:
            dynasm ctx.a:
              arch x64
              mov rax, [rbp + calleeOff]
              cmp rax, [rbp + ctx.chaseBitsOff]
              jne fwd(dynLbl)
          else:
            dynasm ctx.a:
              arch x64
              mov rax, [rbp + calleeOff]
              movabs rcx, calleeBits
              mov [rbp + ctx.chaseBitsOff], rcx
              cmp rax, rcx
              jne fwd(dynLbl)
            ctx.chaseBitsReady = true
            ctx.chaseBitsVal = cast[uint64](calleeBits)
        elif defined(arm64):
          if bitsHit:
            dynasm ctx.a:
              arch aarch64
              ldr x9, [x24, calleeOff]
              ldr x10, [x24, ctx.chaseBitsOff]
              cmp x9, x10
              b.ne fwd(dynLbl)
          else:
            dynasm ctx.a:
              arch aarch64
              ldr x9, [x24, calleeOff]
            armLoadImm64X10(ctx.a, target.calleeBits)
            dynasm ctx.a:
              arch aarch64
              str x10, [x24, ctx.chaseBitsOff]
              cmp x9, x10
              b.ne fwd(dynLbl)
            ctx.chaseBitsReady = true
            ctx.chaseBitsVal = cast[uint64](calleeBits)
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
    # Stack-depth guard: past the runtime floor, learned direct
    # calls (fast-entry self-calls included) take the dynamic
    # helper path below, whose invokeCompiled declines to
    # interpreted execution so the depth guard can unwind as a
    # catchable throw instead of overflowing the OS stack.
    when defined(amd64):
      dynasm ctx.a:
        arch x64
        mov r11, [r13 + offExecRt]
        mov r11, [r11 + offRtStackLimit]
        cmp rsp, r11
        jb fwd(dynLbl)
    elif defined(arm64):
      let stkDirectLbl = ctx.newLabel("stkDirect")
      dynasm ctx.a:
        arch aarch64
        ldr x10, [x21, offExecRt]
        ldr x10, [x10, offRtStackLimit]
        mov x9, sp
        cmp x9, x10
        b.cs fwd(stkDirectLbl)
        b fwd(dynLbl)
      ctx.a.localLabel(stkDirectLbl)
    if ctx.hasFastEntry and isSelf:
      # Fast-entry bodies are allocation-free by analysis (no host,
      # storage, string, array, property, capture, or handler ops), so
      # no GC safepoint can occur across the call; skip root push/pop.
      var intOrdCall: int32 = 0
      for i in 0 ..< argc:
        let v = fn.callArgs.data[argOff + i]
        if v < 0 or int(v) >= fn.numValues:
          ctx.failed = true
          return
        let src = ctx.boxSrc[int(v)]
        let intSrc = if src >= 0: -1'i32 else: fastArgIntSrc(fn, v)
        if src >= 0:
          loadDoubleToReg(ctx, src, i)
        elif intSrc >= 0 and ctx.fastAbi == 1:
          # GPR int ABI: pass the sign-extended spill in the next
          # int argument register (ordinal among int args).
          emitLoadIntArgReg(ctx, intOrdCall, spillOff(intSrc))
          inc intOrdCall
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
        let fastFailLbl = ctx.newLabel("fcF")
        # The callee returns the status in eax/w0 and the raw double
        # result in xmm0/d0. Test the status register directly (the
        # deopt path exits and never falls through here), so the
        # scratch/status spill round-trips are not needed on the hot
        # path: xmm0 stays live across the test into the result store.
        when defined(amd64):
          let expAbi = ctx.fastAbi
          # Same-block chase cache: a verified entry pointer from
          # an earlier site in this block (nonzero scratch) skips
          # the optCode/ABI chase. The identity guard above still
          # ran, and dynamic-call returns zero the scratch, so a
          # stale pointer can only be used when this activation's
          # own earlier fast call verified it for this caller.
          var chaseCallLbl = ctx.newLabel("fcCC")
          if chaseHit:
            dynasm ctx.a:
              arch x64
              mov rax, [rbp + ctx.chaseEntryOff]
              test rax, rax
              jnz fwd(chaseCallLbl)
          dynasm ctx.a:
            arch x64
            mov rax, [r12 + offCodeOptCode]
            test rax, rax
            jz fwd(fastFailLbl)
            mov ecx, [rax + offJitCodeFastEntryAbi]
            cmp ecx, expAbi
            jne fwd(fastFailLbl)
            mov rax, [rax + offJitCodeFastEntry]
            test rax, rax
            jz fwd(fastFailLbl)
          if chaseSlot >= 0:
            dynasm ctx.a:
              arch x64
              mov [rbp + ctx.chaseEntryOff], rax
            ctx.fastChaseReady = true
            ctx.fastChaseSlot = chaseSlot
          ctx.a.localLabel(chaseCallLbl)
          dynasm ctx.a:
            arch x64
            call rax
            test eax, eax
            jz fwd(okLbl)
          emitDeopt(ctx, inst.pc)
          ctx.a.localLabel(okLbl)
          if unboxedResult and ctx.fastAbi == 1 and
              fn.valType.data[int(res)] == uint8(otInt32):
            dynasm ctx.a:
              arch x64
              mov [rbp + resOff], r10
          elif unboxedResult and
              fn.valType.data[int(res)] == uint8(otInt32):
            # Guarded int result: convert with the ioGuardInt32D
            # checks (a recompiled double-typed callee could
            # return a non-integral double here).
            let iFail = ctx.newLabel("fcIF")
            let iDone = ctx.newLabel("fcID")
            dynasm ctx.a:
              arch x64
              cvttsd2si rax, xmm0
              cvtsi2sd xmm1, rax
              ucomisd xmm0, xmm1
              jp fwd(iFail)
              jne fwd(iFail)
              mov rcx, rax
              `shl` rcx, 32
              `sar` rcx, 32
              cmp rax, rcx
              jne fwd(iFail)
              mov [rbp + resOff], rax
              jmp fwd(iDone)
            ctx.a.localLabel(iFail)
            emitDeopt(ctx, inst.pc)
            ctx.a.localLabel(iDone)
          elif unboxedResult:
            storeDoubleFromReg(ctx, res, 0)
          else:
            let dOff = cast[int64](optDoubleOffsetU)
            purifyNanInReg(ctx, 0)
            dynasm ctx.a:
              arch x64
              movq rax, xmm0
              movabs rcx, dOff
              add rax, rcx
              mov [rbp + resOff], rax
        elif defined(arm64):
          let expAbi = ctx.fastAbi
          var chaseCallLblA = ctx.newLabel("fcCA")
          var chaseFullLblA = ctx.newLabel("fcCF")
          if chaseHit:
            dynasm ctx.a:
              arch aarch64
              ldr x13, [x24, ctx.chaseEntryOff]
              cbz x13, fwd(chaseFullLblA)
              b fwd(chaseCallLblA)
            ctx.a.localLabel(chaseFullLblA)
          dynasm ctx.a:
            arch aarch64
            ldr x13, [x20, offCodeOptCode]
            cbz x13, fwd(fastFailLbl)
            ldr w9, [x13, offJitCodeFastEntryAbi]
            cmp w9, expAbi
            b.ne fwd(fastFailLbl)
            ldr x13, [x13, offJitCodeFastEntry]
            cbz x13, fwd(fastFailLbl)
          if chaseSlot >= 0:
            dynasm ctx.a:
              arch aarch64
              str x13, [x24, ctx.chaseEntryOff]
            ctx.fastChaseReady = true
            ctx.fastChaseSlot = chaseSlot
          ctx.a.localLabel(chaseCallLblA)
          dynasm ctx.a:
            arch aarch64
            blr x13
            cbz w0, fwd(okLbl)
          emitDeopt(ctx, inst.pc)
          ctx.a.localLabel(okLbl)
          if unboxedResult and ctx.fastAbi == 1 and
              fn.valType.data[int(res)] == uint8(otInt32):
            dynasm ctx.a:
              arch aarch64
              str x16, [x24, resOff]
          elif unboxedResult and
              fn.valType.data[int(res)] == uint8(otInt32):
            let iFail = ctx.newLabel("fcIF")
            let iDone = ctx.newLabel("fcID")
            dynasm ctx.a:
              arch aarch64
              fcvtzs x9, d0
              scvtf d1, x9
              fcmp d0, d1
              b.vs fwd(iFail)
              b.ne fwd(iFail)
              sxtw x10, w9
              cmp x9, x10
              b.ne fwd(iFail)
              str x9, [x24, resOff]
              b fwd(iDone)
            ctx.a.localLabel(iFail)
            emitDeopt(ctx, inst.pc)
            ctx.a.localLabel(iDone)
          elif unboxedResult:
            storeDoubleFromReg(ctx, res, 0)
          else:
            purifyNanInReg(ctx, 0)
            dynasm ctx.a:
              arch aarch64
              fmov x9, d0
            armLoadImm64X10(ctx.a, optDoubleOffsetU)
            dynasm ctx.a:
              arch aarch64
              add x9, x9, x10
              str x9, [x24, resOff]
        when defined(amd64):
          dynasm ctx.a:
            arch x64
            jmp fwd(finishLbl)
        elif defined(arm64):
          dynasm ctx.a:
            arch aarch64
            b fwd(finishLbl)
        ctx.a.localLabel(fastFailLbl)
        if unboxedResult:
          emitDeopt(ctx, inst.pc)
        else:
          let fastMissNormal = ctx.newLabel("fcFN")
          when defined(amd64):
            dynasm ctx.a:
              arch x64
              cmp qword [rbp + ctx.fastModeOff], 0
              je fwd(fastMissNormal)
          elif defined(arm64):
            dynasm ctx.a:
              arch aarch64
              ldr x9, [x24, ctx.fastModeOff]
              cbz x9, fwd(fastMissNormal)
          emitFastStatusReturn(ctx)
          ctx.a.localLabel(fastMissNormal)
          if chaseSlot >= 0:
            let dynDone1 = ctx.newLabel("cCD")
            emitDynamicCall(ctx, inst, dynDone1, idx)
            ctx.a.localLabel(dynDone1)
            when defined(amd64):
              dynasm ctx.a:
                arch x64
                mov qword [rbp + ctx.chaseEntryOff], 0
                jmp fwd(finishLbl)
            elif defined(arm64):
              dynasm ctx.a:
                arch aarch64
                str xzr, [x24, ctx.chaseEntryOff]
                b fwd(finishLbl)
          else:
            emitDynamicCall(ctx, inst, finishLbl, idx)
        if not hasGuard:
          ctx.a.localLabel(finishLbl)
      if hasGuard:
        ctx.a.localLabel(dynLbl)
        if unboxedResult:
          emitDeopt(ctx, inst.pc)
        else:
          let fastDynNormal = ctx.newLabel("fcDN")
          when defined(amd64):
            dynasm ctx.a:
              arch x64
              cmp qword [rbp + ctx.fastModeOff], 0
              je fwd(fastDynNormal)
          elif defined(arm64):
            dynasm ctx.a:
              arch aarch64
              ldr x9, [x24, ctx.fastModeOff]
              cbz x9, fwd(fastDynNormal)
          emitFastStatusReturn(ctx)
          ctx.a.localLabel(fastDynNormal)
          if chaseSlot >= 0:
            let dynDone2 = ctx.newLabel("cCD")
            emitDynamicCall(ctx, inst, dynDone2, idx)
            ctx.a.localLabel(dynDone2)
            when defined(amd64):
              dynasm ctx.a:
                arch x64
                mov qword [rbp + ctx.chaseEntryOff], 0
                jmp fwd(finishLbl)
            elif defined(arm64):
              dynasm ctx.a:
                arch aarch64
                str xzr, [x24, ctx.chaseEntryOff]
                b fwd(finishLbl)
          else:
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
      if tr < 0:
        armFmovXFromD(ctx.a, 9, 0)
        dynasm ctx.a:
          arch aarch64
          str x9, [x24, resOff]
  of ioReturn:
    emitReturnBody(ctx, inst.a)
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
            fn.valConvHead.data[int(prev.result)] == optNoValue and
            not inlineSkipsCmp(fn, blk.insts.data[pos - 1], idx):
          fusedOp = prev.op
    # Fusion: double compare immediately before this branch left its
    # flags live (see the compare emission); branch on them directly.
    var fusedDOp = ioNop
    if inst.a >= 0 and inst.a < fn.numValues:
      var pos = -1
      for ii in 0 ..< blk.insts.len:
        if blk.insts.data[ii] == idx:
          pos = ii
          break
      if pos > 0 and
          doubleCmpFusedAt(fn, blkId, pos - 1, blk.insts.data[pos - 1]):
        fusedDOp = fn.insts.data[int(blk.insts.data[pos - 1])].op
    if fusedDOp != ioNop:
      let branchTrueD = inst.op == ioBranchTrue
      # NaN: unordered flags (ZF=PF=CF=1 amd64, V=1 arm64); only ioNeD
      # is true. Guard the ordered predicate with a NaN jump.
      let nanTaken = (fusedDOp == ioNeD) == branchTrueD
      when defined(amd64):
        if nanTaken:
          dynasm ctx.a:
            arch x64
            jp fwd(takenLbl)
        else:
          let skipLbl = ctx.newLabel("brDS")
          dynasm ctx.a:
            arch x64
            jp fwd(skipLbl)
          case fusedDOp
          of ioEqD:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                je fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                jne fwd(takenLbl)
          of ioNeD:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                jne fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                je fwd(takenLbl)
          of ioLtD:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                jb fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                jae fwd(takenLbl)
          of ioLeD:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                jbe fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                ja fwd(takenLbl)
          of ioGtD:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                ja fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                jbe fwd(takenLbl)
          else:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                jae fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                jb fwd(takenLbl)
          ctx.a.localLabel(skipLbl)
          discard
        if nanTaken:
          case fusedDOp
          of ioEqD:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                je fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                jne fwd(takenLbl)
          of ioNeD:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                jne fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                je fwd(takenLbl)
          of ioLtD:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                jb fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                jae fwd(takenLbl)
          of ioLeD:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                jbe fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                ja fwd(takenLbl)
          of ioGtD:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                ja fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                jbe fwd(takenLbl)
          else:
            if branchTrueD:
              dynasm ctx.a:
                arch x64
                jae fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch x64
                jb fwd(takenLbl)
      elif defined(arm64):
        if nanTaken:
          dynasm ctx.a:
            arch aarch64
            b.vs fwd(takenLbl)
        else:
          let skipLbl = ctx.newLabel("brDS")
          dynasm ctx.a:
            arch aarch64
            b.vs fwd(skipLbl)
          case fusedDOp
          of ioEqD:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.eq fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.ne fwd(takenLbl)
          of ioNeD:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.ne fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.eq fwd(takenLbl)
          of ioLtD:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.lt fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.ge fwd(takenLbl)
          of ioLeD:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.le fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.gt fwd(takenLbl)
          of ioGtD:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.gt fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.le fwd(takenLbl)
          else:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.ge fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.lt fwd(takenLbl)
          ctx.a.localLabel(skipLbl)
          discard
        if nanTaken:
          case fusedDOp
          of ioEqD:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.eq fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.ne fwd(takenLbl)
          of ioNeD:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.ne fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.eq fwd(takenLbl)
          of ioLtD:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.lt fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.ge fwd(takenLbl)
          of ioLeD:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.le fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.gt fwd(takenLbl)
          of ioGtD:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.gt fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.le fwd(takenLbl)
          else:
            if branchTrueD:
              dynasm ctx.a:
                arch aarch64
                b.ge fwd(takenLbl)
            else:
              dynasm ctx.a:
                arch aarch64
                b.lt fwd(takenLbl)
    elif fusedOp != ioNop:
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
  if idx == ctx.fusedAppendIdx:
    return
  let inst = ctx.fn.insts.data[int(idx)]
  if tryEmitFusedAppend(ctx, blkId, idx):
    return
  emitSingleInst(ctx, blkId, idx)
  when defined(features.vancode.jitLog):
    if ctx.failed:
      stderr.writeLine("opt emit fail inst blk=" & $blkId & " idx=" & $idx &
        " op=" & $inst.op)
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
  # Promoted globals encode slot as 0x80000000 | globalIndex:
  # load from the module globals array instead of frame slots.
  let fromGlobal = slot >= 0x80000000
  let slotOff = (if fromGlobal: slot - 0x80000000 else: slot) * 8
  let outOff = spillOff(valueId)
  if typ == uint8(otTagged):
    when defined(amd64):
      if fromGlobal:
        dynasm ctx.a:
          arch x64
          mov rcx, [r12 + offCodeModule]
          mov rcx, [rcx + offModuleGlobals]
          mov rax, [rcx + slotOff]
          mov [rbp + outOff], rax
      else:
        dynasm ctx.a:
          arch x64
          mov rax, [rbx + slotOff]
          mov [rbp + outOff], rax
    elif defined(arm64):
      if fromGlobal:
        dynasm ctx.a:
          arch aarch64
          ldr x9, [x20, offCodeModule]
          ldr x9, [x9, offModuleGlobals]
          ldr x9, [x9, slotOff]
          str x9, [x24, outOff]
      else:
        dynasm ctx.a:
          arch aarch64
          ldr x9, [x19, slotOff]
          str x9, [x24, outOff]
  else:
    let tmpOff = ctx.hostOutBase
    when defined(amd64):
      if fromGlobal:
        dynasm ctx.a:
          arch x64
          mov rcx, [r12 + offCodeModule]
          mov rcx, [rcx + offModuleGlobals]
          mov rax, [rcx + slotOff]
          mov [rbp + tmpOff], rax
      else:
        dynasm ctx.a:
          arch x64
          mov rax, [rbx + slotOff]
          mov [rbp + tmpOff], rax
    elif defined(arm64):
      if fromGlobal:
        dynasm ctx.a:
          arch aarch64
          ldr x9, [x20, offCodeModule]
          ldr x9, [x9, offModuleGlobals]
          ldr x9, [x9, slotOff]
          str x9, [x24, tmpOff]
      else:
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
    elif typ == uint8(otUInt32):
      var gi = IrInst(op: ioGuardUInt32, result: valueId, a: scratchId,
        pc: 0, resumePc: 0)
      emitGuardUInt32(ctx, gi, true, failLbl)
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
        if op == ioConst or op == ioEntrySlot or op == ioEntryValue or
            op == ioLoadGlobal:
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
      elif inst.op == ioLoadGlobal:
        # Hoisted loop-guard cell load (hoistLoopGuardLoads): reload
        # the cell from the module globals array into the spill.
        let gsl = int32(inst.imm)
        let outOff = spillOff(v)
        when defined(amd64):
          dynasm ctx.a:
            arch x64
            mov rax, [r12 + offCodeModule]
            mov rax, [rax + offModuleGlobals]
            mov ecx, gsl
            mov rax, [rax + rcx*8]
            mov [rbp + outOff], rax
        elif defined(arm64):
          dynasm ctx.a:
            arch aarch64
            ldr x9, [x20, offCodeModule]
            ldr x9, [x9, offModuleGlobals]
            mov x10, gsl
            ldr x9, [x9, x10, lsl, 3]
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
        conv.op == ioGuardInt32 or conv.op == ioGuardInt32D or
        conv.op == ioGuardUInt32 or conv.op == ioGuardUInt32D) and
        conv.resumePc >= 0 and conv.resumePc <= int32(fn.instrCount):
      used[int(conv.resumePc)] = true
    if conv.result >= 0:
      markSnapshotUsedPcs(fn, used, conv.result)
    c = conv.nextConv

proc snapUsedSet(fn: ptr IrFunction): ptr UncheckedArray[bool] =
  ## Snapshot-used pc set for `fn`, mirroring the marking in
  ## emitOptimized's snapshot build (loop headers over-approximated
  ## to any function with a call site). Cached per compile in
  ## threadvar storage; cleared at emitOptimized entry/exit.
  let npc = int(fn.instrCount) + 1
  if snapUsedTls != nil and snapUsedFnTls == cast[pointer](fn) and
      snapUsedLenTls == npc:
    return snapUsedTls
  if snapUsedTls != nil:
    dealloc(cast[pointer](snapUsedTls))
    snapUsedTls = nil
    snapUsedFnTls = nil
    snapUsedLenTls = 0
  let used = cast[ptr UncheckedArray[bool]](alloc0(max(npc, 1) *
    sizeof(bool)))
  if used == nil:
    return nil
  var hasAnyCall = false
  for i in 0 ..< fn.insts.len:
    if fn.insts.data[i].op == ioCall:
      hasAnyCall = true
      break
  let instrCountI = int(fn.instrCount)
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    if hasAnyCall and bi != 0 and b.isLoopHeader and
        b.startPc >= 0 and int(b.startPc) <= instrCountI:
      used[int(b.startPc)] = true
    for ii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[ii])]
      if inst.op == ioGuardValue and inst.resumePc >= 0 and
          inst.resumePc <= instrCountI:
        used[int(inst.resumePc)] = true
      if inst.op == ioHostCall and inst.pc >= 0 and
          inst.pc <= instrCountI:
        used[int(inst.pc)] = true
      if inst.op in {ioCall, ioInlineGuard} and inst.pc >= 0 and
          inst.pc <= instrCountI:
        used[int(inst.pc)] = true
      if inst.op in {ioGetLength, ioStringConcat, ioStringIndex,
          ioStringCharCodeAt, ioArrayGet, ioArraySet, ioPropGet, ioPropSet,
          ioDefineAccessor, ioExtensionCall,
          ioNewArray, ioNewObject, ioNewFunction, ioNewEnvScope,
          ioLoadCapture, ioStoreCapture, ioThrow, ioBarrierDeopt,
          ioBuilderNew, ioBuilderAppend, ioBuilderFreeze} and
          inst.pc >= 0 and inst.pc <= instrCountI:
        used[int(inst.pc)] = true
      if inst.op in {ioBitAnd, ioBitOr, ioBitXor, ioShl, ioShr, ioUShr,
          ioBitNot, ioAddI, ioSubI, ioMulI, ioDivI, ioModI, ioBitAndI,
          ioBitOrI, ioBitXorI, ioShlI, ioShrI, ioBitNotI,
          ioCompareGen} and inst.pc >= 0 and inst.pc <= instrCountI:
        used[int(inst.pc)] = true
      if inst.result >= 0:
        markSnapshotUsedPcs(fn, used, inst.result)
  snapUsedTls = used
  snapUsedFnTls = cast[pointer](fn)
  snapUsedLenTls = npc
  result = used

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
    crossBlock: ptr UncheckedArray[bool], value: int32,
    deferBox: ptr UncheckedArray[bool] = nil) =
  if value < 0:
    return
  var c = fn.valConvHead.data[int(value)]
  while c != optNoValue:
    let conv = fn.insts.data[int(c)]
    # Conversion emitters read the source spill directly, so a conv
    # source must never be register-resident (its spill would be
    # stale). Force spill residency for every conv source, except
    # deferred ioBoxDouble sources: their boxing paths
    # (emitBoxValueToScratch, fast args, returns) are
    # register-aware, and the pre-clobber spill sync covers
    # snapshots at the consuming call pc.
    let deferredBox = conv.op == ioBoxDouble and deferBox != nil and
      int(c) < fn.insts.len and deferBox[int(c)]
    if not deferredBox and conv.a >= 0 and emitBlock[int(conv.a)] >= 0:
      crossBlock[int(conv.a)] = true
    if conv.result >= 0:
      markConvUses(fn, bi, emitBlock, crossBlock, conv.result, deferBox)
    c = conv.nextConv

proc analyzeRegisterAllocation(fn: ptr IrFunction,
    emitBlock: ptr UncheckedArray[int32],
    crossBlock: ptr UncheckedArray[bool],
    blockAlloc: ptr UncheckedArray[bool],
    blockSeg: ptr UncheckedArray[bool] = nil,
    deferBox: ptr UncheckedArray[bool] = nil): bool =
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
    if blockSeg != nil:
      blockSeg[int(bi)] = false
  # Segment mode: blocks containing any safepoint op other than
  # ioInlineGuard also run the allocator; prepareBlockRegs then
  # restricts registers to values that do not cross a safepoint
  # clobber, and emitSegPreSpill syncs allocated registers to
  # spills before each clobber. ioInlineGuard keeps its separate
  # full-allocation semantics (its pop code spills/reloads around
  # the mismatch dynamic call).
  if blockSeg != nil:
    for bi in 0 ..< fn.blocks.len:
      let b = fn.blocks.data[bi]
      var hasClob = false
      for ii in 0 ..< b.insts.len:
        let op = fn.insts.data[int(b.insts.data[ii])].op
        if isSafepointOp(op) and op != ioInlineGuard:
          hasClob = true
          break
      if hasClob:
        blockAlloc[int(bi)] = true
        blockSeg[int(bi)] = true
  # First pass: definition block for every value and phi/edge constraints.
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      let inst = fn.insts.data[int(idx)]
      if isSafepointOp(inst.op) and inst.op != ioInlineGuard and
          (blockSeg == nil or not blockSeg[int(bi)]):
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
        if inst.op in {ioBoxDouble, ioBoxBool, ioBoxInt32, ioBoxUInt32,
            ioIntToDouble, ioIntToBool, ioToBool, ioUIntToDouble,
            ioUIntToInt32, ioIntToUInt32} and inst.a >= 0 and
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
        markConvUses(fn, int32(bi), emitBlock, crossBlock, inst.result,
          deferBox)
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

proc returnKindOf(fn: ptr IrFunction, v: int32): int32 =
  ## Fast-entry return kind for value v: 1 = int32 (ioBoxInt32 or
  ## otInt32-typed), 0 = double (ioBoxDouble or otDouble-typed),
  ## -1 = unknown (other tagged shapes).
  if v < 0 or int(v) >= int(fn.numValues):
    return -1
  let t = fn.valType.data[int(v)]
  if t == uint8(otInt32):
    return 1
  if t == uint8(otDouble):
    return 0
  let di = defInstOf(fn, v)
  if di >= 0:
    let dop = fn.insts.data[int(di)].op
    if dop == ioBoxInt32:
      return 1
    if dop == ioBoxDouble:
      return 0
  -1

proc analyzeFastEntry(fn: ptr IrFunction, boxSrc: ptr UncheckedArray[int32],
    tailCall: ptr UncheckedArray[bool], abi: var int32): bool =
  ## On success, `abi` receives the fast-entry ABI version: 1 when
  ## the return kind is int (GPR int args/result), else 0 (xmm
  ## double args/result with int conversions at the boundary).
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
  abi = 0
  # Per-param kinds from the entry chain head: ioGuardInt32 head =
  # int param (GPR under ABI 1), live ioGuardNumber anywhere =
  # double param. Anything else declines fast entry.
  var paramKinds: array[4, int8]
  for slot in 0 ..< paramCount:
    if slot >= fn.entrySlots.len:
      return false
    let ev = fn.entrySlots.data[slot]
    var kind = -1'i32
    let head = fn.valConvHead.data[int(ev)]
    if head != optNoValue and int(head) < ni:
      let hc = fn.insts.data[int(head)]
      if hc.op == ioGuardInt32 and hc.result >= 0 and
          int(hc.result) < fn.liveVal.len and
          fn.liveVal.data[int(hc.result)] != 0'u8:
        kind = 1
    if kind < 0:
      var c = fn.valConvHead.data[int(ev)]
      while c != optNoValue:
        let conv = fn.insts.data[int(c)]
        if conv.op == ioGuardNumber and conv.result >= 0 and
            int(conv.result) < fn.liveVal.len and
            fn.liveVal.data[int(conv.result)] != 0'u8:
          kind = 0
          break
        c = conv.nextConv
    if kind < 0:
      return false
    paramKinds[slot] = int8(kind)
  var hasSelfCall = false
  var retKind: int32 = -3
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let idx = b.insts.data[ii]
      let inst = fn.insts.data[int(idx)]
      case inst.op
      of ioGetLength, ioIsNumber, ioStringConcat, ioStringIndex,
          ioStringCharCodeAt,
          ioArrayGet, ioArraySet, ioPropGet, ioPropSet, ioDefineAccessor,
          ioCompareGen, ioNotGen, ioExtensionCall, ioTypeofGen, ioNewArray,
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
          # Arg kind must match the parameter kind (GPR vs xmm
          # selection at the call site mirrors the callee's).
          let argKindInt = boxSrc[int(v)] < 0 and
            fastArgIntSrc(fn, v) >= 0
          if argKindInt != (paramKinds[k] == 1):
            return false
      of ioReturn:
        if inst.a < 0 or inst.a >= nv:
          return false
        let rk = returnKindOf(fn, inst.a)
        if retKind == -3:
          retKind = rk
        elif rk != retKind:
          retKind = -2
      else:
        discard
  if not hasSelfCall:
    return false
  abi = (if retKind == 1: 1'i32 else: 0'i32)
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

proc unboxFastCallResults(fn: var IrFunction,
    boxSrc: ptr UncheckedArray[int32],
    tailCall: ptr UncheckedArray[bool]) =
  ## Fast-entry self-calls return an unboxed double in xmm0. When the
  ## call result is consumed only by an immediate ioGuardNumber, type
  ## the call result itself as otDouble, drop the guard, and fold the
  ## guard result onto it. The guarded call paths deopt before executing
  ## on a miss, and nonzero fast-entry status already deopts at the call
  ## pc, so no tagged result value is needed on the hot path.
  let nv = int(fn.numValues)
  let ni = fn.insts.len
  if nv <= 0 or ni <= 0:
    return
  let alias = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let uses = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  if alias == nil or uses == nil:
    if alias != nil: dealloc(cast[pointer](alias))
    if uses != nil: dealloc(cast[pointer](uses))
    return
  for v in 0 ..< nv:
    alias[v] = int32(v)
    uses[v] = 0
  template bumpUse(v: int32) =
    if v >= 0 and int(v) < nv:
      inc uses[int(v)]
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for bii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[bii])]
      if inst.op == ioPhi:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          if off + k >= 0 and off + k < fn.phiIns.len:
            bumpUse(fn.phiIns.data[off + k].value)
        continue
      if inst.a >= 0:
        bumpUse(inst.a)
      if inst.b >= 0:
        bumpUse(inst.b)
      if inst.op == ioArraySet and inst.aux >= 0:
        bumpUse(inst.aux)
      if inst.op == ioDefineAccessor:
        if inst.aux >= 0:
          bumpUse(inst.aux)
        if inst.aux2 >= 0:
          bumpUse(inst.aux2)
      if inst.op in {ioHostCall, ioCall, ioInlineGuard, ioNewArray,
          ioBarrierDeopt, ioExtensionCall}:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          if off + k >= 0 and off + k < fn.callArgs.len:
            bumpUse(fn.callArgs.data[off + k])
      if inst.op == ioInlineGuard and inst.thisVal > 0:
        bumpUse(inst.thisVal - 1)
  for v in 0 ..< nv:
    var c = fn.valConvHead.data[v]
    var steps = 0
    while c != optNoValue and int(c) < ni and steps < 64:
      let conv = fn.insts.data[int(c)]
      if conv.a >= 0:
        bumpUse(conv.a)
      c = conv.nextConv
      inc steps
  var folded = initRawVec[tuple[r, d, guardIdx: int32]]()
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for ii in 0 ..< b.insts.len:
      let ci = b.insts.data[ii]
      let inst = fn.insts.data[int(ci)]
      if inst.op != ioCall or tailCall[int(ci)]:
        continue
      let r = inst.result
      if r < 0 or int(r) >= nv:
        continue
      if fn.valType.data[int(r)] != uint8(otTagged):
        continue
      let ti = int(inst.imm)
      if ti < 0 or ti >= fn.callTargets.len:
        continue
      if cast[pointer](fn.callTargets.data[ti].cb) != cast[pointer](fn.cb):
        continue
      if int(uses[int(r)]) != 1:
        continue
      let gIdx = fn.valConvHead.data[int(r)]
      if gIdx == optNoValue or int(gIdx) >= ni:
        continue
      let guard = fn.insts.data[int(gIdx)]
      if guard.op notin {ioGuardNumber, ioGuardInt32} or guard.a != r or
          guard.nextConv != optNoValue or
          fn.valConvTail.data[int(r)] != gIdx:
        continue
      let d = guard.result
      if d < 0 or int(d) >= nv or d == r:
        continue
      let wantType = (if guard.op == ioGuardNumber: uint8(otDouble)
                      else: uint8(otInt32))
      if fn.valType.data[int(d)] != wantType:
        continue
      folded.add((r, d, gIdx))
  if folded.len == 0:
    freeRawVec(folded)
    dealloc(cast[pointer](alias))
    dealloc(cast[pointer](uses))
    return
  for k in 0 ..< folded.len:
    let ent = folded.data[k]
    alias[int(ent.d)] = ent.r
  template resolveUse(v: int32): int32 =
    if v >= 0 and int(v) < nv and alias[int(v)] != v:
      alias[int(v)]
    else:
      v
  for i in 0 ..< ni:
    var inst = fn.insts.data[i]
    if inst.op == ioPhi:
      continue
    if inst.a >= 0:
      inst.a = resolveUse(inst.a)
    if inst.b >= 0:
      inst.b = resolveUse(inst.b)
    if inst.op == ioArraySet and inst.aux >= 0:
      inst.aux = resolveUse(inst.aux)
    if inst.op == ioDefineAccessor:
      if inst.aux >= 0:
        inst.aux = resolveUse(inst.aux)
      if inst.aux2 >= 0:
        inst.aux2 = resolveUse(inst.aux2)
    if inst.op == ioInlineGuard and inst.thisVal > 0:
      let tv = resolveUse(inst.thisVal - 1)
      if tv >= 0:
        inst.thisVal = tv + 1
    fn.insts.data[i] = inst
  for k in 0 ..< fn.phiIns.len:
    let v = fn.phiIns.data[k].value
    if v >= 0:
      fn.phiIns.data[k].value = resolveUse(v)
  for k in 0 ..< fn.callArgs.len:
    let v = fn.callArgs.data[k]
    if v >= 0:
      fn.callArgs.data[k] = resolveUse(v)
  if fn.slotMap != nil:
    let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
    for i in 0 ..< total:
      let v = fn.slotMap[i]
      if v >= 0:
        fn.slotMap[i] = resolveUse(v)
  for k in 0 ..< folded.len:
    let ent = folded.data[k]
    let r = int(ent.r)
    let d = int(ent.d)
    fn.valConvHead.data[r] = fn.valConvHead.data[d]
    fn.valConvTail.data[r] = fn.valConvTail.data[d]
    fn.valConvHead.data[d] = optNoValue
    fn.valConvTail.data[d] = optNoValue
    fn.valType.data[r] = fn.valType.data[d]
    fn.insts.data[int(ent.guardIdx)].nextConv = optNoValue
    for v in 0 ..< nv:
      if boxSrc[v] == ent.d:
        boxSrc[v] = ent.r
  freeRawVec(folded)
  dealloc(cast[pointer](alias))
  dealloc(cast[pointer](uses))

proc liveValueUseCount(fn: var IrFunction, v: int32): int32 =
  ## Count live SSA uses of `v` over block instructions, phi incomings,
  ## call arguments, and conversion-chain sources (dead unreferenced
  ## instructions and orphaned phi/call rows are ignored).
  if v < 0:
    return 0
  var n = 0'i32
  template bump(x: int32) =
    if x == v:
      inc n
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for bii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[bii])]
      if inst.op == ioPhi:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          if off + k >= 0 and off + k < fn.phiIns.len:
            bump(fn.phiIns.data[off + k].value)
        continue
      bump(inst.a)
      bump(inst.b)
      if inst.op == ioArraySet:
        bump(inst.aux)
      if inst.op == ioDefineAccessor:
        bump(inst.aux)
        bump(inst.aux2)
      if inst.op in {ioHostCall, ioCall, ioInlineGuard, ioNewArray,
          ioBarrierDeopt, ioExtensionCall}:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          if off + k >= 0 and off + k < fn.callArgs.len:
            bump(fn.callArgs.data[off + k])
      if inst.op == ioInlineGuard and inst.thisVal > 0:
        bump(inst.thisVal - 1)
  for vv in 0 ..< int(fn.numValues):
    var c = fn.valConvHead.data[vv]
    var steps = 0
    while c != optNoValue and int(c) < fn.insts.len and steps < 64:
      let conv = fn.insts.data[int(c)]
      bump(conv.a)
      c = conv.nextConv
      inc steps
  n

proc hasLiveIrOp(fn: var IrFunction, op: IrOp): bool =
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for bii in 0 ..< b.insts.len:
      if fn.insts.data[int(b.insts.data[bii])].op == op:
        return true
  false

proc entryValueLive(fn: var IrFunction): bool =
  ## Whether any ioEntryValue result is actually consumed (live use,
  ## conversion chain, or snapshot row); dead entry-this values need
  ## neither the fast-prologue zeroing nor the per-activation load.
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for bii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[bii])]
      if inst.op != ioEntryValue or inst.result < 0 or
          int(inst.result) >= int(fn.numValues):
        continue
      let r = inst.result
      if fn.valConvHead.data[int(r)] != optNoValue:
        return true
      if liveValueUseCount(fn, r) > 0:
        return true
      if fn.slotMap != nil and fn.frameSize > 0:
        let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
        for i in 0 ..< total:
          if fn.slotMap[i] == r:
            return true
  false

proc phiUsedOnlyByReturns(fn: var IrFunction, v: int32): bool =
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for bii in 0 ..< b.insts.len:
      let inst = fn.insts.data[int(b.insts.data[bii])]
      if inst.op == ioReturn:
        if inst.a == v:
          continue
        continue
      if inst.op == ioPhi:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          if off + k >= 0 and off + k < fn.phiIns.len and
              fn.phiIns.data[off + k].value == v:
            return false
        continue
      if inst.a == v or inst.b == v:
        return false
      if inst.op == ioArraySet and inst.aux == v:
        return false
      if inst.op == ioDefineAccessor:
        if inst.aux == v or inst.aux2 == v:
          return false
      if inst.op in {ioHostCall, ioCall, ioInlineGuard, ioNewArray,
          ioBarrierDeopt, ioExtensionCall}:
        let off = int(inst.aux)
        let cnt = int(inst.aux2)
        for k in 0 ..< cnt:
          if off + k >= 0 and off + k < fn.callArgs.len and
              fn.callArgs.data[off + k] == v:
            return false
      if inst.op == ioInlineGuard and inst.thisVal > 0 and
          inst.thisVal - 1 == v:
        return false
  true

proc resolveFastReturnDouble(fn: var IrFunction,
    defOf: ptr UncheckedArray[int32],
    state: ptr UncheckedArray[int8],
    memo: ptr UncheckedArray[int32],
    v: int32, depth: int32): int32 =
  ## Resolve `v` to a raw otDouble SSA value when every path is a numeric
  ## double available without allocating a box: direct doubles, deferred
  ## double boxes, guard-number/int-to-double conversions, numeric return
  ## constants, and return-only phis whose incomings all resolve. Returns
  ## -1 when `v` must stay on the generic tagged return path.
  let nv = int(fn.numValues)
  if v < 0 or int(v) >= nv or depth > 32:
    return -1
  if state[int(v)] == 2'i8:
    return memo[int(v)]
  if state[int(v)] == 1'i8 or state[int(v)] == 3'i8:
    return -1
  if fn.valType.data[int(v)] == uint8(otDouble):
    state[int(v)] = 2'i8
    memo[int(v)] = v
    return v
  let di = int(defOf[int(v)])
  if di >= 0 and di < fn.insts.len:
    let inst = fn.insts.data[di]
    if inst.op == ioBoxDouble:
      let s = inst.a
      if s >= 0 and int(s) < nv and
          fn.valType.data[int(s)] == uint8(otDouble):
        state[int(v)] = 2'i8
        memo[int(v)] = s
        return s
      return -1
    if inst.op == ioConst:
      if fn.valConvHead.data[int(v)] == optNoValue and
          phiUsedOnlyByReturns(fn, v) and isNumber(fromBits(inst.imm)):
        state[int(v)] = 2'i8
        memo[int(v)] = v
        return v
      return -1
    if inst.op == ioPhi:
      if fn.valConvHead.data[int(v)] != optNoValue or
          not phiUsedOnlyByReturns(fn, v):
        state[int(v)] = 3'i8
        return -1
      state[int(v)] = 1'i8
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        if off + k < 0 or off + k >= fn.phiIns.len:
          state[int(v)] = 3'i8
          return -1
        let iv = fn.phiIns.data[off + k].value
        if resolveFastReturnDouble(fn, defOf, state, memo, iv,
            depth + 1) < 0:
          state[int(v)] = 3'i8
          return -1
      state[int(v)] = 2'i8
      memo[int(v)] = v
      return v
  var c = fn.valConvHead.data[int(v)]
  var steps = 0
  while c != optNoValue and int(c) < fn.insts.len and steps < 64:
    let conv = fn.insts.data[int(c)]
    if conv.op in {ioGuardNumber, ioIntToDouble, ioUIntToDouble} and
        conv.result >= 0 and
        int(conv.result) < nv and
        fn.valType.data[int(conv.result)] == uint8(otDouble):
      state[int(v)] = 2'i8
      memo[int(v)] = conv.result
      return conv.result
    c = conv.nextConv
    inc steps
  state[int(v)] = 3'i8
  -1

proc removeConversion(fn: var IrFunction, owner, convIdx: int32) =
  if owner < 0 or int(owner) >= int(fn.numValues):
    return
  var prev = optNoValue
  var c = fn.valConvHead.data[int(owner)]
  var steps = 0
  while c != optNoValue and steps < 64:
    if c == convIdx:
      let nxt = fn.insts.data[int(c)].nextConv
      if prev == optNoValue:
        fn.valConvHead.data[int(owner)] = nxt
      else:
        fn.insts.data[int(prev)].nextConv = nxt
      if fn.valConvTail.data[int(owner)] == c:
        fn.valConvTail.data[int(owner)] = prev
      fn.insts.data[int(c)].nextConv = optNoValue
      return
    prev = c
    c = fn.insts.data[int(c)].nextConv
    inc steps

proc typeFastEntryReturnValues(fn: var IrFunction, abi: int32) =
  ## Fast-entry returns raw doubles. Retype numeric return paths (return
  ## phis over boxed doubles/entry params, numeric constants, arithmetic
  ## results) to raw otDouble so the fast return does not unbox the
  ## parameter or box the result only to untag it again at the boundary.
  ## Only return-only phis/constants are retyped; all other paths stay on
  ## the generic tagged return path. Under the GPR int ABI (abi 1)
  ## returns stay int32-typed and travel in the result register.
  if abi == 1:
    return
  let nv = int(fn.numValues)
  let ni = fn.insts.len
  if nv <= 0 or ni <= 0:
    return
  let defOf = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  let state = cast[ptr UncheckedArray[int8]](
    alloc0(max(nv, 1) * sizeof(int8)))
  let memo = cast[ptr UncheckedArray[int32]](
    alloc0(max(nv, 1) * sizeof(int32)))
  if defOf == nil or state == nil or memo == nil:
    if defOf != nil: dealloc(cast[pointer](defOf))
    if state != nil: dealloc(cast[pointer](state))
    if memo != nil: dealloc(cast[pointer](memo))
    return
  for v in 0 ..< nv:
    defOf[v] = -1'i32
  for i in 0 ..< ni:
    let r = fn.insts.data[i].result
    if r >= 0 and int(r) < nv:
      defOf[int(r)] = int32(i)
  var returnEdits = initRawVec[tuple[instIdx, newVal: int32]]()
  for bi in 0 ..< fn.blocks.len:
    let b = fn.blocks.data[bi]
    for bii in 0 ..< b.insts.len:
      let idx = b.insts.data[bii]
      let inst = fn.insts.data[int(idx)]
      if inst.op != ioReturn or inst.a < 0:
        continue
      let dv = resolveFastReturnDouble(fn, defOf, state, memo, inst.a, 0)
      if dv >= 0 and dv != inst.a:
        returnEdits.add((idx, dv))
  # Retype return-only phis/constants and rewrite phi edges.
  for v in 0 ..< nv:
    if state[v] != 2'i8 or memo[v] != v:
      continue
    if fn.valType.data[v] == uint8(otDouble):
      continue
    let di = int(defOf[v])
    if di < 0:
      continue
    let inst = fn.insts.data[di]
    if inst.op == ioPhi:
      let off = int(inst.aux)
      let cnt = int(inst.aux2)
      for k in 0 ..< cnt:
        let iv = fn.phiIns.data[off + k].value
        if iv >= 0 and int(iv) < nv and state[int(iv)] == 2'i8:
          fn.phiIns.data[off + k].value = memo[int(iv)]
      fn.valType.data[v] = uint8(otDouble)
    elif inst.op == ioConst:
      let vv = fromBits(inst.imm)
      if isNumber(vv):
        fn.insts.data[di].imm = cast[uint64](asNumber(vv))
        fn.valType.data[v] = uint8(otDouble)
  for i in 0 ..< returnEdits.len:
    let ent = returnEdits.data[i]
    fn.insts.data[int(ent.instIdx)].a = ent.newVal
  # Snapshot rows referencing boxed/guarded doubles materialize the same
  # numeric value from the raw double source/guard result.
  if fn.slotMap != nil:
    let total = (int(fn.instrCount) + 1) * int(fn.frameSize)
    for i in 0 ..< total:
      let v = fn.slotMap[i]
      if v >= 0 and int(v) < nv and state[int(v)] == 2'i8 and
          memo[int(v)] != v and
          fn.valType.data[int(v)] != uint8(otDouble):
        fn.slotMap[i] = memo[int(v)]
  # Drop now-unused box conversions from their owners' emission chains.
  for v in 0 ..< nv:
    if state[v] != 2'i8 or memo[v] == v or
        fn.valType.data[v] == uint8(otDouble):
      continue
    let di = int(defOf[v])
    if di < 0 or di >= ni:
      continue
    if fn.insts.data[di].op != ioBoxDouble or
        fn.valConvHead.data[v] != optNoValue:
      continue
    if liveValueUseCount(fn, int32(v)) == 0:
      removeConversion(fn, fn.insts.data[di].a, int32(di))
  freeRawVec(returnEdits)
  dealloc(cast[pointer](defOf))
  dealloc(cast[pointer](state))
  dealloc(cast[pointer](memo))

proc fastEntryNeedsRawSlot(fn: var IrFunction, slot, paramCount: int): bool =
  ## Whether the fast-entry restart must populate the raw entry-slot
  ## spill for `slot`. Parameter values served directly from xmm by the
  ## skipped top guardNumber do not need a boxed raw copy; unused
  ## entry slots need no zero fill either.
  if slot < 0 or slot >= fn.entrySlots.len:
    return true
  let ev = fn.entrySlots.data[slot]
  var uses = liveValueUseCount(fn, ev)
  if slot < paramCount and uses > 0:
    let h = int(fn.valConvHead.data[int(ev)])
    if h != int(optNoValue) and h < fn.insts.len:
      let guard = fn.insts.data[h]
      if guard.op in {ioGuardNumber, ioGuardInt32} and
          guard.nextConv == optNoValue:
        dec uses
  uses > 0

proc emitFastEntryConvChain(ctx: var EmitCtx, value: int32, slot: int,
    skipTopGuard: bool, intOrd: int32 = -1) =
  if value < 0:
    return
  var c = ctx.fn.valConvHead.data[int(value)]
  while c != optNoValue:
    let conv = ctx.fn.insts.data[int(c)]
    if skipTopGuard and conv.op == ioGuardInt32:
      # Int param arrived as an exact double in xmm<slot> (callers
      # convert int32 args via cvtsi2sd); convert straight to the
      # int32 spill without the raw-slot boxing round-trip.
      let outOff = spillOff(conv.result)
      if ctx.fastAbi == 1 and intOrd >= 0:
        # GPR ABI: int param arrived in its argument register.
        emitStoreIntArgReg(ctx, intOrd, outOff)
      else:
        when defined(amd64):
          # cvttsd2si rax, xmm<slot> (manual encoding; slot < 8)
          ctx.a.push(0xF2'u8)
          ctx.a.push(0x48'u8)
          ctx.a.push(0x0F'u8)
          ctx.a.push(0x2C'u8)
          ctx.a.push(uint8(0xC0 or ((slot and 7) shl 3)))
          dynasm ctx.a:
            arch x64
            mov [rbp + outOff], rax
        elif defined(arm64):
          if slot == 0:
            dynasm ctx.a:
              arch aarch64
              fcvtzs x9, d0
          elif slot == 1:
            dynasm ctx.a:
              arch aarch64
              fcvtzs x9, d1
          elif slot == 2:
            dynasm ctx.a:
              arch aarch64
              fcvtzs x9, d2
          elif slot == 3:
            dynasm ctx.a:
              arch aarch64
              fcvtzs x9, d3
          else:
            ctx.failed = true
            return
          dynasm ctx.a:
            arch aarch64
            str x9, [x24, outOff]
      if conv.result >= 0:
        emitFastEntryConvChain(ctx, conv.result, slot, false)
    elif skipTopGuard and conv.op == ioGuardNumber:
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
  spillMapTls = nil
  spillMapSizeTls = 0
  if snapUsedTls != nil:
    dealloc(cast[pointer](snapUsedTls))
    snapUsedTls = nil
    snapUsedFnTls = nil
    snapUsedLenTls = 0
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
  let chaseEntryOffInit = callOutOffInit + 8
  let chaseBitsOffInit = chaseEntryOffInit + 8
  let fastModeOffInit = chaseBitsOffInit + 8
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
    chaseEntryOff: chaseEntryOffInit,
    chaseBitsOff: chaseBitsOffInit,
    chaseBitsVal: 0,
    chaseBitsReady: false,
    fastChaseSlot: -1,
    fastChaseReady: false,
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
  var fastAbiV: int32 = 0
  ctx.hasFastEntry = analyzeFastEntry(addr fn, boxSrcArr, tailCallArr,
    fastAbiV)
  ctx.fastAbi = fastAbiV
  if ctx.hasFastEntry and fn.promotedGlobals.len > 0:
    # Fast-mode deopt returns status without snapshot writeback, so a
    # promoted global would go stale; decline optimization instead.
    dealloc(cast[pointer](boxSrcArr))
    dealloc(cast[pointer](tailCallArr))
    dealloc(cast[pointer](deferBoxArr))
    return
  if ctx.hasFastEntry:
    unboxFastCallResults(fn, boxSrcArr, tailCallArr)
    typeFastEntryReturnValues(fn, fastAbiV)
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
  let blockSegArr = cast[ptr UncheckedArray[bool]](
    alloc0(max(int(fn.blocks.len), 1) * sizeof(bool)))
  let clobberPosArr = cast[ptr UncheckedArray[int32]](
    alloc0(max(fn.insts.len, 1) * sizeof(int32)))
  let guardEventPosArr = cast[ptr UncheckedArray[int32]](
    alloc0(max(fn.insts.len, 1) * sizeof(int32)))
  let phiRegArr = cast[ptr UncheckedArray[int8]](
    alloc0(max(nvAlloc, 1) * sizeof(int8)))
  if emitBlockArr == nil or crossBlockArr == nil or valRegArr == nil or
      defPosArr == nil or lastUseArr == nil or blockAllocArr == nil or
      blockSegArr == nil or clobberPosArr == nil or
      guardEventPosArr == nil or phiRegArr == nil:
    if emitBlockArr != nil: dealloc(cast[pointer](emitBlockArr))
    if crossBlockArr != nil: dealloc(cast[pointer](crossBlockArr))
    if valRegArr != nil: dealloc(cast[pointer](valRegArr))
    if defPosArr != nil: dealloc(cast[pointer](defPosArr))
    if lastUseArr != nil: dealloc(cast[pointer](lastUseArr))
    if blockAllocArr != nil: dealloc(cast[pointer](blockAllocArr))
    if blockSegArr != nil: dealloc(cast[pointer](blockSegArr))
    if clobberPosArr != nil: dealloc(cast[pointer](clobberPosArr))
    if guardEventPosArr != nil: dealloc(cast[pointer](guardEventPosArr))
    if phiRegArr != nil: dealloc(cast[pointer](phiRegArr))
    return
  for i in 0 ..< nvAlloc:
    valRegArr[i] = -1'i8
    defPosArr[i] = -1
    lastUseArr[i] = -1
    phiRegArr[i] = -1'i8
  for i in 0 ..< fn.insts.len:
    clobberPosArr[i] = -1
    guardEventPosArr[i] = -1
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
  ctx.blockSeg = blockSegArr
  ctx.clobberPos = clobberPosArr
  ctx.guardEventPos = guardEventPosArr
  ctx.defPos = defPosArr
  ctx.lastUse = lastUseArr
  ctx.phiReg = phiRegArr
  for i in 0 ..< 16:
    ctx.regOwner[i] = optNoValue
  ctx.regAllocOn = analyzeRegisterAllocation(addr fn, emitBlockArr,
    crossBlockArr, blockAllocArr, blockSegArr, deferBoxArr)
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
        # Segment blocks keep allocator state segment-local; pinning
        # a phi across them would need spill/reload at clobbers.
        var loopSeg = false
        for bi2 in 0 ..< nBlocks:
          if inLoopTmp[int(bi2)] and blockSegArr[int(bi2)]:
            loopSeg = true
            break
        if loopSeg:
          continue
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
    var segBlocks = 0
    for bi in 0 ..< fn.blocks.len:
      if blockAllocArr[int(bi)]:
        inc allocBlocks
      if blockSegArr[int(bi)]:
        inc segBlocks
    stderr.writeLine("opt regalloc cb=" & $fn.cb.id & " blocks=" &
      $allocBlocks & " seg=" & $segBlocks & "/" & $fn.blocks.len)
  var rootBase: pointer = nil
  var rootOffs: ptr UncheckedArray[int32] = nil
  buildSafepointRoots(addr fn, rootOffs, rootBase)
  ctx.rootBase = rootBase
  ctx.rootOffs = rootOffs
  # Build compact deopt snapshots (one descriptor per bytecode pc).
  # Promoted globals append kind 9-12 writeback entries (slot = global
  # index, value = header phi spill) for pcs inside the loop.
  let instrCountI = int(fn.instrCount)
  let snapEntries = int(fn.frameSize) + fn.promotedGlobals.len
  let stride = sizeof(SnapshotHeader) + snapEntries *
    sizeof(SnapshotEntry)
  var promLoopMask: ptr UncheckedArray[bool] = nil
  var promBlockOfPc: ptr UncheckedArray[int32] = nil
  if fn.promotedGlobals.len > 0:
    promLoopMask = cast[ptr UncheckedArray[bool]](
      alloc0(max(fn.promotedGlobals.len * max(fn.blocks.len, 1), 1) *
        sizeof(bool)))
    promBlockOfPc = cast[ptr UncheckedArray[int32]](
      alloc0(max(instrCountI + 1, 1) * sizeof(int32)))
    if promLoopMask != nil and promBlockOfPc != nil:
      for i in 0 ..< instrCountI + 1:
        promBlockOfPc[i] = -1
      for bi in 0 ..< fn.blocks.len:
        let bb = fn.blocks.data[bi]
        var pc2 = int(bb.startPc)
        while pc2 >= 0 and pc2 < int(bb.endPc) and
            pc2 <= instrCountI:
          promBlockOfPc[pc2] = int32(bi)
          inc pc2
      let loopTmp = cast[ptr UncheckedArray[bool]](
        alloc0(max(fn.blocks.len, 1) * sizeof(bool)))
      if loopTmp != nil:
        for pi in 0 ..< fn.promotedGlobals.len:
          computeLoopBlocks(addr fn,
            fn.promotedGlobals.data[pi].header, loopTmp)
          for bi in 0 ..< fn.blocks.len:
            promLoopMask[pi * fn.blocks.len + bi] = loopTmp[bi]
        dealloc(cast[pointer](loopTmp))
      else:
        dealloc(cast[pointer](promLoopMask))
        promLoopMask = nil
    else:
      if promLoopMask != nil: dealloc(cast[pointer](promLoopMask))
      if promBlockOfPc != nil: dealloc(cast[pointer](promBlockOfPc))
      promLoopMask = nil
      promBlockOfPc = nil
  let spillMapArr = computeSpillCoalesce(addr fn)
  spillMapTls = spillMapArr
  spillMapSizeTls = (if spillMapArr != nil: int(fn.numValues) else: 0)
  let snapMem = alloc0(max((instrCountI + 1) * stride, 1))
  if snapMem == nil:
    spillMapTls = nil
    spillMapSizeTls = 0
    if spillMapArr != nil: dealloc(cast[pointer](spillMapArr))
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
    var promCount = 0
    if promLoopMask != nil and promBlockOfPc != nil:
      let blkAtPc = promBlockOfPc[pc]
      if blkAtPc >= 0:
        for pi in 0 ..< fn.promotedGlobals.len:
          if promLoopMask[pi * fn.blocks.len + int(blkAtPc)]:
            inc promCount
    hdrPtr.slotCount = int32(fn.frameSize) + int32(promCount)
    let entries = cast[ptr UncheckedArray[SnapshotEntry]](
      cast[pointer](cast[int](snapMem) + pc * stride +
        sizeof(SnapshotHeader)))
    for slot in 0 ..< int(fn.frameSize):
      var e = SnapshotEntry(slot: int32(slot), value: -1, kind: 4'u8)
      let v = fn.slotMap[pc * int(fn.frameSize) + slot]
      if v >= 0 and v < int(fn.numValues):
        if int(v) < fn.liveVal.len and fn.liveVal.data[int(v)] != 0'u8:
          e.value = (if spillMapArr != nil: spillMapArr[int(v)] else: v)
          let t = fn.valType.data[int(v)]
          if t == uint8(otDouble):
            e.kind = 2'u8
          elif t == uint8(otBool):
            e.kind = 3'u8
          elif t == uint8(otBuilder):
            e.kind = 5'u8
          elif t == uint8(otInt32):
            e.kind = 6'u8
          elif t == uint8(otUInt32):
            e.kind = 8'u8
          else:
            e.kind = 1'u8
      entries[slot] = e
    if promCount > 0:
      var w = int(fn.frameSize)
      let blkAtPc = promBlockOfPc[pc]
      for pi in 0 ..< fn.promotedGlobals.len:
        if blkAtPc >= 0 and
            promLoopMask[pi * fn.blocks.len + int(blkAtPc)]:
          let pg = fn.promotedGlobals.data[pi]
          let pt = fn.valType.data[int(pg.phi)]
          let kind = if pt == uint8(otDouble): 10'u8
            elif pt == uint8(otInt32): 11'u8
            elif pt == uint8(otUInt32): 12'u8
            else: 9'u8
          entries[w] = SnapshotEntry(slot: pg.slot,
            value: (if spillMapArr != nil: spillMapArr[int(pg.phi)]
                    else: pg.phi),
            kind: kind)
          inc w
  if promLoopMask != nil: dealloc(cast[pointer](promLoopMask))
  if promBlockOfPc != nil: dealloc(cast[pointer](promBlockOfPc))
  dealloc(cast[pointer](used))
  dealloc(cast[pointer](valIsEntry))
  ctx.snapBase = snapMem
  ctx.snapStride = stride

  let scratchBytes = (maxPhi + maxScratchArgc + 1) * 8 + callInfoSize + 32 +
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
      jnz fwd("stkOsr")
      mov r11, [r13 + offExecRt]
      mov r11, [r11 + offRtStackLimit]
      cmp rsp, r11
      jae fwd("stkOk")
    let guardAddr = cast[int64](cast[pointer](jitStackDeclineEntry))
    when defined(windows):
      dynasm ctx.a:
        arch x64
        mov rcx, r15
        movabs rax, guardAddr
        call rax
    else:
      dynasm ctx.a:
        arch x64
        mov rdi, r15
        movabs rax, guardAddr
        call rax
    dynasm ctx.a:
      arch x64
      jmp fwd("optEpi")
    ctx.a.localLabel("stkOk")
    dynasm ctx.a:
      arch x64
      jmp fwd(entryLbl)
    ctx.a.localLabel("stkOsr")
    dynasm ctx.a:
      arch x64
      mov rcx, [r12 + offCodeOptCode]
      mov rcx, [rcx + offJitCodePcTable]
      mov rax, [rcx + rax*8]
      jmp rax
  elif defined(arm64):
    let guardAddr = cast[uint64](cast[pointer](jitStackDeclineEntry))
    let gp0 = int(guardAddr and 0xFFFF'u64)
    let gp1 = int((guardAddr shr 16) and 0xFFFF'u64)
    let gp2 = int((guardAddr shr 32) and 0xFFFF'u64)
    let gp3 = int((guardAddr shr 48) and 0xFFFF'u64)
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
      cbnz w9, fwd("stkOsr")
      ldr x9, [x21, offExecRt]
      ldr x9, [x9, offRtStackLimit]
      mov x10, sp
      cmp x10, x9
      b.cs fwd("stkOk")
      mov x0, x23
      movz x16, gp0
      movk x16, gp1, lsl, 16
      movk x16, gp2, lsl, 32
      movk x16, gp3, lsl, 48
      blr x16
      b fwd("optEpi")
    ctx.a.localLabel("stkOk")
    dynasm ctx.a:
      arch aarch64
      b fwd(entryLbl)
    ctx.a.localLabel("stkOsr")
    dynasm ctx.a:
      arch aarch64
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
    ctx.fastChaseReady = false
    ctx.fastChaseSlot = -1
    ctx.chaseBitsReady = false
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
    ctx.fusedAppendIdx = -1
    ctx.skipMulResult = -1
    ctx.fusedModEqIdx = -1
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
      emitSegPreSpill(ctx, blkId, b.insts.data[ii])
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
        for i in 0 ..< int(top.preCount):
          let vr = int(top.preRegs[i])
          let off = spillOff(top.preVals[i])
          when defined(amd64):
            x64StoreSpillXmm(ctx.a, vr, off)
          elif defined(arm64):
            armFmovXFromD(ctx.a, 9, vr)
            dynasm ctx.a:
              arch aarch64
              str x9, [x24, off]
        # The guard's cell load may have been hoisted to the loop
        # preheader (hoistLoopGuardLoads, via an in-loop move); a
        # previous dynamic callee in this loop may have rebound the
        # global, so reload the current cell into the guard operand
        # spill for the dynamic call. Reloading is idempotent when
        # the load was not hoisted (cold mismatch path only).
        block:
          var gsl: int32 = -1
          let gd = defInstOf(addr fn, guard.a)
          if gd >= 0:
            var ginst = fn.insts.data[int(gd)]
            if ginst.op == ioMove and ginst.a >= 0:
              let hd = defInstOf(addr fn, ginst.a)
              if hd >= 0:
                ginst = fn.insts.data[int(hd)]
            if ginst.op == ioLoadGlobal:
              gsl = int32(ginst.imm)
          if gsl >= 0:
            let off = spillOff(guard.a)
            when defined(amd64):
              dynasm ctx.a:
                arch x64
                mov rax, [r12 + offCodeModule]
                mov rax, [rax + offModuleGlobals]
                mov ecx, gsl
                mov rax, [rax + rcx*8]
                mov [rbp + off], rax
            elif defined(arm64):
              dynasm ctx.a:
                arch aarch64
                ldr x9, [x20, offCodeModule]
                ldr x9, [x9, offModuleGlobals]
                mov x10, gsl
                ldr x9, [x9, x10, lsl, 3]
                str x9, [x24, off]
        emitDynamicCall(ctx, fake, convLbl, top.guardIdx)
        ctx.a.localLabel(convLbl)
        emitConversionChain(ctx, guard.b, false, default(LabelName))
        # Folds through this guard's completing move rewired typed
        # uses to a body-defined target the dynamic call never
        # wrote: replay the folded conversion from `res` (tagged)
        # into the target's home. GuardInt32D/UInt32D folds read an
        # otDouble source, so their fallback form guards the tagged
        # result instead. Deopt exits resume at the call site,
        # where the snapshot rows still reference `res`.
        for fi in 0 ..< fn.guardFoldFixups.len:
          let fx = fn.guardFoldFixups.data[fi]
          if fx.guardIdx != top.guardIdx:
            continue
          var saved = fn.insts.data[int(fx.convIdx)]
          var fakeConv = saved
          fakeConv.a = guard.b
          fakeConv.result = fx.target
          fakeConv.pc = guard.pc
          fakeConv.resumePc = guard.resumePc
          fakeConv.site = guard.site
          case fakeConv.op
          of ioGuardInt32D: fakeConv.op = ioGuardInt32
          of ioGuardUInt32D: fakeConv.op = ioGuardUInt32
          else: discard
          fn.insts.data[int(fx.convIdx)] = fakeConv
          emitConversion(ctx, fx.convIdx, false, default(LabelName))
          fn.insts.data[int(fx.convIdx)] = saved
        for i in 0 ..< int(top.preCount):
          let vr = int(top.preRegs[i])
          let off = spillOff(top.preVals[i])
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

    # Fast-entry epilogue: pops exactly what the trimmed fast
    # prologue pushed (fast bodies never write r12/r13/r14 amd64 or
    # x21/x22 arm64; r15/x23 only when needsEntryThis leas it).
    let needsEntryThis = ctx.hasFastEntry and entryValueLive(fn)
    if ctx.hasFastEntry and not ctx.failed:
      ctx.a.localLabel("optFEpi")
      when defined(amd64):
        dynasm ctx.a:
          arch x64
          mov rsp, rbp
          add rsp, totalBytes - shadow
        if needsEntryThis:
          dynasm ctx.a:
            arch x64
            pop r15
        dynasm ctx.a:
          arch x64
          pop rbx
          pop rbp
          ret
      elif defined(arm64):
        dynasm ctx.a:
          arch aarch64
          add sp, sp, totalBytes
          ldp x23, x24, [sp, 48]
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
          if needsEntryThis:
            dynasm ctx.a:
              arch x64
              push r15
          dynasm ctx.a:
            arch x64
            sub rsp, totalBytes
            lea rbp, [rsp + 32]
        else:
          dynasm ctx.a:
            arch x64
            push rbp
            mov rbp, rsp
            push rbx
          if needsEntryThis:
            dynasm ctx.a:
              arch x64
              push r15
          dynasm ctx.a:
            arch x64
            sub rsp, totalBytes
            mov rbp, rsp
        let slotsBase = frameOff + frameObjSize
        dynasm ctx.a:
          arch x64
          lea rbx, [rbp + slotsBase]
          mov qword [rbp + fmOff], 1
        if needsEntryThis:
          dynasm ctx.a:
            arch x64
            lea r15, [rbp + infoBase]
            mov qword [r15 + offEntryThis], 0
        dynasm ctx.a:
          arch x64
          jmp fwd(ctx.fastRestartLbl)
      elif defined(arm64):
        let slotsBase = frameOff + frameObjSize
        dynasm ctx.a:
          arch aarch64
          stp x29, x30, [sp, -80], pre
          mov x29, sp
          stp x19, x20, [sp, 16]
          stp x23, x24, [sp, 48]
          sub sp, sp, totalBytes
          mov x24, sp
          add x19, x24, slotsBase
          mov x9, 1
          str x9, [x24, fmOff]
        if needsEntryThis:
          dynasm ctx.a:
            arch aarch64
            add x23, x24, infoBase
            mov x9, 0
            str x9, [x23, offEntryThis]
        dynasm ctx.a:
          arch aarch64
          b fwd(ctx.fastRestartLbl)
      # Shared restart path for fast entry and self tail calls. The hot
      # path does not materialize the canonical Frame/EntryArgs or box
      # parameters unless a live use actually reads the raw entry-slot
      # value (guard chains for numeric params read xmm directly). Any
      # deopt while fastMode=1 returns status 1 to the fast-entry caller.
      ctx.a.localLabel(ctx.fastRestartLbl)
      when defined(amd64):
        let dOff = cast[int64](optDoubleOffsetU)
        var intOrdB: int32 = 0
        for i in 0 ..< paramCount:
          let isIntP = ctx.fastAbi == 1 and entryParamIsInt(addr fn, i)
          var myOrdB: int32 = -1
          if isIntP:
            myOrdB = intOrdB
            inc intOrdB
          if fastEntryNeedsRawSlot(fn, i, paramCount):
            let off = spillOff(entrySlots.data[i])
            if isIntP:
              let tagBits = cast[int64](optNumberTagU)
              case myOrdB
              of 0:
                dynasm ctx.a:
                  arch x64
                  mov eax, r8d
              of 1:
                dynasm ctx.a:
                  arch x64
                  mov eax, r9d
              of 2:
                dynasm ctx.a:
                  arch x64
                  mov eax, r10d
              of 3:
                dynasm ctx.a:
                  arch x64
                  mov eax, r11d
              else:
                ctx.failed = true
              dynasm ctx.a:
                arch x64
                movabs rcx, tagBits
                `or` rax, rcx
                mov [rbp + off], rax
            else:
              x64MovXmm(ctx.a, 4, i)
              purifyNanInReg(ctx, 4)
              dynasm ctx.a:
                arch x64
                movq rax, xmm4
                movabs rcx, dOff
                add rax, rcx
                mov [rbp + off], rax
        for slot in paramCount ..< frameSize:
          if fastEntryNeedsRawSlot(fn, slot, paramCount):
            let off = spillOff(entrySlots.data[slot])
            dynasm ctx.a:
              arch x64
              mov qword [rbp + off], 0
        var intOrdC: int32 = 0
        for slot in 0 ..< frameSize:
          var myOrdC: int32 = -1
          if slot < paramCount and ctx.fastAbi == 1 and
              entryParamIsInt(addr fn, slot):
            myOrdC = intOrdC
            inc intOrdC
          emitFastEntryConvChain(ctx, entrySlots.data[slot], slot,
            slot < paramCount, myOrdC)
        dynasm ctx.a:
          arch x64
          jmp bwd(ctx.fastBodyLbl)
      elif defined(arm64):
        var intOrdB: int32 = 0
        for i in 0 ..< paramCount:
          let isIntP = ctx.fastAbi == 1 and entryParamIsInt(addr fn, i)
          var myOrdB: int32 = -1
          if isIntP:
            myOrdB = intOrdB
            inc intOrdB
          if fastEntryNeedsRawSlot(fn, i, paramCount):
            let off = spillOff(entrySlots.data[i])
            if isIntP:
              case myOrdB
              of 0:
                dynasm ctx.a:
                  arch aarch64
                  mov w9, w12
              of 1:
                dynasm ctx.a:
                  arch aarch64
                  mov w9, w13
              of 2:
                dynasm ctx.a:
                  arch aarch64
                  mov w9, w14
              of 3:
                dynasm ctx.a:
                  arch aarch64
                  mov w9, w15
              else:
                ctx.failed = true
              armLoadImm64X10(ctx.a, optNumberTagU)
              dynasm ctx.a:
                arch aarch64
                `orr` x9, x9, x10
                str x9, [x24, off]
            else:
              armFmovRR(ctx.a, 4, i)
              purifyNanInReg(ctx, 4)
              armFmovXFromD(ctx.a, 9, 4)
              armLoadImm64X10(ctx.a, optDoubleOffsetU)
              dynasm ctx.a:
                arch aarch64
                add x9, x9, x10
                str x9, [x24, off]
        dynasm ctx.a:
          arch aarch64
          mov x9, 0
        for slot in paramCount ..< frameSize:
          if fastEntryNeedsRawSlot(fn, slot, paramCount):
            let off = spillOff(entrySlots.data[slot])
            dynasm ctx.a:
              arch aarch64
              str x9, [x24, off]
        var intOrdC: int32 = 0
        for slot in 0 ..< frameSize:
          var myOrdC: int32 = -1
          if slot < paramCount and ctx.fastAbi == 1 and
              entryParamIsInt(addr fn, slot):
            myOrdC = intOrdC
            inc intOrdC
          emitFastEntryConvChain(ctx, entrySlots.data[slot], slot,
            slot < paramCount, myOrdC)
        dynasm ctx.a:
          arch aarch64
          b bwd(ctx.fastBodyLbl)
      result.fastEntryOffset = ctx.fastEntryOffset
      result.fastEntryAbi = ctx.fastAbi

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
  dealloc(cast[pointer](blockSegArr))
  dealloc(cast[pointer](clobberPosArr))
  dealloc(cast[pointer](guardEventPosArr))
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
  spillMapTls = nil
  spillMapSizeTls = 0
  if snapUsedTls != nil:
    dealloc(cast[pointer](snapUsedTls))
    snapUsedTls = nil
    snapUsedFnTls = nil
    snapUsedLenTls = 0
  if spillMapArr != nil:
    dealloc(cast[pointer](spillMapArr))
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
