## Optimizing-tier deopt helper: materialize canonical frame slots from a
## compact snapshot and resume Baseline at the exact bytecode pc.

import std/math
import ../../../abi/value
import ../../../abi/types
import ../../heap
import ../../code
import ../../feedback
import ../../vm
import ../layout
import ../entry

when defined(features.vancode.jitLog):
  var optDeoptCount {.global.}: int64
  var optCharCodeSlowCount {.global.}: int64
  var optStringIndexSlowCount {.global.}: int64
  var optConcatSlowCount {.global.}: int64
  # Dynamic-call helper attribution (see jitOptCallDynamicHelper):
  # total entries plus the site/callee state that routed each call
  # here. `unlearned` = no IC at entry (transient until learn+recompile
  # for script targets); `polyMiss`/`megaMiss` = learned IC missed on
  # a site already recorded polymorphic/megamorphic (the durable
  # polymorphic-IC candidates); `monoMiss` = learned IC missed while
  # the profile still looked monomorphic (first sight of a new target).
  # `hit` = callee matches the currently learned IC at helper entry, so
  # the running code was compiled dynamic-only (unlearned at compile
  # time; the learn bump retires it but the live activation keeps
  # executing it) rather than a guarded-code miss. Site-state buckets
  # are only taken on the script-target path; calls that resolve to
  # no target count in total/unhandled only.
  var optDynCallTotal {.global.}: int64
  var optDynCallHost {.global.}: int64
  var optDynCallScript {.global.}: int64
  var optDynCallUnhandled {.global.}: int64
  var optDynCallLearn {.global.}: int64
  var optDynCallUnlearned {.global.}: int64
  var optDynCallPolyMiss {.global.}: int64
  var optDynCallMegaMiss {.global.}: int64
  var optDynCallMonoMiss {.global.}: int64
  var optDynCallHit {.global.}: int64

  proc optDeoptTotal*(): int64 =
    optDeoptCount
  proc optStringSlowTotals*(): tuple[cc, idx, cat: int64] =
    (optCharCodeSlowCount, optStringIndexSlowCount, optConcatSlowCount)
  proc optDynCallTotals*(): tuple[tot, host, script, unhandled, learn,
      unlearned, poly, mega, mono, hit: int64] =
    (optDynCallTotal, optDynCallHost, optDynCallScript,
     optDynCallUnhandled, optDynCallLearn, optDynCallUnlearned,
     optDynCallPolyMiss, optDynCallMegaMiss, optDynCallMonoMiss,
     optDynCallHit)

