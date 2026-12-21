# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) iLiquid, 2019-2020
#     https://github.com/liquidev/
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## A register-based Virtual Machine that executes bytecode produced by the
## register code generator (`register/codegen.nim`, selected at compile
## time with `-d:features.vancode.registerVm`). Frames are windows into one
## flat register file (params at R0.., then locals, then temps). The VM
## features a cached opcode decoder, coroutine support
## (create/resume/yield), an FFI bridge for foreign functions (arguments in
## consecutive registers, passed zero-copy as a `StackView`), tail-call
## optimization for self-recursive calls, and a module import system.
## The Voodoo extension points mirror the stack backend
## (`vmParseChunkCase`, `vmInterpretCase`): host-defined opcodes
## decode into the same `CachedOps` packing (registers in `arg1`,
## immediates/extra register in `arg2`/`arg3`) and execute against
## the register file. JIT compilation is supported through the
## shared IR frontend (`jit/compiler_register.nim`, opt-in via
## `features.vancode.jit`).

import std/[strutils, tables, critbits,
          json, options, hashes, math, unicode]

import pkg/voodoo/extensibles
import ../chunk, ../value
import ../jit/trace_cache

when defined(features.vancode.writeStackOps):
  import pkg/kapsis/interactive/prompts

import ../vmutils
export vmutils

when defined(features.vancode.jitLog):
  import std/syncio

type
  LoopFragment* = object
    ## A validated loop fragment: pcs topPc..backPc with internal
    ## forward jumps, inner back-edges (nested loops), and one or
    ## more exits past the back-edge (conditionals or breaks);
    ## JumpBack at backPc returns to topPc. The compiled closure
    ## returns the exit pc it took. `kinds` samples each frame
    ## slot's TypeId at loop top on the recorded lap (the entry
    ## guard for later compilation).
    topPc*: int
    backPc*: int
    exitPcs*: seq[int]
    frameSize*: int
    kinds*: seq[int32]
    fn*: ForeignProc
      ## Compiled fragment closure (nil until first execution
      ## attempt; see `JitHooks.compileFragmentHook`).
    failed*: bool
      ## Compilation failed; never retry.
    deoptStreak*: int
      ## Consecutive snapshot-exit deopts; resets on a completed
      ## native lap, disables the fragment at cap.
    guardStreak*: int
      ## Consecutive entry-guard (-2) laps; drives kind re-sampling.
    resamples*: int
      ## Times slot kinds were re-sampled for recompilation.
    exitCounts*: seq[int]
      ## Completed native laps per exit pc (parallel to exitPcs);
      ## adaptive-selection telemetry, logged under jitLog.
    exitTotal*: int
      ## Total completed native lap exits.
    seenKinds*: seq[seq[int32]]
      ## Kind samples this fragment has compiled under, including
      ## the initial recording sample. A resample repeating an
      ## earlier sample means the kinds oscillate; recompiling
      ## would thrash, so the fragment disables instead.
  RegisterVm* {.acyclic.} = ref object of Vm
    loopHotCounts*: Table[(int, int), int]
      ## Back-edge executions per (chunk identity, loop-top pc):
      ## drives hot-loop promotion to whole-proc JIT compilation
      ## (the register analogue of the stack VM's trace recording
      ## trigger; the compiled unit is the enclosing proc).
    loopFragments*: Table[(int, int), LoopFragment]
      ## Validated loop fragments recorded at hot loop tops,
      ## keyed by (chunk identity, top pc). Compilation and
      ## guarded execution are layered on this table.
    loopFragmentBad*: Table[(int, int), bool]
      ## Loop tops whose recorded shape is structurally unfit for
      ## fragmentation; never re-recorded.

# Host-injected helper procs (registered via voodoo `extendProc
# "interpreter/vm.nim"`). Types above are visible to them; they must be
# self-contained module-level procs (no access to interpret() locals).
injectHandles()


proc newVm*(): Vm =
  result = RegisterVm(traceCache: newTraceCache())

proc newVirtualMachine*(prefs: VMPreferences): Vm =
  ## Create a new VM instance with optional preferences. If preferences are not
  ## provided, defaults will be used.
  result = RegisterVm(preferences: prefs, traceCache: newTraceCache())

when defined(features.vancode.p0Profile) and not defined(features.vancode.registerVm):
  # Stack-only profiler (consumes stack bytecode positions); never in the
  # register backend.
  ## P0 value-range profiler (JSC-lite spec phase). Gated, zero effect
  ## when off. Aggregates per-PC intermediate value ranges, safe-int
  ## violations, -0/non-finite counts, and per-loop-header live sets +
  ## body effect verdicts. Dumped via exit proc to /tmp/p0profile.txt
  ## and /tmp/p0loops.txt. Temporary: removed before any P1 emitter.
  import std/exitprocs
  const P0SafeMax* = 9007199254740991.0
    ## 2^53-1: float64 represents integers exactly only within +-this.
  type P0Entry* = object
    total*: int
    intCount*: int
    floatCount*: int
    otherCount*: int
    intMin*: int64
    intMax*: int64
    hasInt*: bool
    floatMin*: float64
    floatMax*: float64
    hasFloat*: bool
    safeViol*: int
    negZero*: int
    nonFinite*: int
  type P0Loop* = object
    hits*: int
    maxDepth*: int
    sigs*: seq[string]
    sigExtra*: int
    bodyVerdict*: string
    bodyDone*: bool
  var p0Table* {.global.}: Table[string, P0Entry]
  var p0Loops* {.global.}: Table[string, P0Loop]
  proc p0SafeF(x: float64): bool =
    if x != x: return false
    if x == Inf or x == -Inf: return false
    if abs(x) > P0SafeMax: return false
    if trunc(x) != x: return false
    true
  proc p0KindChar(v: Value): char =
    if v == nil: return 'N'
    case v.typeId
    of tyInt: 'I'
    of tyFloat: 'F'
    of tyBool: 'B'
    else: 'O'
  proc p0RecordF(key: string, x: float64) =
    try:
      var e = p0Table.getOrDefault(key)
      inc e.total
      inc e.floatCount
      if not e.hasFloat: e.floatMin = x; e.floatMax = x; e.hasFloat = true
      else:
        if x < e.floatMin: e.floatMin = x
        if x > e.floatMax: e.floatMax = x
      if x == 0.0 and (1.0 / x) == -Inf: inc e.negZero
      if x != x or x == Inf or x == -Inf: inc e.nonFinite
      elif not p0SafeF(x): inc e.safeViol
      p0Table[key] = e
    except CatchableError: discard
  proc p0RecordI(key: string, v: int64) =
    try:
      var e = p0Table.getOrDefault(key)
      inc e.total
      inc e.intCount
      if not e.hasInt: e.intMin = v; e.intMax = v; e.hasInt = true
      else:
        if v < e.intMin: e.intMin = v
        if v > e.intMax: e.intMax = v
      if abs(v.float) > P0SafeMax: inc e.safeViol
      p0Table[key] = e
    except CatchableError: discard
  proc p0RecordO(key: string) =
    try:
      var e = p0Table.getOrDefault(key)
      inc e.total
      inc e.otherCount
      p0Table[key] = e
    except CatchableError: discard
  proc p0ScanBody(co: CachedOps, tgt, jumpPc: int): string =
    ## One-off body inventory for a loop [tgt..jumpPc]: opcode histogram
    ## plus call targets and an effect verdict. Runs once per loop (on a
    ## late hit, so call sites are resolved). Never raises.
    try:
      var hist = initTable[string, int]()
      var calls: seq[string] = @[]
      var effects: seq[string] = @[]
      for pc in tgt .. jumpPc:
        if pc < 0 or pc >= co.opcodes.len: continue
        let oname = $co.opcodes[pc]
        hist.mgetOrPut(oname, 0).inc
        case co.opcodes[pc]
        of opcSetF, opcSetI, opcSetJ, opcSetDyn, opcPopG, opcConstrObj, opcConstrArray,
            opcThrow, opcImportModule, opcCreateCoro, opcCoroResume,
            opcCoroYield:
          if oname notin effects: effects.add(oname)
        of opcCallD:
          var cn = "unresolved"
          if pc < co.callSites.len and co.callSites[pc].resolved and
              co.callSites[pc].targetProc != nil:
            cn = co.callSites[pc].targetProc.name
          if cn notin calls: calls.add("D:" & cn)
        of opcCallI:
          if "I:indirect" notin calls: calls.add("I:indirect")
        else: discard
      var hs: seq[string] = @[]
      for k in hist.keys: hs.add(k & "=" & $hist[k])
      sort(hs)
      result = "ops[" & hs.join(",") & "] calls[" & calls.join(",") & "]"
      if effects.len > 0:
        result &= " EFFECTS[" & effects.join(",") & "]"
      else:
        result &= " EFFECTFREE-otherwise"
    except CatchableError:
      result = "scan-failed"
  proc p0RecordLoop(cid: int, tgt, jumpPc, depth: int, sig: string,
      co: CachedOps): string =
    ## Returns a body verdict string only on the scan hit (100th), else "".
    ## Never raises; all failures yield "".
    try:
      let key = "c" & $cid & "@" & $tgt & "<-" & $jumpPc
      var e = p0Loops.getOrDefault(key)
      inc e.hits
      if depth > e.maxDepth: e.maxDepth = depth
      if e.sigs.len < 8:
        if sig notin e.sigs: e.sigs.add(sig)
      else:
        if sig notin e.sigs: inc e.sigExtra
      result = ""
      if not e.bodyDone and e.hits >= 100:
        result = p0ScanBody(co, tgt, jumpPc)
        e.bodyVerdict = result
        e.bodyDone = true
      p0Loops[key] = e
    except CatchableError:
      result = ""
  proc p0Dump() =
    try:
      if p0Table.len > 0:
        var keys: seq[string] = @[]
        for k in p0Table.keys: keys.add(k)
        sort(keys)
        var f = open("/tmp/p0profile.txt", fmWrite)
        for k in keys:
          let e = p0Table[k]
          f.writeLine(k & " total=" & $e.total &
            " int=" & $e.intCount &
            (if e.hasInt: " [" & $e.intMin & ".." & $e.intMax & "]" else: "") &
            " float=" & $e.floatCount &
            (if e.hasFloat: " [" & $e.floatMin & ".." & $e.floatMax & "]"
              else: "") &
            " other=" & $e.otherCount &
            " safeViol=" & $e.safeViol & " negZero=" & $e.negZero &
            " nonFinite=" & $e.nonFinite)
        f.close()
      if p0Loops.len > 0:
        var lkeys: seq[string] = @[]
        for k in p0Loops.keys: lkeys.add(k)
        sort(lkeys)
        var g = open("/tmp/p0loops.txt", fmWrite)
        for k in lkeys:
          let e = p0Loops[k]
          g.writeLine(k &
            " hits=" & $e.hits & " maxDepth=" & $e.maxDepth &
            " sigs=" & $e.sigs & " extra=" & $e.sigExtra &
            " body=" & e.bodyVerdict)
        g.close()
      stderr.writeLine("[p0] dumped " & $p0Table.len & " value sites, " &
        $p0Loops.len & " loops")
    except CatchableError: discard
  addExitProc(p0Dump)

proc `{}`[T](x: seq[T], i: int): ptr UncheckedArray[T] =
  result = cast[ptr UncheckedArray[T]](x[i].unsafeAddr)

proc `{}`[T](x: seq[T], i: BackwardsIndex): ptr UncheckedArray[T] =
  result = x{x.len - i.int}

#
# Forward declarations
#
proc parseChunk(currentChunk: Chunk): CachedOps

# proc ffiTypeFor(typeId: TypeId): ptr Type =
#   # FFI helpers
#   case typeId
#   of tyBool, tyInt: addr type_sint64
#   of tyFloat: addr type_double
#   of tyString: addr type_pointer
#   of tyPointer: addr type_pointer
#   else: addr type_void

template regDst*(co: CachedOps, i: int): int =
  ## First packed register (dst / src / sole operand) of instruction `i`.
  co.arg1[i].int and 0xFFFF

template regA*(co: CachedOps, i: int): int =
  ## Second packed register of instruction `i`.
  (co.arg1[i] shr 16).int and 0xFFFF

template regB*(co: CachedOps, i: int): int =
  ## Third packed register of instruction `i` (0xFFFF when unused).
  (co.arg1[i] shr 32).int and 0xFFFF

template getArg2Str*(co: CachedOps, i: int, currentChunk: Chunk): string =
  ## String-table lookup for operands packed into `arg2` (mirrors
  ## `getArg1Str` for the stack decoder).
  let id = co.arg2[i].uint16
  if id < uint16(currentChunk.strings.len):
    currentChunk.strings[id]
  else:
    raise newException(IndexDefect, "String index " & $id & " out of bounds for chunk " & $currentChunk)