proc materializeSnapshot(exec: JitExec, args: ptr JitEntryArgs,
    hdr: ptr SnapshotHeader, spillPtr: pointer): bool =
  ## Fill canonical frame slots from a compact snapshot (shared by the
  ## plain deopt helper and the throw-to-handler helper).
  let entries = cast[ptr UncheckedArray[SnapshotEntry]](
    cast[pointer](cast[int](hdr) + sizeof(SnapshotHeader)))
  let spills = cast[ptr UncheckedArray[uint64]](spillPtr)
  let frame = args.frame
  # Entries past frame.count are promoted-global writebacks (kinds
  # 9-12) handled before the frame-slot bounds check below.
  let slotCount = int(hdr.slotCount)
  # Freezing builder slots allocates, so root every cell-valued snapshot
  # entry before any slot materialization can trigger a collection.
  var rooted = 0
  for i in 0 ..< slotCount:
    let e = entries[i]
    if e.slot < 0 or e.slot >= frame.count or e.value < 0:
      continue
    if e.kind == 1'u8 or e.kind == 5'u8:
      let v = fromBits(spills[int(e.value)])
      if isCell(v):
        discard pushRoot(exec.rt, v)
        inc rooted
  var frozenRoots = 0
  let frameLinked = args.frameLinked
  for i in 0 ..< slotCount:
    let e = entries[i]
    if e.kind >= 9'u8:
      # Promoted-global writeback: materialize the header phi spill
      # into the module globals array (slot = global index).
      if e.value >= 0 and args.cb != nil and args.cb.module != nil:
        let wv = case e.kind
          of 10'u8: doubleValue(cast[float64](spills[int(e.value)]))
          of 11'u8: int32Value(cast[int32](spills[int(e.value)]))
          of 12'u8: doubleValue(float64(cast[uint32](spills[int(e.value)])))
          else: fromBits(spills[int(e.value)])
        args.cb.module.globals[int(e.slot)] = wv
      continue
    if e.slot < 0 or e.slot >= frame.count:
      continue
    case e.kind
    of 0'u8:
      discard
    of 1'u8:
      if e.value >= 0:
        frame.slots[int(e.slot)] = fromBits(spills[int(e.value)])
    of 2'u8:
      if e.value >= 0:
        frame.slots[int(e.slot)] =
          doubleValue(cast[float64](spills[int(e.value)]))
    of 3'u8:
      if e.value >= 0:
        frame.slots[int(e.slot)] = boolValue(spills[int(e.value)] != 0'u64)
    of 4'u8:
      frame.slots[int(e.slot)] = emptyValue()
    of 6'u8:
      if e.value >= 0:
        frame.slots[int(e.slot)] =
          int32Value(cast[int32](spills[int(e.value)]))
    of 8'u8:
      if e.value >= 0:
        frame.slots[int(e.slot)] =
          doubleValue(float64(cast[uint32](spills[int(e.value)])))
    of 5'u8:
      if e.value >= 0:
        let bv = fromBits(spills[int(e.value)])
        if isCell(bv) and kindOfCell(bv) == cellBuilder:
          let frozen = builderFreeze(exec.rt, bv)
          frame.slots[int(e.slot)] = frozen
          if not frameLinked:
            discard pushRoot(exec.rt, frozen)
            inc frozenRoots
        else:
          frame.slots[int(e.slot)] = bv
    else:
      discard
  for _ in 0 ..< frozenRoots:
    discard popRoot(exec.rt)
  for _ in 0 ..< rooted:
    discard popRoot(exec.rt)
  true

proc resumeBaseline(exec: JitExec, args: ptr JitEntryArgs,
    baseCode: JitCode, resumePc: int32): cint =
  ## Re-enter Baseline code at the snapshot resume pc and return its
  ## status (shared deopt tail).
  var baseArgs = args[]
  baseArgs.pc = resumePc
  let entry = cast[JitEntryProc](baseCode.codeBuf.mem)
  if not baseArgs.frameLinked:
    linkFrame(exec.rt, args.frame)
    baseArgs.frameLinked = true
    result = entry(addr baseArgs)
    unlinkFrame(exec.rt, args.frame)
  else:
    result = entry(addr baseArgs)

proc jitOptDeoptHelper*(argsPtr, snapPtr, spillPtr: pointer,
    kind: cint): cint {.cdecl.} =
  ## Materialize canonical frame slots from a compact snapshot and
  ## resume Baseline at the exact bytecode pc.
  when defined(features.vancode.jitLog):
    inc optDeoptCount
  if argsPtr == nil or snapPtr == nil or spillPtr == nil:
    return runError
  let args = cast[ptr JitEntryArgs](argsPtr)
  let cb = args.cb
  if cb == nil or cb.jitCode == nil or args.frame == nil:
    return runError
  let baseCode = cast[JitCode](cb.jitCode)
  if args.exec == nil:
    return runError
  let exec = cast[JitExec](args.exec)
  let hdr = cast[ptr SnapshotHeader](snapPtr)
  if hdr.resumePc < 0 or hdr.resumePc >= baseCode.pcCount:
    return runError
  if not materializeSnapshot(exec, args, hdr, spillPtr):
    return runError
  let exitKind =
    if kind >= 0 and kind < exitKindCount: uint8(kind) else: exitBadType
  let backedOff = noteOptDeopt(cb, int(hdr.resumePc), exitKind)
  when defined(features.vancode.jitLog):
    if backedOff:
      stderr.writeLine("opt backoff cb=" & $cb.id & " pc=" & $hdr.resumePc &
        " kind=" & $exitKind & " budget=" & $(-cb.tier.counter) &
        " count=" & $cb.tier.optBackoffCount)
  resumeBaseline(exec, args, baseCode, hdr.resumePc)

proc jitOptDeoptCatchHelper*(argsPtr, snapPtr, spillPtr: pointer,
    kind: cint, catchSlot: cint, catchPc: cint): cint {.cdecl.} =
  ## Throw delivery for optimizing code: materialize the snapshot at
  ## the throwing call site (whose slotMap reflects try-body state;
  ## the catch pc's own snapshot does not, as the CFG has no edge
  ## into catch blocks), write the thrown value (entry out slot)
  ## into the catch frame slot, pop this frame's innermost compiled
  ## handler, and resume Baseline at the catch pc.
  ## Returns the resumed status, or runError/runUncaughtThrow when the
  ## delivery cannot be made (callers treat those as ordinary exits).
  when defined(features.vancode.jitLog):
    inc optDeoptCount
  if argsPtr == nil or snapPtr == nil or spillPtr == nil:
    return runError
  let args = cast[ptr JitEntryArgs](argsPtr)
  let cb = args.cb
  if cb == nil or cb.jitCode == nil or args.frame == nil:
    return runError
  let baseCode = cast[JitCode](cb.jitCode)
  if args.exec == nil or args.outResult == nil:
    return runUncaughtThrow
  let exec = cast[JitExec](args.exec)
  let hdr = cast[ptr SnapshotHeader](snapPtr)
  if hdr.resumePc < 0 or hdr.resumePc >= baseCode.pcCount:
    return runError
  let thrown = args.outResult[]
  var rootedThrown = false
  if isCell(thrown):
    discard pushRoot(exec.rt, thrown)
    rootedThrown = true
  if not materializeSnapshot(exec, args, hdr, spillPtr):
    if rootedThrown:
      discard popRoot(exec.rt)
    return runError
  if catchSlot >= 0 and int(catchSlot) < args.frame.count:
    args.frame.slots[int(catchSlot)] = thrown
  if rootedThrown:
    discard popRoot(exec.rt)
  # Pop exactly this frame's innermost handler (the catch entered);
  # outer handlers stay for Baseline execution from the catch pc.
  if exec.handlerLen > 0:
    if exec.handlers[int(exec.handlerLen - 1)].frame == args.frame:
      dec exec.handlerLen
  recordOptExit(cb, int(hdr.resumePc), exitThrowToHandler)
  if catchPc < 0 or int(catchPc) >= baseCode.pcCount:
    return runError
  resumeBaseline(exec, args, baseCode, catchPc.int32)

proc jitOptPushRoots*(execPtr, spillsPtr, rootHdrPtr: pointer): cint {.cdecl.} =
  ## Push live tagged SSA values onto the runtime root stack for a safepoint.
  ## The header is [count: int32, value ids...]; each id indexes an 8-byte spill.
  if execPtr == nil or spillsPtr == nil or rootHdrPtr == nil:
    return 0
  let exec = cast[JitExec](execPtr)
  if exec.rt == nil:
    return 0
  let hdr = cast[ptr UncheckedArray[int32]](rootHdrPtr)
  let mapped = int(hdr[0])
  let count = int(hdr[1])
  let baseIdx = 2 + mapped * 2
  let spills = cast[ptr UncheckedArray[uint64]](spillsPtr)
  for i in 0 ..< count:
    let v = spills[int(hdr[baseIdx + i])]
    discard pushRoot(exec.rt, fromBits(v))
  cint(count)

## Deopt helper: pop the snapshot's GC roots off the runtime root stack.
proc jitOptPopRoots*(execPtr, rootHdrPtr: pointer): cint {.cdecl.} =
  if execPtr == nil or rootHdrPtr == nil:
    return 0
  let exec = cast[JitExec](execPtr)
  if exec.rt == nil:
    return 0
  let hdr = cast[ptr UncheckedArray[int32]](rootHdrPtr)
  let count = int(hdr[1])
  for i in 0 ..< count:
    discard popRoot(exec.rt)
  cint(count)

proc indexFromValue(v: Value): tuple[idx: int32, ok: bool] {.inline.} =
  if isInt32(v):
    result = (asInt32(v), true)
  elif isDouble(v):
    let d = asDouble(v)
    if d == d and d == trunc(d) and d >= float64(low(int32)) and
        d <= float64(high(int32)):
      result = (cast[int32](int64(d)), true)
    else:
      result = (0'i32, false)
  else:
    result = (0'i32, false)

proc jitOptExtensionFallback*(argsPtr, infoPtr: pointer): cint {.cdecl.} =
  ## Call the combined extension hook for one bytecode instruction. The
  ## caller has written any operand slots the hook needs into the frame.
  if argsPtr == nil or infoPtr == nil:
    return 0
  let args = cast[ptr JitEntryArgs](argsPtr)
  let info = cast[ptr OptSlowInfo](infoPtr)
  if args.exec == nil or args.cb == nil or args.cb.unlinked == nil or
      args.frame == nil:
    return 0
  let exec = cast[JitExec](args.exec)
  if exec.hooks.execExtension == nil:
    return 0
  if info.pc < 0 or info.pc >= args.cb.unlinked.instrCount:
    return 0
  let instr = instrAt(args.cb.unlinked, int(info.pc))
  var ctxObj {.noinit.}: ExecContextObj
  let ctx = cast[ExecContext](addr ctxObj)
  initExecContext(ctx, exec.rt, args.cb, args.frame, info.pc, args.callee,
    args.thisValue, args.argc, -1)
  ctx.hooks = exec.hooks
  ctx.hookCtx = exec.hookCtx
  var outValue = emptyValue()
  let ok = exec.hooks.execExtension(exec.hookCtx, exec.rt,
    cast[pointer](ctx), unsafeAddr instr, addr outValue)
  if ok == 0:
    return 0
  if info.outPtr != nil:
    cast[ptr uint64](info.outPtr)[] = bitsOf(outValue)
  cint(ok)

proc jitOptStringConcatSlow*(execPtr, infoPtr: pointer): cint {.cdecl.} =
  ## GC-safe string concatenation for the optimizing-tier slow path.
  when defined(features.vancode.jitLog):
    inc optConcatSlowCount
  if execPtr == nil or infoPtr == nil:
    return runError
  let exec = cast[JitExec](execPtr)
  if exec.rt == nil:
    return runError
  let info = cast[ptr OptSlowInfo](infoPtr)
  if info.spills == nil or info.outPtr == nil:
    return runError
  let spills = cast[ptr UncheckedArray[uint64]](info.spills)
  let a = fromBits(spills[int(info.a)])
  let b = fromBits(spills[int(info.b)])
  if not isCell(a) or kindOfCell(a) != cellString or
      not isCell(b) or kindOfCell(b) != cellString:
    return 0
  let v = stringConcat(exec.rt, a, b)
  if isEmpty(v):
    return runError
  cast[ptr uint64](info.outPtr)[] = bitsOf(v)
  1

proc jitOptResolveStringSlow*(execPtr, infoPtr: pointer): cint {.cdecl.} =
  ## Flatten a rope string for the optimizing-tier slow path.
  if execPtr == nil or infoPtr == nil:
    return runError
  let exec = cast[JitExec](execPtr)
  if exec.rt == nil:
    return runError
  let info = cast[ptr OptSlowInfo](infoPtr)
  if info.outPtr == nil:
    return runError
  let v = fromBits(info.a)
  if not isCell(v) or kindOfCell(v) != cellString:
    return 0
  let flat = flattenString(exec.rt, v)
  cast[ptr uint64](info.outPtr)[] = bitsOf(flat)
  1

proc jitOptStringIndexSlow*(execPtr, infoPtr: pointer): cint {.cdecl.} =
  ## String indexing fallback: flatten, bounds-check, and return a cached
  ## single-character string. Returns 0 for non-string/non-integral indices
  ## so the caller can deopt to Baseline.
  when defined(features.vancode.jitLog):
    inc optStringIndexSlowCount
  if execPtr == nil or infoPtr == nil:
    return runError
  let exec = cast[JitExec](execPtr)
  if exec.rt == nil:
    return runError
  let info = cast[ptr OptSlowInfo](infoPtr)
  if info.outPtr == nil:
    return runError
  let base = fromBits(info.a)
  let index = fromBits(info.b)
  if not isCell(base) or kindOfCell(base) != cellString:
    return 0
  let (idx, ok) = indexFromValue(index)
  if not ok:
    return 0
  var outVal = undefinedValue()
  if idx >= 0 and int(idx) < stringLength(base):
    let flat = flattenString(exec.rt, base)
    outVal = singleCharString(exec.rt, stringUnitAt(flat, int(idx)))
  cast[ptr uint64](info.outPtr)[] = bitsOf(outVal)
  1

## Slow path for `ioStringCharCodeAt` (1 = handled, 0 = decline to Baseline).
proc jitOptStringCharCodeAtSlow*(execPtr, infoPtr: pointer): cint {.cdecl.} =
  when defined(features.vancode.jitLog):
    inc optCharCodeSlowCount
  if execPtr == nil or infoPtr == nil:
    return runError
  let exec = cast[JitExec](execPtr)
  if exec.rt == nil:
    return runError
  let info = cast[ptr OptSlowInfo](infoPtr)
  if info.outPtr == nil:
    return runError
  let base = fromBits(info.a)
  let index = fromBits(info.b)
  if not isCell(base) or kindOfCell(base) != cellString:
    return 0
  let (idx, ok) = indexFromValue(index)
  if not ok:
    return 0
  var outVal: Value
  if idx >= 0 and int(idx) < stringLength(base):
    let flat = flattenString(exec.rt, base)
    outVal = doubleValue(float64(stringUnitAt(flat, int(idx))))
  else:
    outVal = doubleValue(0.0 / 0.0)
  cast[ptr uint64](info.outPtr)[] = bitsOf(outVal)
  1

## String-builder slow path: create a builder seeded from `info.a` (1 = handled).
proc jitOptBuilderNew*(execPtr, infoPtr: pointer): cint {.cdecl.} =
  if execPtr == nil or infoPtr == nil:
    return 0
  let exec = cast[JitExec](execPtr)
  if exec.rt == nil:
    return 0
  let info = cast[ptr OptSlowInfo](infoPtr)
  if info.outPtr == nil:
    return 0
  let initial = fromBits(info.a)
  if not isCell(initial) or kindOfCell(initial) != cellString:
    return 0
  let b = newBuilder(exec.rt, initial)
  if isEmpty(b):
    return 0
  cast[ptr uint64](info.outPtr)[] = bitsOf(b)
  1

## String-builder slow path: append `info.b` to the builder in `info.a` (1 = handled).
proc jitOptBuilderAppend*(execPtr, infoPtr: pointer): cint {.cdecl.} =
  if execPtr == nil or infoPtr == nil:
    return 0
  let exec = cast[JitExec](execPtr)
  if exec.rt == nil:
    return 0
  let info = cast[ptr OptSlowInfo](infoPtr)
  let builder = fromBits(info.a)
  let piece = fromBits(info.b)
  if not isCell(builder) or kindOfCell(builder) != cellBuilder:
    return 0
  if not isCell(piece) or kindOfCell(piece) != cellString:
    return 0
  if not builderAppend(exec.rt, builder, piece):
    return 0
  1

## String-builder fused append-index slow path: append str[idx] to the
## builder in `info.a` (idx is a tagged value at `idxPtr`). Returns 0
## for non-string bases/non-integral indices/OOB (undefined piece) so
## the caller deopts to Baseline, mirroring ioBuilderAppend decline.
proc jitOptBuilderAppendIndex*(execPtr, infoPtr, idxPtr: pointer): cint {.cdecl.} =
  if execPtr == nil or infoPtr == nil or idxPtr == nil:
    return 0
  let exec = cast[JitExec](execPtr)
  if exec.rt == nil:
    return 0
  let info = cast[ptr OptSlowInfo](infoPtr)
  let builder = fromBits(info.a)
  let base = fromBits(info.b)
  let index = fromBits(cast[ptr uint64](idxPtr)[])
  if not isCell(builder) or kindOfCell(builder) != cellBuilder:
    return 0
  if not isCell(base) or kindOfCell(base) != cellString:
    return 0
  let (idx, ok) = indexFromValue(index)
  if not ok:
    return 0
  if idx < 0 or int(idx) >= stringLength(base):
    return 0
  # The fused emission does not call pushRoots (its piece SSA spill
  # is never written), so root builder and base across allocation.
  discard pushRoot(exec.rt, builder)
  discard pushRoot(exec.rt, base)
  let flat = flattenString(exec.rt, base)
  let piece = singleCharString(exec.rt, stringUnitAt(flat, int(idx)))
  let appended = builderAppend(exec.rt, builder, piece)
  discard popRoot(exec.rt)
  discard popRoot(exec.rt)
  if not appended:
    return 0
  1

## String-builder slow path: freeze the builder in `info.a` into a string result (1 = handled).
proc jitOptBuilderFreeze*(execPtr, infoPtr: pointer): cint {.cdecl.} =
  if execPtr == nil or infoPtr == nil:
    return 0
  let exec = cast[JitExec](execPtr)
  if exec.rt == nil:
    return 0
  let info = cast[ptr OptSlowInfo](infoPtr)
  if info.outPtr == nil:
    return 0
  let builder = fromBits(info.a)
  if not isCell(builder) or kindOfCell(builder) != cellBuilder:
    return 0
  let frozen = builderFreeze(exec.rt, builder)
  if isEmpty(frozen):
    return 0
  cast[ptr uint64](info.outPtr)[] = bitsOf(frozen)
  1

proc jitOptNewArray*(rt: Runtime, elems: ptr UncheckedArray[Value],
    count: int32, outValue: ptr Value): cint {.cdecl.} =
  ## Generic array allocation for optimizing code (`ioNewArray`):
  ## builds a fresh array holding tagged copies of `elems[0..<count]`.
  if rt == nil or outValue == nil or count < 0 or
      (count > 0 and elems == nil):
    return 0
  let arr = newArrayValue(rt, int(count))
  if isEmpty(arr):
    return 0
  for i in 0 ..< int(count):
    arraySet(arr, i, elems[i])
  outValue[] = arr
  1

proc jitOptNewObject*(rt: Runtime, outValue: ptr Value): cint {.cdecl.} =
  ## Generic empty-object allocation for optimizing code (`ioNewObject`).
  if rt == nil or outValue == nil:
    return 0
  let obj = newObjectValue(rt)
  if isEmpty(obj):
    return 0
  outValue[] = obj
  1

proc jitOptPropGet*(rt: Runtime, base: Value, key: KeyId,
    outValue: ptr Value): cint {.cdecl.} =
  ## Generic property read for optimizing code when no shape IC is
  ## learned yet: own/prototype lookup with core semantics (missing
  ## property reads as undefined, accessor slots invoke the getter).
  ## Returns 0 to deopt for non-objects and when no exec context is
  ## current (Baseline then invokes), `runUncaughtThrow` with the
  ## thrown value in `outValue` when the getter throws.
  if rt == nil or outValue == nil:
    return 0
  if not isCell(base) or kindOfCell(base) != cellObject:
    return 0
  let acc = objectLookupAccessor(rt, base, key)
  if acc.found and acc.isAccessor:
    if isUndefined(acc.get) or isEmpty(acc.get):
      outValue[] = undefinedValue()
      return 1
    let ctx = currentExecContext(rt)
    if ctx == nil:
      return 0
    var outV = emptyValue()
    let (done, threw) = invokeCallableValue(ctx, acc.get, nil, 0, base,
      outV)
    if threw:
      outValue[] = outV
      return runUncaughtThrow
    if not done:
      return 0
    outValue[] = outV
    return 1
  let found = objectLookup(rt, base, key)
  outValue[] = if found.found: found.value else: undefinedValue()
  1

proc jitOptPropSet*(rt: Runtime, base: Value, key: KeyId,
    value: Value, outValue: ptr Value): cint {.cdecl.} =
  ## Generic property write for optimizing code when no shape IC is
  ## learned yet: full shape-transition semantics via the heap
  ## (accessor slots invoke the setter). Returns 0 to deopt for
  ## non-objects and when no exec context is current,
  ## `runUncaughtThrow` with the thrown value in `outValue`.
  if rt == nil or outValue == nil:
    return 0
  if not isCell(base) or kindOfCell(base) != cellObject:
    return 0
  let acc = objectLookupAccessor(rt, base, key)
  if acc.found and acc.isAccessor:
    if isUndefined(acc.set) or isEmpty(acc.set):
      return 1
    let ctx = currentExecContext(rt)
    if ctx == nil:
      return 0
    var argArr: array[1, Value]
    argArr[0] = value
    var outV = emptyValue()
    let (done, threw) = invokeCallableValue(ctx, acc.set,
      cast[ptr UncheckedArray[Value]](addr argArr), 1, base, outV)
    if threw:
      outValue[] = outV
      return runUncaughtThrow
    if not done:
      return 0
    return 1
  let lk = objectLookupSlotKind(rt, base, key)
  if lk.found and (lk.kind and 1'u8) == 0 and (lk.kind and 4'u8) != 0:
    return 1
  discard objectAddProperty(rt, base, key, value)
  1

proc jitOptCompareGen*(rt: Runtime, a, b: Value, kind: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Generic compare for optimizing code (`ioCompareGen`, kind:
  ## 0 eq, 1 ne, 2 lt, 3 le, 4 gt, 5 ge): both-number compares,
  ## strict string-content equality, and eq/ne via core
  ## `valueEquals`, mirroring the VM's opEq-family core semantics
  ## (including its no-hook string fallback). Relational
  ## non-number compares return 0 to deopt (the extension hook
  ## decides those in Baseline). Returns 1 with a bool in
  ## `outValue`, 0 to deopt.
  if rt == nil or outValue == nil:
    return 0
  if isNumber(a) and isNumber(b):
    let fa = asNumber(a)
    let fb = asNumber(b)
    var r = false
    case kind
    of 0: r = fa == fb
    of 1: r = fa != fb
    of 2: r = fa < fb
    of 3: r = fa <= fb
    of 4: r = fa > fb
    else: r = fa >= fb
    outValue[] = boolValue(r)
    return 1
  if kind <= 1:
    if isCell(a) and isCell(b) and kindOfCell(a) == cellString and
        kindOfCell(b) == cellString:
      # Strict string equality by content (the VM's own fallback
      # semantics for core opEq; guests delegating string equality
      # to their hook implement the same strict comparison).
      let fa = flattenString(rt, a)
      let fb = flattenString(rt, b)
      var eq = stringLength(fa) == stringLength(fb)
      if eq:
        for i in 0 ..< stringLength(fa):
          if stringUnitAt(fa, i) != stringUnitAt(fb, i):
            eq = false
            break
      outValue[] = boolValue(if kind == 0: eq else: not eq)
      return 1
    if isCell(a) and isCell(b) and kindOfCell(a) == cellObject and
        kindOfCell(b) == cellObject and uint64(a) != uint64(b):
      # Distinct plain objects may be value-equal to guests (payload
      # objects); deopt so the extension hook decides downstream.
      return 0
    let eq = valueEquals(a, b)
    outValue[] = boolValue(if kind == 0: eq else: not eq)
    return 1
  0

var diagToBoolShown {.global.}: int
var diagNotShown {.global.}: int
var diagNotPrinted {.global.}: int

proc jitOptToBool*(bits: uint64): cint {.cdecl.} =
  ## Tagged truthiness for `ioToBool` on otTagged sources: JS
  ## branch semantics (false/null/undefined/empty/0/NaN/"" are
  ## falsy, everything else truthy) via the core predicate.
  result = if isTruthyValue(fromBits(bits)): 1'i32 else: 0'i32
  when defined(features.vancode.jitLog):
    inc diagToBoolShown
    if diagToBoolShown <= 3 or (result == 1 and bits == 6'u64):
      stderr.writeLine("DIAGTOBOOL bits=" & $bits & " res=" & $result)

proc jitOptNot*(v: Value, outValue: ptr Value): cint {.cdecl.} =
  ## `ioNotGen` helper: JS logical not over a tagged value (pure
  ## truthiness via the core predicate; no allocation).
  if outValue == nil:
    return 0
  outValue[] = boolValue(not isTruthyValue(v))
  when defined(features.vancode.jitLog):
    inc diagNotShown
    let bad = isNumber(v) and asNumber(v) != 0.0 and
      asNumber(v) == asNumber(v) and not isTruthyValue(v)
    let zeroish = uint64(v) == 0'u64 or
      uint64(v) == 0xFFFE000000000000'u64 or uint64(v) == 6'u64 or
      not isNumber(v)
    if diagNotPrinted < 25 and (diagNotShown <= 3 or bad or zeroish or
        diagNotShown mod 1000 == 0):
      inc diagNotPrinted
      stderr.writeLine("DIAGNOT n=" & $diagNotShown & " v=" & $uint64(v) &
        " out=" & $uint64(outValue[]) & " bad=" & $bad)
  1

proc jitOptTypeof*(rt: Runtime, v: Value, outValue: ptr Value): cint {.cdecl.} =
  ## `ioTypeofGen` helper: JS typeof result cell (allocates the
  ## result string; callers root operands across the call).
  if rt == nil or outValue == nil:
    return 0
  outValue[] = typeofStringValue(rt, v)
  1

proc jitOptExtensionCall*(execPtr, cbPtr, framePtr: pointer,
    pc: int32, thisValue: Value,
    outPtr: ptr Value): cint {.cdecl.} =
  ## Generic extension-op execution for optimizing code
  ## (`ioExtensionCall`): runs the hook on a synthesized exec context
  ## over the caller's scratch frame (operand slots pre-boxed by the
  ## emitter). Returns hostCallHandled (1) with `outPtr` holding the
  ## hook result value, hostCallThrow (2) with the thrown value in
  ## `outPtr`, or 0 to deopt (no hook / declined — Baseline then
  ## re-executes the instruction exactly once).
  if execPtr == nil or cbPtr == nil or framePtr == nil or
      outPtr == nil:
    return 0
  let exec = cast[JitExec](execPtr)
  let cb = cast[CodeBlock](cbPtr)
  if exec.rt == nil or cb.unlinked == nil or pc < 0 or
      int(pc) >= cb.unlinked.instrCount:
    return 0
  if exec.hooks.execExtension == nil:
    return 0
  let instr = instrAt(cb.unlinked, int(pc))
  var ctxObj {.noinit.}: ExecContextObj
  let ctx = cast[ExecContext](addr ctxObj)
  initExecContext(ctx, exec.rt, cb, cast[Frame](framePtr), pc,
    emptyValue(), thisValue, 0, -1)
  ctx.hooks = exec.hooks
  ctx.hookCtx = exec.hookCtx
  var outValue = emptyValue()
  let ok = exec.hooks.execExtension(exec.hookCtx, exec.rt,
    cast[pointer](ctx), unsafeAddr instr, addr outValue)
  if ok == 0:
    return 0
  outPtr[] = outValue
  if ok == hostCallThrow:
    return hostCallThrow
  hostCallHandled

proc jitOptDefineAccessor*(rt: Runtime, base: Value, key: KeyId,
    packed: ptr UncheckedArray[Value]): cint {.cdecl.} =
  ## Generic `opDefineAccessor` for optimizing code: mirrors the VM
  ## case including merge with an existing accessor (an absent side
  ## keeps the previous one). `packed` is `[keyValue, getter, setter]`
  ## (keyValue used only when `key` is 0). Returns 0 to deopt for
  ## non-objects and unresolvable computed keys (the interpreter then
  ## reproduces the error); 1 when defined.
  if rt == nil or packed == nil:
    return 0
  if not isCell(base) or kindOfCell(base) != cellObject:
    return 0
  var k = key
  if uint32(k) == 0:
    k = internKeyFromValue(rt, packed[0])
    if uint32(k) == 0:
      return 0
  var getter = packed[1]
  var setter = packed[2]
  let existing = objectOwnAccessor(rt, base, k)
  if existing.found and existing.isAccessor:
    if isUndefined(getter) or isEmpty(getter):
      getter = existing.get
    if isUndefined(setter) or isEmpty(setter):
      setter = existing.set
  discard objectDefineAccessor(rt, base, k, getter, setter)
  1

proc jitOptNewFunction*(rt: Runtime, codeId: int32, env: Value,
    callee: Value, useEnv: int32, outValue: ptr Value): cint {.cdecl.} =
  ## Generic function allocation for optimizing code (`ioNewFunction`):
  ## the captured env comes from the operand slot when present, else
  ## from the callee's own captured env (mirrors the runtime hook).
  if rt == nil or outValue == nil or codeId < 0:
    return 0
  let cb = findCodeBlock(rt, uint32(codeId))
  if cb == nil:
    return 0
  var envVal = emptyValue()
  if useEnv != 0:
    envVal = env
  elif isCell(callee) and kindOfCell(callee) == cellFunction:
    envVal = functionEnv(callee)
  let fnVal = newFunctionValue(rt, cast[pointer](cb), cb.id, envVal)
  if isEmpty(fnVal):
    return 0
  outValue[] = fnVal
  1

proc jitOptNewEnvScope*(rt: Runtime, callee: Value,
    outValue: ptr Value): cint {.cdecl.} =
  ## Capture-environment allocation for optimizing code
  ## (`ioNewEnvScope`): an empty object whose shape prototypes to the
  ## callee's captured env when it has one.
  if rt == nil or outValue == nil:
    return 0
  var proto = emptyValue()
  if isCell(callee) and kindOfCell(callee) == cellFunction:
    proto = functionEnv(callee)
  let shape = if isCell(proto) and kindOfCell(proto) == cellObject:
    shapeWithPrototype(rt, emptyShape(rt), proto)
  else:
    emptyShape(rt)
  let obj = newObjectValue(rt, shape)
  if isEmpty(obj):
    return 0
  outValue[] = obj
  1

proc jitOptLoadCapture*(rt: Runtime, env: Value, key: KeyId,
    outValue: ptr Value): cint {.cdecl.} =
  ## Capture read for optimizing code (`ioLoadCapture`): prototype-chain
  ## lookup in the env object; a missing key (or non-object env) reads
  ## as undefined, matching the runtime hook.
  if rt == nil or outValue == nil:
    return 0
  if not isCell(env) or kindOfCell(env) != cellObject:
    outValue[] = undefinedValue()
    return 1
  let found = objectLookup(rt, env, key)
  outValue[] = if found.found: found.value else: undefinedValue()
  1

proc jitOptStoreCapture*(rt: Runtime, env: Value, key: KeyId,
    value: Value): cint {.cdecl.} =
  ## Capture write for optimizing code (`ioStoreCapture`): update the
  ## nearest env in the prototype chain owning the key, otherwise add
  ## the property to the innermost env. Returns 0 to deopt for
  ## non-object envs, matching the runtime hook.
  if rt == nil:
    return 0
  if not isCell(env) or kindOfCell(env) != cellObject:
    return 0
  var current = env
  for step in 0 ..< 10000:
    discard step
    if not isCell(current) or kindOfCell(current) != cellObject:
      break
    let offset = objectOffsetOfKey(rt, current, key)
    if offset >= 0:
      objectSet(current, offset, value)
      return 1
    current = shapePrototype(rt, objectShapeId(current))
  discard objectAddProperty(rt, env, key, value)
  1

proc hostFast2Trampoline*(ctx: pointer, rt: Runtime,
    args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint {.cdecl.} =
  ## Adapter from a legacy context-free fast entry (carried in `ctx`)
  ## to the ctx-carrying `HostFastProc2` signature.
  if ctx == nil:
    return 0
  cast[HostFastProc](ctx)(rt, args, argc, outValue)

proc jitOptHostCallDynamic*(execPtr, cbPtr: pointer, calleeBits: uint64,
    argsPtr: pointer, argc: int32, outPtr: ptr Value,
    site: int32): cint {.cdecl.} =
  ## Resolve-or-reuse the host IC for an optimizing-tier host call:
  ## learned entries are read straight from feedback; unlearned sites
  ## resolve through the hooks (preferring the ctx-carrying resolver,
  ## falling back to the legacy one via the trampoline) and learn
  ## into feedback (bumping the feedback version, which retires this
  ## optimized code for recompilation on the next tier check).
  ## Returns the fast entry's status, or 0 to deopt to Baseline (which
  ## re-executes the call through its slow helper exactly once). The
  ## emitter also deopts on a throw status, so Baseline propagates
  ## the throw through its handler stack.
  if execPtr == nil or cbPtr == nil or outPtr == nil:
    return 0
  let exec = cast[JitExec](execPtr)
  let cb = cast[CodeBlock](cbPtr)
  if exec.rt == nil or cb.unlinked == nil or site < 0 or
      int(site) >= cb.feedbackCount:
    return 0
  let callee = fromBits(calleeBits)
  let fb = feedbackAt(cb, int(site))
  if fb.hostIcFn == nil or bitsOf(fb.hostIcCallee) != calleeBits:
    var resolvedFn: HostFastProc2 = nil
    var resolvedCtx: pointer = nil
    if exec.hooks.resolveHostCall2 != nil:
      resolvedFn = exec.hooks.resolveHostCall2(exec.hookCtx, exec.rt,
        callee, argc, addr resolvedCtx)
    elif exec.hooks.resolveHostCall != nil:
      let oldFn = exec.hooks.resolveHostCall(exec.hookCtx, exec.rt,
        callee, argc)
      if oldFn != nil:
        resolvedFn = cast[HostFastProc2](cast[pointer](hostFast2Trampoline))
        resolvedCtx = cast[pointer](oldFn)
    if resolvedFn == nil:
      # No fast entry for this callee: run the generic host hook
      # inline instead of deopting on every call (which would retire
      # this optimized code at the first such site). Unhandled still
      # deopts so Baseline reproduces the error path exactly once.
      if exec.hooks.callHost == nil:
        return 0
      let r = exec.hooks.callHost(exec.hookCtx, exec.rt, callee,
        cast[ptr UncheckedArray[Value]](argsPtr), argc, outPtr)
      if r == hostCallUnhandled:
        return 0
      return r
    fb.hostIcFn = cast[pointer](resolvedFn)
    fb.hostIcCtx = resolvedCtx
    fb.hostIcCallee = callee
    inc cb.feedbackVersion
  let r = cast[HostFastProc2](fb.hostIcFn)(
    fb.hostIcCtx, exec.rt,
    cast[ptr UncheckedArray[Value]](argsPtr), argc, outPtr)
  r

proc ensureJitHandlerCap(exec: JitExec) {.inline.} =
  if exec.handlerLen < exec.handlerCap:
    return
  let newCap = if exec.handlerCap == 0: 16'i32 else: exec.handlerCap * 2'i32
  let bytes = int(newCap) * sizeof(JitHandler)
  let mem = if exec.handlers == nil:
    alloc0(bytes)
  else:
    realloc(cast[pointer](exec.handlers), bytes)
  if mem == nil:
    quit(1)
  exec.handlers = cast[ptr UncheckedArray[JitHandler]](mem)
  exec.handlerCap = newCap

## Install an exception handler from compiled code.
proc jitPushHandlerHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    catchSlot: int32, catchPc: int32): cint {.cdecl.} =
  discard cb
  if execPtr == nil or frame == nil:
    return runError
  let exec = cast[JitExec](execPtr)
  ensureJitHandlerCap(exec)
  let isFin = catchSlot < -1
  exec.handlers[exec.handlerLen] = JitHandler(frame: frame,
    catchPc: catchPc,
    catchSlot: if isFin:
      int32(uint32(catchSlot) and 0x7FFF_FFFF'u32) else: catchSlot,
    reserved: if isFin: 1 else: 0)
  inc exec.handlerLen
  0

## Pop the innermost handler from compiled code.
proc jitPopHandlerHelper*(execPtr: pointer, cb: CodeBlock, frame: Frame,
    unused: int32): cint {.cdecl.} =
  discard cb
  discard unused
  if execPtr == nil or frame == nil:
    return 0
  let exec = cast[JitExec](execPtr)
  if exec.handlerLen > 0 and exec.handlers[exec.handlerLen - 1].frame == frame:
    dec exec.handlerLen
  0

## Drop all handlers of a frame (return/throw unwinding).
proc jitPopFrameHandlersHelper*(execPtr: pointer, cb: CodeBlock,
    frame: Frame, unused: int32): cint {.cdecl.} =
  discard cb
  discard unused
  if execPtr == nil or frame == nil:
    return 0
  let exec = cast[JitExec](execPtr)
  while exec.handlerLen > 0 and
      exec.handlers[exec.handlerLen - 1].frame == frame:
    dec exec.handlerLen
  0

proc jitOptCallHelper*(argsPtr, infoPtr: pointer): cint {.cdecl.} =
  ## Generic compiled JS/function call from optimizing code. The callee
  ## identity guard has already verified the target CodeBlock.
  if argsPtr == nil or infoPtr == nil:
    return runError
  let args = cast[ptr JitEntryArgs](argsPtr)
  let info = cast[ptr OptCallInfo](infoPtr)
  let target = cast[CodeBlock](info.targetCb)
  if args.exec == nil or target == nil:
    return runError
  let exec = cast[JitExec](args.exec)
  var outValue = emptyValue()
  var argArr: ptr UncheckedArray[Value] = nil
  if info.argc > 0:
    if info.args == nil:
      return runError
    argArr = cast[ptr UncheckedArray[Value]](info.args)
  discard refreshOptimizingPolicy(target)
  discard advanceOptBackoff(target)
  let status = invokeCompiled(exec, target, info.callee, args.thisValue,
    argArr, info.argc, addr outValue)
  info.outValue = outValue
  if status != runReturn:
    if args.outResult != nil:
      args.outResult[] = outValue
  status


proc jitOptCallDynamicHelper*(argsPtr, infoPtr: pointer): cint {.cdecl.} =
  ## Polymorphic call fallback from optimizing code: resolve the callee at
  ## runtime and invoke it without deoptimizing the caller. The emitter
  ## stores the caller code block in `targetCb` and the call site in
  ## `reserved`, so monomorphic sites learn their IC here (bumping the
  ## feedback version retires this optimized code; the next tier check
  ## recompiles with the direct guarded call). `thisValue`/`hasThis`
  ## carry the receiver for `thisBeforeArgs` calls.
  if argsPtr == nil or infoPtr == nil:
    return runError
  let args = cast[ptr JitEntryArgs](argsPtr)
  let info = cast[ptr OptCallInfo](infoPtr)
  if args.exec == nil:
    return runError
  when defined(features.vancode.jitLog):
    inc optDynCallTotal
  let exec = cast[JitExec](args.exec)
  let callee = info.callee
  # Host-function cells (native addons, patched builtin cells) have no
  # code block: invoke their C entry directly, mirroring the
  # interpreter's `opCall` handling, instead of deopting per call.
  if isCell(callee) and kindOfCell(callee) == cellFunction:
    let fc = functionCell(callee)
    if fc.hostFn != nil:
      when defined(features.vancode.jitLog):
        inc optDynCallHost
      var hargs: ptr UncheckedArray[Value] = nil
      if info.argc > 0:
        if info.args == nil:
          return runError
        hargs = cast[ptr UncheckedArray[Value]](info.args)
      let hThis = if info.hasThis != 0: info.thisValue else: args.thisValue
      var hout = emptyValue()
      let hok = cast[HostFunctionProc](fc.hostFn)(fc.hostCtx, exec.rt,
        hThis, hargs, info.argc, addr hout)
      info.outValue = hout
      if hok == hostCallHandled:
        return runReturn
      if hok == hostCallThrow:
        return runUncaughtThrow
      when defined(features.vancode.jitLog):
        inc optDynCallUnhandled
      return runUnhandledOp
  var target = codeBlockOfFunction(exec.rt, callee)
  if target == nil or target.unlinked == nil or
      not codeBlockValid(target):
    when defined(features.vancode.jitLog):
      inc optDynCallUnhandled
    info.outValue = emptyValue()
    return runUnhandledOp
  if target.jitCode == nil:
    if exec.hooks.jitCompile != nil:
      discard exec.hooks.jitCompile(cast[pointer](exec), exec.rt, target)
    elif exec.hooks.jitEnsureCompiled != nil:
      discard exec.hooks.jitEnsureCompiled(cast[pointer](exec), exec.rt, target)
  if target.jitCode == nil:
    when defined(features.vancode.jitLog):
      inc optDynCallUnhandled
    info.outValue = emptyValue()
    return runUnhandledOp
  when defined(features.vancode.jitLog):
    inc optDynCallScript
  # Record/learn the monomorphic IC for this site when the emitter
  # supplied caller context. Polymorphic sites only accumulate variants.
  if info.targetCb != nil:
    let caller = cast[CodeBlock](info.targetCb)
    let site = int(info.reserved)
    if caller.unlinked != nil and site >= 0 and site < caller.feedbackCount:
      when defined(features.vancode.jitLog):
        # Attribute by the profile as it stood on entry, before this
        # call's recordCallAt folds the new target in.
        let pre = feedbackAt(caller, site)
        var icHit = false
        if pre.callIcCode != nil and pre.callIcRootIdx >= 0 and
            caller.icRoots != nil:
          let ri = int(pre.callIcRootIdx)
          if ri < caller.icRootCount and caller.icRoots[ri] == callee:
            let cand = cast[CodeBlock](pre.callIcCode)
            if cand != nil and codeBlockValid(cand) and
                cand.id == pre.callIcCodeId:
              icHit = true
        if icHit:
          inc optDynCallHit
        elif pre.callIcCode == nil or pre.callIcRootIdx < 0:
          inc optDynCallUnlearned
        elif pre.call.megamorphic:
          inc optDynCallMegaMiss
        elif pre.call.variantCount > 1:
          inc optDynCallPolyMiss
        else:
          inc optDynCallMonoMiss
      recordCallAt(caller, site, target.id)
      let fb = feedbackAt(caller, site)
      if fb.call.variantCount == 1 and not fb.call.megamorphic and
          callIcLookup(caller, site, callee) == nil:
        when defined(features.vancode.jitLog):
          if learnCallIc(caller, site, callee, target):
            inc optDynCallLearn
        else:
          discard learnCallIc(caller, site, callee, target)
  var outValue = emptyValue()
  var argArr: ptr UncheckedArray[Value] = nil
  if info.argc > 0:
    if info.args == nil:
      return runError
    argArr = cast[ptr UncheckedArray[Value]](info.args)
  discard refreshOptimizingPolicy(target)
  discard advanceOptBackoff(target)
  let thisVal = if info.hasThis != 0: info.thisValue else: args.thisValue
  let status = invokeCompiled(exec, target, callee, thisVal,
    argArr, info.argc, addr outValue)
  info.outValue = outValue
  status