proc parseChunk(currentChunk: Chunk): CachedOps =
  # Register-bytecode decoder. Produces the same CachedOps arrays as the
  # stack decoder, with `arg1` packing up to three u16 register indexes
  # (dst | a<<16 | b<<32), `arg2`/`arg3` carrying immediates and call
  # operands, and `frameSize` as the frame high-water mark (max touched
  # register + 1) used to size register windows at call entry.
  var pc = currentChunk.code{0}
  let base = cast[int](pc)
  let codeLen = currentChunk.code.len

  proc readArg[T](pc: var ptr UncheckedArray[uint8]): T =
    result = pc.read[:T](0); inc(pc, sizeof(T))

  var
    opcodes: seq[Opcode]
    arg1: seq[int64]
    arg2: seq[int64]
    arg3: seq[int64]
    flags: seq[int16]
    byteOffsets: seq[int]
    jumpTargets: seq[int]
    strKeys: seq[seq[uint16]]
    frameSize = 1

  template touch(r: int) =
    if r + 1 > frameSize: frameSize = r + 1

  template pack2(a, b: int): int64 =
    a.int64 or (b.int64 shl 16)

  template pack3(a, b, c: int): int64 =
    a.int64 or (b.int64 shl 16) or (c.int64 shl 32)

  template addOp(oc: Opcode, a1: int64 = 0'i64, a2: int64 = 0'i64,
                 a3: int64 = 0'i64, k1: ArgKind = akNone, k2: ArgKind = akNone) =
    opcodes.add(oc)
    arg1.add(a1)
    arg2.add(a2)
    arg3.add(a3)
    flags.add(packFlags(k1, k2))
    byteOffsets.add(opByteOffset)
    jumpTargets.add(-1)
    strKeys.add(@[])

  while cast[int](pc) - base < codeLen:
    let opByteOffset = cast[int](pc) - base
    let oc = Opcode(pc[0])
    inc(pc)
    extendableCase "vmParseChunkCase":
      case oc
      of opcRNoop, opcRTryEnd, opcRReturnVoid:
        addOp(oc)
      of opcRLoadTrue, opcRLoadFalse:
        let d = readArg[uint16](pc).int
        touch(d)
        addOp(oc, d.int64)
      of opcRLoadNil, opcRLoadJNil, opcRLoadPointer:
        let d = readArg[uint16](pc).int
        let t = readArg[uint16](pc).int
        touch(d)
        addOp(oc, d.int64, t.int64, 0, akInt)
      of opcRLoadI:
        let d = readArg[uint16](pc).int
        let v = readArg[int64](pc)
        touch(d)
        addOp(oc, d.int64, v, 0, akInt)
      of opcRLoadF:
        let d = readArg[uint16](pc).int
        let v = readArg[float64](pc)
        touch(d)
        addOp(oc, d.int64, cast[int64](v), 0, akFloat)
      of opcRLoadS, opcRLoadG:
        let d = readArg[uint16](pc).int
        let sid = readArg[uint16](pc).int
        touch(d)
        addOp(oc, d.int64, sid.int64, 0, akString)
      of opcRLoadProc:
        let d = readArg[uint16](pc).int
        let fid = readArg[uint16](pc).int
        let pid = readArg[uint16](pc).int
        touch(d)
        addOp(oc, d.int64, fid.int64, pid.int64, akString, akInt)
      of opcRMove:
        let d = readArg[uint16](pc).int
        let s = readArg[uint16](pc).int
        touch(d); touch(s)
        addOp(oc, pack2(d, s))
      of opcRStoreG:
        let s = readArg[uint16](pc).int
        let sid = readArg[uint16](pc).int
        touch(s)
        addOp(oc, s.int64, sid.int64, 0, akString)
      of opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI,
         opcRAddF, opcRSubF, opcRMultF, opcRDivF,
         opcREqB, opcREqI, opcRLessI, opcRGreaterI,
         opcREqF, opcRLessF, opcRGreaterF, opcREqS, opcRConcatStr:
        let d = readArg[uint16](pc).int
        let a = readArg[uint16](pc).int
        let b = readArg[uint16](pc).int
        touch(d); touch(a); touch(b)
        addOp(oc, pack3(d, a, b))
      of opcRNegI, opcRNegF, opcRInvB:
        let d = readArg[uint16](pc).int
        let a = readArg[uint16](pc).int
        touch(d); touch(a)
        addOp(oc, pack2(d, a))
      of opcRInc, opcRDec:
        let r = readArg[uint16](pc).int
        touch(r)
        addOp(oc, r.int64)
      of opcRGetF:
        let d = readArg[uint16](pc).int
        let recv = readArg[uint16](pc).int
        let fld = readArg[uint16](pc).int
        touch(d); touch(recv)
        addOp(oc, pack2(d, recv), fld.int64)
      of opcRSetF:
        let recv = readArg[uint16](pc).int
        let val = readArg[uint16](pc).int
        let fld = readArg[uint16](pc).int
        touch(recv); touch(val)
        addOp(oc, pack2(recv, val), fld.int64)
      of opcRGetI:
        let d = readArg[uint16](pc).int
        let recv = readArg[uint16](pc).int
        let idx = readArg[uint16](pc).int
        touch(d); touch(recv); touch(idx)
        addOp(oc, pack2(d, recv), idx.int64)
      of opcRSetI:
        let recv = readArg[uint16](pc).int
        let idx = readArg[uint16](pc).int
        let val = readArg[uint16](pc).int
        touch(recv); touch(idx); touch(val)
        addOp(oc, pack2(recv, idx), val.int64)
      of opcRConstrArray:
        let d = readArg[uint16](pc).int
        let first = readArg[uint16](pc).int
        let cnt = readArg[uint16](pc).int
        touch(d)
        if cnt > 0: touch(first + cnt - 1)
        addOp(oc, pack2(d, first), cnt.int64)
      of opcRConstrObj:
        let d = readArg[uint16](pc).int
        let first = readArg[uint16](pc).int
        let cnt = readArg[uint16](pc).int
        touch(d)
        if cnt > 0: touch(first + cnt - 1)
        addOp(oc, pack2(d, first), cnt.int64)
        var keys: seq[uint16]
        for i in 0..<cnt:
          keys.add(readArg[uint16](pc))
        strKeys[^1] = keys
      of opcRGetJ:
        let d = readArg[uint16](pc).int
        let recv = readArg[uint16](pc).int
        let key = readArg[uint16](pc).int
        touch(d); touch(recv); touch(key)
        addOp(oc, pack2(d, recv), key.int64)
      of opcRSetJ:
        let recv = readArg[uint16](pc).int
        let key = readArg[uint16](pc).int
        let val = readArg[uint16](pc).int
        touch(recv); touch(key); touch(val)
        addOp(oc, pack2(recv, key), val.int64)
      of opcRGetDyn:
        let d = readArg[uint16](pc).int
        let recv = readArg[uint16](pc).int
        let key = readArg[uint16](pc).int
        touch(d); touch(recv); touch(key)
        addOp(oc, pack2(d, recv), key.int64)
      of opcRSetDyn:
        let d = readArg[uint16](pc).int
        let recv = readArg[uint16](pc).int
        let key = readArg[uint16](pc).int
        let val = readArg[uint16](pc).int
        touch(d); touch(recv); touch(key); touch(val)
        addOp(oc, pack3(d, recv, key), val.int64)
      of opcRDynOp, opcRPatOp:
        let d = readArg[uint16](pc).int
        let a = readArg[uint16](pc).int
        let b = readArg[uint16](pc).int
        let op = readArg[uint8](pc).int
        if b != 0xFFFF: touch(b)
        touch(d); touch(a)
        addOp(oc, pack3(d, a, b), op.int64)
      of opcRJump, opcRJumpBack, opcRTryBegin:
        let dist = readArg[uint16](pc).int
        addOp(oc, 0, dist.int64)
      of opcRJumpIfTrue, opcRJumpIfFalse:
        let r = readArg[uint16](pc).int
        let dist = readArg[uint16](pc).int
        touch(r)
        addOp(oc, r.int64, dist.int64)
      of opcRCallD:
        let d = readArg[uint16](pc).int
        let argBase = readArg[uint16](pc).int
        let argc = readArg[uint8](pc).int
        let fid = readArg[uint16](pc).int
        let pid = readArg[uint16](pc).int
        touch(d)
        if argc > 0: touch(argBase + argc - 1)
        addOp(oc, pack2(d, argBase), pid.int64,
              argc.int64 or (fid.int64 shl 16))
      of opcRCallI:
        let d = readArg[uint16](pc).int
        let callee = readArg[uint16](pc).int
        let argBase = readArg[uint16](pc).int
        let argc = readArg[uint8](pc).int
        touch(d); touch(callee)
        if argc > 0: touch(argBase + argc - 1)
        addOp(oc, pack2(d, callee), argBase.int64, argc.int64)
      of opcRReturnVal, opcRThrow, opcRCoroYield, opcRCatchValue:
        let r = readArg[uint16](pc).int
        touch(r)
        addOp(oc, r.int64)
      of opcRImportModule:
        let sid = readArg[uint16](pc).int
        addOp(oc, 0, sid.int64, 0, akString)
      of opcRHalt:
        let src = readArg[uint16](pc).int
        if src != 0xFFFF: touch(src)
        addOp(oc, src.int64)
      of opcRCreateCoro:
        let d = readArg[uint16](pc).int
        let pid = readArg[uint16](pc).int
        touch(d)
        addOp(oc, d.int64, pid.int64)
      of opcRCoroResume:
        let d = readArg[uint16](pc).int
        let coroR = readArg[uint16](pc).int
        let argBase = readArg[uint16](pc).int
        let argc = readArg[uint8](pc).int
        touch(d); touch(coroR)
        if argc > 0: touch(argBase + argc - 1)
        addOp(oc, pack2(d, coroR), argBase.int64, argc.int64)
      else:
        addOp(oc)

  # Precompute jump targets (same byte-distance algebra as the stack
  # decoder; conditional jumps carry their condition register first).
  var byteToOp = newSeq[int](codeLen)
  for i in 0..<codeLen:
    byteToOp[i] = -1

  for i, b in byteOffsets:
    if b >= 0 and b < codeLen:
      byteToOp[b] = i

  for i, oc in opcodes:
    case oc
    of opcRJump:
      let dist = arg2[i].int
      let targetByte = byteOffsets[i] + 1 + (dist - 1)
      if targetByte >= 0 and targetByte < codeLen:
        let j = byteToOp[targetByte]
        if j != -1: jumpTargets[i] = j
    of opcRJumpIfTrue, opcRJumpIfFalse:
      let dist = arg2[i].int
      let targetByte = byteOffsets[i] + 1 + 2 + (dist - 1)
      if targetByte >= 0 and targetByte < codeLen:
        let j = byteToOp[targetByte]
        if j != -1: jumpTargets[i] = j
    of opcRJumpBack:
      let dist = arg2[i].int
      let targetByte = byteOffsets[i] - dist
      if targetByte >= 0 and targetByte < codeLen:
        let j = byteToOp[targetByte]
        if j != -1: jumpTargets[i] = j
    else: discard # no jump target

  # sanity check — ensure all arrays are same length
  if opcodes.len != arg1.len or opcodes.len != arg2.len or opcodes.len != arg3.len or opcodes.len != flags.len or opcodes.len != byteOffsets.len or opcodes.len != jumpTargets.len or opcodes.len != strKeys.len:
    raise newException(IndexDefect, "parseChunk: cached ops arrays out-of-sync: opcodes=" & $opcodes.len &
            " arg1=" & $arg1.len & " arg2=" & $arg2.len & " arg3=" & $arg3.len & " flags=" & $flags.len & " off=" & $byteOffsets.len & " jmp=" & $jumpTargets.len & " keys=" & $strKeys.len)

  result = CachedOps(
    opcodes: opcodes,
    arg1: arg1,
    arg2: arg2,
    arg3: arg3,
    flags: flags,
    byteOffsets: byteOffsets,
    jumpTargets: jumpTargets,
    strKeys: strKeys,
    callSites: newSeq[CallSite](opcodes.len),
    frameSize: frameSize
  )

proc getCachedOps*(vm: Vm, currentChunk: Chunk): CachedOps =
  getCachedOpsWith(vm, currentChunk, parseChunk)

proc prewarmScriptOps*(vm: Vm, s: Script) =
  prewarmScriptOpsWith(vm, s, parseChunk)

proc formatVmTrace*(frames: seq[VmTraceFrame]): string =
  ## "  at name (file:ln:col)" lines for a captured trace (position
  ## omitted when the chunk carries no line info). Shared by the
  ## uncaught-error suffix and language `Error.stack` surfaces.
  var s = ""
  for f in frames:
    if f.file.len == 0 and f.ln == 0:
      s.add("\n  at " & f.procName)
    elif f.ln == 0:
      s.add("\n  at " & f.procName & " (" & f.file & ")")
    else:
      s.add("\n  at " & f.procName & " (" & f.file & ":" &
        $f.ln & ":" & $f.col & ")")
  s

const traceRecordableOps* = {opcRLoadI, opcRLoadTrue, opcRLoadFalse, opcRLoadNil,
  opcRLoadS,
  opcRMove, opcRInc, opcRDec,
  opcRLoadG, opcRStoreG,
  opcRLoadF, opcRNegF,
  opcRAddF, opcRSubF, opcRMultF, opcRDivF,
  opcREqF, opcRLessF, opcRGreaterF,
  opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI, opcRNegI,
  opcREqI, opcRLessI, opcRGreaterI,
  opcRInvB,
  opcRGetI, opcRSetI,
  opcRGetF, opcRSetF,
  opcRGetDyn, opcRSetDyn, opcRDynOp, opcRPatOp,
  opcRJump, opcRJumpIfTrue, opcRJumpIfFalse, opcRJumpBack,
  opcRCallD, opcRReturnVal, opcRReturnVoid, opcRHalt,
  opcRNoop}
  ## Opcodes the trace recorder may capture, taken path and
  ## not-taken path alike. One shared set: the two sites drifted
  ## apart once (PushS/GetDyn/DynOp missing from the not-taken
  ## list), which silently aborted recording for every loop whose
  ## not-taken region contained a dynamic access.

proc storeFieldValue(recv: Value, fld: int, val: Value) =
  ## Shared field/index store (mirrors the stack VM's `opcSetF`/`opcSetI`
  ## storage switch): raw storage for scalar kinds, one retain for refs,
  ## and the array-kind note every lane maintains for the JIT.
  case val.typeId
  of tyInt:
    recv.objectVal.fields[fld] =
      ValueStorage(typeId: tyInt, intVal: val.intVal)
    arrNoteStore(recv.objectVal, tyInt)
  of tyBool:
    recv.objectVal.fields[fld] =
      ValueStorage(typeId: tyBool, boolVal: val.boolVal)
    arrNoteStore(recv.objectVal, tyBool)
  of tyFloat:
    recv.objectVal.fields[fld] =
      ValueStorage(typeId: tyFloat, floatVal: val.floatVal)
    arrNoteStore(recv.objectVal, tyFloat)
  of tyNil:
    recv.objectVal.fields[fld] = ValueStorage(typeId: tyNil)
    arrNoteStore(recv.objectVal, tyNil)
  else:
    recv.objectVal.fields[fld] =
      ValueStorage(typeId: val.typeId, refVal: val)
    arrNoteStore(recv.objectVal, val.typeId)

proc interpret*(vm: Vm, script: Script, startChunk: Chunk,
        args: openArray[Value] = [],
        staticString: Option[string] = none(string),
        globaldata = newJObject(),
        localData = newJObject(),
        stepping: Coroutine = nil): Value {.discardable.} =
  ## Interpret register bytecode in the context of the provided script.
  ## Frames are windows into one flat register file: params at R0.., then
  ## locals, then temps (the codegen allocates frame slots via
  ## `varStackPos`). If `stepping` is provided, the VM runs the coroutine
  ## from its saved state until it yields or completes.
  let rvm = cast[RegisterVm](vm)
    ## Backend view for register-only state (fragment tables,
    ## loop hot counts); `vm` stays the public base type.
  var
    regs: seq[Value] = newSeqOfCap[Value](VMInitialPreallocatedStackSize)
    regsData: ptr UncheckedArray[Value] = nil
      ## Unchecked view of `regs` for the step loop (bounds checks
      ## removed; ensureRegs guarantees frame capacity). Refreshed
      ## whenever the seq grows or is reassigned.
    callStack: seq[CallFrame] = newSeqOfCap[CallFrame](256)
    script = script
    currentChunk  = startChunk
    cached = vm.getCachedOps(currentChunk)
    co = cached
    pcIdx  = 0
    frameBase = 0
    tryHandlers: seq[TryHandler] = @[]
      ## Active `try` regions, innermost last.
    routedValue: Value = nil
      ## Value routed to the current catch entry (`opcRCatchValue` source).
    haltResult: Value = nil
    hasHalt = false
    restoredDst = -1
      ## dst register of the frame `restoreFrame` just popped (-1 = none:
      ## imports and callback dispatches write no result register).
    activationDst = -1
      ## dst register of the resumer activation `restoreCoroActivation`
      ## just popped.
    recPendingTop = -1
    recPendingBack = -1
    recPendingChunk = -1
    recPendingDepth = -1
      ## Fragment candidate armed by the back-edge counter: the
      ## next arrival at recPendingTop in the armed chunk/depth
      ## validates the static pc range top..back and samples slot
      ## kinds there (see `LoopFragment`).

  proc ensureRegs(n: int) =
    if regs.len < n:
      let oldLen = regs.len
      regs.setLen(n)
      for i in oldLen..<n:
        regs[i] = Value(typeId: tyNil)
    if regs.len > 0:
      regsData = cast[ptr UncheckedArray[Value]](addr regs[0])

  for a in args:
    regs.add(a)
  if stepping == nil:
    vm.lastTrace = @[]

  # If stepping a coroutine, override state from the coroutine
  if stepping != nil:
    case stepping.state
    of csSuspended:
      regs = stepping.savedStack
      callStack = stepping.savedCallStack
      pcIdx = stepping.savedPcIdx
      currentChunk = stepping.savedChunk
      co = stepping.savedCachedOps
      cached = co
      frameBase = stepping.savedStackBottom
      script = stepping.script
    of csCreated:
      let p = stepping.callee
      if stepping.savedStack.len > 0:
        regs = stepping.savedStack
        callStack = stepping.savedCallStack
        frameBase = stepping.savedStackBottom
      currentChunk = p.chunk
      co = vm.getCachedOps(currentChunk)
      cached = co
      pcIdx = 0
      script = stepping.script
    else:
      raise newException(ValueError,
        "interpret: cannot step a coroutine in state " & $stepping.state)
    stepping.state = csRunning
  ensureRegs(frameBase + co.frameSize)
  if regs.len > 0:
    regsData = cast[ptr UncheckedArray[Value]](addr regs[0])

  when defined(features.vancode.jit):
    # Main-chunk JIT, mirroring the stack VM: run natively instead of
    # interpreting when the host enabled it (compileMainHook +
    # getOutput) and this entry ran hot. Nil = interpret normally.
    if stepping == nil and vm.preferences.enableHotCodeDetection:
      vm.markHot(startChunk)
      markHotChunkGlobal(startChunk)
    if stepping == nil and script.mainProc != nil and
       script.mainProc.jitForeign != nil:
      # Cached main compile from hot-loop promotion (see JumpBack).
      return script.mainProc.jitForeign(nil, 0)
    if stepping == nil and vm.jit.compileMainHook != nil and
        vm.preferences.enableHotCodeDetection and
        getGlobalHotChunkCount(startChunk) >=
          vm.preferences.hotChunkThreshold:
      let mainFn = vm.jit.compileMainHook(cast[pointer](vm),
        cast[pointer](script), cast[pointer](startChunk))
      if mainFn != nil:
        return mainFn(nil, 0)

  template storeFrame(dstR: int) =
    callStack.add(
      (
        currentChunk: currentChunk,
        cachedOps: co,
        pcIdx: pcIdx,
        stackBottom: frameBase,
        script: script,
        dstReg: dstR
      )
    )

  template restoreFrame() =
    let frame = callStack.pop()
    currentChunk = frame.currentChunk
    script = frame.script
    co = frame.cachedOps
    cached = co
    pcIdx = frame.pcIdx
    frameBase = frame.stackBottom
    restoredDst = frame.dstReg

  template pushCoroActivation(savedRegs: seq[Value], dstR: int) =
    ## Suspend the current activation so a coroutine can run in its place.
    vm.coroFrames.add(
      CoroFrame(
        resumer: vm.activeCoroutine,
        stack: savedRegs,
        callStack: callStack,
        pcIdx: pcIdx,
        chunk: currentChunk,
        co: co,
        stackBottom: frameBase,
        script: script,
        dstReg: dstR
      )
    )

  template restoreCoroActivation() =
    ## Return control to the innermost suspended activation, popping its
    ## frame and remembering its resume `dstReg` in `activationDst`.
    activationDst = -1
    if vm.coroFrames.len == 0:
      vm.activeCoroutine = nil
    else:
      let frame = vm.coroFrames[^1]
      vm.coroFrames.setLen(vm.coroFrames.len - 1)
      regs = frame.stack
      callStack = frame.callStack
      pcIdx = frame.pcIdx
      currentChunk = frame.chunk
      co = frame.co
      cached = co
      frameBase = frame.stackBottom
      script = frame.script
      vm.activeCoroutine = frame.resumer
      activationDst = frame.dstReg

    # Defensive: ensure pcIdx is valid
    if pcIdx < 0 or pcIdx >= co.opcodes.len:
      pcIdx = co.opcodes.len - 1
    # The saved activation is a prefix slice (below the resume args);
    # regrow the resumer frame so the delivery write lands in bounds.
    ensureRegs(frameBase + co.frameSize)

  template reloadChunk(newChunk: Chunk, newScript: Script) =
    # switch to a new chunk and script
    currentChunk = newChunk
    script = newScript
    cached = vm.getCachedOps(currentChunk)
    co = cached
    pcIdx = 0

  template captureVmTrace() =
    ## Snapshot the call stack into `vm.lastTrace` (error paths only).
    if vm.preferences.captureStackTraces:
      var frames: seq[VmTraceFrame] = @[]
      var nm0 = ""
      for pr in script.procs:
        if pr.kind == pkNative and pr.chunk == currentChunk:
          nm0 = pr.name
          break
      if nm0.len == 0:
        nm0 = "main"
      let curOff =
        if pcIdx >= 0 and pcIdx < co.byteOffsets.len: co.byteOffsets[pcIdx]
        else: 0
      let pos0 = currentChunk.lineAt(curOff)
      let fr0: VmTraceFrame = (nm0, pos0.file, pos0.ln, pos0.col)
      frames.add(fr0)
      for i in countdown(callStack.len - 1, 0):
        if frames.len >= 128:
          break
        let f = callStack[i]
        var nm = ""
        for pr in f.script.procs:
          if pr.kind == pkNative and pr.chunk == f.currentChunk:
            nm = pr.name
            break
        if nm.len == 0:
          nm = "main"
        let foff =
          if f.pcIdx >= 0 and f.pcIdx < f.cachedOps.byteOffsets.len:
            f.cachedOps.byteOffsets[f.pcIdx]
          else: 0
        let pos = f.currentChunk.lineAt(foff)
        frames.add((nm, pos.file, pos.ln, pos.col))
      vm.lastTrace = frames

  template defectValue(excName, msg: string): Value =
    ## Handler value for a converted engine defect: the language hook
    ## when set, else the message as a plain string.
    if vm.onDefectValue != nil:
      vm.onDefectValue(excName, msg)
    else:
      initValue(msg)

  template unwindToHandler(v: Value): bool =
    ## Pop the top handler, unwind frames to it, route `v` to the catch
    ## entry (`opcRCatchValue` reads it back), and jump there. The
    ## register file needs no truncation: catch code overwrites temps.
    if tryHandlers.len == 0:
      false
    else:
      let h = tryHandlers.pop()
      captureVmTrace()
      while callStack.len > h.callDepth:
        discard callStack.pop()
      frameBase = h.stackBottom
      if h.chunk != currentChunk:
        reloadChunk(h.chunk, h.script)
      else:
        script = h.script
      let routed = v
      routedValue = routed
      if vm.onRoutedError != nil:
        vm.onRoutedError(routed)
      pcIdx = h.catchOp - 1
      true

  template vmTraceSuffix(): string =
    ## "  at name (file:ln:col)" lines for the last captured trace.
    formatVmTrace(vm.lastTrace)

  template execCall(p: Proc, targetScript: Script, dst, argBase, argc: int) =
    ## Shared direct/indirect call sequence. `continue`s the main loop on
    ## native dispatch (the callee frame becomes current); foreign calls
    ## fall through with the result written to `dst`.
    # Arg binding mirrors the stack VM (`stackBottom = len -
    # paramCount`): the callee window binds the LAST paramCount
    # arguments, so a caller-prepended slot (e.g. a receiver `this`)
    # sits below the window instead of shifting every parameter.
    let bindOff = max(0, argc - p.paramCount)
    let bindArgc = argc - bindOff
    vm.markHotProc(p)
    when defined(features.vancode.jit):
      # JIT dispatch (whole-proc register compiler, `jit/jit.nim`):
      # compile once at the hot threshold, then run natively through
      # the same `ForeignProc` contract as a foreign call. Checked
      # before the tail-call shape so a compiled self-recursive proc
      # runs its whole tail loop natively.
      if p.kind == pkNative and p.jitForeign == nil and
         vm.jit.compileProcHook != nil and
         vm.preferences.enableHotCodeDetection and
         p.jitCallCount == vm.preferences.hotProcThreshold:
        let hookFn = vm.jit.compileProcHook(cast[pointer](vm),
          cast[pointer](p))
        if hookFn != nil:
          p.jitForeign = hookFn
      if p.kind == pkNative and p.jitForeign != nil:
        let jitResult =
          if bindArgc > 0:
            p.jitForeign(cast[StackView](addr regs[frameBase + argBase +
              bindOff]), bindArgc)
          else:
            p.jitForeign(nil, 0)
        if p.hasResult:
          regsData[frameBase + dst] = jitResult
        # Step over the call (the loop-bottom increment would land on
        # the result-consuming instruction): `continue` at the next
        # opcode, which for tail position is the `opcRReturnVal`
        # reading `dst` — same discipline as the stack VM's JIT path.
        inc(pcIdx)
        continue
    # Tail-call optimization: reuse the current frame when the call is
    # immediately returned (self-recursive shape, as in the stack VM).
    if p.kind == pkNative and p.chunk == currentChunk and
       pcIdx + 1 < co.opcodes.len and co.opcodes[pcIdx + 1] == opcRReturnVal and
       co.regDst(pcIdx + 1) == dst:
      var tailArgs = newSeq[Value](bindArgc)
      for i in 0..<bindArgc:
        tailArgs[i] = regsData[frameBase + argBase + bindOff + i]
      for i in 0..<bindArgc:
        regsData[frameBase + i] = tailArgs[i]
      ensureRegs(frameBase + max(co.frameSize, p.paramCount))
      pcIdx = 0
      continue
    case p.kind
    of pkNative:
      storeFrame(dst)
      let calleeBase = frameBase + argBase + bindOff
      script = targetScript
      currentChunk = p.chunk
      cached = vm.getCachedOps(currentChunk)
      co = cached
      ensureRegs(calleeBase + max(co.frameSize, p.paramCount))
      frameBase = calleeBase
      pcIdx = 0
      continue
    of pkForeign:
      let callResult =
        if bindArgc > 0:
          p.foreign(cast[StackView](addr regs[frameBase + argBase +
            bindOff]), bindArgc)
        else:
          p.foreign(nil, 0)
      if vm.pendingCallback != nil:
        let cb = vm.pendingCallback
        vm.pendingCallback = nil
        if p.hasResult:
          regsData[frameBase + dst] = callResult
        let cbId = cb.procVal.procId
        let cbScriptStr = cb.procVal.procScript
        var cbScript: Script = nil
        if cbScriptStr == currentChunk.file: cbScript = script
        elif cbScriptStr in script.scripts: cbScript = script.scripts[cbScriptStr]
        elif cbScriptStr in vm.importedModules: cbScript = vm.importedModules[cbScriptStr]
        if cbScript != nil and cbId >= 0 and cbId < cbScript.procs.len:
          let cbProc = cbScript.procs[cbId]
          if cbProc.kind == pkNative:
            storeFrame(dst)
            let cbBase = frameBase + argBase +
              max(0, argc - cbProc.paramCount)
            script = cbScript
            currentChunk = cbProc.chunk
            cached = vm.getCachedOps(currentChunk)
            co = cached
            ensureRegs(cbBase + max(co.frameSize, cbProc.paramCount))
            frameBase = cbBase
            pcIdx = 0
            continue
      if p.hasResult:
        regsData[frameBase + dst] = callResult

  template interpretStep() {.dirty.} =
    # Dirty (verbatim injection): the body keeps the exact name bindings
    # it had inline (`result` still binds to the enclosing proc).
    if pcIdx < 0 or pcIdx >= co.opcodes.len: break

    # Fragment execution: a validated hot loop with a compiled
    # native fragment runs here until its exit conditional fires.
    # Guard failures (-2) fall through to interpreting this lap.
    # Skipped inside try regions (fragment bodies have no calls
    # or throws by construction, and a defect inside would lose
    # its pc) and while stepping coroutines.
    if stepping == nil and tryHandlers.len == 0 and
       vm.jit.compileFragmentHook != nil and co.fragTops.len > 0 and
       pcIdx in co.fragTops:
      let fragKey = (cast[int](currentChunk), pcIdx)
      if rvm.loopFragments.hasKey(fragKey):
        let fragPtr = addr rvm.loopFragments[fragKey]
        if fragPtr.fn == nil and not fragPtr.failed:
          fragPtr.fn = vm.jit.compileFragmentHook(
            cast[pointer](vm), cast[pointer](script),
            cast[pointer](currentChunk), cast[pointer](fragPtr))
          when defined(features.vancode.jitLog):
            if fragPtr.fn != nil:
              stderr.writeLine "[jit-register] fragment compiled " &
                "top=", fragPtr.topPc, " back=", fragPtr.backPc
            else:
              stderr.writeLine "[jit-register] fragment compile " &
                "returned nil top=", fragPtr.topPc, " back=",
                fragPtr.backPc
          if fragPtr.fn == nil:
            fragPtr.failed = true
        if fragPtr.fn != nil and
           regs.len >= frameBase + fragPtr.frameSize:
          let fres = fragPtr.fn(
            cast[StackView](addr regs[frameBase]), fragPtr.frameSize)
          if fres != nil:
            if fres.intVal >= 0:
              for ei, ep in fragPtr.exitPcs:
                if ep.int == fres.intVal and
                   ei < fragPtr.exitCounts.len:
                  inc fragPtr.exitCounts[ei]
                  break
              inc fragPtr.exitTotal
              when defined(features.vancode.jitLog):
                if fragPtr.exitTotal mod 1024 == 0:
                  stderr.writeLine "[jit-register] fragment exits top=" &
                    $fragPtr.topPc & " total=" & $fragPtr.exitTotal &
                    " counts=" & $fragPtr.exitCounts
              pcIdx = fres.intVal
              fragPtr.deoptStreak = 0
              fragPtr.guardStreak = 0
            elif fres.intVal <= -jitDeoptBase:
              # Snapshot exit: native code materialized live slots
              # at the deopt pc; resume interpreting there.
              pcIdx = (-jitDeoptBase - fres.intVal).int
              inc fragPtr.deoptStreak
              if fragPtr.deoptStreak >= 64:
                fragPtr.failed = true
                when defined(features.vancode.jitLog):
                  stderr.writeLine "[jit-register] fragment " &
                    "deopt-disabled top=", fragPtr.topPc,
                    " exits=", fragPtr.exitCounts
            elif fres.intVal == -2:
              inc fragPtr.guardStreak
              if fragPtr.guardStreak >= 8:
                fragPtr.guardStreak = 0
                # Kind phase change: re-sample slot kinds from the
                # current frame and recompile on the next lap
                # (capped; identical kinds disable instead).
                if fragPtr.resamples < 4 and
                    regs.len >= frameBase + co.frameSize:
                  var newKinds = newSeq[int32](co.frameSize)
                  for ri in 0 ..< co.frameSize:
                    let rv = regsData[frameBase + ri]
                    newKinds[ri] = if rv == nil: tyNil.int32
                      else: rv.typeId.int32
                  if newKinds != fragPtr.kinds and
                     newKinds in fragPtr.seenKinds:
                    # Kinds oscillate between phases (A/B/A...):
                    # recompiling for a previously seen sample
                    # would thrash, so disable instead.
                    fragPtr.failed = true
                    when defined(features.vancode.jitLog):
                      stderr.writeLine "[jit-register] fragment " &
                        "oscillation-disabled top=", fragPtr.topPc,
                        " exits=", fragPtr.exitCounts
                  elif newKinds != fragPtr.kinds:
                    fragPtr.kinds = newKinds
                    fragPtr.fn = nil
                    fragPtr.failed = false
                    fragPtr.seenKinds.add(newKinds)
                    inc fragPtr.resamples
                    when defined(features.vancode.jitLog):
                      stderr.writeLine "[jit-register] fragment " &
                        "resampled top=", fragPtr.topPc,
                        " n=", fragPtr.resamples
                  else:
                    fragPtr.failed = true
                    when defined(features.vancode.jitLog):
                      stderr.writeLine "[jit-register] fragment " &
                        "guard-disabled top=", fragPtr.topPc,
                        " exits=", fragPtr.exitCounts
                else:
                  fragPtr.failed = true

    let oc = co.opcodes[pcIdx]

    # Fragment recording: at an armed loop top, validate the
    # static pc range and sample slot kinds. Valid shapes:
    # internal forward jumps and inner back-edges (nested loops,
    # diamonds), one or more exit targets past the back-edge
    # (conditionals or unconditional breaks), no conditional
    # back-edges, no calls-indirect/returns/try/coroutines.
    if recPendingTop >= 0 and pcIdx == recPendingTop and
       currentChunk != nil and
       cast[int](currentChunk) == recPendingChunk and
       callStack.len == recPendingDepth:
      let recTop = recPendingTop
      let recBack = recPendingBack
      let recKey = (recPendingChunk, recTop)
      var fit = recBack > recTop and recBack < co.opcodes.len
      var exitPcs: seq[int] = @[]
      if fit:
        for q in recTop .. recBack:
          let qoc = co.opcodes[q]
          case qoc
          of opcRJumpIfTrue, opcRJumpIfFalse:
            let t = co.jumpTargets[q]
            if t > recBack:
              if t notin exitPcs:
                exitPcs.add(t)
            elif t <= q or t < recTop:
              fit = false
              break
          of opcRJump:
            let t = co.jumpTargets[q]
            if t > recBack:
              if t notin exitPcs:
                exitPcs.add(t)
            elif t == q or t < recTop:
              fit = false
              break
          of opcRJumpBack:
            let t = co.jumpTargets[q]
            if q == recBack:
              if t != recTop:
                fit = false
                break
            elif t < recTop or t >= q:
              fit = false
              break
          of opcRReturnVal, opcRReturnVoid, opcRHalt,
             opcRTryBegin, opcRThrow, opcRCoroYield, opcRCoroResume,
             opcRCreateCoro, opcRImportModule:
            fit = false
            break
          else:
            discard
      recPendingTop = -1
      if fit and exitPcs.len > 0:
        var kinds = newSeq[int32](co.frameSize)
        for ri in 0 ..< co.frameSize:
          let rv = regsData[frameBase + ri]
          kinds[ri] = if rv == nil: tyNil.int32 else: rv.typeId.int32
        rvm.loopFragments[recKey] =
          LoopFragment(topPc: recTop, backPc: recBack, exitPcs: exitPcs,
            frameSize: co.frameSize, kinds: kinds,
            exitCounts: newSeq[int](exitPcs.len), seenKinds: @[kinds])
        if recTop notin co.fragTops:
          co.fragTops.add(recTop)
      else:
        when defined(features.vancode.jitLog):
          stderr.writeLine "[jit-register] fragment record rejected" &
            " top=", recTop, " back=", recBack, " exits=", exitPcs.len
        rvm.loopFragmentBad[recKey] = true

    # Main opcode dispatch. The `vmInterpretCase` anchor mirrors the
    # stack backend: host branches see `oc`, `co`, `regs`,
    # `frameBase` and the register packing templates.
    extendableCase "vmInterpretCase":
      case oc
      #
      # Loads
      #
      of opcRNoop:
        discard
      of opcRLoadTrue:
        regsData[frameBase + co.regDst(pcIdx)] = initValue(true)
      of opcRLoadFalse:
        regsData[frameBase + co.regDst(pcIdx)] = initValue(false)
      of opcRLoadNil:
        regsData[frameBase + co.regDst(pcIdx)] =
          initObject(co.arg2[pcIdx].uint16, nilObject)
      of opcRLoadJNil:
        regsData[frameBase + co.regDst(pcIdx)] = initValue(newJNull())
      of opcRLoadI:
        regsData[frameBase + co.regDst(pcIdx)] = initValue(co.arg2[pcIdx])
      of opcRLoadF:
        regsData[frameBase + co.regDst(pcIdx)] =
          initValue(cast[float64](co.arg2[pcIdx]))
      of opcRLoadS:
        regsData[frameBase + co.regDst(pcIdx)] =
          initValue(co.getArg2Str(pcIdx, currentChunk))
      of opcRLoadPointer:
        regsData[frameBase + co.regDst(pcIdx)] =
          initValue(cast[pointer](0), "")
      of opcRLoadG:
        regsData[frameBase + co.regDst(pcIdx)] =
          vm.globals[co.getArg2Str(pcIdx, currentChunk)]
      of opcRStoreG:
        vm.globals[co.getArg2Str(pcIdx, currentChunk)] =
          regsData[frameBase + co.regDst(pcIdx)]
      of opcRLoadProc:
        regsData[frameBase + co.regDst(pcIdx)] =
          initValue(co.arg3[pcIdx].int, co.getArg2Str(pcIdx, currentChunk))
      of opcRMove:
        regsData[frameBase + co.regDst(pcIdx)] =
          regsData[frameBase + co.regA(pcIdx)]
      #
      # Arithmetic (int lanes read `.intVal` directly, like the stack VM;
      # float lanes promote ints, like the stack VM)
      #
      of opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI:
        let aAI = regsData[frameBase + co.regA(pcIdx)].intVal
        let bAI = regsData[frameBase + co.regB(pcIdx)].intVal
        let rAI = case oc
          of opcRAddI: aAI + bAI
          of opcRSubI: aAI - bAI
          of opcRMultI: aAI * bAI
          of opcRDivI: aAI div bAI
          of opcRModI: aAI mod bAI
          else: 0
        regsData[frameBase + co.regDst(pcIdx)] = initValue(rAI)
      of opcRAddF, opcRSubF, opcRMultF, opcRDivF:
        let aAF = regsData[frameBase + co.regA(pcIdx)]
        let bAF = regsData[frameBase + co.regB(pcIdx)]
        let av = if aAF.typeId == tyInt: aAF.intVal.float else: aAF.floatVal
        let bv = if bAF.typeId == tyInt: bAF.intVal.float else: bAF.floatVal
        let rAF = case oc
          of opcRAddF: av + bv
          of opcRSubF: av - bv
          of opcRMultF: av * bv
          of opcRDivF: av / bv
          else: 0.0
        regsData[frameBase + co.regDst(pcIdx)] = initValue(rAF)
      of opcRNegI:
        regsData[frameBase + co.regDst(pcIdx)] =
          initValue(-regsData[frameBase + co.regA(pcIdx)].intVal)
      of opcRNegF:
        regsData[frameBase + co.regDst(pcIdx)] =
          initValue(-regsData[frameBase + co.regA(pcIdx)].floatVal)
      of opcRInvB:
        regsData[frameBase + co.regDst(pcIdx)] =
          initValue(not regsData[frameBase + co.regA(pcIdx)].boolVal)
      of opcRInc:
        let r = frameBase + co.regDst(pcIdx)
        regsData[r] = initValue(regsData[r].intVal + 1)
      of opcRDec:
        let r = frameBase + co.regDst(pcIdx)
        regsData[r] = initValue(regsData[r].intVal - 1)
      #
      # Comparisons / strings
      #
      of opcREqB:
        regsData[frameBase + co.regDst(pcIdx)] = initValue(
          regsData[frameBase + co.regA(pcIdx)].boolVal ==
          regsData[frameBase + co.regB(pcIdx)].boolVal)
      of opcREqI:
        regsData[frameBase + co.regDst(pcIdx)] = initValue(
          regsData[frameBase + co.regA(pcIdx)].intVal ==
          regsData[frameBase + co.regB(pcIdx)].intVal)
      of opcRLessI:
        regsData[frameBase + co.regDst(pcIdx)] = initValue(
          regsData[frameBase + co.regA(pcIdx)].intVal <
          regsData[frameBase + co.regB(pcIdx)].intVal)
      of opcRGreaterI:
        regsData[frameBase + co.regDst(pcIdx)] = initValue(
          regsData[frameBase + co.regA(pcIdx)].intVal >
          regsData[frameBase + co.regB(pcIdx)].intVal)
      of opcREqF, opcRLessF, opcRGreaterF:
        let aCF = regsData[frameBase + co.regA(pcIdx)]
        let bCF = regsData[frameBase + co.regB(pcIdx)]
        let av = if aCF.typeId == tyInt: aCF.intVal.float else: aCF.floatVal
        let bv = if bCF.typeId == tyInt: bCF.intVal.float else: bCF.floatVal
        let rCF = case oc
          of opcREqF: av == bv
          of opcRLessF: av < bv
          else: av > bv
        regsData[frameBase + co.regDst(pcIdx)] = initValue(rCF)
      of opcREqS:
        regsData[frameBase + co.regDst(pcIdx)] = initValue(
          strFlat(regsData[frameBase + co.regA(pcIdx)]) ==
          strFlat(regsData[frameBase + co.regB(pcIdx)]))
      of opcRConcatStr:
        let aCS = regsData[frameBase + co.regA(pcIdx)]
        let bCS = regsData[frameBase + co.regB(pcIdx)]
        var resultCS = strConcatValues(aCS, bCS)
        if aCS != nil and bCS != nil and aCS.typeId == tyString and
           bCS.typeId == tyString:
          strCombineMeta(resultCS, aCS, bCS)
        regsData[frameBase + co.regDst(pcIdx)] = resultCS
      #
      # Arrays / objects / JSON / dynamic shapes
      #
      of opcRConstrArray:
        let count = co.arg2[pcIdx].int
        var arr = initArray(count)
        if count > 0:
          let first = frameBase + co.regA(pcIdx)
          for i in 0..<count:
            arr.objectVal.fields[i] = regsData[first + i].toStorage
          arrKindRecompute(arr.objectVal)
        regsData[frameBase + co.regDst(pcIdx)] = arr
      of opcRConstrObj:
        let count = co.arg2[pcIdx].int
        var obj = initObject(tyObjectStorage, count)
        if count > 0:
          let first = frameBase + co.regA(pcIdx)
          let keys = co.strKeys[pcIdx]
          for i in 0 ..< count:
            if i < keys.len:
              obj.objectVal.keys.add(currentChunk.strings[keys[i]])
            obj.objectVal.fields[i] = regsData[first + i].toStorage
          arrKindRecompute(obj.objectVal)
        regsData[frameBase + co.regDst(pcIdx)] = obj
      of opcRGetF:
        let recvGF = regsData[frameBase + co.regA(pcIdx)]
        regsData[frameBase + co.regDst(pcIdx)] =
          recvGF.objectVal.fields[co.arg2[pcIdx].int].toValue
      of opcRSetF:
        storeFieldValue(regsData[frameBase + co.regDst(pcIdx)], co.arg2[pcIdx].int,
                        regsData[frameBase + co.regA(pcIdx)])
      of opcRGetI:
        let idxGI = regsData[frameBase + co.arg2[pcIdx].int].intVal
        let recvGI = regsData[frameBase + co.regA(pcIdx)]
        regsData[frameBase + co.regDst(pcIdx)] =
          recvGI.objectVal.fields[idxGI].toValue
      of opcRSetI:
        let idxSI = regsData[frameBase + co.regA(pcIdx)].intVal
        storeFieldValue(regsData[frameBase + co.regDst(pcIdx)], idxSI.int,
                        regsData[frameBase + co.arg2[pcIdx].int])
      of opcRGetJ:
        let keyGJ = regsData[frameBase + co.arg2[pcIdx].int]
        let objGJ = regsData[frameBase + co.regA(pcIdx)]
        var jsonValue: JsonNode
        case keyGJ.typeId
        of tyInt:
          jsonValue = objGJ.jsonVal[keyGJ.intVal.int]
        of tyString:
          jsonValue = objGJ.jsonVal[strFlat(keyGJ)]
        else: discard
        regsData[frameBase + co.regDst(pcIdx)] = initValue(jsonValue)
      of opcRSetJ:
        let valSJ = regsData[frameBase + co.arg2[pcIdx].int]
        let keySJ = regsData[frameBase + co.regA(pcIdx)]
        let recvSJ = regsData[frameBase + co.regDst(pcIdx)]
        if recvSJ == nil or recvSJ.typeId != tyJsonStorage or
           recvSJ.jsonVal == nil:
          raise newException(FieldDefect, "opcRSetJ on non-JSON value")
        let jv = recvSJ.jsonVal
        if jv.kind == JObject:
          let (ok, k) = dynObjectKey(keySJ)
          if not ok:
            raise newException(FieldDefect, "opcRSetJ: invalid object key")
          jv[k] = jsonOfValue(valSJ)
        elif jv.kind == JArray:
          let (ok, n) = dynArrayPos(keySJ)
          if not ok or n < 0 or n >= jv.len:
            raise newException(IndexDefect,
              "opcRSetJ: array index out of range")
          jv.elems[n.int] = jsonOfValue(valSJ)
        else:
          raise newException(FieldDefect, "opcRSetJ on non-container JSON")
      of opcRGetDyn:
        regsData[frameBase + co.regDst(pcIdx)] = dynGetProp(
          regsData[frameBase + co.regA(pcIdx)],
          regsData[frameBase + co.arg2[pcIdx].int])
      of opcRSetDyn:
        regsData[frameBase + co.regDst(pcIdx)] = dynSetProp(
          regsData[frameBase + co.regA(pcIdx)],
          regsData[frameBase + co.regB(pcIdx)],
          regsData[frameBase + co.arg2[pcIdx].int])
      of opcRDynOp:
        let opId = DynOpId(co.arg2[pcIdx].int)
        if opId.int < dopNeg.int:
          regsData[frameBase + co.regDst(pcIdx)] = dynBinaryOp(opId,
            regsData[frameBase + co.regA(pcIdx)],
            regsData[frameBase + co.regB(pcIdx)])
        else:
          regsData[frameBase + co.regDst(pcIdx)] = dynUnaryOp(opId,
            regsData[frameBase + co.regA(pcIdx)])
      of opcRPatOp:
        let opId = PatOpId(co.arg2[pcIdx].int)
        if opId.int < popArrTail.int:
          regsData[frameBase + co.regDst(pcIdx)] = dynPatOp(opId,
            regsData[frameBase + co.regA(pcIdx)], nil)
        else:
          regsData[frameBase + co.regDst(pcIdx)] = dynPatOp(opId,
            regsData[frameBase + co.regA(pcIdx)],
            regsData[frameBase + co.regB(pcIdx)])
      #
      # Modules
      #
      of opcRImportModule:
        let chunkPath = co.getArg2Str(pcIdx, currentChunk)
        let other = script.scripts[chunkPath]
        storeFrame(-1)
        let importedBase = frameBase + co.frameSize
        inc(vm.lvl) # increase module import level
        reloadChunk(other.mainChunk, other)
        ensureRegs(importedBase + co.frameSize)
        frameBase = importedBase
        continue # jump to new chunk
      #
      # Control flow
      #
      of opcRJump:
        let tgt = co.jumpTargets[pcIdx]
        if tgt >= 0: pcIdx = tgt - 1
      of opcRJumpIfTrue:
        let val = regsData[frameBase + co.regDst(pcIdx)]
        let cond =
          if val == nil: false
          else:
            case val.typeId
            of tyBool: val.boolVal
            of tyJsonStorage:
              val.jsonVal != nil and val.jsonVal.kind == JBool and val.jsonVal.bVal
            else: false
        if cond:
          let tgt = co.jumpTargets[pcIdx]
          if tgt >= 0:
            pcIdx = tgt - 1
      of opcRJumpIfFalse:
        let val = regsData[frameBase + co.regDst(pcIdx)]
        let cond =
          if val == nil: false
          else:
            case val.typeId
            of tyBool: val.boolVal
            of tyJsonStorage:
              val.jsonVal != nil and val.jsonVal.kind == JBool and val.jsonVal.bVal
            else: false
        if not cond:
          let tgt = co.jumpTargets[pcIdx]
          if tgt >= 0:
            pcIdx = tgt - 1
      of opcRJumpBack:
        let tgt = co.jumpTargets[pcIdx]
        let backPcInstr = pcIdx
        if tgt >= 0:
          pcIdx = tgt - 1
          when defined(features.vancode.jit):
            # Hot-loop promotion: count back-edges; at the threshold,
            # compile the enclosing proc natively (dispatch happens
            # at the next call). The current frame keeps interpreting,
            # so results are exact by construction.
            if vm.preferences.enableHotCodeDetection and
               vm.jit.compileProcHook != nil:
              let key = (cast[int](currentChunk), tgt)
              rvm.loopHotCounts[key] =
                rvm.loopHotCounts.getOrDefault(key) + 1
              if rvm.loopHotCounts[key] ==
                  vm.preferences.hotLoopThreshold:
                var promoted = false
                for p in script.procs:
                  if p.kind == pkNative and
                     p.chunk == currentChunk and p.jitForeign == nil:
                    let fn = vm.jit.compileProcHook(
                      cast[pointer](vm), cast[pointer](p))
                    if fn != nil:
                      p.jitForeign = fn
                    promoted = true
                    break
                if not promoted and currentChunk == script.mainChunk and
                   vm.jit.compileMainHook != nil and
                   (script.mainProc == nil or
                    script.mainProc.jitForeign == nil):
                  # Main-chunk loop: compile the whole main chunk and
                  # cache it on `script.mainProc`; the interpret()
                  # entry dispatch runs it natively from the next run.
                  let mainFn = vm.jit.compileMainHook(
                    cast[pointer](vm), cast[pointer](script),
                    cast[pointer](currentChunk))
                  if mainFn != nil and script.mainProc != nil:
                    script.mainProc.jitForeign = mainFn
                # Arm fragment recording for the best candidate:
                # among loop tops in this chunk at or past the
                # threshold, prefer the deepest nested (innermost
                # loops usually dominate execution), then the
                # highest back-edge count. Validation happens on
                # the next lap at the chosen top.
                var bestTop = -1
                var bestBack = -1
                var bestDepth = -1
                var bestCount = -1
                for (kCand, cCand) in rvm.loopHotCounts.pairs:
                  if kCand[0] != cast[int](currentChunk) or
                     cCand < vm.preferences.hotLoopThreshold:
                    continue
                  if rvm.loopFragments.hasKey(kCand) or
                     rvm.loopFragmentBad.getOrDefault(kCand):
                    continue
                  var candBack = -1
                  var candDepth = 0
                  for q in 0 ..< co.opcodes.len:
                    if co.opcodes[q] == opcRJumpBack and
                       co.jumpTargets[q] == kCand[1]:
                      candBack = q
                      for q2 in 0 ..< co.opcodes.len:
                        if co.opcodes[q2] == opcRJumpBack and
                           co.jumpTargets[q2] < kCand[1] and q2 > q:
                          inc candDepth
                      break
                  if candBack < 0:
                    continue
                  if candDepth > bestDepth or
                     (candDepth == bestDepth and cCand > bestCount):
                    bestTop = kCand[1]
                    bestBack = candBack
                    bestDepth = candDepth
                    bestCount = cCand
                if bestTop >= 0:
                  recPendingTop = bestTop
                  recPendingBack = bestBack
                  recPendingChunk = cast[int](currentChunk)
                  recPendingDepth = callStack.len
              elif vm.preferences.hotLoopThreshold > 0 and
                   rvm.loopHotCounts[key] >
                     vm.preferences.hotLoopThreshold and
                   rvm.loopHotCounts[key] mod
                     (vm.preferences.hotLoopThreshold * 4) == 0:
                # Phase re-arm: a fragment whose compilation
                # returned nil under an earlier kind regime may
                # compile after a kind phase change. Retry at
                # sparse multiples; identical or previously seen
                # kinds stay failed (oscillation guard shared
                # with the guard-resample path).
                let fk = (cast[int](currentChunk), tgt)
                if rvm.loopFragments.hasKey(fk):
                  let fp = addr rvm.loopFragments[fk]
                  if fp.failed and fp.fn == nil and
                     fp.resamples < 4 and
                     regs.len >= frameBase + co.frameSize:
                    var sampleKinds = newSeq[int32](co.frameSize)
                    for ri in 0 ..< co.frameSize:
                      let rv = regsData[frameBase + ri]
                      sampleKinds[ri] = if rv == nil: tyNil.int32
                        else: rv.typeId.int32
                    if sampleKinds != fp.kinds and
                       sampleKinds notin fp.seenKinds:
                      fp.kinds = sampleKinds
                      fp.seenKinds.add(sampleKinds)
                      fp.failed = false
                      inc fp.resamples
                      when defined(features.vancode.jitLog):
                        stderr.writeLine "[jit-register] fragment " &
                          "re-armed top=", fp.topPc,
                          " n=", fp.resamples
      of opcRTryBegin:
        # Push a handler: resolve the u16 catch distance to an op index
        # (binary search over ascending byte offsets).
        let dist = co.arg2[pcIdx].int
        let targetByte = co.byteOffsets[pcIdx] + 1 + (dist - 1)
        var targetOp = -1
        var loB = 0
        var hiB = co.byteOffsets.len - 1
        while loB <= hiB:
          let midB = (loB + hiB) shr 1
          if co.byteOffsets[midB] == targetByte:
            targetOp = midB
            break
          elif co.byteOffsets[midB] < targetByte:
            loB = midB + 1
          else:
            hiB = midB - 1
        if targetOp < 0:
          raise newException(ValueError, "opcRTryBegin: bad catch target")
        tryHandlers.add((catchOp: targetOp, stackLen: 0,
          callDepth: callStack.len, stackBottom: frameBase,
          chunk: currentChunk, script: script))
      of opcRTryEnd:
        # Codegen balances every begin; tolerate strays.
        if tryHandlers.len > 0:
          discard tryHandlers.pop()
      of opcRThrow:
        let thrownVal = regsData[frameBase + co.regDst(pcIdx)]
        if not unwindToHandler(thrownVal):
          captureVmTrace()
          raise newException(CatchableError,
            throwDisplay(thrownVal) & vmTraceSuffix())
      of opcRCatchValue:
        regsData[frameBase + co.regDst(pcIdx)] = routedValue
      #
      # Calls
      #
      of opcRCallD:
        let dst = co.regDst(pcIdx)
        let argBase = co.regA(pcIdx)
        let argc = (co.arg3[pcIdx] and 0xFF).int
        let procId = co.arg2[pcIdx].int
        var targetScript: Script
        var p: Proc
        if co.callSites[pcIdx].resolved:
          targetScript = co.callSites[pcIdx].target
          p = co.callSites[pcIdx].targetProc
        else:
          let chunkPath = currentChunk.strings[(co.arg3[pcIdx] shr 16).uint16]
          targetScript =
            if chunkPath == currentChunk.file: script
            else:
              if chunkPath in script.scripts:
                script.scripts[chunkPath]
              else:
                if chunkPath in vm.importedModules:
                  vm.importedModules[chunkPath]
                elif procId >= 0 and procId < script.procs.len:
                  script
                else:
                  raise newException(ValueError,
                    "opcRCallD: target module not found: " & chunkPath)
          if procId < 0 or procId >= targetScript.procs.len:
            raise newException(ValueError,
              "opcRCallD: proc " & $procId & " not found in '" & chunkPath &
              "' (" & $targetScript.procs.len & " procs)")
          p = targetScript.procs[procId]
          co.callSites[pcIdx].target = targetScript
          co.callSites[pcIdx].targetProc = p
          if p.kind == pkNative and p.chunk != nil:
            co.callSites[pcIdx].calleeOps = vm.getCachedOps(p.chunk)
          co.callSites[pcIdx].resolved = true
        execCall(p, targetScript, dst, argBase, argc)
      of opcRCallI:
        let dst = co.regDst(pcIdx)
        let calleeReg = co.regA(pcIdx)
        let argBase = co.arg2[pcIdx].int
        let argc = co.arg3[pcIdx].int
        let procVal = regsData[frameBase + calleeReg]
        if procVal.typeId != tyProc:
          raise newException(ValueError, "opcRCallI: expected a proc value")
        let pId = procVal.procVal.procId
        let pScript = procVal.procVal.procScript
        var targetScript: Script = nil
        if pScript == currentChunk.file: targetScript = script
        elif pScript in script.scripts: targetScript = script.scripts[pScript]
        elif pScript in vm.importedModules: targetScript = vm.importedModules[pScript]
        elif pId >= 0 and pId < script.procs.len:
          targetScript = script
        if targetScript == nil or pId < 0 or pId >= targetScript.procs.len:
          raise newException(ValueError, "opcRCallI: target proc not found")
        let p = targetScript.procs[pId]
        execCall(p, targetScript, dst, argBase, argc)
      of opcRReturnVal:
        let rv = regsData[frameBase + co.regDst(pcIdx)]
        if stepping != nil:
          stepping.state = csCompleted
          stepping.result = rv
          return rv
        if callStack.len == 0:
          if vm.activeCoroutine != nil:
            let coro = vm.activeCoroutine
            coro.state = csCompleted
            coro.result = rv
            restoreCoroActivation()
            if activationDst >= 0:
              regsData[frameBase + activationDst] = rv
          else:
            return rv
        else:
          restoreFrame()
          if restoredDst >= 0:
            regsData[frameBase + restoredDst] = rv
      of opcRReturnVoid:
        if stepping != nil:
          stepping.state = csCompleted
          stepping.result = Value(typeId: tyNil)
          return Value(typeId: tyNil)
        if callStack.len == 0 and vm.activeCoroutine != nil:
          let coro = vm.activeCoroutine
          coro.state = csCompleted
          coro.result = Value(typeId: tyNil)
          restoreCoroActivation()
          if activationDst >= 0:
            regsData[frameBase + activationDst] = Value(typeId: tyNil)
        elif callStack.len == 0:
          return Value(typeId: tyNil)
        else:
          restoreFrame()
      #
      # Coroutines
      #
      of opcRCreateCoro:
        let pid = co.arg2[pcIdx].int
        if pid < 0 or pid >= script.procs.len:
          raise newException(ValueError,
            "opcRCreateCoro: invalid proc id " & $pid)
        let p = script.procs[pid]
        if p.kind != pkNative:
          raise newException(ValueError,
            "opcRCreateCoro: only native procs can be used as coroutines")
        let coro = Coroutine(state: csCreated, callee: p, script: script)
        regsData[frameBase + co.regDst(pcIdx)] =
          initValue[Coroutine](tyCoroutine, coro)
      of opcRCoroResume:
        let dst = co.regDst(pcIdx)
        let coroR = co.regA(pcIdx)
        let argBase = co.arg2[pcIdx].int
        let argc = co.arg3[pcIdx].int
        let coroVal = regsData[frameBase + coroR]
        if coroVal.typeId != tyCoroutine:
          raise newException(ValueError,
            "opcRCoroResume: expected a coroutine value, got typeId " & $coroVal.typeId)
        if coroVal.objectVal == nil or coroVal.objectVal.foreign.data == nil:
          raise newException(ValueError,
            "opcRCoroResume: invalid coroutine value")
        let coro = cast[Coroutine](coroVal.objectVal.foreign.data)
        case coro.state
        of csCreated:
          let paramCount = coro.callee.paramCount
          if argc < paramCount:
            raise newException(ValueError,
              "opcRCoroResume: not enough arguments for coroutine" &
              " (need " & $paramCount & ", have " & $argc & ")")
          pushCoroActivation(regs[0..<frameBase + argBase], dst)
          vm.activeCoroutine = coro
          var coroRegs = newSeqOfCap[Value](VMInitialPreallocatedStackSize)
          for i in 0..<paramCount:
            coroRegs.add(regsData[frameBase + argBase + i])
          regs = coroRegs
          frameBase = 0
          callStack = newSeqOfCap[CallFrame](256)
          let p = coro.callee
          script = coro.script
          currentChunk = p.chunk
          cached = vm.getCachedOps(currentChunk)
          co = cached
          ensureRegs(co.frameSize)
          pcIdx = 0
          coro.state = csRunning
          continue
        of csSuspended:
          pushCoroActivation(regs, dst)
          regs = coro.savedStack
          callStack = coro.savedCallStack
          pcIdx = coro.savedPcIdx
          currentChunk = coro.savedChunk
          co = coro.savedCachedOps
          cached = co
          frameBase = coro.savedStackBottom
          script = coro.script
          vm.activeCoroutine = coro
          coro.state = csRunning
          if regs.len > 0:
            regsData = cast[ptr UncheckedArray[Value]](addr regs[0])
          continue
        of csRunning:
          raise newException(ValueError,
            "opcRCoroResume: coroutine is already running")
        of csCompleted, csErrored:
          raise newException(ValueError,
            "opcRCoroResume: coroutine is already completed")
      of opcRCoroYield:
        let val = regsData[frameBase + co.regDst(pcIdx)]
        if stepping != nil:
          stepping.savedStack = regs
          stepping.savedCallStack = callStack
          stepping.savedPcIdx = pcIdx + 1
          stepping.savedChunk = currentChunk
          stepping.savedCachedOps = co
          stepping.savedStackBottom = frameBase
          stepping.state = csSuspended
          stepping.result = val
          return val
        if vm.activeCoroutine == nil:
          raise newException(ValueError,
            "opcRCoroYield: yield outside of a coroutine")
        let coro = vm.activeCoroutine
        coro.savedStack = regs
        coro.savedCallStack = callStack
        coro.savedPcIdx = pcIdx + 1
        coro.savedChunk = currentChunk
        coro.savedCachedOps = co
        coro.savedStackBottom = frameBase
        coro.state = csSuspended
        restoreCoroActivation()
        if activationDst >= 0:
          regsData[frameBase + activationDst] = val
      of opcRHalt:
        let src = co.regDst(pcIdx)
        let hv =
          if src == 0xFFFF: Value(typeId: tyNil)
          else: regsData[frameBase + src]
        if stepping != nil:
          stepping.state = csCompleted
          stepping.result = hv
          return hv
        if vm.lvl == 0:
          haltResult = hv
          hasHalt = true
          break # top-level halt
        else:
          restoreFrame()
          dec(vm.lvl)
      else: discard # unhandled opcode (should not happen if parser is correct)
    inc(pcIdx)

  # Main execution loop. Dispatch lives in `interpretStep` so the guarded
  # path can wrap one iteration: with an active `try` region, Nim errors
  # convert to handler jumps; otherwise the bare step runs.
  while true:
    if tryHandlers.len == 0:
      interpretStep()
    else:
      try:
        interpretStep()
      except VmControlError:
        raise
      except CatchableError as e:
        if unwindToHandler(defectValue("Error", e.msg)):
          inc(pcIdx)
        else:
          raise
      except FieldDefect as e:
        if unwindToHandler(defectValue("TypeError", e.msg)):
          inc(pcIdx)
        else:
          raise

  if stepping != nil and stepping.state == csRunning:
    stepping.state = csCompleted
    stepping.result = if hasHalt: haltResult else: Value(typeId: tyNil)
    return stepping.result

  if hasHalt:
    return haltResult
  return Value(typeId: tyNil)

proc stepCoroutine*(vm: Vm, coro: Coroutine): CoroutineResult =
  stepCoroutineWith(vm, coro, interpret)
