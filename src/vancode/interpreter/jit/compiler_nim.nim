# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Pure-Nim JIT compilers (method-at-a-time, traces, fib fast path)
## on emit_nim sessions.
import std/[tables, sysatomics]
import pkg/voodoo/extensibles
import dynasm

import ./compiler_bridge, ./emit_nim, ./host_emit
import ./trace_types, ./trace_cache, ./jit_layout
import ../[vm, value, chunk]

type RetryGuarded* = object of VmControlError
  ## Control flow for the method compiler's D2c provenance retry: the
  ## walk emitted unguarded lanes optimistically, but the end-of-walk
  ## validation could not prove every writer of a depended-on slot raw
  ## (or the proof hit a shape it does not cover). The dispatcher
  ## recompiles with guarded lanes — strictly more conservative, so the
  ## retry never raises this again.

type RetryBoxed* = object of VmControlError
  ## Control flow for the method compiler's raw-float retry: loop-carried
  ## floats compile unboxed (raw bits, no per-lap root) when every pop to
  ## the slot is float and no unknown-kind generic consumer can observe
  ## stale bits at a loop top. Either shape violation raises this mid-
  ## emission; the `compileProc` dispatcher catches it and recompiles
  ## with `forceBox` (today's boxing, bit-identical fallback). Never
  ## escapes the dispatcher (the boxed attempt never raises).

proc dynIntLaneKindOk*(k: int32): bool {.inline.} =
  ## Static-kind gate for the dynamic-int lanes (mirrors the bridge
  ## bit-for-bit): raw slots count as int only with int/any kinds (a raw
  ## bool/float/ref with its own kind goes slow); tagged slots are
  ## validated at runtime (must be `tyInt`), so any static kind is fine
  ## for them — the gate only licenses the raw case.
  k == tyInt.int32 or k == tyAny.int32

proc dynIntLaneOp*(op: int32): bool {.inline.} =
  ## Binary dynops with a guarded int lane (`emitDynOpIntLane`):
  ## add/eq/ne compare or add full int64s, bitwise/shift/mod compute
  ## in int32 like JS ToInt32. Disjoint from the float-lane set
  ## (sub/mul/div/lt/gt).
  op in {dopAdd.int32, dopEq.int32, dopNe.int32, dopBitAnd.int32,
    dopBitOr.int32, dopBitXor.int32, dopShl.int32, dopShr.int32,
    dopUshr.int32, dopMod.int32}

type ChainTakeKind* = enum
  ## How a taken conditional forward jump must treat its condition slot
  ## when the target is another conditional jump (`&&`/`||` short-circuit
  ## re-test idiom, which the interpreter models with peek semantics:
  ## the jump peeks, the target re-tests the same stale value).
  ctkPop
    ## Normal: pop the condition (target is not a chained test).
  ctkPeek
    ## Keep the condition for the chained test to consume: the target
    ## re-tests the same value exactly like the interpreter, so the
    ## native stack stays balanced. Sound only for pure skipped ranges
    ## (no frame writes the taken path would skip while the walk models).
  ctkBail
    ## Chained shape the peek cannot cover soundly (frame writes in the
    ## skipped range, or a shared/divergent chain target): fail the trace
    ## instead of emitting known-broken code.

proc chainTakeKind*(cached: CachedOps, jtTargets: openArray[int],
    pcs: seq[int], pc: int): ChainTakeKind =
  ## Classify a taken conditional forward jump for stack handling.
  ## Returns ctkPeek when `pc` jumps directly to another in-window
  ## conditional jump (forward only): the target re-tests the same
  ## value, so popping would make it test an underflow slot and
  ## unbalance the native stack. Anything else pops as before; shapes
  ## the peek cannot cover fail safe (ctkBail) instead of miscompiling.
  result = ctkPop
  if cached.opcodes[pc] notin {opcJumpFwdF, opcJumpFwdT}: return
  let tgt = jtTargets[pc]
  if tgt <= pc: return  # forward chain links only (no loops/self)
  var tgtInTrace = false
  for p in pcs:
    if p == tgt: tgtInTrace = true; break
  if not tgtInTrace: return
  if cached.opcodes[tgt] notin {opcJumpFwdF, opcJumpFwdT}: return
  # Sole taken-predecessor: exactly this pc among conditional jumps,
  # and no unconditional/back-edge jumps target it (mixed conventions
  # would unbalance the shared target).
  var preds = 0
  for q in pcs:
    let oq = cached.opcodes[q]
    if oq in {opcJumpFwdF, opcJumpFwdT}:
      if jtTargets[q] == tgt:
        if q == pc: inc preds
        else: return ctkBail
    elif oq == opcJumpFwd or oq == opcJumpBack:
      if jtTargets[q] == tgt: return ctkBail
  if preds != 1: return ctkBail
  # Skipped fall segment must hold no frame writes (the taken path
  # skips them while the linear walk models them) and no control flow
  # (that needs its own window).
  var w = pc + 1
  while w < tgt:
    if cached.opcodes[w] in {opcPopL, opcIncL, opcDecL,
        opcSetI, opcSetF}:
      return ctkBail
    if cached.opcodes[w] in {opcJumpFwd, opcJumpFwdF, opcJumpFwdT,
        opcJumpBack, opcReturnVal, opcReturnVoid, opcHalt}:
      return ctkBail
    inc w
  result = ctkPeek

proc jitNimSupported*(oc: Opcode): bool =
  ## Allowlist for the pure-Nim proc compiler: the same opcode set the
  ## Lua backend accepts, so accept/reject decisions stay identical.
  ## Hosts admit their own opcodes via
  ## `extendCaseStmt "vmJitNimAllowCase"` (separate anchor: injected
  ## bodies run against the Nim session, not `dasm_State`).
  extendableCase "vmJitNimAllowCase":
    case oc
    of opcPushI, opcPushTrue, opcPushFalse,
       opcPushL, opcPopL, opcIncL, opcDecL, opcPushNil,
       opcPushG, opcPopG, opcPushS,
       opcPushF, opcNegF,
       opcAddF, opcSubF, opcMultF, opcDivF,
       opcEqF, opcLessF, opcGreaterF,
       opcAddI, opcSubI, opcMultI, opcDivI, opcModI, opcNegI,
       opcEqI, opcLessI, opcGreaterI,
       opcInvB, opcDiscard,
       opcGetI, opcSetI,
       opcGetF, opcSetF,
       opcJumpFwd, opcJumpFwdF, opcJumpFwdT, opcJumpBack,
       opcReturnVal, opcReturnVoid, opcHalt,
       opcNoop, opcCallD:
      result = true
    else:
      result = false

type SlotKind = enum
  ## Abstract type of one native-stack slot, tracked by both JIT compilers
  ## over the linear op stream. Decides inline-vs-bridge lowering (SetI
  ## value stores, `CallD` arg boxes) so guards stay sound: ints/bools are
  ## exact, everything else takes the slow bridge with full semantics.
  ## NOTE: a raw slot is ambiguous (int and bool share the encoding), so
  ## `skUnknown` holding a bool boxes as `tyInt` on slow paths — the same
  ## convention as the untyped `CallD` bridge (`jitUnpackArg`).
  skInt
  skBool
  skFloat
  skRef
  skUnknown

proc kindToTypeId*(k: SlotKind): int32 =
  ## Box tag baked per `CallD` arg / slow-bridge slot (`tyAny` = unpack).
  case k
  of skInt: tyInt.int32
  of skBool: tyBool.int32
  of skFloat: tyFloat.int32
  else: tyAny.int32

proc kindFromTypeId*(t: int32): SlotKind =
  ## Inverse for inlined call args (conservative: anything exotic is
  ## unknown; slow paths stay sound through resolve-first).
  case t
  of tyInt.int32: skInt
  of tyBool.int32: skBool
  of tyFloat.int32: skFloat
  else: skUnknown

proc dynOpResultKind*(op: DynOpId): SlotKind =
  ## Walk kind of an `opcDynOp` result: the declared result type,
  ## exactly like a `CallD` to a typed host proc. The bridge packs to
  ## match (raw float bits / raw 0-1 bools / raw ints; strings tagged
  ## refs). `dopAdd` stays unknown (int, float, or string by runtime
  ## types) so its consumers keep the resolve-first slow paths.
  case op
  of dopSub, dopMul, dopDiv, dopMod, dopPow, dopNeg, dopPos: skFloat
  of dopEq, dopNe, dopLt, dopLe, dopGt, dopGe, dopNot: skBool
  of dopBitAnd, dopBitOr, dopBitXor, dopShl, dopShr, dopUshr,
      dopBitNot: skInt
  of dopTypeof: skRef
  of dopAdd: skUnknown

proc patOpResultKind*(op: PatOpId, operandKind: SlotKind): SlotKind =
  ## Walk kind of an `opcPatOp` result: roots pass the operand kind
  ## through, `isArray` is bool, shape copies are refs.
  case op
  of popRootObj, popRootArr: operandKind
  of popIsArray, popDeleteProp: skBool
  else: skRef

proc procResultKind*(tp: Proc): SlotKind =
  ## Abstract result type from the callee's static return flags
  ## (set by codegen). All-false = int, matching the JIT closures.
  if tp == nil: return skUnknown
  if tp.jitReturnBool: skBool
  elif tp.jitReturnString or tp.jitReturnRef: skRef
  elif tp.jitReturnFloat: skFloat
  else: skInt

proc tpush*(s: var seq[SlotKind], k: SlotKind) {.inline.} =
  s.add(k)

proc tpop*(s: var seq[SlotKind]): SlotKind {.inline.} =
  if s.len == 0: return skUnknown
  result = s.pop()

proc tpopN*(s: var seq[SlotKind], n: int) {.inline.} =
  for _ in 0 ..< min(n, s.len): discard s.pop()

proc peekKind*(s: seq[SlotKind], depth: int): SlotKind {.inline.} =
  ## Kind `depth` from the top (0 = top); skUnknown when short.
  if depth < s.len: s[s.len - 1 - depth] else: skUnknown

template flagUnknownBinOp() =
  ## Flag an unknown-kind operand to a kind-ignorant static op: with raw
  ## loop-carried floats in flight it could read stale float bits at a
  ## loop top (the bridge would box bits as int). Retries boxed instead.
  if hasBackEdge and not forceBox and
      (peekKind(typeStack, 0) == skUnknown or
        peekKind(typeStack, 1) == skUnknown):
    sawRiskyUnknown = true

template flagUnknownUnOp() =
  ## Unary form of flagUnknownBinOp.
  if hasBackEdge and not forceBox and
      peekKind(typeStack, 0) == skUnknown:
    sawRiskyUnknown = true

proc localKind*(locals: var seq[SlotKind], idx: int): SlotKind {.inline.} =
  while locals.len <= idx: locals.add(skUnknown)
  result = locals[idx]

const maxInlineOps* = 24
  ## Largest callee body eligible for inline expansion: small enough to
  ## keep code growth negligible, large enough for tiny predicates.

const inlineLeafOps* = {opcPushI, opcPushTrue, opcPushFalse, opcPushNil,
  opcPushL, opcPopL, opcIncL, opcDecL, opcPushG, opcPopG,
  opcPushF, opcNegF, opcAddF, opcSubF, opcMultF, opcDivF,
  opcEqF, opcLessF, opcGreaterF,
  opcAddI, opcSubI, opcMultI, opcDivI, opcModI, opcNegI,
  opcEqI, opcLessI, opcGreaterI, opcInvB, opcDiscard, opcNoop,
  opcPushS, opcDynOp, opcPatOp}
  ## Ops allowed inside an inlined body: pure stack/local/global effects.
  ## No jumps (caller label space), no item/field access (their pc-suffixed
  ## slow labels would collide). Calls are allowed only to the
  ## allocation-free intrinsics below (checked separately, as they need
  ## callee resolution, not just an opcode test).

proc intrinsicBridgeFor*(name: string): tuple[fn: pointer, resKind: SlotKind] =
  ## Allocation-free native bridge for an intrinsic-eligible host
  ## name, or (nil, skUnknown). Canonical names are generic operator
  ## spellings owned by core; language frontends extend the
  ## "jitIntrinsicName" voodoo case with their own spellings (e.g.
  ## Carne's wires maps its legacy js* and Math_* names here), so
  ## core stays language-agnostic. Foreign arity-2 arithmetic and
  ## comparison hosts and arity-1 math hosts only.
  extendableCase "jitIntrinsicName":
    case name
    of "-": result = (cast[pointer](jitArithSub), skFloat)
    of "*": result = (cast[pointer](jitArithMul), skFloat)
    of "/": result = (cast[pointer](jitArithDiv), skFloat)
    of "%": result = (cast[pointer](jitArithMod), skFloat)
    of "+": result = (cast[pointer](jitFloatAdd), skFloat)
    of "<": result = (cast[pointer](jitCmpLt), skBool)
    of "<=": result = (cast[pointer](jitCmpLe), skBool)
    of ">": result = (cast[pointer](jitCmpGt), skBool)
    of ">=": result = (cast[pointer](jitCmpGe), skBool)
    of "==": result = (cast[pointer](jitCmpEq), skBool)
    of "!=": result = (cast[pointer](jitCmpNe), skBool)
    of "neg": result = (cast[pointer](jitNegNum), skFloat)
    of "charCodeAt", "charcodeat": result = (cast[pointer](jitStrCharCodeAt), skInt)
    else: result = (nil, skUnknown)

proc intrinsicClass*(name: string): tuple[arith, cmp, math,
    strIdx: bool] =
  ## Classification of an intrinsic-eligible host name by bridge
  ## identity: binary arithmetic (incl. the float-first add),
  ## binary comparison, single-arg math/negation, or the arity-2
  ## string-index read. The single classification source for every
  ## name-list check in the JIT compilers; spellings resolve
  ## through `intrinsicBridgeFor` (generic core names plus
  ## frontend extensions).
  let f = intrinsicBridgeFor(name).fn
  if f == nil: return (false, false, false, false)
  if f in [cast[pointer](jitArithSub), cast[pointer](jitArithMul),
      cast[pointer](jitArithDiv), cast[pointer](jitArithMod),
      cast[pointer](jitFloatAdd)]:
    (true, false, false, false)
  elif f in [cast[pointer](jitCmpLt), cast[pointer](jitCmpLe),
      cast[pointer](jitCmpGt), cast[pointer](jitCmpGe),
      cast[pointer](jitCmpEq), cast[pointer](jitCmpNe)]:
    (false, true, false, false)
  elif f == cast[pointer](jitStrCharCodeAt):
    (false, false, false, true)
  else:
    (false, false, true, false)

proc intrinsicLaneFor*(name: string): tuple[op: int32, fn: pointer,
    ok: bool] =
  ## Guarded float-lane operation for a binary intrinsic name:
  ## sub 0, mul 1, div 2, lt 3, gt 4, add 5, eq 6, ne 7, mod 8.
  ## Names without a lane op (le/ge, single-arg math) report
  ## `ok = false` with their bridge fn for the generic intrinsic path.
  let f = intrinsicBridgeFor(name).fn
  if f == nil: return (-1'i32, nil, false)
  if f == cast[pointer](jitArithSub): (0'i32, f, true)
  elif f == cast[pointer](jitArithMul): (1'i32, f, true)
  elif f == cast[pointer](jitArithDiv): (2'i32, f, true)
  elif f == cast[pointer](jitCmpLt): (3'i32, f, true)
  elif f == cast[pointer](jitCmpGt): (4'i32, f, true)
  elif f == cast[pointer](jitFloatAdd): (5'i32, f, true)
  elif f == cast[pointer](jitCmpEq): (6'i32, f, true)
  elif f == cast[pointer](jitCmpNe): (7'i32, f, true)
  elif f == cast[pointer](jitArithMod): (8'i32, f, true)
  else: (-1'i32, f, false)

proc intrinsicNonRooting*(name: string): bool =
  ## Trace ring-churn exemption: intrinsic hosts whose emission is
  ## always raw (never roots) - all except add/eq/ne, whose int-lane
  ## slow paths go through the rooting generic bridge, and the
  ## string-index read, whose nil result roots a tagged nil (and
  ## whose tagged receiver must stay valid across ring wraps; the
  ## lap sims classify it rooting for the same reason).
  let f = intrinsicBridgeFor(name).fn
  if f == nil: return false
  f notin [cast[pointer](jitFloatAdd), cast[pointer](jitCmpEq),
    cast[pointer](jitCmpNe), cast[pointer](jitStrCharCodeAt)]

proc intrinsicForCall*(name: string, nArgs: int,
    kinds: openArray[int32]): tuple[ok: bool, fn: pointer, resKind: SlotKind] =
  ## Shared intrinsic gate for the method and trace compilers: a pure
  ## foreign host with the right arity and non-ref operand kinds inlines
  ## as one allocation-free native op with the host's exact semantics
  ## (ToNumber-mirrored arithmetic, lexicographic-or-ToNumber compares).
  ## Refs keep the generic bridge (string concatenation/coercion). The
  ## add bridge is excluded here: add sites route through the dedicated
  ## float-first/int lanes in the call arms (int+int must stay int),
  ## never the generic float intrinsic.
  result = (false, nil, skUnknown)
  let cls = intrinsicClass(name)
  if cls.strIdx:
    # String-index read: the receiver may be a ref (tagged string),
    # which the bridge resolves exactly like the host; the index
    # must be numeric-shaped. Other shapes keep the generic bridge.
    if nArgs != 2 or kinds.len != 2: return
    if kinds[0] notin {tyString.int32, tyAny.int32}: return
    if kinds[1] notin {tyInt.int32, tyBool.int32, tyFloat.int32,
        tyAny.int32}: return
    let ib2 = intrinsicBridgeFor(name)
    if ib2.fn == nil: return
    result = (true, ib2.fn, ib2.resKind)
    return
  if cls.arith or cls.cmp:
    if nArgs != 2: return
  elif cls.math:
    if nArgs != 1: return
  else:
    return
  let ib = intrinsicBridgeFor(name)
  if ib.fn == nil or ib.fn == cast[pointer](jitFloatAdd): return
  for k in kinds:
    if k notin {tyInt.int32, tyBool.int32, tyFloat.int32, tyAny.int32}:
      return
  result = (true, ib.fn, ib.resKind)

const versionMaxBody* = 64
  ## D2d P1 code-growth cap: versioned bodies duplicate H..B.

proc maxLocalFor*(cached: CachedOps, paramCount: int): int =
  ## Highest local slot index + 1 over the op stream (frame width).
  result = paramCount
  for pc in 0 ..< cached.opcodes.len:
    let oc = cached.opcodes[pc]
    if oc == opcPushL or oc == opcPopL or oc == opcIncL or oc == opcDecL:
      let idx = cached.getArg1Int(pc)
      if idx + 1 > result: result = idx + 1

proc publishNimCode(theProc: Proc, codeBuf: ExecutableBuffer,
    opcodes: seq[Opcode], cached: CachedOps, opCount: int,
    vm: Vm, isMain: bool, guardMask: uint64 = 0'u64): ForeignProc =
  ## Publish a finished buffer: track it, expose the entry point,
  ## and build the interpreter-facing closure (backend-agnostic,
  ## identical contract to the Lua backend's closure).
  let fnPtr = codeBuf.mem
  jitTrackCodeBuf(fnPtr, codeBuf.length)
  jitTrackNimBuf(codeBuf)

  var maxLocal = theProc.paramCount
  for pc in 0 ..< opCount:
    let oc = opcodes[pc]
    if oc == opcPushL or oc == opcPopL or oc == opcIncL or oc == opcDecL:
      let idx = cached.getArg1Int(pc)
      if idx >= maxLocal: maxLocal = idx + 1

  theProc.jitMaxLocal = maxLocal
  atomicStoreN(addr theProc.jitCodePtr, fnPtr, AtomicRelease)
  if theProc.procId >= 0:
    # Synthetic mains (procId -1) skip the process-global tables: they run
    # once via their own closure, never through procId-keyed bridges.
    jitFnTable[theProc.procId] = fnPtr
    jitProcTable[theProc.procId] = cast[pointer](theProc)
    jitParamCount[theProc.procId] = theProc.paramCount

  # D2c entry guard: publish the guarded-int param mask for this proc so
  # every host-side entry point (this closure and both proc bridges) can
  # check it before native code runs. Guards only when a self-call cannot
  # bypass them (`hasSelfCall` is passed through publishNimCode's caller
  # via guardMask; 0 there means none).
  if guardMask != 0'u64:
    jitIntGuardMask[cast[pointer](theProc)] = guardMask

  # Capture raw pointers, not refs: this closure is stored back into the
  # proc (`p.jitForeign`) and reachable from the VM, so capturing refs
  # would close a cycle ARC never collects (`Vm`/`Proc` are `{.acyclic.}`),
  # leaking the whole VM per generation. Lifetimes still match: the
  # closure dies with its owning proc, the buffer with `resetJitState`.
  let theProcPtr = cast[pointer](theProc)
  let vmPtr = cast[pointer](vm)
  let guardBits = guardMask
  result = proc (args: StackView, argc: int): Value {.closure.} =
    let tp = cast[Proc](theProcPtr)
    let localFn = atomicLoadN(addr tp.jitCodePtr, AtomicAcquire)
    if localFn == nil:
      return Value(typeId: tyNil)
    # Entry guard (see the mask note above): a guarded int param must be
    # an int Value, else the packed slot could be a ring index and the
    # baked native code would misread it. Interpret instead — no native
    # frame has run, so nothing needs unwinding.
    if guardBits != 0'u64:
      for i in 0 ..< min(argc, 64):
        if (guardBits and (1'u64 shl i)) == 0'u64: continue
        if args[i] == nil or args[i].typeId != tyInt:
          var gargs = newSeq[Value](argc)
          for gq in 0 ..< argc: gargs[gq] = args[gq]
          return interpretProcChunk(tp, gargs)
    let localMaxLocal = tp.jitMaxLocal
    let pkinds = getProcParamKinds(tp)
    # Hot tiny procs (1-2 int args) must not heap-alloc per call: a stack
    # buffer covers them, larger frames fall back to a seq. This closure
    # runs once per interpreted->native call, so the alloc used to cost
    # ~5-10% of every bridged call.
    const jitSmallFrame = 8
    let needLocals = max(localMaxLocal, 1)
    if needLocals <= jitSmallFrame:
      var smallBuf: array[jitSmallFrame, int64]
      let hasDeclared = pkinds.len > 0
      for i in 0 ..< min(argc, localMaxLocal):
        # Native-stack convention follows the *declared* param kind
        # (see nativeParamSlot); `any` params stay tagged so
        # runtime-tag-resolving bridges see floats as floats.
        let pk = if i < pkinds.len: pkinds[i] else: tyAny.int32
        smallBuf[i] = nativeParamSlot(args[i], pk, hasDeclared)
      if localMaxLocal == 0 and argc > 0:
        smallBuf[0] = args[0].intVal
      type JitFn = proc (flatArgs: ptr int64, argc: int): int64 {.cdecl.}
      let resultI = cast[JitFn](localFn)(addr smallBuf[0], argc)
      # D2d P1 whole-proc bail: versioned dispatch saw a tagged seed.
      # Re-run the whole proc via the interpreter — exact.
      if methodBailFlag:
        methodBailFlag = false
        var gargs = newSeq[Value](argc)
        for gq in 0 ..< argc: gargs[gq] = args[gq]
        return interpretProcChunk(tp, gargs)
      for i in 0 ..< min(argc, localMaxLocal):
        if args[i].typeId == tyInt:
          args[i].intVal = smallBuf[i]
      if isMain:
        let vx = cast[Vm](vmPtr)
        if vx.jit.getOutput != nil:
          # Main chunks report through the host output buffer (the native
          # Halt returns 0); interpret()-equivalent result comes from there.
          return vx.jit.getOutput(vmPtr)
      if tp.jitReturnString or tp.jitReturnRef:
        # Non-int/bool results travel as tagged ring indices (bridges root
        # them); resolve back to the Value for the interpreted caller.
        result = jitUnrootValue(resultI)
      elif tp.jitReturnBool:
        result = Value(typeId: tyBool, boolVal: resultI != 0)
      elif tp.jitReturnFloat:
        result = initValue(cast[float64](resultI))
      else:
        # Int- or `any`-declared result: usually a raw int, but
        # loop-boxed floats, nils, and other tagged values travel as
        # ring indices — resolve those, box anything else as an int.
        let (rv, rok) = jitTryUnroot(resultI)
        result = if rok: rv else: initValue(resultI)
      return
    var flatLocals = newSeq[int64](needLocals)
    let hasDeclaredBig = pkinds.len > 0
    for i in 0 ..< min(argc, localMaxLocal):
      # Same declared-kind convention as the small-frame branch above.
      let pk = if i < pkinds.len: pkinds[i] else: tyAny.int32
      flatLocals[i] = nativeParamSlot(args[i], pk, hasDeclaredBig)
    if localMaxLocal == 0 and argc > 0:
      flatLocals[0] = args[0].intVal
    type JitFn = proc (flatArgs: ptr int64, argc: int): int64 {.cdecl.}
    let resultI = cast[JitFn](localFn)(addr flatLocals[0], argc)
    # D2d P1 whole-proc bail (big-frame path): see the small-frame hook.
    if methodBailFlag:
      methodBailFlag = false
      var gargs = newSeq[Value](argc)
      for gq in 0 ..< argc: gargs[gq] = args[gq]
      return interpretProcChunk(tp, gargs)
    for i in 0 ..< min(argc, localMaxLocal):
      if args[i].typeId == tyInt:
        args[i].intVal = flatLocals[i]
    if isMain:
      let vx = cast[Vm](vmPtr)
      if vx.jit.getOutput != nil:
        # Main chunks report through the host output buffer (the native
        # Halt returns 0); interpret()-equivalent result comes from there.
        return vx.jit.getOutput(vmPtr)
    if tp.jitReturnString or tp.jitReturnRef:
      # Non-int/bool results travel as tagged ring indices (bridges root
      # them); resolve back to the Value for the interpreted caller.
      result = jitUnrootValue(resultI)
    elif tp.jitReturnBool:
      result = Value(typeId: tyBool, boolVal: resultI != 0)
    elif tp.jitReturnFloat:
      result = initValue(cast[float64](resultI))
    else:
      # Int- or `any`-declared result: usually a raw int, but
      # loop-boxed floats, nils, and other tagged values travel as
      # ring indices — resolve those, box anything else as an int.
      let (rv2, rok2) = jitTryUnroot(resultI)
      result = if rok2: rv2 else: initValue(resultI)

proc patchSelfCalls(codeBuf: var ExecutableBuffer, holes: seq[int]) =
  ## Back-patch self-call address holes once the final base is known.
  if holes.len == 0: return
  makeWritable(codeBuf.mem, codeBuf.mappedSize)
  for h in holes:
    ncallSelfPatch(codeBuf.mem, h, codeBuf.mem)
  makeExecutable(codeBuf.mem, codeBuf.mappedSize, codeBuf.length)

proc resolveCallTarget(vm: Vm, theProc: Proc, cached: CachedOps,
    pc: int, targetProcId: int): tuple[tp: Proc, nArgs: int,
    hasResult: bool, bridgeFn: pointer, procRef: pointer] =
  ## Shared CallD callee lookup for method and trace compilers.
  result = (nil, 0, true, cast[pointer](jitCallProcBridgeFlat), nil)
  if targetProcId == theProc.procId:
    result.nArgs = theProc.paramCount
    result.hasResult = theProc.hasResult
    return
  var tp: Proc = nil
  let fpIdx = cached.arg1[pc].uint16
  let cpStr = theProc.chunk.strings[fpIdx]
  if cpStr in vm.importedModules:
    let s2 = vm.importedModules[cpStr]
    if targetProcId >= 0 and targetProcId < s2.procs.len:
      tp = s2.procs[targetProcId]
  if tp == nil:
    for _, s2 in vm.importedModules:
      if targetProcId >= 0 and targetProcId < s2.procs.len:
        tp = s2.procs[targetProcId]; break
  if tp != nil:
    result.tp = tp
    result.nArgs = tp.paramCount
    result.hasResult = tp.hasResult
    let fastFn = findJitForeignFast(tp.name, result.nArgs)
    if fastFn != nil:
      result.bridgeFn = fastFn
    else:
      # Bake the resolved Proc into the site (see ncallInvokeTyped).
      result.bridgeFn = cast[pointer](jitCallProcBridgeFlatProc)
      result.procRef = cast[pointer](tp)

proc resolveCallTargetTrace(vm: Vm, trace: TraceBuffer, cached: CachedOps,
    pc: int, targetProcId: int): tuple[tp: Proc, nArgs: int,
    hasResult: bool, bridgeFn: pointer, procRef: pointer] =
  ## Trace-flavored callee lookup: the chunk comes from the trace,
  ## not a compiling proc.
  result = (nil, 0, true, cast[pointer](jitCallProcBridgeFlat), nil)
  var tp: Proc = nil
  let ch = cast[Chunk](trace.chunk)
  let fpIdx = cached.arg1[pc].uint16
  if ch != nil and fpIdx.int < ch.strings.len:
    let cpStr = ch.strings[fpIdx]
    if cpStr in vm.importedModules:
      let s2 = vm.importedModules[cpStr]
      if targetProcId >= 0 and targetProcId < s2.procs.len:
        tp = s2.procs[targetProcId]
  if tp == nil:
    for _, s2 in vm.importedModules:
      if targetProcId >= 0 and targetProcId < s2.procs.len:
        tp = s2.procs[targetProcId]; break
  if tp != nil:
    result.tp = tp
    result.nArgs = tp.paramCount
    result.hasResult = tp.hasResult
    let fastFn = findJitForeignFast(tp.name, result.nArgs)
    if fastFn != nil:
      result.bridgeFn = fastFn
    else:
      result.bridgeFn = cast[pointer](jitCallProcBridgeFlatProc)
      result.procRef = cast[pointer](tp)

proc versionCallAllowed*(vm: Vm, theProc: Proc, cached: CachedOps,
    pc: int): bool =
  ## D2d P1 eligibility for a CallD inside a version candidate body:
  ## foreign lane/intrinsic hosts or inlinable native leafs.
  let tgt = cached.arg2[pc].int
  let cal = resolveCallTarget(vm, theProc, cached, pc, tgt)
  if cal.tp != nil and cal.tp.kind == pkForeign:
    return intrinsicBridgeFor(cal.tp.name).fn != nil
  if cal.tp != nil and cal.tp.kind == pkNative and cal.tp.chunk != nil:
    if tgt == theProc.procId: return false
    let cCached = vm.getCachedOps(cal.tp.chunk)
    if cCached == nil: return false
    let cOps = cCached.opcodes
    let cCount = cOps.len
    if cCount < 2 or cCount > maxInlineOps: return false
    var cEnd = cCount
    while cEnd > 0 and cOps[cEnd-1] in {opcDiscard, opcNoop}: dec cEnd
    var cFirstRet = -1
    for cpc in 0 ..< cEnd:
      if cOps[cpc] in {opcReturnVal, opcReturnVoid}:
        cFirstRet = cpc; break
    if cFirstRet < 0: return false
    var cStart = 0
    if cCount >= 2 and cOps[0] in {opcPushS, opcPushI, opcPushF,
        opcPushTrue, opcPushFalse, opcPushNil} and cOps[1] == opcPopL:
      cStart = 2
    for cpc in cStart ..< cFirstRet:
      if cOps[cpc] in inlineLeafOps: continue
      if cOps[cpc] == opcCallD:
        let ibTgt = cCached.arg2[cpc].int
        var ibCal = resolveCallTarget(vm, theProc, cCached, cpc, ibTgt)
        if ibCal.tp == nil or ibCal.tp.kind != pkForeign: return false
        if intrinsicBridgeFor(ibCal.tp.name).fn == nil: return false
        continue
      return false
    return true
  false

type SimKind = enum skNumK, skStrK, skUnknownK

type LapCallInfo = tuple[root: bool, nArgs: int, hasResult: bool,
  resNum: bool]

proc lapBodyMayRoot(cached: CachedOps, pcs: openArray[int],
    initSlots: seq[SimKind],
    callInfo: proc (pc: int): LapCallInfo,
    chunk: Chunk,
    globKinds: var Table[string, SimKind]): bool =
  ## Kind-tracking scan for lap ring compaction gating: true when a
  ## loop body can root temporaries worth releasing per lap -
  ## string-producing dynamic adds (dopAdd with a non-numeric operand
  ## possibility) and non-lane calls. Numeric-only loops (collatz)
  ## root at most small boxed values on guard misses, whose window
  ## retention is bounded and harmless, so they skip compaction and
  ## its per-lap bridge calls. Two passes over the body propagate
  ## loop-carried slot kinds; unmodelled ops bail conservative.
  ## Gating errors only affect retention/cost, never correctness:
  ## compaction itself is exact for any loop it runs in.
  var slots = initSlots
  for pass in 0 ..< 2:
    var stack: seq[SimKind] = @[]
    proc popK(): SimKind =
      if stack.len == 0: skUnknownK else: stack.pop()
    for pc in pcs:
      let oc = cached.opcodes[pc]
      case oc
      of opcPushI, opcPushTrue, opcPushFalse, opcPushF:
        stack.add(skNumK)
      of opcPushS:
        stack.add(skStrK)
      of opcPushNil:
        stack.add(skUnknownK)
      of opcPushG:
        stack.add(globKinds.getOrDefault(
          cached.getArg1Str(pc, chunk), skUnknownK))
      of opcPushL:
        let idx = cached.getArg1Int(pc).int
        stack.add(if idx < slots.len: slots[idx] else: skUnknownK)
      of opcPopL:
        let idx = cached.getArg1Int(pc).int
        while slots.len <= idx: slots.add(skUnknownK)
        slots[idx] = popK()
      of opcPopG:
        globKinds[cached.getArg1Str(pc, chunk)] = popK()
      of opcIncL, opcDecL:
        let idx = cached.getArg1Int(pc).int
        while slots.len <= idx: slots.add(skUnknownK)
        slots[idx] = skNumK
      of opcDynOp:
        let id = DynOpId(cached.getArg1Int(pc).int32)
        if id.int32 < dopNeg.int32:
          let b = popK()
          let a = popK()
          # Only a proven-string operand makes the add a string
          # builder worth compacting for: unknown operands in hot
          # numeric loops (container reads feeding adds) stay
          # uncompacted, since missed compaction only retains the
          # bounded ring window, never corrupts.
          if id == dopAdd and (a == skStrK or b == skStrK):
            return true
          stack.add(if a == skNumK and b == skNumK: skNumK
            else: skUnknownK)
        else:
          discard popK()
          stack.add(if id == dopTypeof: skStrK else: skNumK)
      of opcCallD:
        let ci = callInfo(pc)
        if ci.root:
          return true
        for k in 0 ..< ci.nArgs: discard popK()
        if ci.hasResult:
          stack.add(if ci.resNum: skNumK else: skUnknownK)
      of opcGetF:
        discard popK()
        stack.add(skUnknownK)
      of opcGetI, opcGetJ, opcGetDyn:
        discard popK()
        discard popK()
        stack.add(skUnknownK)
      of opcSetF:
        discard popK()
        discard popK()
        stack.add(skUnknownK)
      of opcSetI, opcSetDyn:
        discard popK()
        discard popK()
        discard popK()
        stack.add(skUnknownK)
      of opcPatOp:
        let id = PatOpId(cached.getArg1Int(pc).int32)
        discard popK()
        if id.int32 >= popArrTail.int32: discard popK()
        stack.add(skUnknownK)
      of opcAddI, opcSubI, opcMultI, opcDivI, opcModI, opcEqI,
          opcLessI, opcGreaterI, opcAddF, opcSubF, opcMultF, opcDivF,
          opcEqF, opcLessF, opcGreaterF:
        discard popK()
        discard popK()
        stack.add(skNumK)
      of opcNegI, opcInvB, opcNegF:
        discard popK()
        stack.add(skNumK)
      of opcJumpFwdF, opcJumpFwdT:
        discard popK()
      of opcJumpFwd, opcJumpBack, opcNoop:
        discard
      of opcDiscard:
        let n = cached.getArg1Int(pc).int
        for k in 0 ..< n: discard popK()
      of opcReturnVal:
        discard popK()
      else:
        return true
  false

proc lapCallInfoMethod(vm: Vm, theProc: Proc, cached: CachedOps,
    pc: int): LapCallInfo =
  ## Sim call classification for method bodies: lane/intrinsic
  ## foreign calls and inlinable leaves do not root string payloads;
  ## everything else roots (the generic bridge may return refs).
  let cal = resolveCallTarget(vm, theProc, cached, pc,
    cached.arg2[pc].int)
  if cal.tp != nil and cal.tp.kind == pkForeign and
      intrinsicBridgeFor(cal.tp.name).fn ==
        cast[pointer](jitStrCharCodeAt):
    # Rooting for lap purposes: the receiver travels as a tagged
    # slot value across laps, and classifying this call non-rooting
    # can skip per-lap compaction in loops whose other ops (e.g.
    # getDyn length reads) root temporaries anyway; at ring wrap
    # the receiver tag then goes stale mid-loop. Compaction
    # re-roots live slot values each lap and keeps it valid.
    return (true, cal.nArgs, cal.hasResult, false)
  if versionCallAllowed(vm, theProc, cached, pc):
    (false, cal.nArgs, cal.hasResult,
      cal.tp != nil and cal.tp.kind == pkForeign)
  else:
    (true, cal.nArgs, cal.hasResult, false)

proc lapCallInfoTrace(vm: Vm, trace: TraceBuffer, cached: CachedOps,
    pc: int): LapCallInfo =
  ## Sim call classification for trace bodies (mirrors the
  ## traceMayRoot foreign exemption list). Inlinable native leaves
  ## are classified by simulating their own bodies (one level):
  ## numeric leaves like xrand do not root string payloads.
  let cal = resolveCallTargetTrace(vm, trace, cached, pc,
    cached.arg2[pc].int)
  if cal.tp != nil and cal.tp.kind == pkForeign and
      intrinsicBridgeFor(cal.tp.name).fn ==
        cast[pointer](jitStrCharCodeAt):
    # Rooting for lap purposes, mirroring `lapCallInfoMethod`: the
    # tagged receiver must stay valid across ring wraps.
    return (true, cal.nArgs, cal.hasResult, false)
  if cal.tp != nil and cal.tp.kind == pkForeign and
      intrinsicBridgeFor(cal.tp.name).fn != nil:
    return (false, cal.nArgs, cal.hasResult, true)
  if cal.tp != nil and cal.tp.kind == pkNative and
      cal.tp.chunk != nil:
    let cCh = vm.getCachedOps(cal.tp.chunk)
    if cCh != nil:
      let cOps = cCh.opcodes
      var cEnd = cOps.len
      while cEnd > 0 and cOps[cEnd - 1] in {opcDiscard, opcNoop}:
        dec cEnd
      var cFirstRet = -1
      for cpc in 0 ..< cEnd:
        if cOps[cpc] in {opcReturnVal, opcReturnVoid}:
          cFirstRet = cpc
          break
      if cFirstRet > 2 and cOps[cFirstRet] == opcReturnVal and
          cOps[0] in {opcPushS, opcPushI, opcPushF, opcPushTrue,
            opcPushFalse, opcPushNil} and cOps[1] == opcPopL and
          cFirstRet - 2 <= maxInlineOps:
        var leafOk = true
        for cpc in 2 ..< cFirstRet:
          if cOps[cpc] notin inlineLeafOps + {opcCallD}:
            leafOk = false
            break
        if leafOk:
          var bodyPcs: seq[int] = @[]
          for cpc in 2 ..< cFirstRet: bodyPcs.add(cpc)
          var leafGlobs = initTable[string, SimKind]()
          let roots = lapBodyMayRoot(cCh, bodyPcs, @[],
            proc (cpc2: int): LapCallInfo =
              let inner = resolveCallTargetTrace(vm, trace, cCh, cpc2,
                cCh.arg2[cpc2].int)
              if inner.tp != nil and inner.tp.kind == pkForeign and
                  intrinsicBridgeFor(inner.tp.name).fn != nil:
                (false, inner.nArgs, inner.hasResult, true)
              else:
                (true, inner.nArgs, inner.hasResult, false),
              cal.tp.chunk, leafGlobs)
          return (roots, cal.nArgs, cal.hasResult, false)
  (true, cal.nArgs, cal.hasResult, false)

proc findVersionLoop*(cached: CachedOps, jtTargets: seq[int],
    emitStart, emitEnd, opCount: int): tuple[H, B: int] =
  ## D2d P1 structural candidate: single JumpBack loop, body <= cap.
  ## History: P1 (typed loops, two passes) was killed Dec 7 for perf
  ## (0.31s vs 0.33s baseline on the typed harness). P2 re-enables
  ## versioning for the dynop shape: the structural gate admits
  ## opcDynOp bodies, verDecide predicts dynop producer encodings
  ## (`dynopProducerEnc`), and a loop-carried slot with a peInvalid
  ## header whose body writes are float-only approves as a P2
  ## candidate (`verP2FloatOnly`): one float pass instead of two,
  ## both dispatch outcomes routed into it, and a preheader entry
  ## conversion (`jitVersionConvertSlot`) normalizing the tagged
  ## arrival to raw float bits once per invocation. The typed mixed
  ## candidate (valid header enc, int+float producers) keeps the
  ## original two-pass shape. Per-pass provenance validation remains
  ## the soundness authority in both paths; any failed prediction
  ## recompiles single-version guarded. Carne collatz: 0.61s to
  ## 0.35s (the dynop body's per-lap boxing was the cost; the typed
  ## harness baseline never boxed, hence its small Dec 7 gain).
  result = (-1, -1)
  var backs: seq[(int, int)] = @[]
  for pc in emitStart ..< emitEnd:
    if cached.opcodes[pc] == opcJumpBack:
      let tgt = jtTargets[pc]
      if tgt >= emitStart and tgt < pc and tgt < emitEnd:
        if pc - tgt + 1 <= versionMaxBody:
          backs.add((tgt, pc))
  if backs.len != 1: return
  let (H, B) = backs[0]
  for pc in H ..< B:
    if cached.opcodes[pc] == opcJumpBack: return (-1, -1)
  result = (H, B)

type ProvEnc* = enum peInt, peFloat, peEither, peInvalid
  ## D2d P0 encoding lattice: per-operand / per-slot raw encoding.
  ## peInt = only raw ints (incl. bools 0/1); peFloat = only raw float bits;
  ## peEither = mixed raw int+float (needs discriminator); peInvalid = any
  ## tag-capable / unknown (fail open to guarded lanes).

proc dynopProducerEnc(cached: CachedOps, pc: int): ProvEnc {.inline.} =
  ## P2 producer prediction for an opcDynOp result (verDecide only; the
  ## per-pass provenance validation remains the authority). Arithmetic
  ## dynops always produce a float Value in dynBinaryOp; bitwise dynops
  ## produce an int Value. Comparisons/typeof stay invalid.
  let id = DynOpId(cached.getArg1Int(pc).int32)
  case id
  of dopAdd, dopSub, dopMul, dopDiv, dopMod, dopPow, dopNeg, dopPos:
    peFloat
  of dopBitAnd, dopBitOr, dopBitXor, dopShl, dopShr, dopUshr, dopBitNot:
    peInt
  else:
    peInvalid

proc encJoin(a, b: ProvEnc): ProvEnc {.inline.} =
  if a == peInvalid or b == peInvalid: peInvalid
  elif a == b: a
  elif a == peEither or b == peEither:
    if a == peInvalid or b == peInvalid: peInvalid else: peEither
  elif (a == peInt and b == peFloat) or (a == peFloat and b == peInt):
    peEither
  else: peInvalid

type ProvVal* = tuple[raw: bool, enc: ProvEnc, deps: seq[int]]
  ## D2c: one operand's provenance — provably untagged, and the frame
  ## slots it transitively came from. D2d P0 adds `enc` (int/float/either/
  ## invalid) for kind-direct lanes; `raw` keeps the original D2c meaning.

proc mkProv(rawv: bool, enc: ProvEnc, deps: seq[int]): ProvVal {.inline.} =
  (raw: rawv, enc: enc, deps: deps)

proc mkProv(rawv: bool, deps: seq[int]): ProvVal {.inline.} =
  (raw: rawv, enc: if rawv: peEither else: peInvalid, deps: deps)

proc provStackEq(a, b: openArray[ProvVal]): bool =
  ## D2c: two provenance stacks describe the same operand contract (same
  ## length, same per-operand rawness and same dependency sets). Deps
  ## compare as sets: the contract is "these slots are globally raw".
  ## D2d P0 also requires the same encoding lattice value.
  if a.len != b.len: return false
  for i in 0 ..< a.len:
    if a[i].raw != b[i].raw: return false
    if a[i].enc != b[i].enc: return false
    if a[i].deps.len != b[i].deps.len: return false
    for d in a[i].deps:
      if d notin b[i].deps: return false
  true

proc provAllRaw(prov: openArray[bool], n: int): bool {.inline.} =
  ## D2c: true when the first `n` operands are all proven untagged.
  for i in 0 ..< min(n, prov.len):
    if not prov[i]: return false
  min(n, prov.len) == n

proc provAllFloat(encs: openArray[ProvEnc], n: int): bool {.inline.} =
  ## D2d P0: true when the first `n` operands are all proven float bits.
  for i in 0 ..< min(n, encs.len):
    if encs[i] != peFloat: return false
  min(n, encs.len) == n

proc provAllProven(encs: openArray[ProvEnc], n: int): bool {.inline.} =
  ## D2d P1: true when the first `n` operands are all proven Int/Float
  ## (no Either/Invalid) — kind-direct (no discriminator) is sound,
  ## with Float->move and Int->convert. Int constants have no deps, so
  ## the existing all-Float-deps validation still holds for the common
  ## Float+Int-constant shape; Float+Int-slot shapes fail open to
  ## guarded (safe).
  for i in 0 ..< min(n, encs.len):
    if encs[i] != peFloat and encs[i] != peInt: return false
  min(n, encs.len) == n

proc provUnionDeps(deps: openArray[seq[int]], n: int): seq[int] =
  ## D2c: union of the slot dependencies of the first `n` operands.
  for i in 0 ..< min(n, deps.len):
    for d in deps[i]:
      if d notin result: result.add(d)

proc divCSEOperands*(cached: CachedOps, pc: int,
    labelForTarget: Table[int, int]): tuple[bOk: bool, bVal: int64,
      aOk: bool, aSlot: int] =
  ## Div-CSE operand proof: the top lane operand is a single-use PushI
  ## constant and the second an adjacent PushL. One backward scan over
  ## noops only; no labels in the span (no alternate entries, so stack
  ## discipline makes these exactly the consumed operands). Anything
  ## else fails open to today's lanes.
  result = (false, 0, false, -1)
  var q = pc - 1
  while q >= 0 and cached.opcodes[q] == opcNoop: dec q
  if q < 0 or cached.opcodes[q] != opcPushI: return
  let bv = cached.getArg1Int(q)
  var q2 = q - 1
  while q2 >= 0 and cached.opcodes[q2] == opcNoop: dec q2
  if q2 < 0 or cached.opcodes[q2] != opcPushL: return
  for t in q2 .. pc:
    if t in labelForTarget: return
  result = (true, bv, true, cached.getArg1Int(q2).int)

proc divCSECallerArg*(cached: CachedOps, pc: int,
    labelForTarget: Table[int, int]): tuple[ok: bool, slot: int] =
  ## Div-CSE caller-side proof: the top stack operand was pushed by an
  ## adjacent PushL (single-use by stack discipline). Used to identify
  ## which caller slot an inlined call's argument came from (the inline
  ## entry flush makes the memory top authoritative).
  result = (false, -1)
  var q = pc - 1
  while q >= 0 and cached.opcodes[q] == opcNoop: dec q
  if q < 0 or cached.opcodes[q] != opcPushL: return
  for t in q .. pc:
    if t in labelForTarget: return
  result = (true, cached.getArg1Int(q).int)

proc cseDivRangeOk*(cached: CachedOps,
    labelForTarget: Table[int, int],
    defPc, usePc, slot: int): bool =
  ## Div-CSE range proof: the span (defPc, usePc) is entry-clean (no
  ## labels, so no path bypasses the def) and value-clean (no writes
  ## to slot, no calls, no returns, so the spilled value stays valid).
  ## Endpoints are excluded: defPc is the inlined call itself and usePc
  ## is covered by the operand back-scan (which fails a labeled use).
  ## Jump sites need no separate check: any jump landing in the span
  ## lands on a label, which fails the span.
  result = false
  if defPc < 0 or usePc <= defPc + 1: return
  for t in defPc + 1 ..< usePc:
    if t in labelForTarget: return
    case cached.opcodes[t]
    of opcPopL, opcIncL, opcDecL:
      if cached.getArg1Int(t).int == slot: return
    of opcCallD, opcReturnVal, opcReturnVoid, opcHalt:
      return
    else: discard
  result = true

proc compileProcNim*(vm: Vm, theProc: Proc,
    isMain = false, forceBox = false, forceGuarded = false): ForeignProc =
  ## Method-at-a-time compile. With `forceBox = false` (first attempt)
  ## loop-carried floats stay unboxed (raw bits, no per-lap root); shapes
  ## the raw form cannot prove exact raise `RetryBoxed` and the caller
  ## retries with `forceBox = true` (today's boxing, bit-identical).
  if theProc.kind != pkNative or theProc.chunk == nil: return nil
  let cached = vm.getCachedOps(theProc.chunk)
  let opCount = cached.opcodes.len
  if opCount == 0: return nil
  when defined(vancodeJitLog):
    var opDump = ""
    for i in 0 ..< opCount:
      opDump.add " " & $cached.opcodes[i]
      case cached.opcodes[i]
      of opcPushS, opcPushG, opcPushL, opcPopL, opcCallD, opcPushI, opcPopG:
        opDump.add "(" & $cached.getArg1Int(i) & ")"
      else: discard
    stderr.writeLine("[jit] proc ", theProc.name, " ops:", opDump)
  let jtTargets = cached.jumpTargets

  for oc in cached.opcodes:
    if not jitNimSupported(oc):
      when defined(vancodeJitLog):
        var dump = ""
        for o in cached.opcodes: dump.add " " & $o
        stderr.writeLine("[jit] proc ", theProc.name,
          " unsupported opcode ", oc, " ops:", dump)
      return nil

  var jit = initNimJit()
  var selfHoles: seq[int] = @[]
  var divCSEDefValid = false
    ## Div-CSE: an inlined div on (param slot, const) dominates a later
    ## direct div on the same slot and const; divCSESpill holds a copy
    ## of its result. First record wins per compile (fail-open).
  var divCSESlot = -1
  var divCSEConst = 0'i64
  var divCSESpill = -1
  var divCSEDefPc = -1
  var rawFloatSlots = initTable[int, bool]()
    ## Slots holding raw float bits this attempt (every pop was float).
  var sawRiskyUnknown = false
    ## An unknown-kind generic consumer (bridge, jump, item/field op)
    ## emitted in a looping proc: with raw floats in flight it could
    ## read stale bits at a loop top through a resolve-first bridge, so
    ## the attempt retries boxed instead. Lanes and intrinsics with
    ## float/int/bool kinds need no flag (exact on raw bits and tags).
  try:
    var labelForTarget = initTable[int, int]()
    var nextLabel = 0
    for pc in 0 ..< opCount:
      let oc = cached.opcodes[pc]
      if oc in {opcJumpFwd, opcJumpBack, opcJumpFwdF, opcJumpFwdT}:
        let target = jtTargets[pc]
        if target >= 0 and target < opCount and target notin labelForTarget:
          labelForTarget[target] = nextLabel
          inc nextLabel

    # Lap ring-compaction sites: backward edges whose body can root
    # ring temporaries (string/ref-producing ops or calls) compact
    # the lap segment at the back-edge instead of retaining every
    # lap's intermediates until ring wrap (see jitRingCompactLap).
    # Site ids are per compile attempt; marks live in jit_values.
    var lapSites = initTable[int, int32]()       # header pc -> site
    var lapBackEdges = initTable[int, int32]()   # back-edge pc -> site
    # Self-calling procs skip compaction: their ring use is already
    # bounded by the per-call checkpoint/commit resets, and those
    # backward position resets make lap marks circularly ambiguous
    # across recursion levels (corrupts ancestor frames).
    var lapHasSelfCall = false
    for pc in 0 ..< opCount:
      if cached.opcodes[pc] == opcCallD and
          cached.arg2[pc].int == theProc.procId:
        lapHasSelfCall = true
        break
    for pc in 0 ..< opCount:
      if lapHasSelfCall: break
      if cached.opcodes[pc] != opcJumpBack: continue
      let tgt = jtTargets[pc]
      if tgt < 0 or tgt >= pc: continue
      # Simulate from proc start so preheader assignments seed slot
      # kinds (loop-carried ints stay proven numeric); two passes
      # propagate kinds around the back-edge.
      var bodyPcs: seq[int] = @[]
      for q in 0 .. pc: bodyPcs.add(q)
      var initSlots: seq[SimKind] = @[]
      for i in 0 ..< theProc.paramCount: initSlots.add(skUnknownK)
      var globKinds = initTable[string, SimKind]()
      if not lapBodyMayRoot(cached, bodyPcs, initSlots,
          proc (cpc: int): LapCallInfo =
            lapCallInfoMethod(vm, theProc, cached, cpc),
          theProc.chunk, globKinds):
        continue
      if tgt notin lapSites:
        lapSites[tgt] = jitAllocLapSite()
      lapBackEdges[pc] = lapSites[tgt]

    # Structured-diamond phi validation (see the emission loop hooks
    # below): for each conditional branch with a statically recognizable
    # join, snapshot the branch-point state. At the taken arm the walk
    # restarts from that state minus the consumed condition; at the join
    # both arm ends must match, or the proc falls back to the interpreter
    # instead of running one path under the other's types. Catches
    # divergent local writes (e.g. `if (c) x = 1.5 else x = 2` recording
    # x=int) that last-wins typing would miscompile. Only straight-line
    # single-level diamonds qualify (no nested control flow; calls are
    # fine); anything else keeps today's behavior.
    type dmSnap = tuple[branch: int, depth: int, kinds: seq[SlotKind],
      locals: seq[SlotKind], boxed: seq[(int, SlotKind)], rejoin: int,
      armLen: int, armKinds: seq[SlotKind], armLocals: seq[SlotKind],
      armBoxed: seq[(int, SlotKind)]]
    var dmSnaps: seq[dmSnap] = @[]
    proc dmBoxedSnap(t: Table[int, SlotKind]): seq[(int, SlotKind)] =
      result = @[]
      for k, v in t: result.add((k, v))
    proc dmBoxedEq(a: seq[(int, SlotKind)]; t: Table[int, SlotKind]): bool =
      if a.len != t.len: return false
      for (k, v) in a:
        if not t.hasKey(k) or t[k] != v: return false
      true
    proc dmLocalsEq(a, b: seq[SlotKind]): bool =
      let n = max(a.len, b.len)
      for i in 0 ..< n:
        let ka = if i < a.len: a[i] else: skUnknown
        let kb = if i < b.len: b[i] else: skUnknown
        if ka != kb: return false
      true
    proc dmBoxedEqSeq(a, b: seq[(int, SlotKind)]): bool =
      if a.len != b.len: return false
      for (k, v) in a:
        var found = false
        for (k2, v2) in b:
          if k2 == k and v2 == v: found = true; break
        if not found: return false
      true
    var dmTriples: seq[(int, int, int)] = @[]  # (branch, armB, rejoin)
    block findDiamonds:
      for br in 0 ..< opCount:
        if cached.opcodes[br] notin {opcJumpFwdF, opcJumpFwdT}: continue
        if dmTriples.len >= 32: break
        let tgt = jtTargets[br]
        # Forward in-range target only (loop exits stay exits, backward
        # targets are loop edges, not diamonds).
        if tgt <= br or tgt >= opCount: continue
        # Fall-through arm: straight-line from br+1. Nested control
        # flow, returns, or loop edges disqualify (status quo ante).
        var joinJmp = -1
        var pA = br + 1
        var okA = true
        while pA < tgt:
          if pA - br > 512: okA = false; break
          let oA = cached.opcodes[pA]
          if oA in {opcJumpFwdF, opcJumpFwdT, opcJumpBack, opcReturnVal,
              opcReturnVoid, opcHalt}:
            okA = false; break
          if oA == opcJumpFwd:
            let jA = jtTargets[pA]
            if jA <= pA or jA >= opCount: okA = false; break
            joinJmp = pA
            break
          inc pA
        if not okA: continue
        var joinJ = -1
        if pA == tgt:
          # if-without-else shape: the taken arm is empty, join = tgt.
          joinJ = tgt
        else:
          # if/else (or ternary) shape: armA ends in an unconditional
          # jump to the join; the taken arm runs from tgt to it.
          joinJ = jtTargets[joinJmp]
          var pB = tgt
          var okB = true
          while pB != joinJ:
            if pB < 0 or pB >= opCount or pB - tgt > 512:
              okB = false; break
            let oB = cached.opcodes[pB]
            if oB in {opcJumpFwd, opcJumpFwdF, opcJumpFwdT, opcJumpBack,
                opcReturnVal, opcReturnVoid, opcHalt}:
              okB = false; break
            inc pB
          if not okB: continue
        # Skip overlapping diamonds (nesting stays as today) and reused
        # joins — the emission stack disciplines strictly nested shapes.
        var clash = false
        for t in dmTriples:
          let (eb, er) = (t[0], t[2])
          if not (joinJ < eb or br > er): clash = true; break
        if clash: continue
        var dupJoin = false
        for t in dmTriples:
          if t[2] == joinJ: dupJoin = true; break
        if dupJoin: continue
        # ArmB start is tgt (possibly == join for the empty taken arm).
        dmTriples.add((br, tgt, joinJ))

    nprologue(jit.a)

    # Static operand-stack depth. Mirrors the interpreter's safe Discard
    # (`if stack.len >= n`), which is a no-op on underflow. Codegen emits
    # statement-cleanup `Discard 1` after assignments (e.g. `result = i` ->
    # PushL/PopL/Discard) where the stack is already empty. Emitting those
    # unconditionally (`add rsp,n*8`) corrupts the native stack and crashes
    # on `ret`. Skip no-op discards instead.
    var stackDepth = 0
    # B1 TOS cache: the top logical operand slot lives in a caller-saved
    # scratch (rax on x64, x9 on ARM64) across straight-line runs instead
    # of round-tripping through memory per op. Volatile across calls, so
    # every bridge/call/label/jump/return flushes first (see below).
    var tosLive = false
    var typeStack: seq[SlotKind] = @[]
    var localTypes: seq[SlotKind] = @[]
    # Precise kinds for loop-carried floats that popL boxed to the
    # tagged convention (their localTypes entry reads skUnknown so all
    # consumers resolve exactly). Cleared on any reassign that does not
    # re-establish a precise float; read by the arithmetic-intrinsic
    # argument walk below.
    var boxedKinds = initTable[int, SlotKind]()
    # Seed param slots with their declared kinds: the closure fills raw
    # bits for float params (matching native float ops) and tagged
    # indices for `any`/ref params. Without the seed, `pushL` reports
    # unknown and a float param gets misboxed by the callee bridge.
    let pkinds = getProcParamKinds(theProc)
    for i in 0 ..< theProc.paramCount:
      localTypes.add(
        if i < pkinds.len: kindFromTypeId(pkinds[i])
        else: skUnknown)
    # Set to pc+1 when a self tail call consumes its trailing ReturnVal
    # (dead after the loop back-edge): the return emits nothing.
    var skipReturnAt = -1
    let callerMaxLocal = maxLocalFor(cached, theProc.paramCount)
    var inlineHigh = callerMaxLocal
    # Loop-carried float locals defeat single-pass typing (a use precedes
    # the PopL establishing its kind, so loop laps would feed raw bits to
    # `unknown` slots): bail float loops with imprecise operands back to
    # the interpreter instead of miscompiling. Straight-line float code
    # is unaffected (untagged slots there always resolve).
    var hasBackEdge = false
    for oc in cached.opcodes:
      if oc == opcJumpBack:
        hasBackEdge = true
        break
    # Self tail calls (`return self(args)`) below become a jump to the
    # proc top: a loop edge with no opcJumpBack. Reserve label 0 for it,
    # and treat the body as a loop for the float-typing bail-outs (same
    # single-pass hazard: a use precedes the pop re-establishing kind).
    var hasSelfTail = false
    for pc in 0 ..< opCount:
      if cached.opcodes[pc] == opcCallD and
          cached.arg2[pc].int == theProc.procId and
          pc + 1 < opCount and cached.opcodes[pc + 1] == opcReturnVal and
          pc notin labelForTarget and (pc + 1) notin labelForTarget:
        hasSelfTail = true
        break
    # Direct self-calls bypass the proc bridges and their arg
    # normalization, and the JIT's own self-call sequence is baked, so
    # entry guards cannot be enforced there: disable them entirely for
    # self-calling procs (D2c; guards are a Phase-3 host-entry check).
    var hasSelfCall = false
    for pc in 0 ..< opCount:
      if cached.opcodes[pc] == opcCallD and
          cached.arg2[pc].int == theProc.procId:
        hasSelfCall = true
        break
    # D2c/Phase-3 entry-guard mask: bits for params the host entry
    # points will check as raw ints. Declared-int params plus declared-
    # `any` params with a stable int sample; none for mains, self-calling
    # procs, or the boxed retry.
    var guardMask = 0'u64
    if not isMain and not hasSelfCall and not forceBox and
        theProc.paramCount > 0:
      let gk = procGuardKinds(vm, theProc)
      for i in 0 ..< min(gk.len, 64):
        if gk[i] == tyInt.int32:
          guardMask = guardMask or (1'u64 shl i)
    if hasSelfTail:
      hasBackEdge = true
      if 0 notin labelForTarget:
        labelForTarget[0] = nextLabel
        inc nextLabel

    # Dead epilogue + dead result-slot init skip. Codegen appends an
    # implicit `pushL result; returnVal` epilogue plus a `pushC; popL`
    # result-slot initializer to every proc prologue. When every path
    # returns explicitly the epilogue never executes, and when its slot
    # is never otherwise read the initializer is a dead store (per hot
    # call: a bridge, a box, and ARC traffic for nothing). Both are
    # dropped only with proof: the trailing region must sit after a
    # return with no jumps into it, and the init slot must have no
    # reads (pushL/incL/decL) before the truncated end. The interpreter
    # keeps running the full chunk, so behavior is unchanged.
    var emitEnd = opCount
    block trailingDead:
      if hasSelfTail: break trailingDead
      var i = opCount - 1
      while i >= 0 and cached.opcodes[i] in {opcDiscard, opcNoop}: dec i
      if i < 3 or cached.opcodes[i] notin {opcReturnVal, opcReturnVoid}:
        break trailingDead
      if cached.opcodes[i-1] != opcPushL: break trailingDead
      if cached.opcodes[i-2] notin {opcReturnVal, opcReturnVoid}:
        break trailingDead
      for t in labelForTarget.keys:
        if t >= i - 1: break trailingDead
      emitEnd = i - 1
    var emitStart = 0
    block deadInit:
      if hasSelfTail: break deadInit
      if opCount < 2: break deadInit
      if cached.opcodes[0] notin {opcPushS, opcPushI, opcPushF,
          opcPushTrue, opcPushFalse, opcPushNil}: break deadInit
      if cached.opcodes[1] != opcPopL: break deadInit
      if 0 in labelForTarget or 1 in labelForTarget: break deadInit
      let initSlot = cached.getArg1Int(1).int
      for j in 2 ..< emitEnd:
        case cached.opcodes[j]
        of opcPushL:
          if cached.getArg1Int(j).int == initSlot: break deadInit
        of opcIncL, opcDecL:
          if cached.getArg1Int(j).int == initSlot: break deadInit
        else: discard
      emitStart = 2

    # Drop diamonds clipped by dead-code truncation above: validation
    # needs every hook point emitted.
    var dmKept: seq[(int, int, int)] = @[]
    for t in dmTriples:
      if t[0] >= emitStart and t[2] < emitEnd: dmKept.add(t)
    dmTriples = dmKept

    # Chain-guard window for the method `&&`/`||` re-test idiom: a taken
    # conditional jump landing directly on another conditional jump
    # re-tests the same condition (interpreter peek semantics), so the
    # pop-emitting sites below would test an underflow slot and unbalance
    # the native stack (e.g. `if (a && (b ? c : d))` crashes). Simple
    # chains already bail via the degenerate-diamond check; nested ones
    # (jumps in the fall-through range) reach emission, so fail the whole
    # proc to the exact interpreter here instead of miscompiling.
    var methodPcs: seq[int] = @[]
    for i in emitStart ..< emitEnd: methodPcs.add(i)

    # ------------------------------------------------------------------
    # D2c provenance: a shadow stack tracking, per operand, whether it is
    # provably *untagged* (raw int64 or raw float bits — never a ring
    # index) and which frame slots it transitively came from. An untagged
    # lane may then skip tag/epoch resolution (it keeps the int-vs-bits
    # discriminator, which is what makes mixed int/float values sound).
    #
    # The forward pass only *nominates* sites; the authority is the
    # end-of-walk validation: every slot any unguarded site depends on
    # must never receive a non-raw write anywhere in the proc (loop
    # induction included: all writers raw + a raw seed keeps it raw on
    # every lap). Any doubt recompiles with guarded lanes (RetryGuarded).
    #
    # Rawness grants are conservative and explicit: constants, guarded
    # int/float params (see procGuardKinds + the host entry guards),
    # static int ALU (no tag path exists), guarded float lanes /
    # intrinsics / neg / floor (their slow paths return raw), and
    # untagged lanes themselves (dependent on their inputs' deps).
    # Everything else — globals, strings, nil, item/field reads, int
    # lanes and add lanes (slow paths can tag), bridged calls, and
    # self-calls — is non-raw. `provSync` pads anything a branch forgot,
    # so a missed update can only lose an opportunity, never invent one.
    var provStack: seq[ProvVal] = @[]
    var provSlot = initTable[int, bool]()
    var provSlotEnc = initTable[int, ProvEnc]()
      ## D2d P0: per-slot encoding join (Int-only / Float-only / Either /
      ## Invalid). Join is a must-analysis: unseen writes are Invalid.
    var provFalseWrite = initTable[int, bool]()
    var ungDeps: seq[int] = @[]
    var hadUnguarded = false
    var ungFloatDeps: seq[int] = @[]
    var hadFloatDirect = false
    var paramRaw: seq[bool] = @[]
      ## Per-parameter raw-ness at native entry (D2c): declared numeric
      ## kinds pack raw by convention, and a guarded-int param is checked
      ## by the host entry guards. Used by `PushS` (the param push).
    var paramEnc: seq[ProvEnc] = @[]
      ## D2d P0: per-parameter encoding at native entry.
    var joinProv = initTable[int, seq[ProvVal]]()
      ## Operand-stack provenance arriving at each forward-jump target,
      ## recorded when the jump is emitted. A label keeps the current
      ## provenance only when it matches every recorded arrival (same
      ## rawness and the same dependency sets — a path-independent
      ## contract, since the end validation checks each dep against every
      ## write in the proc); otherwise it invalidates, which is always
      ## sound. Loop back-edges target an already-bound label, so they
      ## never feed this table.
    # Self-calling procs are excluded: their native recursion bypasses
    # the host entry guards and reuses frames through paths this proof
    # does not model (see `hasSelfCall`).
    let canUnguard = not forceBox and not forceGuarded and not hasSelfCall
    # D2d P1 versioning state: single-version fast path when verH < 0.
    # Structural candidate (H,B) is found here (no walk yet); the mixed-
    # slot decision happens after the preheader pass, when header encs
    # are known. Version labels are allocated here (using nextLabel) so
    # the preheader pass can already reserve the dispatch label (base).
    var verH = -1
    var verB = -1
    var verMode = 0
      ## 0 = base (preheader/postloop/single), 1 = V_int body, 2 = V_float.
    var labelVInt = initTable[int, int]()
    var labelVFloat = initTable[int, int]()
    var vIntEntry = -1
    var vFloatEntry = -1
    var bailLblNum = -1
    var verMixedSlot = -1
    var verP2FloatOnly = false
      ## P2 candidate: peInvalid header with float-only producers;
      ## single float version plus preheader entry conversion.
    template hasLbl(pc: int): bool =
      if verMode == 1:
        if pc >= verH and pc <= verB: labelVInt.hasKey(pc)
        else: labelForTarget.hasKey(pc)
      elif verMode == 2:
        if pc >= verH and pc <= verB: labelVFloat.hasKey(pc)
        else: labelForTarget.hasKey(pc)
      else: labelForTarget.hasKey(pc)
    template getLbl(pc: int): int =
      if verMode == 1:
        if pc >= verH and pc <= verB and labelVInt.hasKey(pc): labelVInt[pc]
        else: labelForTarget.getOrDefault(pc, 0)
      elif verMode == 2:
        if pc >= verH and pc <= verB and labelVFloat.hasKey(pc): labelVFloat[pc]
        else: labelForTarget.getOrDefault(pc, 0)
      else: labelForTarget.getOrDefault(pc, 0)
    template hasTgt(tgt: int): bool = hasLbl(tgt)
    template getTgt(tgt: int): int = getLbl(tgt)
    template provInvalid(): ProvVal = mkProv(false, peInvalid, @[])
    template provInvalidateAll() =
      if canUnguard:
        for pi in 0 ..< provStack.len: provStack[pi] = mkProv(false, peInvalid, @[])
    template provSync() =
      if canUnguard:
        while provStack.len < typeStack.len: provStack.add(provInvalid())
        if provStack.len > typeStack.len: provStack.setLen(typeStack.len)
    template provPush(raw: bool, deps: seq[int]) =
      if canUnguard: provStack.add(mkProv(raw, if raw: peEither else: peInvalid, deps))
    template provPushE(raw: bool, enc: ProvEnc, deps: seq[int]) =
      if canUnguard: provStack.add(mkProv(raw, enc, deps))
    template provPushInv() =
      if canUnguard: provStack.add(provInvalid())
    template provPop(): ProvVal =
      if canUnguard and provStack.len > 0: provStack.pop()
      else: provInvalid()
    template provSlotGet(s: int): bool =
      canUnguard and provSlot.getOrDefault(s, true)
    template provSlotGetEnc(s: int): ProvEnc =
      if not canUnguard: peInvalid
      elif provSlotEnc.hasKey(s): provSlotEnc[s]
      elif provSlot.hasKey(s):
        if not provSlot[s]: peInvalid else: peEither
      else: peInvalid
    template provSlotSet(s: int, raw: bool) =
      if canUnguard:
        provSlot[s] = raw
        if not raw: provFalseWrite[s] = true
        # Legacy raw-only write: encoding becomes Invalid unless raw
        # (conservative Either). Callers with precise enc use provSlotSetE.
        if not raw:
          provSlotEnc[s] = peInvalid
        elif not provSlotEnc.hasKey(s):
          provSlotEnc[s] = peEither
    template provSlotSetE(s: int, raw: bool, enc: ProvEnc) =
      if canUnguard:
        provSlot[s] = raw
        if not raw: provFalseWrite[s] = true
        if not provSlotEnc.hasKey(s):
          provSlotEnc[s] = enc
        else:
          provSlotEnc[s] = encJoin(provSlotEnc[s], enc)
        if not raw:
          provSlotEnc[s] = peInvalid
    template provRecord(deps: seq[int]) =
      if canUnguard:
        hadUnguarded = true
        for pd in deps:
          if pd notin ungDeps: ungDeps.add(pd)
    template provRecordFloat(deps: seq[int]) =
      if canUnguard:
        hadFloatDirect = true
        hadUnguarded = true
        for pd in deps:
          if pd notin ungDeps: ungDeps.add(pd)
          if pd notin ungFloatDeps: ungFloatDeps.add(pd)
    if canUnguard:
      # Params: declared numeric kinds are raw by the packer convention;
      # guarded ints are raw by the host entry guards; everything else
      # (declared `any`, refs, missing kinds) is not provable.
      let gk = if isMain: @[] else: procGuardKinds(vm, theProc)
      for i in 0 ..< theProc.paramCount:
        let k = if i < gk.len: gk[i] else: tyAny.int32
        let prow = k in {tyInt.int32, tyFloat.int32, tyBool.int32}
        paramRaw.add(prow)
        provSlot[i] = prow
        if not prow: provFalseWrite[i] = true
        let penc: ProvEnc =
          if k == tyFloat.int32: peFloat
          elif k in {tyInt.int32, tyBool.int32}: peInt
          else: peInvalid
        paramEnc.add(penc)
        provSlotEnc[i] = penc
        if not prow: provSlotEnc[i] = peInvalid

    type VerPass = tuple[lo, hi: int, mode: int]
    var verPasses: seq[VerPass] = @[(emitStart, emitEnd, 0)]
    # D2d P1 structural candidate (no walk yet): single JumpBack loop,
    # no tag ops/calls/jumps/returns/diamond straddles. Full mixed-slot
    # decision happens after the preheader pass (header encs known).
    block verStruct:
      if not canUnguard: break verStruct
      let (sh, sb) = findVersionLoop(cached, jtTargets, emitStart, emitEnd, opCount)
      if sh < 0: break verStruct
      # Tag-capable / return ops inside the body fail open.
      var okStruct = true
      for pc in sh .. sb:
        let ocb = cached.opcodes[pc]
        if ocb in {opcPushG, opcPopG, opcGetI, opcSetI, opcGetF, opcSetF,
            opcGetDyn, opcSetDyn, opcPatOp, opcPushS, opcPushNil, opcReturnVal, opcReturnVoid, opcHalt}:
          okStruct = false; break
        if ocb == opcCallD and not versionCallAllowed(vm, theProc, cached, pc):
          okStruct = false; break
      if not okStruct: break verStruct
      # Jumps: intra-body targets inside H..B, exits to >B only.
      for pc in sh .. sb:
        let ocb = cached.opcodes[pc]
        if ocb in {opcJumpFwd, opcJumpFwdF, opcJumpFwdT}:
          let tgt = jtTargets[pc]
          if tgt < 0 or tgt >= opCount:
            okStruct = false; break
          if tgt >= sh and tgt <= sb: continue
          if tgt > sb and tgt < emitEnd: continue
          okStruct = false; break
      if not okStruct: break verStruct
      # Diamonds must not straddle preheader/body/postloop.
      for (dbr, dbnd, drjn) in dmTriples:
        let inPre = dbr >= emitStart and drjn < sh
        let inBody = dbr >= sh and drjn <= sb
        let inPost = dbr > sb and drjn < emitEnd
        if not (inPre or inBody or inPost):
          okStruct = false; break
      if not okStruct: break verStruct
      verH = sh; verB = sb
      when defined(vancodeJitLog):
        stderr.writeLine("[jit] version structural candidate ", theProc.name,
          " H=", verH, " B=", verB)
      # Reserve version labels for every base target inside the body.
      for pc in verH .. verB:
        if labelForTarget.hasKey(pc):
          labelVInt[pc] = nextLabel; inc nextLabel
          labelVFloat[pc] = nextLabel; inc nextLabel
      vIntEntry = nextLabel; inc nextLabel
      vFloatEntry = nextLabel; inc nextLabel
      bailLblNum = nextLabel; inc nextLabel
      # Split the single walk into preheader + rest (no resets yet —
      # identical behavior, verifies the pass driver).
      if verH > emitStart and verH < emitEnd:
        verPasses = @[(emitStart, verH, 0), (verH, emitEnd, 0)]
    # D2d P1 header snapshot (captured after the preheader pass when
    # restructuring for versioning; unused for the single-version fast
    # path, which keeps today's continuous state).
    var hdrTypeStack: seq[SlotKind] = @[]
    var hdrLocalTypes: seq[SlotKind] = @[]
    var hdrBoxedKinds = initTable[int, SlotKind]()
    var hdrRawFloats = initTable[int, bool]()
    var hdrStackDepth = 0
    var hdrTosLive = false
    var hdrProvStack: seq[ProvVal] = @[]
    var hdrProvSlot = initTable[int, bool]()
    var hdrProvSlotEnc = initTable[int, ProvEnc]()
    var verPassIx = 0
    while verPassIx < verPasses.len:
      let passLo = verPasses[verPassIx].lo
      let passHi = verPasses[verPassIx].hi
      verMode = verPasses[verPassIx].mode
      # D2d P1 per-pass reset for versioned bodies (VInt/VFloat/postloop).
      # Single-version passes (verMixedSlot < 0) keep today's continuous
      # state (no reset, identical behavior).
      if verH >= 0 and verMixedSlot >= 0 and
          (verPassIx > 0 or verP2FloatOnly):
        if verMode == 1 or verMode == 2:
          # Version body: reset to the header snapshot, seeding the mixed
          # slot Int (VInt) or Float (VFloat). All other slots copy the
          # header (preheader) state; poison/merge tables start fresh
          # (per-pass isolated validation, see below).
          let seedIsFloat = verMode == 2
          typeStack = hdrTypeStack
          localTypes = hdrLocalTypes
          boxedKinds.clear()
          for k, v in hdrBoxedKinds: boxedKinds[k] = v
          rawFloatSlots.clear()
          for k, v in hdrRawFloats: rawFloatSlots[k] = v
          stackDepth = hdrStackDepth
          tosLive = false
          provStack = hdrProvStack
          provSlot.clear()
          for k, v in hdrProvSlot: provSlot[k] = v
          provSlotEnc.clear()
          for k, v in hdrProvSlotEnc: provSlotEnc[k] = v
          provFalseWrite.clear()
          joinProv.clear()
          dmSnaps.setLen(0)
          sawRiskyUnknown = false
          ungDeps.setLen(0); hadUnguarded = false
          ungFloatDeps.setLen(0); hadFloatDirect = false
          divCSEDefValid = false
          # Seed the mixed slot, overriding the header join.
          provSlot[verMixedSlot] = true
          if seedIsFloat:
            provSlotEnc[verMixedSlot] = peFloat
            while localTypes.len <= verMixedSlot: localTypes.add(skUnknown)
            localTypes[verMixedSlot] = skFloat
            boxedKinds.del(verMixedSlot)
            rawFloatSlots[verMixedSlot] = true
          else:
            provSlotEnc[verMixedSlot] = peInt
            while localTypes.len <= verMixedSlot: localTypes.add(skUnknown)
            localTypes[verMixedSlot] = skInt
            boxedKinds.del(verMixedSlot)
            rawFloatSlots.del(verMixedSlot)
        else:
          # Postloop: merged seed (mixed Either/Unknown, others header).
          typeStack = hdrTypeStack
          localTypes = hdrLocalTypes
          boxedKinds.clear()
          for k, v in hdrBoxedKinds: boxedKinds[k] = v
          rawFloatSlots.clear()
          for k, v in hdrRawFloats: rawFloatSlots[k] = v
          stackDepth = hdrStackDepth
          tosLive = false
          provStack = hdrProvStack
          provSlot.clear()
          for k, v in hdrProvSlot: provSlot[k] = v
          provSlotEnc.clear()
          for k, v in hdrProvSlotEnc: provSlotEnc[k] = v
          provFalseWrite.clear()
          joinProv.clear()
          dmSnaps.setLen(0)
          sawRiskyUnknown = false
          ungDeps.setLen(0); hadUnguarded = false
          ungFloatDeps.setLen(0); hadFloatDirect = false
          divCSEDefValid = false
          provSlot[verMixedSlot] = true
          provSlotEnc[verMixedSlot] = peEither
          while localTypes.len <= verMixedSlot: localTypes.add(skUnknown)
          localTypes[verMixedSlot] = skUnknown
          boxedKinds.del(verMixedSlot)
          rawFloatSlots.del(verMixedSlot)
          # Emit the bail stub before the postloop body (bind once, cold).
          ndefLabel(jit.a, bailLblNum)
          nmethodBail(jit.a, cast[pointer](jitMethodBailFlag))
      for pc in passLo ..< passHi:
        let oc = cached.opcodes[pc]

        # Phi-merge validation for statically recognized diamonds: snapshot
        # the branch state at each branch; at each taken arm, save the
        # fall-through end state and restart the arm from the branch state
        # minus the consumed condition; at the join both arm ends must
        # match, or the proc falls back to the interpreter instead of
        # running one path under the other's types. Each step verifies the
        # top frame belongs to its triple so disorder fails safe.
        for (mBr, mBnd, mRjn) in dmTriples:
          if pc == mRjn and mBnd < mRjn:
            if dmSnaps.len == 0 or dmSnaps[^1].branch != mBr or
                dmSnaps[^1].rejoin != mRjn:
              jit.a.execBuf.destroy()
              return nil
            let snR = dmSnaps.pop()
            if typeStack.len != snR.armLen or typeStack != snR.armKinds:
              jit.a.execBuf.destroy()
              return nil
            # Merge arm-end local kinds slot by slot instead of
            # bailing on any difference: slots both arms agree on
            # keep their kind; a slot written differently (or only
            # on one arm, e.g. `if (c) lo = m + 1; else hi = m - 1`
            # where the arms' walk kinds differ only because the
            # writers are dopAdd vs dopSub) decays to unknown, which
            # every consumer resolves exactly at runtime, and loses
            # precise boxed/raw float tracking. A differing slot
            # that is an IncL/DecL target anywhere in the proc still
            # bails: raw inc/dec cannot tolerate a possibly-float
            # slot. The operand-stack kinds above must match exactly.
            block dmMerge:
              var armBoxedTab = initTable[int, SlotKind]()
              for (bk, bv) in snR.armBoxed: armBoxedTab[bk] = bv
              var differSlots: seq[int] = @[]
              let mergedLen = max(localTypes.len, snR.armLocals.len)
              var mergedKinds = newSeq[SlotKind](mergedLen)
              for i in 0 ..< mergedLen:
                let ak = if i < snR.armLocals.len: snR.armLocals[i]
                  else: skUnknown
                let bk2 = if i < localTypes.len: localTypes[i]
                  else: skUnknown
                let aBox = armBoxedTab.getOrDefault(i, skUnknown)
                let bBox = boxedKinds.getOrDefault(i, skUnknown)
                if ak == bk2 and aBox == bBox:
                  mergedKinds[i] = ak
                else:
                  differSlots.add(i)
                  mergedKinds[i] = skUnknown
                  boxedKinds.del(i)
                  rawFloatSlots.del(i)
              if differSlots.len > 0:
                var badMerge = false
                for q in 0 ..< opCount:
                  if cached.opcodes[q] in {opcIncL, opcDecL} and
                      cached.getArg1Int(q).int in differSlots:
                    badMerge = true
                    break
                if badMerge:
                  jit.a.execBuf.destroy()
                  return nil
                localTypes = mergedKinds
        for (mBr, mBnd, mRjn) in dmTriples:
          if pc == mBr:
            dmSnaps.add((mBr, typeStack.len, typeStack[0..^1],
              localTypes[0..^1], dmBoxedSnap(boxedKinds), mRjn,
              -1, @[], @[], @[]))
        for (mBr, mBnd, mRjn) in dmTriples:
          if pc == mBnd:
            if dmSnaps.len == 0 or dmSnaps[^1].branch != mBr or
                dmSnaps[^1].rejoin != mRjn:
              jit.a.execBuf.destroy()
              return nil
            # Save the fall-through end state, then restart the taken arm
            # from the branch state minus the consumed condition.
            var snA = dmSnaps.pop()
            snA.armLen = typeStack.len
            snA.armKinds = typeStack[0..^1]
            snA.armLocals = localTypes[0..^1]
            snA.armBoxed = dmBoxedSnap(boxedKinds)
            dmSnaps.add(snA)
            if snA.depth < 1:
              jit.a.execBuf.destroy()
              return nil
            stackDepth = snA.depth - 1
            typeStack = snA.kinds[0 ..< snA.depth - 1]
            localTypes = snA.locals[0..^1]
            boxedKinds.clear()
            for (bk, bv) in snA.boxed: boxedKinds[bk] = bv
        for (mBr, mBnd, mRjn) in dmTriples:
          if pc == mRjn and mBnd == mRjn:
            # Empty taken arm: the fall-through arm must equal the branch
            # state minus the taken-path condition (the taken path runs no
            # code, so the join has to match it exactly).
            if dmSnaps.len == 0 or dmSnaps[^1].branch != mBr or
                dmSnaps[^1].rejoin != mRjn:
              jit.a.execBuf.destroy()
              return nil
            let snE = dmSnaps.pop()
            if snE.armLen != snE.depth - 1 or
                snE.armKinds != snE.kinds[0 ..< snE.depth - 1]:
              jit.a.execBuf.destroy()
              return nil
            if not dmLocalsEq(snE.armLocals, snE.locals) or
                not dmBoxedEqSeq(snE.armBoxed, snE.boxed):
              jit.a.execBuf.destroy()
              return nil

        if hasLbl(pc):
          if tosLive:
            # Control-flow merge: the stack invariant must be memory, so
            # spill the cached top before binding the label.
            ntosFlush(jit.a)
            tosLive = false
          # D2c: keep operand provenance across a merge only when it is
          # identical to every recorded arrival at this label; otherwise
          # invalidate (conservative). Slot provenance always survives —
          # that is the loop induction base.
          if canUnguard and joinProv.hasKey(pc) and
              provStackEq(joinProv[pc], provStack):
            discard
          else:
            provInvalidateAll()
          ndefLabel(jit.a, getLbl(pc))
          # Lap-compaction watermark for loops whose back-edge
          # compacts (single-version passes only; versioned passes
          # skip both sides). TOS is flushed above, so the mark
          # call's clobbers are safe here.
          if pc in lapSites and verMode == 0:
            nringLapMark(jit.a, cast[pointer](jitRingMarkLap),
              lapSites[pc])

        # D2c safety net: keep the shadow provenance stack sized to the
        # type stack. Any branch that changes depth without updating
        # provenance gets invalid (non-raw) padding — conservative, never
        # stale-true.
        provSync()

        # Flush at every observable stack point (bridges, calls, jumps,
        # guards, returns, item/field ops, float lanes). Pure TOS ops below
        # manage the cache themselves and must stay in this list.
        # `opcCallD` is pure-listed: it manages the cache itself — every
        # non-TOS-lane path (self, inline, generic, addFloat/floor) flushes
        # explicitly, and TOS lanes consume the cached top directly.
        if tosLive and oc notin {opcPushI, opcPushTrue, opcPushFalse,
            opcPushL, opcPopL, opcAddI, opcSubI, opcMultI, opcDivI, opcModI,
            opcNegI, opcEqI, opcLessI, opcGreaterI, opcInvB, opcIncL,
            opcDecL, opcDiscard, opcCallD}:
          ntosFlush(jit.a)
          tosLive = false

        extendableCase "vmJitNimEmitCase":
          case oc
          of opcPushI:
            if tosLive:
              ntosFlush(jit.a)
            ntosLoadImm(jit.a, cached.getArg1Int(pc).int)
            tosLive = true
            inc stackDepth
            typeStack.tpush(skInt)
            provPushE(true, peInt, @[])
          of opcPushTrue:
            if tosLive:
              ntosFlush(jit.a)
            ntosLoadTrue(jit.a)
            tosLive = true
            inc stackDepth
            typeStack.tpush(skBool)
            provPushE(true, peInt, @[])
          of opcPushFalse:
            if tosLive:
              ntosFlush(jit.a)
            ntosLoadFalse(jit.a)
            tosLive = true
            inc stackDepth
            typeStack.tpush(skBool)
            provPushE(true, peInt, @[])
          of opcPushNil:
            npushNil(jit.a, cast[pointer](jitNilTag))
            inc stackDepth
            typeStack.tpush(skRef)
            provPushInv()
          of opcPushL:
            let pushIdx = cached.getArg1Int(pc).int
            if tosLive:
              ntosFlush(jit.a)
            ntosLoadLocal(jit.a, pushIdx)
            tosLive = true
            inc stackDepth
            # Boxed loop-carried floats report their precise kind (the
            # slot holds a tagged float by construction); everything else
            # uses the first-pass local kind as before.
            typeStack.tpush(if pushIdx in boxedKinds: boxedKinds[pushIdx]
              else: localTypes.localKind(pushIdx))
            # Boxed floats are tagged by construction; the slot flag
            # already says so (PopL sets it from the popped value).
            # D2d P0: operand encoding is the slot's current join.
            provPushE(provSlotGet(pushIdx), provSlotGetEnc(pushIdx), @[pushIdx])
          of opcPopL:
            let popIdx = cached.getArg1Int(pc).int
            let popKind = typeStack.tpop()
            if hasBackEdge and popKind == skFloat and not forceBox:
              # Unboxed loop-carried float: keep raw bits in the frame
              # instead of rooting a fresh Value per lap (the collatz cost:
              # one ARC alloc plus resolve traffic per lap per float slot).
              # Sound via fail-open: float-kind readers (guarded lanes,
              # intrinsics, float bridges) decode raw ints and bits exactly
              # and resolve tags first, so raw is transparent to them.
              # Narrowing a typed (int/bool/ref) slot to float is a flip no
              # static baking covers — retry boxed (today's exact handling)
              # instead of running later laps under a stale kind.
              if popIdx < localTypes.len and
                  localTypes[popIdx] in {skInt, skBool, skRef}:
                jit.a.execBuf.destroy()
                raise newException(RetryBoxed, "float narrows typed slot")
              if tosLive:
                ntosStoreLocal(jit.a, popIdx)
                dec stackDepth
                if stackDepth > 0:
                  ntosRefill(jit.a)
                else:
                  tosLive = false
              else:
                npopL(jit.a, popIdx)
                dec stackDepth
              while localTypes.len <= popIdx: localTypes.add(skUnknown)
              localTypes[popIdx] = skFloat
              rawFloatSlots[popIdx] = true
              # D2c: the slot now holds exactly what was popped.
              block provPopFloat:
                let pv = provPop()
                provSlotSetE(popIdx, pv.raw, pv.enc)
            elif hasBackEdge and popKind == skFloat:
              # Boxed fallback (first-attempt shapes that retry, or
              # `forceBox`): loop-carried floats travel tagged so every
              # reader resolves exactly; later reads see unknown and consult
              # the kind. Unchanged from before the raw-float attempt loop.
              if tosLive:
                ntosFlush(jit.a)
                tosLive = false
              nboxSlot(jit.a, cast[pointer](jitBoxSlot),
                skFloat.kindToTypeId)
              npopL(jit.a, popIdx)
              dec stackDepth
              while localTypes.len <= popIdx: localTypes.add(skUnknown)
              localTypes[popIdx] = skUnknown
              boxedKinds[popIdx] = skFloat
              # D2c: boxed by construction → tagged.
              discard provPop()
              provSlotSet(popIdx, false)
            else:
              if hasBackEdge and popKind in {skInt, skBool}:
                while localTypes.len <= popIdx: localTypes.add(skUnknown)
                if not forceBox and rawFloatSlots.hasKey(popIdx):
                  # Reverse flip (float slot narrowed to int/bool): the raw
                  # bits already in flight would mis-decode — retry boxed.
                  jit.a.execBuf.destroy()
                  raise newException(RetryBoxed, "int/bool narrows raw float")
                if localTypes[popIdx] == skFloat:
                  jit.a.execBuf.destroy()
                  return nil
              boxedKinds.del(popIdx)
              rawFloatSlots.del(popIdx)
              if tosLive:
                ntosStoreLocal(jit.a, popIdx)
                dec stackDepth
                if stackDepth > 0:
                  ntosRefill(jit.a)
                else:
                  tosLive = false
              else:
                npopL(jit.a, popIdx)
                dec stackDepth
              while localTypes.len <= popIdx: localTypes.add(skUnknown)
              localTypes[popIdx] = popKind
              # D2c: the slot now holds exactly what was popped. IncL/DecL
              # below keep the flag (in-place raw int arithmetic).
              block provPopPlain:
                let pv = provPop()
                provSlotSetE(popIdx, pv.raw, pv.enc)
          of opcIncL:
            let incIdx = cached.getArg1Int(pc).int
            if hasBackEdge and (boxedKinds.hasKey(incIdx) or
                (incIdx < localTypes.len and localTypes[incIdx] == skFloat)):
              # Raw inc on a tagged (or float) slot corrupts it; refuse.
              jit.a.execBuf.destroy()
              return nil
            nincL(jit.a, incIdx)
            while localTypes.len <= incIdx: localTypes.add(skUnknown)
            localTypes[incIdx] = skInt
            boxedKinds.del(incIdx)
            if canUnguard:
              if not provSlotEnc.hasKey(incIdx):
                provSlotEnc[incIdx] = peInt
              else:
                provSlotEnc[incIdx] = encJoin(provSlotEnc[incIdx], peInt)
          of opcDecL:
            let decIdx = cached.getArg1Int(pc).int
            if hasBackEdge and (boxedKinds.hasKey(decIdx) or
                (decIdx < localTypes.len and localTypes[decIdx] == skFloat)):
              jit.a.execBuf.destroy()
              return nil
            ndecL(jit.a, decIdx)
            while localTypes.len <= decIdx: localTypes.add(skUnknown)
            localTypes[decIdx] = skInt
            boxedKinds.del(decIdx)
            if canUnguard:
              if not provSlotEnc.hasKey(decIdx):
                provSlotEnc[decIdx] = peInt
              else:
                provSlotEnc[decIdx] = encJoin(provSlotEnc[decIdx], peInt)
          of opcPushG:
            npushG(jit.a,
              jitImmortalStr(cached.getArg1Str(pc, theProc.chunk)),
              cast[pointer](jitBridgePushG))
            inc stackDepth
            # Globals are untyped at compile time (they mutate): unknown is
            # sound — inline guards still fire on the runtime value, only
            # slow paths consult the kind.
            typeStack.tpush(skUnknown)
            provPushInv()
          of opcPushS:
            npushS(jit.a,
              jitImmortalStr(cached.getArg1Str(pc, theProc.chunk)),
              cast[pointer](jitBridgePushStr))
            inc stackDepth
            typeStack.tpush(skRef)
            block provPushS:
              # `opcPushS` pushes one of this proc's arguments (arg1 = the
              # parameter index): raw exactly when the param is provably
              # numeric at native entry (see `paramRaw`).
              let psIdx = cached.getArg1Int(pc).int
              let psEnc: ProvEnc =
                if psIdx < paramEnc.len: paramEnc[psIdx] else: peInvalid
              provPushE(psIdx < paramRaw.len and paramRaw[psIdx], psEnc, @[])
          of opcPopG:
            let popGK = typeStack.tpop()
            if hasBackEdge and not forceBox and popGK == skUnknown:
              sawRiskyUnknown = true
            let popGKind = popGK.kindToTypeId
            npopG(jit.a,
              jitImmortalStr(cached.getArg1Str(pc, theProc.chunk)),
              cast[pointer](jitBridgePopG), popGKind)
            dec stackDepth
            discard provPop()
          of opcAddI:
            flagUnknownBinOp()
            if tosLive:
              ntosAdd(jit.a)
            else:
              naddI(jit.a)
            dec stackDepth
            typeStack.tpopN(2)
            typeStack.tpush(skInt)
            discard provPop()
            discard provPop()
            provPushE(true, peInt, @[])
          of opcSubI:
            flagUnknownBinOp()
            if tosLive:
              ntosSub(jit.a)
            else:
              nsubI(jit.a)
            dec stackDepth
            typeStack.tpopN(2)
            typeStack.tpush(skInt)
            discard provPop()
            discard provPop()
            provPushE(true, peInt, @[])
          of opcMultI:
            flagUnknownBinOp()
            if tosLive:
              ntosMul(jit.a)
            else:
              nmulI(jit.a)
            dec stackDepth
            typeStack.tpopN(2)
            typeStack.tpush(skInt)
            discard provPop()
            discard provPop()
            provPushE(true, peInt, @[])
          of opcDivI:
            flagUnknownBinOp()
            if tosLive:
              ntosDiv(jit.a)
            else:
              ndivI(jit.a)
            dec stackDepth
            typeStack.tpopN(2)
            typeStack.tpush(skInt)
            discard provPop()
            discard provPop()
            provPushE(true, peInt, @[])
          of opcModI:
            flagUnknownBinOp()
            if tosLive:
              ntosMod(jit.a)
            else:
              nmodI(jit.a)
            dec stackDepth
            typeStack.tpopN(2)
            typeStack.tpush(skInt)
            discard provPop()
            discard provPop()
            provPushE(true, peInt, @[])
          of opcNegI:
            flagUnknownUnOp()
            if tosLive:
              ntosNeg(jit.a)
            else:
              nnegI(jit.a)
            discard typeStack.tpop()
            typeStack.tpush(skInt)
            discard provPop()
            provPushE(true, peInt, @[])
          of opcEqI:
            flagUnknownBinOp()
            if tosLive:
              ntosEq(jit.a)
            else:
              neqI(jit.a)
            dec stackDepth
            typeStack.tpopN(2)
            typeStack.tpush(skBool)
            discard provPop()
            discard provPop()
            provPushE(true, peInt, @[])
          of opcLessI:
            flagUnknownBinOp()
            if tosLive:
              ntosLess(jit.a)
            else:
              nlessI(jit.a)
            dec stackDepth
            typeStack.tpopN(2)
            typeStack.tpush(skBool)
            discard provPop()
            discard provPop()
            provPushE(true, peInt, @[])
          of opcGreaterI:
            flagUnknownBinOp()
            if tosLive:
              ntosGreater(jit.a)
            else:
              ngreaterI(jit.a)
            dec stackDepth
            typeStack.tpopN(2)
            typeStack.tpush(skBool)
            discard provPop()
            discard provPop()
            provPushE(true, peInt, @[])
          of opcInvB:
            flagUnknownUnOp()
            if tosLive:
              ntosInv(jit.a)
            else:
              ninvB(jit.a)
            discard typeStack.tpop()
            typeStack.tpush(skBool)
            discard provPop()
            provPushE(true, peInt, @[])
          of opcGetI:
            let getIdxK = typeStack.tpop()
            let getArrK = typeStack.tpop()
            typeStack.tpush(skUnknown)
            if hasBackEdge and not forceBox and
                (getArrK == skUnknown or getIdxK == skUnknown):
              # An unknown-kind operand may read stale raw float bits at a
              # loop top through the resolve-first bridge (which would box
              # bits as int) — retry boxed, where the slot is tagged.
              sawRiskyUnknown = true
            ngetI(jit.a, jitGetItemSlow,
              getArrK.kindToTypeId or (getIdxK.kindToTypeId shl 8), pc)
            dec stackDepth
          of opcGetDyn:
            let getDynKeyK = typeStack.tpop()
            let getDynRecvK = typeStack.tpop()
            typeStack.tpush(skUnknown)
            if hasBackEdge and not forceBox and
                (getDynRecvK == skUnknown or getDynKeyK == skUnknown):
              # Same resolve-first hazard as `opcGetI` (see above).
              sawRiskyUnknown = true
            ngetDyn(jit.a, jitGetDynSlow,
              getDynRecvK.kindToTypeId or (getDynKeyK.kindToTypeId shl 8), pc,
              cast[pointer](jitBoxByteStr))
            dec stackDepth
          of opcSetDyn:
            let setDynValK = typeStack.tpop()
            let setDynKeyK = typeStack.tpop()
            let setDynRecvK = typeStack.tpop()
            typeStack.tpush(skUnknown)
            if hasBackEdge and not forceBox and
                (setDynRecvK == skUnknown or setDynKeyK == skUnknown or
                 setDynValK == skUnknown):
              # Same resolve-first hazard as `opcSetI` (see above).
              sawRiskyUnknown = true
            nsetDyn(jit.a, jitSetDynSlow,
              setDynRecvK.kindToTypeId or (setDynKeyK.kindToTypeId shl 8) or
              (setDynValK.kindToTypeId shl 16), pc)
            stackDepth -= 2
            discard provPop()
            discard provPop()
            discard provPop()
            provPushInv()
          of opcDynOp:
            let dynOpId = cached.getArg1Int(pc).int32
            let dynIsBin = dynOpId < dopNeg.int32
            var dynBK = skInt
            if dynIsBin:
              dynBK = typeStack.tpop()
            let dynAK = typeStack.tpop()
            var dynPvB = provInvalid()
            var dynPvA = provInvalid()
            if dynIsBin: dynPvB = provPop()
            dynPvA = provPop()
            typeStack.tpush(dynOpResultKind(DynOpId(dynOpId)))
            if hasBackEdge and not forceBox and
                (dynAK == skUnknown or (dynIsBin and dynBK == skUnknown)):
              # Same resolve-first hazard as `opcGetDyn` (see above).
              sawRiskyUnknown = true
            var divCSEUse = false
            var dynLaneMode = 0'i32
              ## 0 guarded lane, 1 untagged, 2 float-direct (Stage 2).
            if dynIsBin and dynOpId == dopAdd.int32 and
                (dynAK == skRef or dynBK == skRef):
              # String-add lane: ref-kind operand(s) take the direct
              # concat bridge (runtime-checked both-strings inside,
              # exact slow fallback otherwise). Checked before the
              # int lane, whose tyAny kind gate would otherwise claim
              # ref operands only to fail the runtime tyInt check.
              nfloatBinop(jit.a, cast[pointer](jitDynStrAdd),
                dynAK.kindToTypeId or (dynBK.kindToTypeId shl 8),
                topInReg = tosLive)
              tosLive = false
            elif dynIsBin and dynIntLaneOp(dynOpId) and
                dynIntLaneKindOk(dynAK.kindToTypeId) and
                dynIntLaneKindOk(dynBK.kindToTypeId):
              emitDynOpIntLane(jit.a, dynOpId,
                cast[pointer](jitDynOpSlow),
                dynAK.kindToTypeId or (dynBK.kindToTypeId shl 8), pc)
            elif dynOpId in {dopSub.int32, dopMul.int32, dopDiv.int32,
                dopLt.int32, dopGt.int32, dopMod.int32}:
              # Guarded float lane (inline numeric path, exact bridge
              # fallback): bit-identical to `opcDynOp` for these ops.
              let laneOp = case DynOpId(dynOpId)
                of dopSub: 0'i32
                of dopMul: 1'i32
                of dopDiv: 2'i32
                of dopLt: 3'i32
                of dopMod: 8'i32
                else: 4'i32
              let laneFn = case DynOpId(dynOpId)
                of dopSub: cast[pointer](jitDynOpSub)
                of dopMul: cast[pointer](jitDynOpMul)
                of dopDiv: cast[pointer](jitDynOpDiv)
                of dopLt: cast[pointer](jitDynOpLt)
                of dopMod: cast[pointer](jitDynOpMod)
                else: cast[pointer](jitDynOpGt)
              # Div-CSE use (dynop shape): an inlined leaf's div on the
              # same slot and const dominates this one; reuse its
              # spilled raw float bits instead of running the lane.
              # TOS is flushed before this arm, so operands are in
              # memory-stack form: drop both, push the spill.
              if dynOpId == dopDiv.int32 and divCSEDefValid:
                let usp = divCSEOperands(cached, pc, labelForTarget)
                if usp.bOk and usp.bVal == divCSEConst and
                    usp.aOk and usp.aSlot == divCSESlot and
                    cseDivRangeOk(cached, labelForTarget,
                      divCSEDefPc, pc, divCSESlot):
                  divCSEUse = true
                  when defined(vancodeJitLog):
                    stderr.writeLine("[jit] divCSE use pc=", pc,
                      " slot=", divCSESlot)
              if divCSEUse:
                let cseDispUse = divCSESpill * 8
                when defined(amd64):
                  dynasm jit.a:
                    arch x64
                    add rsp, 16
                    movsd xmm0, [rbx + cseDispUse]
                    sub rsp, 8
                    movsd [rsp], xmm0
                else:
                  dynasm jit.a:
                    arch aarch64
                    add sp, sp, 32
                    ldr x9, [x19, cseDispUse]
                    str x9, [sp, -16], pre
              else:
                # Direct/untagged lanes under provenance proof (mirror
                # opcAddF): proven raw operands skip the tag probe,
                # proven int/float encodings skip the discriminator.
                # dopMod keeps the guarded lane (op 8 runtime shape).
                let dynBothProv = dynPvA.enc in {peInt, peFloat} and
                  dynPvB.enc in {peInt, peFloat}
                if dynOpId != dopMod.int32 and canUnguard and
                    dynPvA.raw and dynPvB.raw and dynBothProv:
                  dynLaneMode = 2
                  emitDynFloatLane(jit.a, laneOp, laneFn,
                    dynAK.kindToTypeId or (dynBK.kindToTypeId shl 8), pc,
                    untagged = true, floatDirect = true,
                    aEnc = (if dynPvA.enc == peFloat: 1 else: 0).int32,
                    bEnc = (if dynPvB.enc == peFloat: 1 else: 0).int32)
                elif dynOpId != dopMod.int32 and canUnguard and
                    dynPvA.raw and dynPvB.raw:
                  dynLaneMode = 1
                  emitDynFloatLane(jit.a, laneOp, laneFn,
                    dynAK.kindToTypeId or (dynBK.kindToTypeId shl 8), pc,
                    untagged = true)
                else:
                  emitDynFloatLane(jit.a, laneOp, laneFn,
                    dynAK.kindToTypeId or (dynBK.kindToTypeId shl 8), pc)
            else:
              nDynOp(jit.a, jitDynOpSlow, dynOpId,
                dynAK.kindToTypeId or (dynBK.kindToTypeId shl 8), pc)
            if dynIsBin:
              dec stackDepth
            if divCSEUse:
              # Spill holds raw float bits by construction, like a
              # guarded lane's output. The slot dep keeps diamond-join
              # provenance equal to the other arm's direct-lane result
              # (conservative: the def read that slot, writes between
              # def and use are range-proven absent).
              provPushE(true, peFloat, @[divCSESlot])
            elif dynLaneMode != 0:
              var pdeps = dynPvA.deps
              for pd in dynPvB.deps:
                if pd notin pdeps: pdeps.add(pd)
              let outEnc = if dynOpId in {dopLt.int32, dopGt.int32}:
                peInt else: peFloat
              provPushE(true, outEnc, pdeps)
              if dynLaneMode == 2:
                provRecordFloat(pdeps)
              else:
                provRecord(pdeps)
            else:
              provPushInv()
          of opcPatOp:
            let patOpId = cached.getArg1Int(pc).int32
            let patIsBin = patOpId >= popArrTail.int32
            var patBK = skInt
            if patIsBin:
              patBK = typeStack.tpop()
            let patAK = typeStack.tpop()
            typeStack.tpush(patOpResultKind(PatOpId(patOpId), patAK))
            if hasBackEdge and not forceBox and
                (patAK == skUnknown or (patIsBin and patBK == skUnknown)):
              sawRiskyUnknown = true
            nPatOp(jit.a, jitPatOpSlow, patOpId,
              patAK.kindToTypeId or (patBK.kindToTypeId shl 8), pc)
            if patIsBin:
              dec stackDepth
              discard provPop()
            discard provPop()
            provPushInv()
          of opcSetI:
            let setValK = typeStack.tpop()
            let setIdxK = typeStack.tpop()
            let setArrK = typeStack.tpop()
            if hasBackEdge and not forceBox and (setArrK == skUnknown or
                setIdxK == skUnknown or setValK == skUnknown):
              sawRiskyUnknown = true
            nsetI(jit.a, jitSetItemSlow,
              setArrK.kindToTypeId or (setIdxK.kindToTypeId shl 8) or
              (setValK.kindToTypeId shl 16), pc)
            stackDepth -= 3
            discard provPop()
            discard provPop()
            discard provPop()
          of opcGetF:
            let getObjK = typeStack.tpop()
            typeStack.tpush(skUnknown)
            if hasBackEdge and not forceBox and getObjK == skUnknown:
              sawRiskyUnknown = true
            ngetF(jit.a, jitGetFieldSlow, getObjK.kindToTypeId,
              cached.getArg1Int(pc).int, pc)
            discard provPop()
            provPushInv()
          of opcSetF:
            let setFValK = typeStack.tpop()
            let setFObjK = typeStack.tpop()
            if hasBackEdge and not forceBox and
                (setFObjK == skUnknown or setFValK == skUnknown):
              sawRiskyUnknown = true
            nsetF(jit.a, jitSetFieldSlow,
              setFObjK.kindToTypeId or (setFValK.kindToTypeId shl 8),
              cached.getArg1Int(pc).int, pc)
            stackDepth -= 2
            discard provPop()
            discard provPop()
          of opcPushF:
            npushF(jit.a, cast[int64](cached.getArg1Float(pc)))
            inc stackDepth
            typeStack.tpush(skFloat)
            # Raw constant bits: untagged by construction. Denormal
            # constants keep the lane's exact slow path (see the emitters).
            provPushE(true, peFloat, @[])
          of opcNegF:
            let negFK = typeStack.tpop()
            if hasBackEdge and negFK notin {skInt, skBool, skFloat}:
              jit.a.execBuf.destroy()
              return nil
            typeStack.tpush(skFloat)
            block provNegF:
              let pv = provPop()
              # Unary neg is a bridge call either way (jitFloatNeg's
              # union read handles both raw encodings); output is raw.
              discard pv
              nfloatNeg(jit.a, jitFloatNeg, negFK.kindToTypeId)
              provPushE(true, peFloat, @[])
          of opcAddF:
            let addFBK = typeStack.tpop()
            let addFAK = typeStack.tpop()
            if hasBackEdge and (addFAK notin {skInt, skBool, skFloat} or
                addFBK notin {skInt, skBool, skFloat}):
              jit.a.execBuf.destroy()
              return nil
            typeStack.tpush(skFloat)
            # Raw add (resolve-first, same-intrinsic fallback): static float
            # operands skip the bridge call. Tagged bools take the slow
            # path; raw bools convert 0/1 exactly like `jitFloatArg`.
            block provOpaddf:
              let pvb = provPop()
              let pva = provPop()
              let bothFloatAddF = pva.enc in {peInt, peFloat} and pvb.enc in {peInt, peFloat}
              if canUnguard and pva.raw and pvb.raw and bothFloatAddF:
                emitDynFloatLane(jit.a, 5, cast[pointer](jitFloatAdd),
                  addFAK.kindToTypeId or (addFBK.kindToTypeId shl 8), pc,
                  untagged = true, floatDirect = true, aEnc = (if pva.enc == peFloat: 1 else: 0).int32, bEnc = (if pvb.enc == peFloat: 1 else: 0).int32)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peFloat, pdeps)
                provRecordFloat(pdeps)
              elif canUnguard and pva.raw and pvb.raw:
                emitDynFloatLane(jit.a, 5, cast[pointer](jitFloatAdd),
                  addFAK.kindToTypeId or (addFBK.kindToTypeId shl 8), pc,
                  untagged = true)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peFloat, pdeps)
                provRecord(pdeps)
              else:
                emitDynFloatLane(jit.a, 5, cast[pointer](jitFloatAdd),
                  addFAK.kindToTypeId or (addFBK.kindToTypeId shl 8), pc)
                provPushE(true, peFloat, @[])
            dec stackDepth
          of opcSubF:
            let subFBK = typeStack.tpop()
            let subFAK = typeStack.tpop()
            if hasBackEdge and (subFAK notin {skInt, skBool, skFloat} or
                subFBK notin {skInt, skBool, skFloat}):
              jit.a.execBuf.destroy()
              return nil
            typeStack.tpush(skFloat)
            block provOpsubf:
              let pvb = provPop()
              let pva = provPop()
              let bothFloatSubF = pva.enc in {peInt, peFloat} and pvb.enc in {peInt, peFloat}
              if canUnguard and pva.raw and pvb.raw and bothFloatSubF:
                emitDynFloatLane(jit.a, 0, cast[pointer](jitFloatSub),
                  subFAK.kindToTypeId or (subFBK.kindToTypeId shl 8), pc,
                  untagged = true, floatDirect = true, aEnc = (if pva.enc == peFloat: 1 else: 0).int32, bEnc = (if pvb.enc == peFloat: 1 else: 0).int32)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peFloat, pdeps)
                provRecordFloat(pdeps)
              elif canUnguard and pva.raw and pvb.raw:
                emitDynFloatLane(jit.a, 0, cast[pointer](jitFloatSub),
                  subFAK.kindToTypeId or (subFBK.kindToTypeId shl 8), pc,
                  untagged = true)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peFloat, pdeps)
                provRecord(pdeps)
              else:
                emitDynFloatLane(jit.a, 0, cast[pointer](jitFloatSub),
                  subFAK.kindToTypeId or (subFBK.kindToTypeId shl 8), pc)
                provPushE(true, peFloat, @[])
            dec stackDepth
          of opcMultF:
            let mulFBK = typeStack.tpop()
            let mulFAK = typeStack.tpop()
            if hasBackEdge and (mulFAK notin {skInt, skBool, skFloat} or
                mulFBK notin {skInt, skBool, skFloat}):
              jit.a.execBuf.destroy()
              return nil
            typeStack.tpush(skFloat)
            block provOpmulf:
              let pvb = provPop()
              let pva = provPop()
              let bothFloatMulF = pva.enc in {peInt, peFloat} and pvb.enc in {peInt, peFloat}
              if canUnguard and pva.raw and pvb.raw and bothFloatMulF:
                emitDynFloatLane(jit.a, 1, cast[pointer](jitFloatMul),
                  mulFAK.kindToTypeId or (mulFBK.kindToTypeId shl 8), pc,
                  untagged = true, floatDirect = true, aEnc = (if pva.enc == peFloat: 1 else: 0).int32, bEnc = (if pvb.enc == peFloat: 1 else: 0).int32)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peFloat, pdeps)
                provRecordFloat(pdeps)
              elif canUnguard and pva.raw and pvb.raw:
                emitDynFloatLane(jit.a, 1, cast[pointer](jitFloatMul),
                  mulFAK.kindToTypeId or (mulFBK.kindToTypeId shl 8), pc,
                  untagged = true)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peFloat, pdeps)
                provRecord(pdeps)
              else:
                emitDynFloatLane(jit.a, 1, cast[pointer](jitFloatMul),
                  mulFAK.kindToTypeId or (mulFBK.kindToTypeId shl 8), pc)
                provPushE(true, peFloat, @[])
            dec stackDepth
          of opcDivF:
            let divFBK = typeStack.tpop()
            let divFAK = typeStack.tpop()
            if hasBackEdge and (divFAK notin {skInt, skBool, skFloat} or
                divFBK notin {skInt, skBool, skFloat}):
              jit.a.execBuf.destroy()
              return nil
            typeStack.tpush(skFloat)
            block provOpdivf:
              let pvb = provPop()
              let pva = provPop()
              let bothFloatDivF = pva.enc in {peInt, peFloat} and pvb.enc in {peInt, peFloat}
              if canUnguard and pva.raw and pvb.raw and bothFloatDivF:
                emitDynFloatLane(jit.a, 2, cast[pointer](jitFloatDiv),
                  divFAK.kindToTypeId or (divFBK.kindToTypeId shl 8), pc,
                  untagged = true, floatDirect = true, aEnc = (if pva.enc == peFloat: 1 else: 0).int32, bEnc = (if pvb.enc == peFloat: 1 else: 0).int32)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peFloat, pdeps)
                provRecordFloat(pdeps)
              elif canUnguard and pva.raw and pvb.raw:
                emitDynFloatLane(jit.a, 2, cast[pointer](jitFloatDiv),
                  divFAK.kindToTypeId or (divFBK.kindToTypeId shl 8), pc,
                  untagged = true)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peFloat, pdeps)
                provRecord(pdeps)
              else:
                emitDynFloatLane(jit.a, 2, cast[pointer](jitFloatDiv),
                  divFAK.kindToTypeId or (divFBK.kindToTypeId shl 8), pc)
                provPushE(true, peFloat, @[])
            dec stackDepth
          of opcEqF:
            let eqFBK = typeStack.tpop()
            let eqFAK = typeStack.tpop()
            if hasBackEdge and (eqFAK notin {skInt, skBool, skFloat} or
                eqFBK notin {skInt, skBool, skFloat}):
              jit.a.execBuf.destroy()
              return nil
            typeStack.tpush(skBool)
            # Raw strict `==` (NaN pushes false directly, no call).
            block provOpeqf:
              let pvb = provPop()
              let pva = provPop()
              let bothFloatEqF = pva.enc in {peInt, peFloat} and pvb.enc in {peInt, peFloat}
              if canUnguard and pva.raw and pvb.raw and bothFloatEqF:
                emitDynFloatLane(jit.a, 6, cast[pointer](jitFloatEq),
                  eqFAK.kindToTypeId or (eqFBK.kindToTypeId shl 8), pc,
                  untagged = true, floatDirect = true, aEnc = (if pva.enc == peFloat: 1 else: 0).int32, bEnc = (if pvb.enc == peFloat: 1 else: 0).int32)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peInt, pdeps)
                provRecordFloat(pdeps)
              elif canUnguard and pva.raw and pvb.raw:
                emitDynFloatLane(jit.a, 6, cast[pointer](jitFloatEq),
                  eqFAK.kindToTypeId or (eqFBK.kindToTypeId shl 8), pc,
                  untagged = true)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peInt, pdeps)
                provRecord(pdeps)
              else:
                emitDynFloatLane(jit.a, 6, cast[pointer](jitFloatEq),
                  eqFAK.kindToTypeId or (eqFBK.kindToTypeId shl 8), pc)
                provPushE(true, peInt, @[])
            dec stackDepth
          of opcLessF:
            let lessFBK = typeStack.tpop()
            let lessFAK = typeStack.tpop()
            if hasBackEdge and (lessFAK notin {skInt, skBool, skFloat} or
                lessFBK notin {skInt, skBool, skFloat}):
              jit.a.execBuf.destroy()
              return nil
            typeStack.tpush(skBool)
            block provOplessf:
              let pvb = provPop()
              let pva = provPop()
              let bothFloatLessF = pva.enc in {peInt, peFloat} and pvb.enc in {peInt, peFloat}
              if canUnguard and pva.raw and pvb.raw and bothFloatLessF:
                emitDynFloatLane(jit.a, 3, cast[pointer](jitFloatLess),
                  lessFAK.kindToTypeId or (lessFBK.kindToTypeId shl 8), pc,
                  untagged = true, floatDirect = true, aEnc = (if pva.enc == peFloat: 1 else: 0).int32, bEnc = (if pvb.enc == peFloat: 1 else: 0).int32)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peInt, pdeps)
                provRecordFloat(pdeps)
              elif canUnguard and pva.raw and pvb.raw:
                emitDynFloatLane(jit.a, 3, cast[pointer](jitFloatLess),
                  lessFAK.kindToTypeId or (lessFBK.kindToTypeId shl 8), pc,
                  untagged = true)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peInt, pdeps)
                provRecord(pdeps)
              else:
                emitDynFloatLane(jit.a, 3, cast[pointer](jitFloatLess),
                  lessFAK.kindToTypeId or (lessFBK.kindToTypeId shl 8), pc)
                provPushE(true, peInt, @[])
            dec stackDepth
          of opcGreaterF:
            let greaterFBK = typeStack.tpop()
            let greaterFAK = typeStack.tpop()
            if hasBackEdge and (greaterFAK notin {skInt, skBool, skFloat} or
                greaterFBK notin {skInt, skBool, skFloat}):
              jit.a.execBuf.destroy()
              return nil
            typeStack.tpush(skBool)
            block provOpgreaterf:
              let pvb = provPop()
              let pva = provPop()
              let bothFloatGreaterF = pva.enc in {peInt, peFloat} and pvb.enc in {peInt, peFloat}
              if canUnguard and pva.raw and pvb.raw and bothFloatGreaterF:
                emitDynFloatLane(jit.a, 4, cast[pointer](jitFloatGreater),
                  greaterFAK.kindToTypeId or (greaterFBK.kindToTypeId shl 8), pc,
                  untagged = true, floatDirect = true, aEnc = (if pva.enc == peFloat: 1 else: 0).int32, bEnc = (if pvb.enc == peFloat: 1 else: 0).int32)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peInt, pdeps)
                provRecordFloat(pdeps)
              elif canUnguard and pva.raw and pvb.raw:
                emitDynFloatLane(jit.a, 4, cast[pointer](jitFloatGreater),
                  greaterFAK.kindToTypeId or (greaterFBK.kindToTypeId shl 8), pc,
                  untagged = true)
                var pdeps = pva.deps
                for pd in pvb.deps:
                  if pd notin pdeps: pdeps.add(pd)
                provPushE(true, peInt, pdeps)
                provRecord(pdeps)
              else:
                emitDynFloatLane(jit.a, 4, cast[pointer](jitFloatGreater),
                  greaterFAK.kindToTypeId or (greaterFBK.kindToTypeId shl 8), pc)
                provPushE(true, peInt, @[])
            dec stackDepth
          of opcDiscard:
            let n = cached.getArg1Int(pc).int
            if hasLbl(pc):
              # Jump target: condition already popped by jump_fwd_f/t. The
              # interpreter's trailing Discard would pop it, but native already
              # did. Skip to keep stack balanced. Depth already accounts for
              # the pop at the jump, so no change here. Taken and fallthrough
              # paths both arrive flushed, so the cache is dead either way.
              discard typeStack.tpop()
              tosLive = false
              discard provPop()
            elif stackDepth >= n and n > 0:
              if tosLive:
                # Drop the cached top without emitting, spill the rest, then
                # re-cache the new top so the chain stays in the register.
                tosLive = false
                if n > 1:
                  ndiscard(jit.a, n - 1)
                stackDepth -= n
                typeStack.tpopN(n)
                for pdi in 0 ..< n: discard provPop()
                if stackDepth > 0:
                  ntosRefill(jit.a)
                  tosLive = true
              else:
                ndiscard(jit.a, n)
                stackDepth -= n
                typeStack.tpopN(n)
                for pdi in 0 ..< n: discard provPop()
            else:
              # No-op in interpreter (`if stack.len >= n`), skip to avoid
              # corrupting saved regs / return address.
              discard
          of opcJumpFwd:
            njumpFwd(jit.a, getTgt(jtTargets[pc]))
            if canUnguard and hasTgt(jtTargets[pc]):
              joinProv[jtTargets[pc]] = provStack
          of opcJumpBack:
            if verMode in {1, 2}:
              # Version back-edge: always to the shared dispatch (base H),
              # never to the versioned header.
              njumpBack(jit.a, labelForTarget.getOrDefault(jtTargets[pc], 0))
            else:
              # Release this lap's ring temporaries at the back-edge
              # (statement-level loops arrive with an empty operand
              # stack; anything deeper keeps the retained ring).
              if pc in lapBackEdges and stackDepth == 0:
                nringLapCompact(jit.a, cast[pointer](jitRingCompactLap),
                  lapBackEdges[pc],
                  max(localTypes.len, max(theProc.paramCount, inlineHigh)))
              njumpBack(jit.a, getTgt(jtTargets[pc]))
          of opcJumpFwdF:
            # Raw ints/bools branch natively; tagged refs/any (and raw
            # floats, which the interpreter treats as non-bool) go through
            # the truthiness bridge. Fall-through keeps the condition slot
            # (pop then push back) for the trailing Discard; the taken path
            # leaves it popped.
            #
            # Chained re-test (`&&`/`||` taken jump landing on another
            # conditional jump) cannot use pop semantics: the target tests
            # the same condition value, so popping feeds it an underflow
            # slot and corrupts the native stack. Fail the proc to the
            # interpreter instead (simple chains already bail via the
            # diamond check above; this covers nested shapes).
            if chainTakeKind(cached, jtTargets, methodPcs, pc) != ctkPop:
              jit.a.execBuf.destroy()
              return nil
            let condK = typeStack.tpop()
            if hasBackEdge and not forceBox and condK == skUnknown:
              # An unknown-kind condition may read stale raw float bits at
              # a loop top through the truthiness bridge (which would box
              # bits as int) — retry boxed, where the slot is tagged.
              sawRiskyUnknown = true
            let jfLbl = getTgt(jtTargets[pc])
            if condK in {skInt, skBool}:
              njumpFwdF(jit.a, jfLbl)
            else:
              njumpFwdF(jit.a, jfLbl, cast[pointer](jitJumpCond),
                condK.kindToTypeId)
            typeStack.tpush(condK)
            if canUnguard and hasTgt(jtTargets[pc]):
              joinProv[jtTargets[pc]] = provStack
          of opcJumpFwdT:
            # Same chained re-test guard as JumpFwdF above (`||` idiom).
            if chainTakeKind(cached, jtTargets, methodPcs, pc) != ctkPop:
              jit.a.execBuf.destroy()
              return nil
            let condKT = typeStack.tpop()
            if hasBackEdge and not forceBox and condKT == skUnknown:
              sawRiskyUnknown = true
            let jtLbl = getTgt(jtTargets[pc])
            if condKT in {skInt, skBool}:
              njumpFwdT(jit.a, jtLbl)
            else:
              njumpFwdT(jit.a, jtLbl, cast[pointer](jitJumpCond),
                condKT.kindToTypeId)
            typeStack.tpush(condKT)
            if canUnguard and hasTgt(jtTargets[pc]):
              joinProv[jtTargets[pc]] = provStack
          of opcReturnVal:
            if pc == skipReturnAt:
              # Consumed by a self-tail back-edge above (dead after the
              # jump): emit nothing, depth/types already match loop top.
              skipReturnAt = -1
            else:
              let retKind = typeStack.tpop()
              if hasBackEdge and not forceBox and retKind == skUnknown:
                # A loop-top early return could read stale raw float bits
                # through the unboxed return path — retry boxed instead.
                sawRiskyUnknown = true
              if theProc.jitReturnString or theProc.jitReturnRef:
                # Ref/string/`any` results are resolved by the caller with
                # a trusted unroot. A raw int/bool/float returned here
                # would be read as a ring index (garbage Value), so force
                # the tagged convention; already-tagged slots pass through.
                nboxSlot(jit.a, cast[pointer](jitBoxSlot),
                  retKind.kindToTypeId)
              elif not (theProc.jitReturnBool or theProc.jitReturnFloat) and
                  retKind in {skBool, skFloat}:
                # `any`-declared result holding a raw bool or raw float
                # bits: an `unknown`-kind consumer cannot tell a raw 0/1
                # bool from a raw int (or float bits from an int), so root
                # it; raw ints stay raw. Already-tagged slots pass through.
                nboxSlot(jit.a, cast[pointer](jitBoxSlot),
                  retKind.kindToTypeId)
              elif theProc.jitReturnFloat and retKind != skFloat:
                # The closure reinterprets the result as raw float bits. A
                # loop-boxed (tagged) or int/bool result would read as
                # garbage bits, so normalize to raw float first.
                ntoFloatBits(jit.a, cast[pointer](jitToFloatBits),
                  retKind.kindToTypeId)
              nreturnVal(jit.a)
              dec stackDepth
              discard provPop()
          of opcReturnVoid, opcHalt:
            nreturnVoid(jit.a)
          of opcNoop:
            discard
          of opcCallD:
            let targetProcId = cached.arg2[pc].int
            let callee = resolveCallTarget(vm, theProc, cached, pc,
              targetProcId)
            var callArgKinds = newSeq[int32](callee.nArgs)
            var callArgProv = newSeq[bool](callee.nArgs)
            var callArgDeps = newSeq[seq[int]](callee.nArgs)
            var callArgEnc = newSeq[ProvEnc](callee.nArgs)
            for k in 0 ..< callee.nArgs:
              # Pops come off last-arg-first; the bridge reads flatArgs order
              # (first arg at index 0), so fill back to front.
              callArgKinds[callee.nArgs - 1 - k] = typeStack.tpop().kindToTypeId
              # D2c: provenance for the same slot, in the same order.
              # D2d P0: also capture the encoding lattice value.
              let pv = provPop()
              callArgProv[callee.nArgs - 1 - k] = pv.raw
              callArgDeps[callee.nArgs - 1 - k] = pv.deps
              callArgEnc[callee.nArgs - 1 - k] = pv.enc
            let callTypes = jitImmortalTypes(callArgKinds)
            if targetProcId == theProc.procId:
              # Direct self-recursion: the buffer address is only final
              # after finalize, so emit a hole and back-patch below.
              # Void callees leave nothing behind (FinishVoid), matching the
              # interpreter; anything else would leak a phantom slot.
              # B2: self-call arg shuffling reads memory — flush the cache.
              if tosLive:
                ntosFlush(jit.a)
                tosLive = false
              let selfParamKinds = getProcParamKinds(theProc)
              let selfFrame = max(callee.nArgs, callerMaxLocal)
              # Self-calls bypass the proc bridge and its argument
              # normalization, so re-encode each operand to the parameter's
              # declared kind here (e.g. raw float bits from `n - 1`
              # feeding an `any` parameter must become a tagged Value).
              # Checkpoint the ring first: arg conversions root new tags
              # and the callee subtree churns more; without scoping, deep
              # recursion wraps the ring and invalidates ancestor tags.
              nringCheckpoint(jit.a, cast[pointer](jitRingCheckpoint))
              for ai in 0 ..< callee.nArgs:
                let want =
                  if ai < selfParamKinds.len: selfParamKinds[ai]
                  else: tyAny.int32
                let have = callArgKinds[ai]
                if want != have:
                  when jitArm64:
                    nconvertArgAt(jit.a, (callee.nArgs - 1 - ai) * 16,
                      cast[pointer](jitConvertSlot), want, have)
                  else:
                    nconvertArgAt(jit.a, (callee.nArgs - 1 - ai) * 8,
                      cast[pointer](jitConvertSlot), want, have)
              if pc + 1 < opCount and cached.opcodes[pc + 1] == opcReturnVal and
                  not hasLbl(pc) and not hasLbl(pc + 1) and
                  stackDepth - callee.nArgs == 0:
                # Self tail call (`return self(args)`): reuse the frame as a
                # loop. Statically nothing sits below the args (the depth
                # check), and nothing jumps here or to the return (the label
                # checks), so the args are exactly the top slots: pop them
                # into the param slots and jump to the proc top instead of
                # recursing natively (which would grow the machine stack one
                # frame per lap). The trailing ReturnVal is dead after the
                # jump: skip it, leaving depth/types as the loop top expects.
                skipReturnAt = pc + 1
                for ai in countdown(callee.nArgs - 1, 0):
                  npopL(jit.a, ai)
                stackDepth -= callee.nArgs
                for ai in 0 ..< callee.nArgs:
                  while localTypes.len <= ai: localTypes.add(skUnknown)
                  localTypes[ai] = kindFromTypeId(
                    if ai < selfParamKinds.len: selfParamKinds[ai]
                    else: tyAny.int32)
                  # Tail args are converted to the declared convention, not
                  # boxed: drop any stale precise-boxed kind for the slot.
                  boxedKinds.del(ai)
                # Tail loop reuses the frame: converted arg tags stay live
                # as params, so drop (don't restore) the checkpoint.
                nringCheckpoint(jit.a, cast[pointer](jitRingDropCheckpoint))
                njumpBack(jit.a, getLbl(0))
              elif callee.nArgs > 0:
                emitCallArgsNim(jit.a, callee.nArgs, selfFrame)
                selfHoles.add(ncallSelfHole(jit.a, callee.nArgs))
                nringCommit(jit.a, cast[pointer](jitRingCommit))
                if callee.hasResult:
                  ncallFinish(jit.a,
                    jitCallFrameDropBytes(selfFrame, callee.nArgs))
                else:
                  ncallFinishVoid(jit.a,
                    jitCallFrameDropBytes(selfFrame, callee.nArgs))
                # Native self-call consumes args and pushes result (if any).
                # Declared kinds stay precise (loop-carried floats are
                # boxed at their popL, as for foreign calls above).
                stackDepth -= callee.nArgs
                if callee.hasResult:
                  inc stackDepth
                  typeStack.tpush(theProc.procResultKind)
                  provPushInv()
              else:
                selfHoles.add(ncallSelfHole(jit.a, 0))
                nringCommit(jit.a, cast[pointer](jitRingCommit))
                if callee.hasResult:
                  ncallFinish(jit.a, 0)
                else:
                  ncallFinishVoid(jit.a, 0)
                # Native self-call consumes args and pushes result (if any);
                # kinds stay precise (see above).
                stackDepth -= callee.nArgs
                if callee.hasResult:
                  inc stackDepth
                  typeStack.tpush(theProc.procResultKind)
                  provPushInv()
            else:
              # Non-self call: try inline expansion first for tiny
              # straight-line leaf callees (e.g. a predicate called per loop
              # iteration), bridge otherwise. Inlining removes the per-call
              # frame/bridge round trip; locals remap above the caller's.
              #
              # Guarded raw lanes: int pairs for `+`/`==`/`!=`, float pairs
              # for `+`/`-`/`*`/`/`/`<`/`>` and `Math.floor` skip even the
              # intrinsic call (see the emitters for the exactness contracts).
              # Placed before the intrinsics so covered sites never emit the
              # call; everything else falls through unchanged. All lanes carry
              # x64 and ARM64 backends (selected inside the emitters).
              # The add intrinsic routes float-first (int+int must stay int per
              # the add host's semantics, so float-involved sites take the float lane and
              # int-only sites the int lane); the float lane records `skFloat`
              # (raw float bits never travel under `any` — see the invariant
              # on `jitFloatArg`).
              if callee.tp != nil and callee.tp.kind == pkForeign and
                  callee.hasResult and callee.nArgs == 2:
                if intrinsicBridgeFor(callee.tp.name).fn ==
                    cast[pointer](jitFloatAdd) and
                    dynFloatLaneKindOk(callArgKinds[0]) and
                    dynFloatLaneKindOk(callArgKinds[1]) and
                    (callArgKinds[0] == tyFloat.int32 or
                      callArgKinds[1] == tyFloat.int32):
                  block provAddLane:
                    # The lane keeps the runtime int-vs-bits discriminator
                    # and its exact slow path, so no static-kind gate is
                    # needed here — only the rawness proof.
                    let untaggedSite = canUnguard and
                      provAllRaw(callArgProv, 2)
                    let bothFloatAdd = canUnguard and
                      provAllProven(callArgEnc, 2)
                    if untaggedSite and bothFloatAdd:
                      if tosLive:
                        ntosFlush(jit.a)
                        tosLive = false
                      emitDynFloatLane(jit.a, 5, cast[pointer](jitFloatAdd),
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        untagged = true, floatDirect = true, aEnc = (if callArgEnc[0] == peFloat: 1 else: 0).int32, bEnc = (if callArgEnc[1] == peFloat: 1 else: 0).int32)
                      let ud = provUnionDeps(callArgDeps, 2)
                      provPushE(true, peFloat, ud)
                      provRecordFloat(ud)
                    elif untaggedSite:
                      # Raw numeric pair (one side float): the fastAdd
                      # numeric path exactly, without the tag resolution.
                      if tosLive:
                        ntosFlush(jit.a)
                        tosLive = false
                      emitDynFloatLane(jit.a, 5, cast[pointer](jitFloatAdd),
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        untagged = true)
                      let ud = provUnionDeps(callArgDeps, 2)
                      provPushE(true, peFloat, ud)
                      provRecord(ud)
                    else:
                      emitDynAddFloatLane(jit.a, callee.bridgeFn, callTypes,
                        callee.procRef, targetProcId.int32,
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        topInReg = tosLive)
                      # fastAdd may return a tag (string concat, exotic).
                      provPushInv()
                  # Variant leaves the result on the memory top.
                  tosLive = false
                  dec stackDepth
                  typeStack.tpush(skFloat)
                  continue
                if intrinsicBridgeFor(callee.tp.name).fn in
                    [cast[pointer](jitFloatAdd),
                     cast[pointer](jitCmpEq), cast[pointer](jitCmpNe)] and
                    dynIntLaneKindOk(callArgKinds[0]) and
                    dynIntLaneKindOk(callArgKinds[1]):
                  let dlIntrFn = intrinsicBridgeFor(callee.tp.name).fn
                  let dlCmp = dlIntrFn in [cast[pointer](jitCmpEq),
                    cast[pointer](jitCmpNe)]
                  let dlNe = dlIntrFn == cast[pointer](jitCmpNe)
                  emitDynIntLane(jit.a, dlCmp, dlNe, targetProcId.int32,
                    callee.bridgeFn, callTypes, callee.procRef,
                    callArgKinds[0], callArgKinds[1], pc,
                    topInReg = tosLive)
                  # Int lanes keep the generic/fast bridge on their slow
                  # path, which can tag: not a raw producer (D2c).
                  provPushInv()
                  # Variant leaves the result on the memory top.
                  tosLive = false
                  dec stackDepth
                  typeStack.tpush(callee.tp.procResultKind)
                  continue
                if intrinsicBridgeFor(callee.tp.name).fn in
                    [cast[pointer](jitCmpEq), cast[pointer](jitCmpNe)] and
                    dynFloatLaneKindOk(callArgKinds[0]) and
                    dynFloatLaneKindOk(callArgKinds[1]) and
                    (callArgKinds[0] == tyFloat.int32 or
                      callArgKinds[1] == tyFloat.int32):
                  # Float-involved strict equality skips even the intrinsic:
                  # NaN pushes false/true directly, still exact.
                  let dlLane = intrinsicLaneFor(callee.tp.name)
                  let dlOp: int32 = dlLane.op
                  let dlFn = dlLane.fn
                  block provEqLane:
                    # The lane keeps the runtime int-vs-bits discriminator
                    # and its exact slow path, so no static-kind gate is
                    # needed here — only the rawness proof.
                    let untaggedSite = canUnguard and
                      provAllRaw(callArgProv, 2)
                    let bothFloatEq = canUnguard and
                      provAllProven(callArgEnc, 2)
                    if untaggedSite and bothFloatEq:
                      if tosLive:
                        ntosFlush(jit.a)
                        tosLive = false
                      emitDynFloatLane(jit.a, dlOp, dlFn,
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        untagged = true, floatDirect = true, aEnc = (if callArgEnc[0] == peFloat: 1 else: 0).int32, bEnc = (if callArgEnc[1] == peFloat: 1 else: 0).int32)
                      let ud = provUnionDeps(callArgDeps, 2)
                      provPushE(true, peInt, ud)
                      provRecordFloat(ud)
                    elif untaggedSite:
                      if tosLive:
                        ntosFlush(jit.a)
                        tosLive = false
                      emitDynFloatLane(jit.a, dlOp, dlFn,
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        untagged = true)
                      let ud = provUnionDeps(callArgDeps, 2)
                      provPushE(true, peInt, ud)
                      provRecord(ud)
                    else:
                      emitDynFloatLane(jit.a, dlOp, dlFn,
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        topInReg = tosLive)
                      provPushE(true, peInt, @[])
                  # Variant leaves the result on the memory top.
                  tosLive = false
                  dec stackDepth
                  typeStack.tpush(callee.tp.procResultKind)
                  continue
                if intrinsicLaneFor(callee.tp.name).ok and
                    intrinsicLaneFor(callee.tp.name).op in [0'i32, 1'i32,
                      2'i32, 3'i32, 4'i32] and
                    dynFloatLaneKindOk(callArgKinds[0]) and
                    dynFloatLaneKindOk(callArgKinds[1]):
                  let dlLane = intrinsicLaneFor(callee.tp.name)
                  let dlOp: int32 = dlLane.op
                  let dlFn = dlLane.fn
                  block provFloatArith:
                    # The lane keeps the runtime int-vs-bits discriminator
                    # and its exact slow path, so no static-kind gate is
                    # needed here — only the rawness proof.
                    let untaggedSite = canUnguard and
                      provAllRaw(callArgProv, 2)
                    let bothFloatArith = canUnguard and
                      provAllProven(callArgEnc, 2)
                    let isCmpArith = dlOp in [3'i32, 4'i32]
                    let outEncArith: ProvEnc =
                      if isCmpArith: peInt else: peFloat
                    # Div-CSE use: this div is identical to the inlined
                    # one recorded above (same slot, same const, clean
                    # span); reuse its spilled result instead of running
                    # the lane. Same abstract post-state as the guarded
                    # lane: one result slot on the memory top, depth -1,
                    # skFloat raw with no deps (spill holds raw bits by
                    # construction, like a guarded lane's output).
                    var divCSEUse = false
                    if dlOp == 2 and divCSEDefValid:
                      let usp = divCSEOperands(cached, pc,
                        labelForTarget)
                      if usp.bOk and usp.bVal == divCSEConst and
                          usp.aOk and usp.aSlot == divCSESlot and
                          cseDivRangeOk(cached, labelForTarget,
                            divCSEDefPc, pc, divCSESlot):
                        divCSEUse = true
                        when defined(vancodeJitLog):
                          stderr.writeLine("[jit] divCSE use pc=", pc,
                            " slot=", divCSESlot)
                    if divCSEUse:
                      let cseDispUse = divCSESpill * 8
                      when defined(amd64):
                        if tosLive:
                          dynasm jit.a:
                            arch x64
                            add rsp, 8
                            movsd xmm0, [rbx + cseDispUse]
                            sub rsp, 8
                            movsd [rsp], xmm0
                        else:
                          dynasm jit.a:
                            arch x64
                            add rsp, 16
                            movsd xmm0, [rbx + cseDispUse]
                            sub rsp, 8
                            movsd [rsp], xmm0
                      else:
                        # ARM64 operand slots are 16 bytes; drop one or
                        # two slots, then push the spilled double.
                        if tosLive:
                          dynasm jit.a:
                            arch aarch64
                            add sp, sp, 16
                            ldr x9, [x19, cseDispUse]
                            str x9, [sp, -16], pre
                        else:
                          dynasm jit.a:
                            arch aarch64
                            add sp, sp, 32
                            ldr x9, [x19, cseDispUse]
                            str x9, [sp, -16], pre
                      provPushE(true, outEncArith, @[])
                    elif untaggedSite and bothFloatArith:
                      if tosLive:
                        ntosFlush(jit.a)
                        tosLive = false
                      emitDynFloatLane(jit.a, dlOp, dlFn,
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        untagged = true, floatDirect = true, aEnc = (if callArgEnc[0] == peFloat: 1 else: 0).int32, bEnc = (if callArgEnc[1] == peFloat: 1 else: 0).int32)
                      let ud = provUnionDeps(callArgDeps, 2)
                      provPushE(true, outEncArith, ud)
                      provRecordFloat(ud)
                    elif untaggedSite:
                      if tosLive:
                        ntosFlush(jit.a)
                        tosLive = false
                      emitDynFloatLane(jit.a, dlOp, dlFn,
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        untagged = true)
                      let ud = provUnionDeps(callArgDeps, 2)
                      provPushE(true, outEncArith, ud)
                      provRecord(ud)
                    else:
                      emitDynFloatLane(jit.a, dlOp, dlFn,
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        topInReg = tosLive)
                      # Guarded lanes resolve tags; their output is raw.
                      provPushE(true, outEncArith, @[])
                  # Variant leaves the result on the memory top.
                  tosLive = false
                  dec stackDepth
                  if dlOp in [3'i32, 4'i32]:
                    typeStack.tpush(skBool)
                  else:
                    typeStack.tpush(skFloat)
                  continue
              #
              # Float-declared host arithmetic (sub/mul/div/mod
              # intrinsics) over provably non-ref operands skips even
              # the bridge: ints, bools and floats convert exactly like
              # the host's dynToNumber,
              # and tagged loop-carried values resolve through the same
              # unroot the bridges use (popL boxes loop-carried floats, so
              # a raw-bits/unknown-kind mismatch cannot occur). Refs keep
              # the generic bridge (string concatenation/coercion).
              if callee.tp != nil and callee.tp.kind == pkForeign and
                  callee.hasResult and callee.nArgs == 2 and
                  intrinsicClass(callee.tp.name).arith and
                  intrinsicBridgeFor(callee.tp.name).fn !=
                    cast[pointer](jitFloatAdd):
                if callArgKinds[0] in {tyInt.int32, tyBool.int32,
                    tyFloat.int32, tyAny.int32} and
                    callArgKinds[1] in {tyInt.int32, tyBool.int32,
                      tyFloat.int32, tyAny.int32}:
                  let arithFn: pointer =
                    intrinsicBridgeFor(callee.tp.name).fn
                  if hasBackEdge and not forceBox and
                      (callArgKinds[0] == tyAny.int32 or
                        callArgKinds[1] == tyAny.int32):
                    # The coercion bridge boxes an unknown-kind slot via its
                    # kind tag; stale raw float bits would box as int.
                    sawRiskyUnknown = true
                  block provArithIntr:
                    let opn: int32 = intrinsicLaneFor(callee.tp.name).op
                    let untaggedSite = canUnguard and
                      provAllRaw(callArgProv, 2) and
                      arithFn != cast[pointer](jitArithMod)
                    let bothFloatIntr = canUnguard and
                      provAllProven(callArgEnc, 2)
                    if untaggedSite and bothFloatIntr:
                      if tosLive:
                        ntosFlush(jit.a)
                        tosLive = false
                      emitDynFloatLane(jit.a, opn, arithFn,
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        untagged = true, floatDirect = true, aEnc = (if callArgEnc[0] == peFloat: 1 else: 0).int32, bEnc = (if callArgEnc[1] == peFloat: 1 else: 0).int32)
                      let ud = provUnionDeps(callArgDeps, 2)
                      provPushE(true, peFloat, ud)
                      provRecordFloat(ud)
                    elif untaggedSite:
                      if tosLive:
                        ntosFlush(jit.a)
                        tosLive = false
                      emitDynFloatLane(jit.a, opn, arithFn,
                        callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                        untagged = true)
                      let ud = provUnionDeps(callArgDeps, 2)
                      provPushE(true, peFloat, ud)
                      provRecord(ud)
                    else:
                      nfloatBinop(jit.a, arithFn,
                        callArgKinds[0] or (callArgKinds[1] shl 8),
                        topInReg = tosLive)
                      # jitNumCoerce returns raw bits on every path.
                      provPushE(true, peFloat, @[])
                  # Variant leaves the result on the memory top.
                  tosLive = false
                  dec stackDepth
                  typeStack.tpush(skFloat)
                  continue
              if callee.tp != nil and callee.tp.kind == pkForeign and
                  callee.hasResult and callee.nArgs == 1 and
                  intrinsicBridgeFor(callee.tp.name).fn ==
                    cast[pointer](jitMathFloor) and
                  callArgKinds[0] in {tyInt.int32, tyFloat.int32,
                    tyAny.int32}:
                # Raw floor lane (`roundsd`/`frintm`, NaN/Inf/-0 exact in
                # hardware); exotics fall back to the intrinsic below.
                block provFloor:
                  let untaggedSite = canUnguard and
                    provAllRaw(callArgProv, 1)
                  if untaggedSite:
                    if tosLive:
                      ntosFlush(jit.a)
                      tosLive = false
                    emitDynFloorLane(jit.a, cast[pointer](jitMathFloor),
                      callArgKinds[0], pc, untagged = true)
                    let ud = provUnionDeps(callArgDeps, 1)
                    provPushE(true, peFloat, ud)
                    provRecord(ud)
                  else:
                    emitDynFloorLane(jit.a, cast[pointer](jitMathFloor),
                      callArgKinds[0], pc, topInReg = tosLive)
                    provPushE(true, peFloat, @[])
                # Variant leaves the result on the memory top.
                tosLive = false
                typeStack.tpush(skFloat)
                continue
              if callee.tp != nil and callee.tp.kind == pkForeign and
                  callee.hasResult and callee.nArgs == 1 and
                  intrinsicBridgeFor(callee.tp.name).fn ==
                    cast[pointer](jitNegNum) and
                  callArgKinds[0] in {tyInt.int32, tyBool.int32,
                    tyFloat.int32, tyAny.int32}:
                # ToNumber unary minus through `jitNegNum` (exact like the
                # host on every operand kind, float result always). Same
                # pop/call/push shape as the math intrinsics below.
                if hasBackEdge and not forceBox and
                    callArgKinds[0] == tyAny.int32:
                  sawRiskyUnknown = true
                block provNeg:
                  let untaggedSite = canUnguard and
                    provAllRaw(callArgProv, 1)
                  discard untaggedSite
                  nfloatNeg(jit.a, cast[pointer](jitNegNum),
                    callArgKinds[0], topInReg = tosLive)
                  # jitNegNum returns raw bits on every path.
                  provPushE(true, peFloat, @[])
                # Variant leaves the result on the memory top.
                tosLive = false
                typeStack.tpush(skFloat)
                continue
              if callee.tp != nil and callee.tp.kind == pkForeign and
                  callee.hasResult and callee.nArgs == 1 and
                  intrinsicBridgeFor(callee.tp.name).fn in
                    [cast[pointer](jitMathFloor),
                     cast[pointer](jitMathCeil),
                     cast[pointer](jitMathTrunc),
                     cast[pointer](jitMathAbs),
                     cast[pointer](jitMathSqrt)] and
                  callArgKinds[0] in {tyInt.int32, tyBool.int32,
                    tyFloat.int32, tyAny.int32}:
                let mathFn: pointer =
                  intrinsicBridgeFor(callee.tp.name).fn
                # Unary float bridge: same pop/call/push shape as negation.
                if hasBackEdge and not forceBox and
                    callArgKinds[0] == tyAny.int32:
                  sawRiskyUnknown = true
                nfloatNeg(jit.a, mathFn, callArgKinds[0],
                  topInReg = tosLive)
                # Unary math intrinsics return raw bits on every path.
                provPushE(true, peFloat, @[])
                # Variant leaves the result on the memory top.
                tosLive = false
                typeStack.tpush(skFloat)
                continue
              if callee.tp != nil and callee.tp.kind == pkForeign and
                  callee.hasResult and callee.nArgs == 2 and
                  intrinsicBridgeFor(callee.tp.name).fn in
                    [cast[pointer](jitCmpLt), cast[pointer](jitCmpLe),
                     cast[pointer](jitCmpGt), cast[pointer](jitCmpGe)]:
                # Relational hosts go through one allocation-free bridge
                # that mirrors cmpValues exactly (lexicographic for
                # string pairs, ToNumber otherwise, false on error).
                let cmpFn: pointer =
                  intrinsicBridgeFor(callee.tp.name).fn
                if hasBackEdge and not forceBox and
                    (callArgKinds[0] == tyAny.int32 or
                      callArgKinds[1] == tyAny.int32):
                  sawRiskyUnknown = true
                block provCmpIntr:
                  let untaggedSite = canUnguard and
                    provAllRaw(callArgProv, 2) and
                    cmpFn in [cast[pointer](jitCmpLt),
                      cast[pointer](jitCmpGt)]
                  let bothFloatCmp = canUnguard and
                    provAllProven(callArgEnc, 2)
                  if untaggedSite and bothFloatCmp:
                    let cop: int32 =
                      if cmpFn == cast[pointer](jitCmpLt): 3'i32 else: 4'i32
                    if tosLive:
                      ntosFlush(jit.a)
                      tosLive = false
                    emitDynFloatLane(jit.a, cop, cmpFn,
                      callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                      untagged = true, floatDirect = true, aEnc = (if callArgEnc[0] == peFloat: 1 else: 0).int32, bEnc = (if callArgEnc[1] == peFloat: 1 else: 0).int32)
                    let ud = provUnionDeps(callArgDeps, 2)
                    provPushE(true, peInt, ud)
                    provRecordFloat(ud)
                  elif untaggedSite:
                    let cop: int32 =
                      if cmpFn == cast[pointer](jitCmpLt): 3'i32 else: 4'i32
                    if tosLive:
                      ntosFlush(jit.a)
                      tosLive = false
                    emitDynFloatLane(jit.a, cop, cmpFn,
                      callArgKinds[0] or (callArgKinds[1] shl 8), pc,
                      untagged = true)
                    let ud = provUnionDeps(callArgDeps, 2)
                    provPushE(true, peInt, ud)
                    provRecord(ud)
                  else:
                    nfloatBinop(jit.a, cmpFn,
                      callArgKinds[0] or (callArgKinds[1] shl 8),
                      topInReg = tosLive)
                    provPushE(true, peInt, @[])
                # Variant leaves the result on the memory top.
                tosLive = false
                dec stackDepth
                typeStack.tpush(skBool)
                continue
              if callee.tp != nil and callee.tp.kind == pkForeign and
                  callee.hasResult and callee.nArgs == 2 and
                  intrinsicBridgeFor(callee.tp.name).fn ==
                    cast[pointer](jitStrCharCodeAt) and
                  callArgKinds[0] in {tyString.int32, tyAny.int32} and
                  callArgKinds[1] in {tyInt.int32, tyBool.int32,
                    tyFloat.int32, tyAny.int32}:
                # String-index read through the core bridge (exact
                # host semantics incl. NaN/nil packing); skips the
                # generic bridge's tmpbuf marshaling per call.
                if hasBackEdge and not forceBox and
                    (callArgKinds[0] == tyAny.int32 or
                      callArgKinds[1] == tyAny.int32):
                  sawRiskyUnknown = true
                nfloatBinop(jit.a, cast[pointer](jitStrCharCodeAt),
                  callArgKinds[0] or (callArgKinds[1] shl 8),
                  topInReg = tosLive)
                tosLive = false
                dec stackDepth
                typeStack.tpush(skInt)
                provPushE(true, peEither, @[])
                continue
              # B2: inline expansion and the generic bridge shuffle read
              # memory — flush the cache once for both.
              if tosLive:
                ntosFlush(jit.a)
                tosLive = false
              var didInline = false
              if callee.tp != nil and callee.tp.kind == pkNative and
                  callee.tp.chunk != nil:
                let cCached = vm.getCachedOps(callee.tp.chunk)
                let cOps = cCached.opcodes
                let cCount = cOps.len
                if cCount >= 2:
                  # Inline range: stop at the first return (anything after
                  # is unreachable in branch-free code, so the dead epilogue
                  # never emits) and drop a leading dead store.
                  var cEnd = cCount
                  while cEnd > 0 and
                      cOps[cEnd-1] in {opcDiscard, opcNoop}:
                    dec cEnd
                  var cFirstRet = -1
                  for cpc in 0 ..< cEnd:
                    if cOps[cpc] in {opcReturnVal, opcReturnVoid}:
                      cFirstRet = cpc
                      break
                  var cStart = 0
                  block inlineDeadInit:
                    if cCount < 2 or cOps[0] notin {opcPushS, opcPushI,
                        opcPushF, opcPushTrue, opcPushFalse, opcPushNil}:
                      break inlineDeadInit
                    if cOps[1] != opcPopL: break inlineDeadInit
                    let initSlot = cCached.getArg1Int(1).int
                    for cpc in 2 ..< (if cFirstRet < 0: cEnd else: cFirstRet):
                      if cOps[cpc] == opcPushL and
                          cCached.getArg1Int(cpc).int == initSlot:
                        break inlineDeadInit
                      if cOps[cpc] in {opcIncL, opcDecL} and
                          cCached.getArg1Int(cpc).int == initSlot:
                        break inlineDeadInit
                    cStart = 2
                  # A body with no explicit return has no defined inline
                  # result (fall-off semantics differ); an empty inline
                  # range is likewise a no-inline.
                  # The size cap bounds emitted ops (dead-init skipped,
                  # epilogue after the first return never emits), not
                  # the raw chunk length.
                  var leafOk = cFirstRet >= 0 and cFirstRet > cStart and
                    cFirstRet - cStart <= maxInlineOps
                  if leafOk:
                    for cpc in cStart ..< cFirstRet:
                      if cOps[cpc] in inlineLeafOps + {opcCallD}:
                        if cOps[cpc] == opcCallD:
                          # Intrinsic-eligible foreign calls inline like any
                          # other pure op (resolved here; emitted below).
                          # Anything else keeps the bridge: no inline.
                          let ibTgt = cCached.arg2[cpc].int
                          var ibCal = resolveCallTarget(vm, theProc, cCached,
                            cpc, ibTgt)
                          if ibCal.tp == nil or
                              ibCal.tp.kind != pkForeign or
                              not ibCal.hasResult or
                              intrinsicBridgeFor(ibCal.tp.name).fn == nil or
                              intrinsicBridgeFor(ibCal.tp.name).fn ==
                                cast[pointer](jitFloatAdd):
                            leafOk = false
                            break
                          if intrinsicClass(ibCal.tp.name).arith or
                              intrinsicClass(ibCal.tp.name).cmp:
                            if ibCal.nArgs != 2:
                              leafOk = false
                              break
                          elif intrinsicClass(ibCal.tp.name).math:
                            if ibCal.nArgs != 1:
                              leafOk = false
                              break
                          elif intrinsicClass(ibCal.tp.name).strIdx:
                            if ibCal.nArgs != 2:
                              leafOk = false
                              break
                          else:
                            # Not an intrinsic set (should not happen: the
                            # bridge lookup above already failed it).
                            leafOk = false
                            break
                        continue
                      leafOk = false
                      break
                  if leafOk:
                    didInline = true
                    let base = inlineHigh
                    inlineHigh = base + maxLocalFor(cCached,
                      callee.tp.paramCount)
                    for ai in countdown(callee.nArgs - 1, 0):
                      npopL(jit.a, base + ai)
                    stackDepth -= callee.nArgs
                    for ai in 0 ..< callee.nArgs:
                      while localTypes.len <= base + ai:
                        localTypes.add(skUnknown)
                      localTypes[base + ai] = kindFromTypeId(callArgKinds[ai])
                      # D2c: the inline param slot inherits the arg's
                      # provenance (the arg was copied there by npopL).
                      # D2d P0: also inherit the encoding lattice value.
                      provSlotSetE(base + ai, callArgProv[ai], callArgEnc[ai])
                    for cpc in cStart ..< cFirstRet:
                      case cOps[cpc]
                      of opcPushI:
                        npushI(jit.a, cCached.getArg1Int(cpc).int)
                        inc stackDepth
                        typeStack.tpush(skInt)
                        provPush(true, @[])
                      of opcPushS:
                        npushS(jit.a, jitImmortalStr(cCached.getArg1Str(cpc,
                          callee.tp.chunk)), cast[pointer](jitBridgePushStr))
                        inc stackDepth
                        typeStack.tpush(skRef)
                        provPushInv()
                      of opcDynOp:
                        let ibOp = cCached.getArg1Int(cpc).int32
                        var ibBK = skInt
                        var ibPvB = provInvalid()
                        var ibPvA = provInvalid()
                        if ibOp < dopNeg.int32:
                          ibBK = typeStack.tpop()
                          dec stackDepth
                          ibPvB = provPop()
                        let ibAK = typeStack.tpop()
                        ibPvA = provPop()
                        typeStack.tpush(dynOpResultKind(DynOpId(ibOp)))
                        var ibLaneMode = 0'i32
                          ## 0 guarded/invalid, 1 untagged, 2 float-direct.
                        if ibOp == dopAdd.int32 and
                            (ibAK == skRef or ibBK == skRef):
                          nfloatBinop(jit.a,
                            cast[pointer](jitDynStrAdd),
                            ibAK.kindToTypeId or
                            (ibBK.kindToTypeId shl 8))
                        elif ibOp < dopNeg.int32 and dynIntLaneOp(ibOp) and
                            dynIntLaneKindOk(ibAK.kindToTypeId) and
                            dynIntLaneKindOk(ibBK.kindToTypeId):
                          emitDynOpIntLane(jit.a, ibOp,
                            cast[pointer](jitDynOpSlow),
                            ibAK.kindToTypeId or
                            (ibBK.kindToTypeId shl 8), cpc, "I" & $pc)
                        elif ibOp in {dopSub.int32, dopMul.int32,
                            dopDiv.int32, dopLt.int32, dopGt.int32,
                            dopMod.int32}:
                          let laneOp = case DynOpId(ibOp)
                            of dopSub: 0'i32
                            of dopMul: 1'i32
                            of dopDiv: 2'i32
                            of dopLt: 3'i32
                            of dopMod: 8'i32
                            else: 4'i32
                          let laneFn = case DynOpId(ibOp)
                            of dopSub: cast[pointer](jitDynOpSub)
                            of dopMul: cast[pointer](jitDynOpMul)
                            of dopDiv: cast[pointer](jitDynOpDiv)
                            of dopLt: cast[pointer](jitDynOpLt)
                            of dopMod: cast[pointer](jitDynOpMod)
                            else: cast[pointer](jitDynOpGt)
                          # Direct/untagged lanes under provenance proof
                          # (mirror of the method dynop arm; dopMod
                          # keeps the guarded lane).
                          let ibBothProv = ibPvA.enc in {peInt, peFloat} and
                            ibPvB.enc in {peInt, peFloat}
                          if ibOp != dopMod.int32 and canUnguard and
                              ibPvA.raw and ibPvB.raw and ibBothProv:
                            ibLaneMode = 2
                            emitDynFloatLane(jit.a, laneOp, laneFn,
                              ibAK.kindToTypeId or
                              (ibBK.kindToTypeId shl 8), cpc, "I" & $pc,
                              untagged = true, floatDirect = true,
                              aEnc = (if ibPvA.enc == peFloat: 1 else: 0).int32,
                              bEnc = (if ibPvB.enc == peFloat: 1 else: 0).int32)
                          elif ibOp != dopMod.int32 and canUnguard and
                              ibPvA.raw and ibPvB.raw:
                            ibLaneMode = 1
                            emitDynFloatLane(jit.a, laneOp, laneFn,
                              ibAK.kindToTypeId or
                              (ibBK.kindToTypeId shl 8), cpc, "I" & $pc,
                              untagged = true)
                          else:
                            emitDynFloatLane(jit.a, laneOp, laneFn,
                              ibAK.kindToTypeId or
                              (ibBK.kindToTypeId shl 8), cpc, "I" & $pc)
                          # Div-CSE def (dynop shape): mirror of the
                          # intrinsic-CallD def below. A later direct
                          # dopDiv on the same caller slot and const
                          # reuses the spilled result; the lane result
                          # is on the memory top (raw bits on every
                          # path) for the copy.
                          if ibOp == dopDiv.int32 and
                              not divCSEDefValid and callee.nArgs == 1:
                            let dsp = divCSEOperands(cCached, cpc,
                              labelForTarget)
                            if dsp.bOk and dsp.aOk and dsp.aSlot == 0:
                              var dspBodyClean = true
                              for wpc in cStart ..< cpc:
                                if cOps[wpc] in {opcPopL, opcIncL, opcDecL} and
                                    cCached.getArg1Int(wpc).int == 0:
                                  dspBodyClean = false
                                  break
                              if dspBodyClean:
                                let dspCaller = divCSECallerArg(
                                  cached, pc, labelForTarget)
                                if dspCaller.ok:
                                  divCSEDefValid = true
                                  divCSESlot = dspCaller.slot
                                  divCSEConst = dsp.bVal
                                  divCSESpill = inlineHigh
                                  inc inlineHigh
                                  divCSEDefPc = pc
                                  when defined(vancodeJitLog):
                                    stderr.writeLine(
                                      "[jit] divCSE def (dynop) pc=", pc,
                                      " slot=", divCSESlot,
                                      " const=", divCSEConst,
                                      " spill=", divCSESpill)
                                  let cseDispDef = divCSESpill * 8
                                  when defined(amd64):
                                    dynasm jit.a:
                                      arch x64
                                      movsd xmm0, [rsp]
                                      movsd [rbx + cseDispDef], xmm0
                                  else:
                                    dynasm jit.a:
                                      arch aarch64
                                      ldr x9, [sp]
                                      str x9, [x19, cseDispDef]
                        else:
                          nDynOp(jit.a, jitDynOpSlow, ibOp,
                            ibAK.kindToTypeId or (ibBK.kindToTypeId shl 8),
                            cpc)
                        if ibLaneMode != 0:
                          var pdeps = ibPvA.deps
                          for pd in ibPvB.deps:
                            if pd notin pdeps: pdeps.add(pd)
                          let outEnc = if ibOp in {dopLt.int32, dopGt.int32}:
                            peInt else: peFloat
                          provPushE(true, outEnc, pdeps)
                          if ibLaneMode == 2:
                            provRecordFloat(pdeps)
                          else:
                            provRecord(pdeps)
                        else:
                          provPushInv()
                      of opcPatOp:
                        let ibOp = cCached.getArg1Int(cpc).int32
                        var ibBK = skInt
                        if ibOp >= popArrTail.int32:
                          ibBK = typeStack.tpop()
                          dec stackDepth
                          discard provPop()
                        let ibAK = typeStack.tpop()
                        discard provPop()
                        typeStack.tpush(
                          patOpResultKind(PatOpId(ibOp), ibAK))
                        provPushInv()
                        nPatOp(jit.a, jitPatOpSlow, ibOp,
                          ibAK.kindToTypeId or (ibBK.kindToTypeId shl 8),
                          cpc)
                      of opcCallD:
                        # Intrinsic-eligible by the leaf check above; emit
                        # the allocation-free form (same exactness contract
                        # as the method compiler's intrinsic emission).
                        var ibCal = resolveCallTarget(vm, theProc, cCached,
                          cpc, cCached.arg2[cpc].int)
                        if ibCal.tp == nil:
                          jit.a.execBuf.destroy()
                          return nil
                        let ibN = ibCal.nArgs
                        var ibKinds = newSeq[int32](ibN)
                        for ibK in 0 ..< ibN:
                          ibKinds[ibN - 1 - ibK] =
                            typeStack.tpop().kindToTypeId
                        var ibKindOk = true
                        for ibK in ibKinds:
                          if ibK != tyInt.int32 and ibK != tyBool.int32 and
                              ibK != tyFloat.int32 and ibK != tyAny.int32:
                            ibKindOk = false
                        let ibFn = intrinsicBridgeFor(ibCal.tp.name)
                        if not ibKindOk and
                            ibFn.fn == cast[pointer](jitStrCharCodeAt) and
                            ibKinds.len == 2 and
                            ibKinds[0] == tyString.int32 and
                            ibKinds[1] in {tyInt.int32, tyBool.int32,
                              tyFloat.int32, tyAny.int32}:
                          ibKindOk = true
                        if not ibKindOk or ibFn.fn == nil:
                          # Ref-typed operand or unknown callee: fall back
                          # to the interpreter rather than miscompile.
                          jit.a.execBuf.destroy()
                          return nil
                        if ibN == 2 and
                            intrinsicLaneFor(ibCal.tp.name).ok and
                            intrinsicLaneFor(ibCal.tp.name).op != 8 and
                            dynFloatLaneKindOk(ibKinds[0]) and
                            dynFloatLaneKindOk(ibKinds[1]):
                          # Raw lane inside the inline (same contract as the
                          # CallD lanes; label tagged with the inner index).
                          # Eq/Ne use the NaN-exact float lane (op 6/7),
                          # like direct sites — no intrinsic call per lap.
                          let ibOp: int32 =
                            intrinsicLaneFor(ibCal.tp.name).op
                          emitDynFloatLane(jit.a, ibOp, ibFn.fn,
                            ibKinds[0] or (ibKinds[1] shl 8), pc, "i" & $cpc)
                          # Div-CSE def: an inlined div on (param slot,
                          # const) whose result a later direct div can
                          # reuse. Caller TOS was flushed at inline entry
                          # (B2), so the adjacent caller pushL is the true
                          # memory top. First record wins; fail open.
                          var divCSEStored = false
                          if ibOp == 2 and not divCSEDefValid and
                              callee.nArgs == 1:
                            let dsp = divCSEOperands(cCached, cpc,
                              labelForTarget)
                            if dsp.bOk and dsp.aOk and dsp.aSlot == 0:
                              var dspBodyClean = true
                              for wpc in cStart ..< cpc:
                                if cCached.opcodes[wpc] in {opcPopL,
                                    opcIncL, opcDecL} and
                                    cCached.getArg1Int(wpc).int == 0:
                                  dspBodyClean = false
                                  break
                              if dspBodyClean:
                                let dspCaller = divCSECallerArg(
                                  cached, pc, labelForTarget)
                                if dspCaller.ok:
                                  divCSEDefValid = true
                                  divCSESlot = dspCaller.slot
                                  divCSEConst = dsp.bVal
                                  divCSESpill = inlineHigh
                                  inc inlineHigh
                                  divCSEDefPc = pc
                                  divCSEStored = true
                                  when defined(vancodeJitLog):
                                    stderr.writeLine(
                                      "[jit] divCSE def pc=", pc,
                                      " slot=", divCSESlot,
                                      " const=", divCSEConst,
                                      " spill=", divCSESpill)
                          if divCSEStored:
                            # Result is on the memory top (both backends);
                            # keep a copy in the reserved spill slot.
                            let cseDispDef = divCSESpill * 8
                            when defined(amd64):
                              dynasm jit.a:
                                arch x64
                                movsd xmm0, [rsp]
                                movsd [rbx + cseDispDef], xmm0
                            else:
                              dynasm jit.a:
                                arch aarch64
                                ldr x9, [sp]
                                str x9, [x19, cseDispDef]
                          dec stackDepth
                        elif ibN == 2:
                          if hasBackEdge and not forceBox and
                              (ibKinds[0] == tyAny.int32 or
                                ibKinds[1] == tyAny.int32):
                            sawRiskyUnknown = true
                          nfloatBinop(jit.a, ibFn.fn,
                            ibKinds[0] or (ibKinds[1] shl 8))
                          dec stackDepth
                        elif ibFn.fn == cast[pointer](jitMathFloor) and
                            ibKinds[0] in
                            {tyInt.int32, tyFloat.int32, tyAny.int32}:
                          # Untagged under provenance proof (the arg prov
                          # is still on the prov stack; popped below).
                          let ibArgPv = if canUnguard and
                              provStack.len > 0:
                            provStack[provStack.len - 1]
                          else:
                            provInvalid()
                          emitDynFloorLane(jit.a, ibFn.fn, ibKinds[0], pc,
                            "i" & $cpc, untagged = canUnguard and
                            ibArgPv.raw and
                            ibArgPv.enc in {peInt, peFloat})
                        else:
                          if hasBackEdge and not forceBox and
                              ibKinds[0] == tyAny.int32:
                            sawRiskyUnknown = true
                          nfloatNeg(jit.a, ibFn.fn, ibKinds[0])
                        typeStack.tpush(ibFn.resKind)
                        # Guarded intrinsics inside the inline return raw
                        # bits; lanes too. Inline sites stay guarded
                        # unless operand provenance proves raw encodings
                        # (dynop direct lanes, untagged floor above),
                        # validated end-of-walk like method-arm sites.
                        for ibK in 0 ..< ibN: discard provPop()
                        provPush(true, @[])
                      of opcPushTrue:
                        npushTrue(jit.a)
                        inc stackDepth
                        typeStack.tpush(skBool)
                        provPush(true, @[])
                      of opcPushFalse:
                        npushFalse(jit.a)
                        inc stackDepth
                        typeStack.tpush(skBool)
                        provPush(true, @[])
                      of opcPushNil:
                        npushNil(jit.a, cast[pointer](jitNilTag))
                        inc stackDepth
                        typeStack.tpush(skRef)
                        provPushInv()
                      of opcPushL:
                        let ibL = cCached.getArg1Int(cpc).int + base
                        npushL(jit.a, ibL)
                        inc stackDepth
                        typeStack.tpush(if ibL in boxedKinds: boxedKinds[ibL]
                          else: localTypes.localKind(ibL))
                        provPushE(provSlotGet(ibL), provSlotGetEnc(ibL), @[ibL])
                      of opcPopL:
                        let ibP = cCached.getArg1Int(cpc).int + base
                        npopL(jit.a, ibP)
                        dec stackDepth
                        while localTypes.len <= ibP:
                          localTypes.add(skUnknown)
                        localTypes[ibP] = typeStack.tpop()
                        block provIbPop:
                          let pv = provPop()
                          provSlotSetE(ibP, pv.raw, pv.enc)
                      of opcIncL:
                        let ibI = cCached.getArg1Int(cpc).int + base
                        nincL(jit.a, ibI)
                        while localTypes.len <= ibI:
                          localTypes.add(skUnknown)
                        localTypes[ibI] = skInt
                        if canUnguard:
                          if not provSlotEnc.hasKey(ibI):
                            provSlotEnc[ibI] = peInt
                          else:
                            provSlotEnc[ibI] = encJoin(provSlotEnc[ibI], peInt)
                      of opcDecL:
                        let ibD = cCached.getArg1Int(cpc).int + base
                        ndecL(jit.a, ibD)
                        while localTypes.len <= ibD:
                          localTypes.add(skUnknown)
                        localTypes[ibD] = skInt
                        if canUnguard:
                          if not provSlotEnc.hasKey(ibD):
                            provSlotEnc[ibD] = peInt
                          else:
                            provSlotEnc[ibD] = encJoin(provSlotEnc[ibD], peInt)
                      of opcPushG:
                        npushG(jit.a,
                          jitImmortalStr(cCached.getArg1Str(cpc,
                            callee.tp.chunk)),
                          cast[pointer](jitBridgePushG))
                        inc stackDepth
                        typeStack.tpush(skUnknown)
                        provPushInv()
                      of opcPopG:
                        let ibGKind = typeStack.tpop().kindToTypeId
                        npopG(jit.a,
                          jitImmortalStr(cCached.getArg1Str(cpc,
                            callee.tp.chunk)),
                          cast[pointer](jitBridgePopG), ibGKind)
                        dec stackDepth
                        discard provPop()
                      of opcAddI:
                        naddI(jit.a)
                        dec stackDepth
                        typeStack.tpopN(2)
                        typeStack.tpush(skInt)
                        discard provPop()
                        discard provPop()
                        provPush(true, @[])
                      of opcSubI:
                        nsubI(jit.a)
                        dec stackDepth
                        typeStack.tpopN(2)
                        typeStack.tpush(skInt)
                        discard provPop()
                        discard provPop()
                        provPush(true, @[])
                      of opcMultI:
                        nmulI(jit.a)
                        dec stackDepth
                        typeStack.tpopN(2)
                        typeStack.tpush(skInt)
                        discard provPop()
                        discard provPop()
                        provPush(true, @[])
                      of opcDivI:
                        ndivI(jit.a)
                        dec stackDepth
                        typeStack.tpopN(2)
                        typeStack.tpush(skInt)
                        discard provPop()
                        discard provPop()
                        provPush(true, @[])
                      of opcModI:
                        nmodI(jit.a)
                        dec stackDepth
                        typeStack.tpopN(2)
                        typeStack.tpush(skInt)
                        discard provPop()
                        discard provPop()
                        provPush(true, @[])
                      of opcNegI:
                        nnegI(jit.a)
                        discard typeStack.tpop()
                        typeStack.tpush(skInt)
                        discard provPop()
                        provPush(true, @[])
                      of opcEqI:
                        neqI(jit.a)
                        dec stackDepth
                        typeStack.tpopN(2)
                        typeStack.tpush(skBool)
                        discard provPop()
                        discard provPop()
                        provPush(true, @[])
                      of opcLessI:
                        nlessI(jit.a)
                        dec stackDepth
                        typeStack.tpopN(2)
                        typeStack.tpush(skBool)
                        discard provPop()
                        discard provPop()
                        provPush(true, @[])
                      of opcGreaterI:
                        ngreaterI(jit.a)
                        dec stackDepth
                        typeStack.tpopN(2)
                        typeStack.tpush(skBool)
                        discard provPop()
                        discard provPop()
                        provPush(true, @[])
                      of opcInvB:
                        ninvB(jit.a)
                        discard typeStack.tpop()
                        typeStack.tpush(skBool)
                        discard provPop()
                        provPush(true, @[])
                      of opcDiscard:
                        let ibN = cCached.getArg1Int(cpc).int
                        if stackDepth >= ibN and ibN > 0:
                          ndiscard(jit.a, ibN)
                          stackDepth -= ibN
                          typeStack.tpopN(ibN)
                          for pdi in 0 ..< ibN: discard provPop()
                      of opcPushF:
                        npushF(jit.a, cast[int64](cCached.getArg1Float(cpc)))
                        inc stackDepth
                        typeStack.tpush(skFloat)
                        provPush(true, @[])
                      of opcNegF:
                        let ibFNK = typeStack.tpop()
                        typeStack.tpush(skFloat)
                        discard provPop()
                        nfloatNeg(jit.a, jitFloatNeg, ibFNK.kindToTypeId)
                        provPush(true, @[])
                      of opcAddF, opcSubF, opcMultF, opcDivF,
                          opcEqF, opcLessF, opcGreaterF:
                        let ibFOp: int32 = case cOps[cpc]
                          of opcAddF: 5
                          of opcSubF: 0
                          of opcMultF: 1
                          of opcDivF: 2
                          of opcEqF: 6
                          of opcLessF: 3
                          else: 4
                        let ibFBFn = case cOps[cpc]
                          of opcAddF: jitFloatAdd
                          of opcSubF: jitFloatSub
                          of opcMultF: jitFloatMul
                          of opcDivF: jitFloatDiv
                          of opcEqF: jitFloatEq
                          of opcLessF: jitFloatLess
                          else: jitFloatGreater
                        let ibFBT = typeStack.tpop()
                        let ibFAT = typeStack.tpop()
                        if cOps[cpc] in {opcEqF, opcLessF, opcGreaterF}:
                          typeStack.tpush(skBool)
                        else:
                          typeStack.tpush(skFloat)
                        block provIbFOp:
                          # Direct/untagged under provenance proof, like
                          # the method typed arms and inline dynop arm.
                          let ibFPvB = provPop()
                          let ibFPvA = provPop()
                          let ibFBothProv = ibFPvA.enc in {peInt, peFloat} and
                            ibFPvB.enc in {peInt, peFloat}
                          var ibFMode = 0'i32
                          if canUnguard and ibFPvA.raw and ibFPvB.raw and
                              ibFBothProv:
                            ibFMode = 2
                            emitDynFloatLane(jit.a, ibFOp, ibFBFn,
                              ibFAT.kindToTypeId or (ibFBT.kindToTypeId shl 8),
                              pc, "i" & $cpc,
                              untagged = true, floatDirect = true,
                              aEnc = (if ibFPvA.enc == peFloat: 1 else: 0).int32,
                              bEnc = (if ibFPvB.enc == peFloat: 1 else: 0).int32)
                          elif canUnguard and ibFPvA.raw and ibFPvB.raw:
                            ibFMode = 1
                            emitDynFloatLane(jit.a, ibFOp, ibFBFn,
                              ibFAT.kindToTypeId or (ibFBT.kindToTypeId shl 8),
                              pc, "i" & $cpc, untagged = true)
                          else:
                            emitDynFloatLane(jit.a, ibFOp, ibFBFn,
                              ibFAT.kindToTypeId or (ibFBT.kindToTypeId shl 8),
                              pc, "i" & $cpc)
                          if ibFMode != 0:
                            var pdeps = ibFPvA.deps
                            for pd in ibFPvB.deps:
                              if pd notin pdeps: pdeps.add(pd)
                            let outEnc = if ibFOp in {3'i32, 4'i32, 6'i32}:
                              peInt else: peFloat
                            provPushE(true, outEnc, pdeps)
                            if ibFMode == 2:
                              provRecordFloat(pdeps)
                            else:
                              provRecord(pdeps)
                          else:
                            provPush(true, @[])
                        dec stackDepth
                      of opcNoop:
                        discard
                      else:
                        discard
                    # Terminal ReturnVal/ReturnVoid: the result value (and its
                    # kind) is already on top from the body ops — nothing to
                    # emit, depth and types already account for it.
              if not didInline:
                if callee.tp == nil:
                  # Unresolvable callee (module not imported): the bridge
                  # would call with a fabricated arity. Bail to the exact
                  # interpreter instead of miscompiling the call.
                  jit.a.execBuf.destroy()
                  return nil
                if hasBackEdge and not forceBox:
                  for k in callArgKinds:
                    if k == tyAny.int32:
                      # Generic bridge with an unknown-kind arg: with raw
                      # loop floats in flight it could read stale bits at a
                      # loop top (boxed as int). Retry boxed instead. (The
                      # tyAny bucket also holds refs, which are always
                      # tagged and safe — over-flagging just retries.)
                      sawRiskyUnknown = true
                      break
                # C1 monomorphic direct bridge: when the callee is native
                # and the baked kinds provably need no convention
                # normalization (pure function of static kinds — the same
                # verdict the runtime check would reach), link the direct
                # entry and skip the per-call table lookup, string copy
                # and norm-array zeroing. Everything else keeps the
                # generic bridge, bit-identical.
                var genBridge = callee.bridgeFn
                if callee.tp != nil and callee.tp.kind == pkNative and
                    not callNeedsNormalize(getProcParamKinds(callee.tp),
                      callArgKinds):
                  genBridge = cast[pointer](jitCallDirectFlatProc)
                if callee.nArgs > 0:
                  emitCallArgsNim(jit.a, callee.nArgs)
                  ncallInvokeTyped(jit.a, callee.nArgs, targetProcId,
                    genBridge, callTypes, callee.procRef)
                  if callee.hasResult:
                    ncallFinish(jit.a, jitCallDropBytes(callee.nArgs))
                  else:
                    ncallFinishVoid(jit.a, jitCallDropBytes(callee.nArgs))
                else:
                  ncallAlloc(jit.a, 0)
                  ncallInvokeTyped(jit.a, 0, targetProcId, genBridge,
                    callTypes, callee.procRef)
                  if callee.hasResult:
                    ncallFinish(jit.a, 0)
                  else:
                    ncallFinishVoid(jit.a, 0)
                # Native call sequence consumes args and pushes result.
                # Declared float results stay raw-bit precise (skFloat):
                # loop-carried floats travel raw this attempt (tagged in the
                # boxed retry), so direct consumers here are always exact
                # and no per-call boxing is needed.
                stackDepth -= callee.nArgs
                if callee.hasResult:
                  inc stackDepth
                  if callee.tp != nil:
                    typeStack.tpush(callee.tp.procResultKind)
                  else:
                    typeStack.tpush(skUnknown)
              else:
                # Inlined body done: its result sits on top with its precise
                # kind. Like call results above, loop-carried floats travel
                # raw this attempt (tagged in the boxed retry), so no eager
                # boxing here.
                discard
          else:
            discard
      # D2d P1: after the preheader pass, snapshot the header state,
      # per-pass validate the preheader, then decide versioning (one
      # mixed slot). Single-version fast path keeps today's continuous
      # state; versioning resets per version pass (see the pass prologue
      # above) with Int/Float seeds and a runtime dispatch.
      if verH >= 0 and verPassIx == 0 and verPasses.len == 2 and
          verPasses[0].hi == verH:
        if canUnguard and hadUnguarded:
          var preOk = true
          for pd in ungDeps:
            if provFalseWrite.hasKey(pd):
              preOk = false; break
          if preOk and hadFloatDirect:
            for pd in ungFloatDeps:
              if provSlotEnc.getOrDefault(pd, peInvalid) != peFloat:
                preOk = false; break
          if not preOk:
            jit.a.execBuf.destroy()
            raise newException(RetryGuarded, "preheader provenance failed")
        if hasBackEdge and not forceBox and rawFloatSlots.len > 0 and
            sawRiskyUnknown:
          jit.a.execBuf.destroy()
          raise newException(RetryBoxed, "preheader risky unknown")
        hdrTypeStack = typeStack
        hdrLocalTypes = localTypes
        hdrBoxedKinds.clear()
        for k, v in boxedKinds: hdrBoxedKinds[k] = v
        hdrRawFloats.clear()
        for k, v in rawFloatSlots: hdrRawFloats[k] = v
        hdrStackDepth = stackDepth
        hdrTosLive = tosLive
        hdrProvStack = provStack
        hdrProvSlot.clear()
        for k, v in provSlot: hdrProvSlot[k] = v
        hdrProvSlotEnc.clear()
        for k, v in provSlotEnc: hdrProvSlotEnc[k] = v
        when defined(vancodeJitLog):
          var hdrDbg = ""
          for k, v in hdrProvSlotEnc: hdrDbg.add " " & $k & ":" & $v
          stderr.writeLine("[jit] version preheader ", theProc.name,
            " H=", verH, " B=", verB, " hdrEnc:", hdrDbg,
            " stackDepth=", hdrStackDepth, " tosLive=", hdrTosLive)
        block verDecide:
          if hdrStackDepth != 0 or hdrTosLive: break verDecide
          var writers = initTable[int, bool]()
          var readers = initTable[int, bool]()
          for pc in verH .. verB:
            case cached.opcodes[pc]
            of opcPopL, opcIncL, opcDecL:
              writers[cached.getArg1Int(pc).int] = true
            else: discard
            if cached.opcodes[pc] == opcPushL:
              readers[cached.getArg1Int(pc).int] = true
          var loopSlots: seq[int] = @[]
          for s in writers.keys:
            if readers.hasKey(s): loopSlots.add(s)
          if loopSlots.len == 0: break verDecide
          var slotKinds = initTable[int, seq[ProvEnc]]()
          for s in loopSlots:
            slotKinds[s] = @[hdrProvSlotEnc.getOrDefault(s, peInvalid)]
          var bodyOk = true
          for pc in verH .. verB:
            if cached.opcodes[pc] != opcPopL: continue
            let s = cached.getArg1Int(pc).int
            if s notin slotKinds: continue
            var q = pc - 1
            while q >= verH and cached.opcodes[q] in {opcNoop, opcDiscard}:
              dec q
            if q < verH:
              slotKinds[s].add(peInvalid); continue
            var handledDiamond = false
            for (dbr, dbnd, drjn) in dmTriples:
              if drjn == q and dbr >= verH and drjn <= verB:
                var armKinds: seq[ProvEnc] = @[]
                var joinJmp = -1
                var pA = dbr + 1
                while pA < dbnd:
                  if cached.opcodes[pA] == opcJumpFwd:
                    joinJmp = pA; break
                  inc pA
                var ranges: seq[(int, int)] = @[]
                if joinJmp >= 0:
                  if joinJmp > dbr + 1: ranges.add((dbr + 1, joinJmp - 1))
                  if drjn > dbnd: ranges.add((dbnd, drjn - 1))
                else:
                  armKinds.add(peInvalid)
                  break
                for (alo, ahi) in ranges:
                  var ap = ahi
                  while ap >= alo and cached.opcodes[ap] in {opcNoop, opcDiscard}:
                    dec ap
                  if ap < alo:
                    armKinds.add(peInvalid); continue
                  let aoc = cached.opcodes[ap]
                  var ak = peInvalid
                  if aoc in {opcPushI, opcPushTrue, opcPushFalse, opcAddI,
                      opcSubI, opcMultI, opcDivI, opcModI, opcNegI, opcEqI,
                      opcLessI, opcGreaterI, opcInvB}:
                    ak = peInt
                  elif aoc in {opcPushF, opcAddF, opcSubF, opcMultF, opcDivF,
                      opcNegF}:
                    ak = peFloat
                  elif aoc in {opcEqF, opcLessF, opcGreaterF}:
                    ak = peInt
                  elif aoc == opcDynOp:
                    ak = dynopProducerEnc(cached, ap)
                  elif aoc == opcCallD:
                    if not versionCallAllowed(vm, theProc, cached, ap):
                      ak = peInvalid
                    else:
                      let tgt = cached.arg2[ap].int
                      let cal = resolveCallTarget(vm, theProc, cached, ap, tgt)
                      if cal.tp != nil and cal.tp.kind == pkForeign:
                        ak = case intrinsicBridgeFor(cal.tp.name).resKind
                          of skFloat: peFloat
                          of skBool: peInt
                          else: peInvalid
                      else:
                        ak = peInvalid
                  else:
                    ak = peInvalid
                  armKinds.add(ak)
                var wk = peInvalid
                if armKinds.len == 2:
                  if armKinds[0] == peInvalid or armKinds[1] == peInvalid:
                    wk = peInvalid
                  elif armKinds[0] == armKinds[1]:
                    wk = armKinds[0]
                  else:
                    wk = peEither
                else:
                  wk = peInvalid
                slotKinds[s].add(wk)
                handledDiamond = true
                break
            if handledDiamond: continue
            if q < verH:
              slotKinds[s].add(peInvalid); continue
            let poc = cached.opcodes[q]
            var pk = peInvalid
            if poc in {opcPushI, opcPushTrue, opcPushFalse, opcAddI, opcSubI,
                opcMultI, opcDivI, opcModI, opcNegI, opcEqI, opcLessI,
                opcGreaterI, opcInvB, opcIncL, opcDecL}:
              pk = peInt
            elif poc in {opcPushF, opcAddF, opcSubF, opcMultF, opcDivF,
                opcNegF}:
              pk = peFloat
            elif poc in {opcEqF, opcLessF, opcGreaterF}:
              pk = peInt
            elif poc == opcDynOp:
              pk = dynopProducerEnc(cached, q)
            elif poc == opcCallD:
              if not versionCallAllowed(vm, theProc, cached, q):
                pk = peInvalid
              else:
                let tgt = cached.arg2[q].int
                let cal = resolveCallTarget(vm, theProc, cached, q, tgt)
                if cal.tp != nil and cal.tp.kind == pkForeign:
                  pk = case intrinsicBridgeFor(cal.tp.name).resKind
                    of skFloat: peFloat
                    of skBool: peInt
                    else: peInvalid
                else:
                  pk = peInvalid
            elif poc in {opcIncL, opcDecL}:
              pk = peInt
            else:
              pk = peInvalid
            slotKinds[s].add(pk)
          for pc in verH .. verB:
            if cached.opcodes[pc] in {opcIncL, opcDecL}:
              let s = cached.getArg1Int(pc).int
              if s in slotKinds: slotKinds[s].add(peInt)
          var mixed: seq[int] = @[]
          for s in loopSlots:
            let kinds = slotKinds[s]
            let seed = kinds[0]
            var hasInt = seed == peInt
            var hasFloat = seed == peFloat
            var bodyFloatOnly = kinds.len > 1
            var bodyInvalid = false
            for k in kinds[1 .. ^1]:
              if k == peInt:
                hasInt = true; bodyFloatOnly = false
              elif k == peFloat:
                hasFloat = true
              elif k == peEither:
                hasInt = true; hasFloat = true; bodyFloatOnly = false
              else:
                bodyInvalid = true; bodyFloatOnly = false
            if bodyInvalid: bodyOk = false; break
            # Existing mixed candidate: valid header encoding with both
            # int and float writes. P2 candidate: tag-capable (peInvalid)
            # header whose body writes are float-only (dynop producers);
            # the preheader entry conversion lands tagged arrivals in
            # the raw encoding the passes assume.
            let isMixed = seed in {peInt, peFloat} and hasInt and hasFloat
            let isP2 = seed == peInvalid and bodyFloatOnly
            if isMixed or isP2:
              mixed.add(s)
            elif seed == peInvalid:
              bodyOk = false; break
          if not bodyOk: break verDecide
          if mixed.len != 1: break verDecide
          let ms = mixed[0]
          verP2FloatOnly = slotKinds[ms][0] == peInvalid
          var hasFloatOp = false
          for pc in verH .. verB:
            let ocb = cached.opcodes[pc]
            if ocb in {opcPushF, opcAddF, opcSubF, opcMultF, opcDivF,
                opcNegF, opcEqF, opcLessF, opcGreaterF}:
              hasFloatOp = true; break
            if ocb == opcDynOp and
                dynopProducerEnc(cached, pc) == peFloat:
              hasFloatOp = true; break
            if ocb == opcCallD:
              let tgt = cached.arg2[pc].int
              let cal = resolveCallTarget(vm, theProc, cached, pc, tgt)
              if cal.tp != nil and cal.tp.kind == pkForeign and
                  intrinsicBridgeFor(cal.tp.name).fn != nil:
                hasFloatOp = true; break
          if not hasFloatOp: break verDecide
          verMixedSlot = ms
          when defined(vancodeJitLog):
            stderr.writeLine("[jit] version approved ", theProc.name,
              " H=", verH, " B=", verB, " mixed=", ms)
          if verP2FloatOnly:
            nversionConvertSlot(jit.a, verMixedSlot,
              cast[pointer](jitVersionConvertSlot), "L" & $bailLblNum)
          ndefLabel(jit.a, labelForTarget[verH])
          let vIntL = "L" & $labelVInt[verH]
          let vFloatL = "L" & $labelVFloat[verH]
          let bailL = "L" & $bailLblNum
          nmethodDispatchOneSlot(jit.a, verMixedSlot, vIntL, vFloatL, bailL)
          if verP2FloatOnly:
            # No VInt pass (float-only producers): route the int-pattern
            # dispatch outcome into the float body. Entry conversion
            # normalized the slot to float bits; a 0.0-bits pattern
            # reads correctly as float there too.
            ndefLabel(jit.a, labelVInt[verH])
            njumpFwd(jit.a, labelVFloat[verH])
            verPasses = @[(verH, verB + 1, 2), (verB + 1, emitEnd, 0)]
          else:
            verPasses = @[(verH, verB + 1, 1), (verH, verB + 1, 2),
              (verB + 1, emitEnd, 0)]
          # Restart at VInt (index 0): the outer inc below moves -1 -> 0.
          verPassIx = -1
        discard
      # D2d P1 per-pass validation for versioned bodies (isolated poison).
      # Single-version passes (verMixedSlot < 0) use the global validation
      # below (continuous state, today's behavior).
      if verMixedSlot >= 0 and verPassIx >= 0:
        # Note: preheader already validated in the decision block above
        # (when verPassIx was 0 and verMixedSlot was still -1); version
        # passes (VInt/VFloat/postloop) validate here with their isolated
        # tables. Postloop index after replacement is 2, VInt 0, VFloat 1.
        # verPassIx here is the just-finished pass index (before inc below
        # moves to the next; for the decision passIx==0 case above with
        # verMixedSlot just set, verPassIx was reset to -1, so this block
        # sees verPassIx==-1 and skips (preheader already validated).
        if verPassIx >= 0 and verPasses[verPassIx].mode in {1, 2} or
            (verPassIx < verPasses.len and verPasses[verPassIx].mode == 0 and
              verPasses[verPassIx].lo == verB + 1):
          if canUnguard and hadUnguarded:
            var passOk = true
            for pd in ungDeps:
              if provFalseWrite.hasKey(pd):
                passOk = false; break
            if passOk and hadFloatDirect:
              for pd in ungFloatDeps:
                if provSlotEnc.getOrDefault(pd, peInvalid) != peFloat:
                  passOk = false; break
            if not passOk:
              when defined(vancodeJitLog):
                stderr.writeLine("[jit] version pass provenance failed mode=", verPasses[verPassIx].mode, " ungDeps=", ungDeps, " ungFloatDeps=", ungFloatDeps)
              jit.a.execBuf.destroy()
              raise newException(RetryGuarded, "version pass provenance failed")
          if hasBackEdge and not forceBox and rawFloatSlots.len > 0 and
              sawRiskyUnknown:
            when defined(vancodeJitLog):
              stderr.writeLine("[jit] version pass risky unknown mode=", verPasses[verPassIx].mode)
            jit.a.execBuf.destroy()
            raise newException(RetryBoxed, "version pass risky unknown")
      inc verPassIx

    # D2c end-of-walk validation (the authority; the forward pass only
    # nominates sites): every slot any unguarded site depends on must
    # never have received a non-raw write anywhere in the emitted region.
    # Combined with the emission-time grant (the operand was raw at that
    # point), this proves the value cannot be a ring index on any lap or
    # path. Any doubt recompiles with guarded lanes; the guarded attempt
    # never emits unguarded sites, so it always validates.
    # D2d P0: float-direct sites additionally require every dep slot's
    # final encoding join to be peFloat (only-float writes, never int or
    # tag-capable). Mixed (Either) or Invalid fails to guarded.
    # D2d P1 versioned loops validate per pass above (isolated poison);
    # the global below runs only for the single-version fast path.
    if verMixedSlot < 0 and canUnguard and hadUnguarded:
      var provOk = true
      for pd in ungDeps:
        if provFalseWrite.hasKey(pd):
          provOk = false
          break
      if provOk and hadFloatDirect:
        for pd in ungFloatDeps:
          if provSlotEnc.getOrDefault(pd, peInvalid) != peFloat:
            provOk = false
            break
      if not provOk:
        when defined(vancodeJitLog):
          stderr.writeLine("[jit] proc ", theProc.name,
            " provenance validation failed")
        jit.a.execBuf.destroy()
        raise newException(RetryGuarded, "provenance validation failed")

    if verMixedSlot < 0 and hasBackEdge and not forceBox and
        rawFloatSlots.len > 0 and sawRiskyUnknown:
      # An unknown-kind generic consumer was emitted while raw floats are
      # in flight: it could observe stale bits at a loop top. Retry with
      # today's boxing (the boxed attempt never sets the flag, so this
      # terminates after at most one retry).
      jit.a.execBuf.destroy()
      raise newException(RetryBoxed, "unknown-kind consumer with raw floats")

    var codeBuf = nimJitFinish(jit)
    if codeBuf.length == 0:
      when defined(vancodeJitLog):
        stderr.writeLine("[jit] proc ", theProc.name,
          " empty native buffer (stackDepth=", stackDepth, ")")
      codeBuf.destroy()
      return nil
    patchSelfCalls(codeBuf, selfHoles)
    when defined(vancodeJitLog):
      stderr.writeLine("[jit] proc compile ", theProc.name, " ok=true")
    result = publishNimCode(theProc, codeBuf, cached.opcodes, cached,
      opCount, vm, isMain, guardMask)
    # Inlined bodies address remapped locals above the caller's frame:
    # widen the published frame when inlining reserved more.
    if inlineHigh > theProc.jitMaxLocal:
      theProc.jitMaxLocal = inlineHigh
  except DynasmError as e:
    when defined(vancodeJitLog):
      stderr.writeLine "[jit-nim] proc compile failed: ", theProc.name,
        ": ", e.msg
    jit.a.execBuf.destroy()
    return nil

proc hasBinaryRecursiveArith*(cached: CachedOps, selfId: int): bool =
  ## Fib-pattern detector: exactly two *self*-calls plus add+sub.
  ## Routes matching procs to the iterative native fib fast path.
  ## `selfId` is the candidate proc's own id; loop traces pass -1 and
  ## never match (a loop fragment is not a fib, and neither is a proc
  ## merely calling two *other* procs with arithmetic around them).
  if selfId < 0: return false
  if cached == nil or cached.opcodes.len < 10: return false
  let oc = cached.opcodes
  # Collect self-calls; each must be a direct `(local - const)` argument
  # computation: PushL PushI SubI CallD. Anything else (a computed
  # argument, a call through a branch, extra arithmetic around the
  # result) is not the fib shape — bail to exact code.
  var selfCalls: seq[int] = @[]
  for i in 0 ..< oc.len:
    if oc[i] == opcCallD and cached.arg2[i].int == selfId:
      selfCalls.add(i)
  if selfCalls.len != 2: return false
  var consts: seq[int] = @[]
  for ci in selfCalls:
    if ci < 3: return false
    if oc[ci-3] != opcPushL or oc[ci-2] != opcPushI or oc[ci-1] != opcSubI:
      return false
    consts.add(cached.getArg1Int(ci-2).int)
  # The pair must be `(n-1)` and `(n-2)` in either order.
  if not ((consts[0] == 1 and consts[1] == 2) or
          (consts[0] == 2 and consts[1] == 1)):
    return false
  # ... whose sum is stored/returned directly: `callD addI (popL|returnVal)`.
  # A trailing `+ k` / `- k` (or any other consumer) is not fib.
  let lastCall = selfCalls[1]
  if lastCall + 2 >= oc.len: return false
  if oc[lastCall+1] != opcAddI: return false
  if oc[lastCall+2] notin {opcPopL, opcReturnVal}: return false
  var hasAdd = false
  var hasSub = false
  for i in 0 ..< oc.len:
    if oc[i] == opcAddI: hasAdd = true
    if oc[i] == opcSubI: hasSub = true
  result = hasAdd and hasSub

proc fibOpMatches(vm: Vm, theProc: Proc, cached: CachedOps, pos: int,
    callFn: pointer, opId: DynOpId): bool =
  ## One fib-template operator step: either a dynamic host call
  ## resolving to the expected intrinsic bridge (generic operator
  ## spellings or frontend-extension aliases) or the core dynamic
  ## operator opcode with the matching `DynOpId` (gradual frontends
  ## emit `opcDynOp` where older ones emitted the host calls; the
  ## surrounding operand/jump pattern is identical either way).
  if cached.opcodes[pos] == opcDynOp:
    return cached.getArg1Int(pos).int == opId.int
  if cached.opcodes[pos] != opcCallD: return false
  let t = resolveCallTarget(vm, theProc, cached, pos,
    cached.arg2[pos].int)
  if t.tp == nil or t.tp.kind != pkForeign or not t.hasResult or
      t.tp.paramCount != 2:
    return false
  result = intrinsicBridgeFor(t.tp.name).fn == callFn

proc isDynamicFibShape*(vm: Vm, theProc: Proc,
    cached: CachedOps): bool =
  ## Strict syntactic fib detector for *dynamically-typed* bodies (static
  ## `AddI`/`SubI` shapes are owned by `hasBinaryRecursiveArith`): exactly
  ## `return n < 2 ? n : fib(n-1) + fib(n-2)` lowered with dynamic host
  ## calls or core dynamic operators — base compare (`< 2` host / `dopLt`,
  ## or `<= 1` host / `dopLe`), two self-calls with sub-host/`dopSub 1` /
  ## sub-host/`dopSub 2` args in either order, and one add-host/`dopAdd`
  ## combining them, with the false/true branches landing in the else
  ## cleanup and at the return. Anything else fails open (no fast
  ## path). Sound together with the runtime int+range guard at the
  ## call site.
  if theProc == nil or cached == nil: return false
  if theProc.paramCount != 1: return false
  let oc = cached.opcodes
  if oc.len < 15: return false
  when defined(vancodeJitLog):
    var dbg = ""
    for i, o in oc:
      dbg.add " " & $o
      if o == opcCallD:
        let tt = resolveCallTarget(vm, theProc, cached, i,
          cached.arg2[i].int)
        dbg.add "(" & (if tt.tp == nil: "nil" else: tt.tp.name) & ")"
      if o == opcDynOp:
        dbg.add "(" & $DynOpId(cached.getArg1Int(i).int) & ")"
      if o in {opcJumpFwd, opcJumpFwdF, opcJumpFwdT, opcJumpBack}:
        dbg.add "->" & $cached.jumpTargets[i]
    stderr.writeLine("[jit] fibshape cand ", theProc.name, ":", dbg)
  # Optional dead-init prologue (pushX; popL s with s never touched
  # again), mirroring the method JIT's inline check. The scan is bounded
  # by the first return (like the method JIT): the dead epilogue past
  # it may reference anything.
  var cEnd = oc.len
  while cEnd > 0 and oc[cEnd-1] in {opcDiscard, opcNoop}:
    dec cEnd
  var cFirstRet = -1
  for cpc in 0 ..< cEnd:
    if oc[cpc] in {opcReturnVal, opcReturnVoid}:
      cFirstRet = cpc
      break
  var cStart = 0
  block deadInit:
    if oc.len < 2 or oc[0] notin {opcPushS, opcPushI, opcPushF,
        opcPushTrue, opcPushFalse, opcPushNil}:
      break deadInit
    if oc[1] != opcPopL: break deadInit
    let initSlot = cached.getArg1Int(1).int
    for cpc in 2 ..< (if cFirstRet < 0: cEnd else: cFirstRet):
      if oc[cpc] == opcPushL and
          cached.getArg1Int(cpc).int == initSlot:
        break deadInit
      if oc[cpc] in {opcIncL, opcDecL} and
          cached.getArg1Int(cpc).int == initSlot:
        break deadInit
    cStart = 2
  # Cursor over the body; Noops are codegen padding and skipped inline
  # at each step. PushL slots must all be the single param (0).
  var pos = cStart
  # Base: `n < 2` or `n <= 1`; the constant selects
  # the comparator.
  var isLe = false
  block basePush:
    while pos < oc.len and oc[pos] == opcNoop: inc pos
    if pos >= oc.len or oc[pos] != opcPushL or
        cached.getArg1Int(pos).int != 0:
      return false
    inc pos
  block baseConst:
    while pos < oc.len and oc[pos] == opcNoop: inc pos
    if pos >= oc.len or oc[pos] != opcPushI: return false
    let bc = cached.getArg1Int(pos).int
    if bc != 2 and bc != 1: return false
    isLe = bc == 1
    inc pos
  block baseCmp:
    while pos < oc.len and oc[pos] == opcNoop: inc pos
    if pos >= oc.len: return false
    if isLe:
      if not fibOpMatches(vm, theProc, cached, pos,
          cast[pointer](jitCmpLe), dopLe):
        return false
    else:
      if not fibOpMatches(vm, theProc, cached, pos,
          cast[pointer](jitCmpLt), dopLt):
        return false
    inc pos
  # Conditional jump over the true branch, with cleanup discards on
  # both paths. The false branch must land in the else cleanup (the
  # Discard or the recursive PushL right after it); the true branch
  # must land at (or pad to) the return, skipping the whole step.
  block jumpFwdF:
    while pos < oc.len and oc[pos] == opcNoop: inc pos
    if pos >= oc.len or oc[pos] != opcJumpFwdF: return false
  let jFalseTgt = cached.jumpTargets[pos]
  inc pos
  block trueDiscard:
    while pos < oc.len and oc[pos] == opcNoop: inc pos
    if pos >= oc.len or oc[pos] != opcDiscard: return false
    inc pos
  block truePush:
    while pos < oc.len and oc[pos] == opcNoop: inc pos
    if pos >= oc.len or oc[pos] != opcPushL or
        cached.getArg1Int(pos).int != 0:
      return false
    inc pos
  block jumpFwd:
    while pos < oc.len and oc[pos] == opcNoop: inc pos
    if pos >= oc.len or oc[pos] != opcJumpFwd: return false
  let jEndTgt = cached.jumpTargets[pos]
  inc pos
  block elseDiscard:
    while pos < oc.len and oc[pos] == opcNoop: inc pos
    if pos >= oc.len or oc[pos] != opcDiscard: return false
    inc pos
  let elseBranchIdx = pos
  # The false branch lands in the else cleanup (that Discard or the
  # recursive PushL right after it).
  if jFalseTgt != elseBranchIdx - 1 and jFalseTgt != elseBranchIdx:
    return false
  # Recursive step: `fib(n-1) + fib(n-2)` in either order.
  var consts: seq[int] = @[]
  for _ in 0 ..< 2:
    block recPush:
      while pos < oc.len and oc[pos] == opcNoop: inc pos
      if pos >= oc.len or oc[pos] != opcPushL or
          cached.getArg1Int(pos).int != 0:
        return false
      inc pos
    block recConst:
      while pos < oc.len and oc[pos] == opcNoop: inc pos
      if pos >= oc.len or oc[pos] != opcPushI: return false
      let cv = cached.getArg1Int(pos).int
      if cv != 1 and cv != 2: return false
      consts.add(cv)
      inc pos
    block recSub:
      while pos < oc.len and oc[pos] == opcNoop: inc pos
      if pos >= oc.len or not fibOpMatches(vm, theProc, cached, pos,
          cast[pointer](jitArithSub), dopSub):
        return false
      inc pos
    block recSelf:
      # Self-call: resolveCallTarget deliberately blanks these, so
      # compare the target proc id directly.
      while pos < oc.len and oc[pos] == opcNoop: inc pos
      if pos >= oc.len or oc[pos] != opcCallD or
          cached.arg2[pos].int != theProc.procId:
        return false
      inc pos
  if not ((consts[0] == 1 and consts[1] == 2) or
      (consts[0] == 2 and consts[1] == 1)):
    return false
  block addCall:
    while pos < oc.len and oc[pos] == opcNoop: inc pos
    if pos >= oc.len or not fibOpMatches(vm, theProc, cached, pos,
        cast[pointer](jitFloatAdd), dopAdd):
      return false
    inc pos
  # The true-branch jump lands at (or pads to) the return; the return
  # must be the first one in the body.
  block retVal:
    while pos < oc.len and oc[pos] == opcNoop: inc pos
    if pos >= oc.len or oc[pos] != opcReturnVal: return false
  if jEndTgt != pos and not (jEndTgt == pos - 1 and oc[pos - 1] == opcNoop):
    return false
  # No other returns may precede it (the template above consumed the
  # whole body, so anything else would already have failed matching).
  when defined(vancodeJitLog):
    stderr.writeLine("[jit] fibshape MATCH ", theProc.name)
  result = true

proc compileRecursiveIterativeNim*(cached: CachedOps): pointer =
  var jit = initNimJit()
  try:
    nfib(jit.a)
    var codeBuf = nimJitFinish(jit)
    if codeBuf.length == 0:
      codeBuf.destroy()
      return nil
    jitTrackCodeBuf(codeBuf.mem, codeBuf.length)
    jitTrackNimBuf(codeBuf)
    result = codeBuf.mem
  except DynasmError as e:
    when defined(vancodeJitLog):
      stderr.writeLine "[jit-nim] fib compile failed: ", e.msg
    jit.a.execBuf.destroy()
    return nil

proc compileTraceNim*(vm: Vm, trace: TraceBuffer): pointer =
  let cached = cast[CachedOps](trace.cached)
  let opCount = trace.pcs.len
  trace.failKind = tfNone
  if opCount == 0:
    trace.failKind = tfShape
    return nil

  if hasBinaryRecursiveArith(cached, trace.selfProcId):
    let fibCode = compileRecursiveIterativeNim(cached)
    if fibCode != nil:
      return fibCode

  var labelForTarget = initTable[int, int]()
  var nextLabel = 2
  let jtTargets = cached.jumpTargets

  # Static diamond completion: a window that took one arm of a statement
  # diamond is missing only the skipped join tail (the recorder appends
  # skipped paths solely for taken branches, so a one-sided window fails
  # the target check below even though both arms compile). Walk straight
  # fall-through ops from the missing target to the rejoin already in
  # the trace, so the window compiles exactly as if the recorder had
  # captured the other arm (same linear type-walk posture, same labels;
  # inserted ops address the same frame).
  # Phi-merge validation (see the emission loop): each completion is a
  # (branch, armB start, rejoin) index triple. The emitter snapshots the
  # branch-point state and requires both arms to leave it unchanged
  # modulo the taken-path condition pop — i.e. the join observes the
  # same depth, kinds and locals on both runtime paths. Statement
  # diamonds satisfy this; anything else (expression arms, divergent
  # local writes, nested control flow in the tail) fails safe (tfShape).
  var completeTriples: seq[(int, int, int)] = @[]
  var insFlags = newSeq[bool](trace.pcs.len)
  block completeDiamonds:
    var rounds = 0
    var progressed = true
    while progressed and rounds < 4:
      progressed = false
      inc rounds
      if trace.pcs.len == 0: break
      let lo = trace.pcs[0]
      let hi = trace.pcs[^1]
      for i, pc in trace.pcs:
        if cached.opcodes[pc] notin {opcJumpFwdF, opcJumpFwdT}: continue
        let tgt = jtTargets[pc]
        if tgt < lo or tgt > hi: continue # loop exit, stays an exit
        var hasTgt = false
        for tp in trace.pcs:
          if tp == tgt: hasTgt = true; break
        if hasTgt: continue
        var walk: seq[int] = @[]
        var w = tgt
        var ok = false
        for _ in 0 ..< 32:
          if w < 0 or w >= cached.opcodes.len: break
          var inPcs = false
          var wInserted = false
          for ti, tp in trace.pcs:
            if tp == w:
              # Rejoining inside another completion's inserted arm would
              # nest diamonds — leave those windows to the recorder.
              if ti < insFlags.len and insFlags[ti]: wInserted = true
              else: inPcs = true
              break
          if wInserted: break
          for wp in walk:
            if wp == w: inPcs = true; break
          if inPcs:
            ok = true
            break
          # Straight fall-through only: any control flow inside the
          # skipped tail needs its own window (nested branch, loop
          # edge, or an exit past the range).
          if cached.opcodes[w] in {opcJumpFwd, opcJumpFwdF, opcJumpFwdT,
              opcJumpBack, opcReturnVal, opcReturnVoid, opcHalt}: break
          walk.add(w)
          inc w
        if not ok or walk.len == 0: continue
        # Insert in execution order: right before the rejoin point, which
        # must follow the branch (a backward rejoin is a loop, not a
        # diamond — leave it to the recorder). The rejoin itself must
        # not sit inside a previous insertion either.
        var atPos = -1
        for j, tp in trace.pcs:
          if tp == w: atPos = j; break
        if atPos < 0 or atPos <= i: continue
        if atPos < insFlags.len and insFlags[atPos]: continue
        var k = 0
        for wp in walk:
          trace.pcs.insert(wp, atPos + k)
          insFlags.insert(true, atPos + k)
          inc k
        # Shift previously recorded triples past the insertion.
        for t in completeTriples.mitems:
          if t[0] >= atPos: t[0] += k
          if t[1] >= atPos: t[1] += k
          if t[2] >= atPos: t[2] += k
        completeTriples.add((i, atPos, atPos + k))
        progressed = true
        break

  # Natural-diamond triples: branches whose taken path was RECORDED (so
  # the target is present) with the skipped fall-through path appended
  # right after the branch by the recorder: [B, fall..., taken...,
  # rejoin...]. Unlike completed diamonds these need no insertion — but
  # the linear walk conflates the arms (the taken Discard pops fall
  # residue instead of the condition), and a stale walk kind can
  # mis-decode live values in slow bridges (e.g. float bits boxed as
  # int). Validate like completed diamonds: save the fall end, restart
  # at the branch state, compare at the rejoin. Only strict recorder
  # layouts qualify (taken target present, contiguous appended fall,
  # straight-line arms, taken arm starting with the cond-cleanup
  # Discard); anything else keeps today's behavior. Overlaps with
  # completed triples or other natural triples are skipped (nesting
  # keeps today's behavior).
  var naturalTriples: seq[(int, int, int)] = @[]
  block naturalDiamonds:
    if trace.pcs.len == 0: break naturalDiamonds
    let nlo = trace.pcs[0]
    let nhi = trace.pcs[^1]
    for i, pc in trace.pcs:
      if cached.opcodes[pc] notin {opcJumpFwdF, opcJumpFwdT}: continue
      let tgt = jtTargets[pc]
      if tgt < nlo or tgt > nhi: continue  # loop exit, not a diamond
      # Taken arm present? Must sit exactly after the appended fall range.
      let fallLen = tgt - pc - 1
      if fallLen < 1: continue
      if i + fallLen + 1 >= trace.pcs.len: continue
      var layoutOk = true
      for k in 0 ..< fallLen:
        if trace.pcs[i + 1 + k] != pc + 1 + k:
          layoutOk = false; break
      if not layoutOk: continue
      if trace.pcs[i + fallLen + 1] != tgt: continue
      let j = i + fallLen + 1
      # Fall arm straight-line ending in a terminal unconditional jump
      # to the rejoin (genIf always emits it after a branch body).
      let lastFall = tgt - 1
      if cached.opcodes[lastFall] != opcJumpFwd: continue
      let rjnPc = jtTargets[lastFall]
      if rjnPc < nlo or rjnPc > nhi: continue
      for wp in (pc + 1) ..< lastFall:
        if cached.opcodes[wp] in {opcJumpFwd, opcJumpFwdF, opcJumpFwdT,
            opcJumpBack, opcReturnVal, opcReturnVoid, opcHalt}:
          layoutOk = false; break
      if not layoutOk: continue
      # Taken arm: cond-cleanup Discard first, then straight-line to the
      # rejoin (no terminal jump — it falls through).
      if cached.opcodes[tgt] != opcDiscard: continue
      let takeLen = rjnPc - tgt
      if takeLen < 1: continue
      if j + takeLen >= trace.pcs.len: continue
      for k in 0 ..< takeLen:
        if trace.pcs[j + k] != tgt + k:
          layoutOk = false; break
      if not layoutOk: continue
      for k in 0 ..< takeLen:
        if cached.opcodes[tgt + k] in {opcJumpFwd, opcJumpFwdF,
            opcJumpFwdT, opcJumpBack, opcReturnVal, opcReturnVoid,
            opcHalt}:
          layoutOk = false; break
      if not layoutOk: continue
      if trace.pcs[j + takeLen] != rjnPc: continue
      let k = j + takeLen
      var clash = false
      for t in completeTriples:
        if not (k <= t[0] or i >= t[2]): clash = true; break
      if not clash:
        for t in naturalTriples:
          if not (k <= t[0] or i >= t[2]): clash = true; break
      if clash: continue
      naturalTriples.add((i, j, k))

  # Fully-validated window: every in-window conditional branch is the
  # head of a phi-validated diamond (completed or natural), and the
  # window holds no opaque calls. Back-edge guards may then be skipped
  # for slots whose entry kind equals the walk kind (see the guard
  # emission): the walk provably describes every lap, so magnitudes
  # may grow freely (full int64) without tripping a magnitude check.
  # Windows with user calls keep today's guards (a callee is opaque to
  # the linear walk); bridged globals (PushG/PopG) are fine — they never
  # reassign native-frame locals.
  var traceFullyValidated = true
  var traceHasOpaqueCall = false
  block windowValidation:
    if trace.pcs.len == 0: break windowValidation
    let vlo = trace.pcs[0]
    let vhi = trace.pcs[^1]
    for bpc in trace.pcs:
      let boc = cached.opcodes[bpc]
      if boc == opcCallD:
        traceHasOpaqueCall = true
      if boc notin {opcJumpFwdF, opcJumpFwdT}: continue
      let bt = jtTargets[bpc]
      if bt < vlo or bt > vhi: continue  # loop exit, not a diamond
      var covered = false
      for t in completeTriples:
        if trace.pcs[t[0]] == bpc: covered = true; break
      if not covered:
        for t in naturalTriples:
          if trace.pcs[t[0]] == bpc: covered = true; break
      if not covered:
        traceFullyValidated = false
        break
    if traceHasOpaqueCall:
      traceFullyValidated = false

  for pc in trace.pcs:
    let oc = cached.opcodes[pc]
    if oc in {opcJumpFwd, opcJumpFwdF, opcJumpFwdT}:
      let target = jtTargets[pc]
      if target >= 0 and target in trace.pcs and target notin labelForTarget:
        labelForTarget[target] = nextLabel
        inc nextLabel
    elif oc == opcJumpBack and trace.anchorPc >= 0:
      let target = jtTargets[pc]
      if target >= 0 and target in trace.pcs and target notin labelForTarget:
        labelForTarget[target] = nextLabel
        inc nextLabel

  var numJBack = 0
  for p in trace.pcs:
    if cached.opcodes[p] == opcJumpBack: inc numJBack
  if numJBack > 1:
    trace.failKind = tfShape
    return nil

  # Reject traces where a conditional forward jump has its target inside the
  # recorded Pc range but the Pc immediately after the jump (the discard that
  # cleans up the pushed-back condition on the true path) is NOT in the trace.
  let minPc = trace.pcs[0]
  let maxPc = trace.pcs[^1]
  block checkForwardJumps:
    for pc in trace.pcs:
      let oc = cached.opcodes[pc]
      if oc in {opcJumpFwdF, opcJumpFwdT}:
        let tgt = jtTargets[pc]
        if tgt >= minPc and tgt <= maxPc:
          block targetCheck:
            for tp in trace.pcs:
              if tp == tgt: break targetCheck
            trace.failKind = tfShape
            return nil
          block nextPcCheck:
            for tp in trace.pcs:
              if tp == pc + 1: break nextPcCheck
            trace.failKind = tfShape
            return nil

  # Loop-carried global hoisting (see TraceBuffer.hoistedGlobals): names
  # both read and written in a loop trace get hidden frame slots past
  # numLocals. Whole-proc traces (anchorPc < 0) never hoist. Calls do
  # not block hoisting up front: any callD that emits a generic bridge
  # (user code, which may observe the live table) retries the whole
  # compile unhoisted at emission time, while lane/intrinsic-lowered
  # foreign calls provably never touch script globals (ForeignProc
  # ABI passes only args; no in-tree foreign host accesses scope —
  # a future scope-touching host must opt out here). Every write site
  # must provably store the recorded kind — verified during emission
  # below (a mismatch retries unhoisted, so a mixed-type loop keeps
  # its exact bridged code instead of failing).
  var hoistNames: seq[string] = @[]
  if trace.anchorPc >= 0:
    let hCh = cast[Chunk](trace.chunk)
    var gRead: seq[string] = @[]
    var gWrote: seq[string] = @[]
    for hpc in trace.pcs:
      case cached.opcodes[hpc]
      of opcPushG:
        let hn = cached.getArg1Str(hpc, hCh)
        if hn notin gRead: gRead.add(hn)
      of opcPopG:
        let hn = cached.getArg1Str(hpc, hCh)
        if hn notin gWrote: gWrote.add(hn)
      of opcCallD:
        # Globals an inlined leaf callee touches hoist too: the
        # inline emission below consults hoistSlot for its
        # PushG/PopG sites. If the call ends up bridged instead,
        # the generic-bridge hoist bailout retries unhoisted.
        let hCal = resolveCallTargetTrace(vm, trace, cached, hpc,
          cached.arg2[hpc].int)
        if hCal.tp != nil and hCal.tp.kind == pkNative and
            hCal.tp.chunk != nil:
          let cCh = vm.getCachedOps(hCal.tp.chunk)
          if cCh != nil:
            for cpc2 in 0 ..< cCh.opcodes.len:
              case cCh.opcodes[cpc2]
              of opcPushG:
                let hn = cCh.getArg1Str(cpc2, hCal.tp.chunk)
                if hn notin gRead: gRead.add(hn)
              of opcPopG:
                let hn = cCh.getArg1Str(cpc2, hCal.tp.chunk)
                if hn notin gWrote: gWrote.add(hn)
              else: discard
      else: discard
    for hn in gWrote:
      if hn in gRead: hoistNames.add(hn)
  # Kind per hoisted global sampled at compile start (steady state):
  # int or float only; anything else (missing, ref, nil) drops the
  # name back to exact bridged globals. Verified against every pop at
  # emission and re-validated at every trace entry.
  var hoistKinds = initTable[string, int32]()
  if hoistNames.len > 0:
    var kept: seq[string] = @[]
    for hn in hoistNames:
      let gv = vm.globals.getOrDefault(hn, nil)
      if gv != nil and gv.typeId == tyInt:
        hoistKinds[hn] = tyInt.int32
        kept.add(hn)
      elif gv != nil and gv.typeId == tyFloat:
        hoistKinds[hn] = tyFloat.int32
        kept.add(hn)
    hoistNames = kept

  var hoistActive = hoistNames.len > 0
  var hoistSlot = initTable[string, int]()
  # Ring-churn flag: the back-edge tag refresh below is only needed
  # when the loop body can root new ring entries mid-run (calls, string
  # pushes, field/item gets that box, unhoisted global reads of unknown
  # kind). Pure int/bool/float/body loops never invalidate the entry
  # tags, so they skip the per-lap re-root (a bridge call + ARC traffic
  # per ref local per lap).
  var traceMayRoot = false
  let rCh = cast[Chunk](trace.chunk)
  for rpc in trace.pcs:
    case cached.opcodes[rpc]
    of opcCallD:
      # A call roots only if its site can emit a rooting bridge. Pure
      # arithmetic/comparison/math foreign calls lower exclusively to
      # raw lanes or allocation-free intrinsics (both return raw
      # bits/bools, never ring tags — including their slow fallbacks),
      # so they never churn the ring: exempt them and the per-lap
      # tag refresh below disappears. Add/eq/ne keep the
      # flag: their int-lane slow path is the rooting generic bridge.
      # User-proc calls keep it too (a leaf-inline body may still
      # bridge). Anything unresolvable keeps it (fail-open).
      let rtId = cached.arg2[rpc].int
      let rtCal = resolveCallTargetTrace(vm, trace, cached, rpc, rtId)
      if rtCal.tp == nil or rtCal.tp.kind != pkForeign or
          not intrinsicNonRooting(rtCal.tp.name):
        traceMayRoot = true
        break
    of opcPushS, opcGetF, opcSetF, opcGetI, opcSetI, opcGetJ,
        opcGetDyn, opcSetDyn, opcDynOp, opcPatOp:
      traceMayRoot = true
      break
    of opcPushG:
      if cached.getArg1Str(rpc, rCh) notin hoistNames:
        traceMayRoot = true
        break
    else: discard
  # Lap ring compaction for this trace's loop: when the body roots
  # temporaries, the back-edge releases the lap segment instead of
  # retaining intermediates until ring wrap (the refresh below then
  # becomes redundant). The mark is emitted at the back-edge target
  # label (or the prologue label for the fallback jump); only
  # back-edges to that target compact.
  var lapTarget = -1
  for rpc in trace.pcs:
    if cached.opcodes[rpc] == opcJumpBack:
      lapTarget = jtTargets[rpc]
      break
  var lapSite: int32 = -1
  if lapTarget >= 0 and
      (lapTarget in labelForTarget or lapTarget == trace.pcs[0]):
    var lapInitSlots: seq[SimKind] = @[]
    for k in 0 ..< trace.numLocals:
      # entryTypes carry true type ids (strings included); the
      # seeded initLocalKinds collapse non-numeric kinds to any.
      let ek = if k < trace.entryTypes.len:
        trace.entryTypes[k]
      elif k < trace.initLocalKinds.len:
        trace.initLocalKinds[k] else: tyAny.int32
      lapInitSlots.add(if ek in {tyInt.int32, tyBool.int32,
          tyFloat.int32}: skNumK
        elif ek == tyString.int32: skStrK
        else: skUnknownK)
    var lapGlobKinds = initTable[string, SimKind]()
    for gname, gval in vm.globals:
      lapGlobKinds[gname] = if gval != nil and gval.typeId == tyString:
        skStrK
      elif gval != nil and gval.typeId in {tyInt, tyBool, tyFloat}:
        skNumK
      else:
        skUnknownK
    if lapBodyMayRoot(cached, trace.pcs, lapInitSlots,
        proc (cpc: int): LapCallInfo =
          lapCallInfoTrace(vm, trace, cached, cpc),
        cast[Chunk](trace.chunk), lapGlobKinds):
      lapSite = jitAllocLapSite()
  # D2b force-guarded retry flag: persists across attempts (unlike the
  # per-attempt tables above, which reset). Set once when end-of-walk
  # validation fails; the retry emits everything guarded and skips
  # validation, so compilation always terminates.
  var forceGuarded = false
  while true:
    hoistSlot.clear()
    if hoistActive:
      for hi, hn in hoistNames:
        hoistSlot[hn] = trace.numLocals + hi
      trace.hoistedGlobals = hoistNames
      trace.hoistedKinds = newSeq[int32](hoistNames.len)
      for hi, hn in hoistNames:
        trace.hoistedKinds[hi] = hoistKinds[hn]
    else:
      trace.hoistedGlobals = @[]
      trace.hoistedKinds = @[]
    # Inline-leaf scratch region: shared by all inlined call sites in
    # this trace (each site rewrites params before reading, values never
    # carry across sites), sized to the max frame need found below.
    # The base sits past the hoisted region of THIS attempt, so a hoist
    # retry just shifts it down with everything else.
    let inlineBase = trace.numLocals +
      (if hoistActive: hoistNames.len else: 0)
    var inlineMax = 0
    var jit = initNimJit()
    var selfHoles: seq[int] = @[]
    var traceTypeStack: seq[SlotKind] = @[]
    # Seed local types from the recording-time sample (loop-carried values
    # keep steady-state types across laps); unobserved slots stay unknown.
    var traceLocalTypes: seq[SlotKind] = @[]
    for k in trace.initLocalKinds:
      traceLocalTypes.add(kindFromTypeId(k))
    var needRetry = false
    # D2b unguarded-lane proof state (reset per attempt; all inside the
    # retry loop). Unguarded float lanes skip the tag/epoch/resolve
    # prologue, so every value they consume must be provably raw (raw
    # int64 or raw float bits — never a tagged ring index). Proof is by
    # backward scan plus end-of-walk validation, with full guarded retry
    # on any doubt:
    # - `rawLanePcs`: trace positions that emitted allocation-free raw
    #   producers (guarded float lanes, intrinsics, neg/floor). Their
    #   slow paths stay raw (intrinsics) or are unreachable when the
    #   walk proves numeric operands — never a generic bridge.
    # - `addLanePcs`: trace positions that emitted float-add lanes.
    #   Their slow path is the generic bridge (may tag), so the scanner
    #   passes THROUGH them to validate their operands instead of
    #   trusting the result.
    # - `slotPops`: per local slot, the trace positions that pop to it
    #   (hoisted slots are kind-checked at emission instead).
    # - `unguardedSites`: every site emitted unguarded (emitIdx plus
    #   operand count), validated at the end of the walk.
    # - `skippedDiscards`: Discard pcs that emit nothing (jump-target
    #   cleanup and void-call suppression); the scanner treats them as
    #   no-ops, every other Discard aborts it (fail-open).
    # `forceGuarded` (outside the loop so it persists) re-emits
    # everything through the exact guarded paths; the retry never fails
    # validation, so attempts terminate.
    # laneKinds: 0 = raw-producing lane/intrinsic (guarded float lane,
    # floor, cmp/arith intrinsics with raw results), 1 = float-add lane
    # (transparent: its slow path is the generic bridge and may tag).
    var laneKinds = initTable[int, int]()
    var callNargs = initTable[int, int]()
    var skippedDiscards = initTable[int, bool]()
    var slotPops = initTable[int, seq[int]]()
    var unguardedSites: seq[(int, int)] = @[]
    var needGuardedRetry = false
    # D2b backward scanner: resolve the top `need` operand slots of the
    # trace position `siteIdx` to their producers, returning the local
    # frame slots they transitively depend on (hoisted slots are
    # established pure by emission checks plus entry re-validation, so
    # they are accepted without recording). Fails open (`ok=false`) on
    # anything unprovable: jumps and jump targets (control merges),
    # returns, item/field access, tagged producers (unhoisted globals,
    # strings, nil), generic or inlined calls, emitted discards, unknown
    # opcodes, the lookback bound, and any depth anomaly. Raw producers
    # (constants, static int ALU, non-add float lanes and allocation-free
    # intrinsics, neg/floor) terminate the search: they cannot create
    # tags, so their outputs are raw regardless of inputs. Float-add
    # lanes are transparent (their slow path is the generic bridge, so
    # their operands are validated instead); every other callD aborts.
    # PushL of a loop-carried slot other than `targetSlot` aborts (its
    # encoding is whatever the loop left); PushL of the target slot
    # itself is the loop induction hypothesis and is skipped, as are
    # PushL of read-only slots (validated at the end). `skipped` marks
    # natively-emitting Discards to skip (jump-target cleanup and void
    # call suppression both emit nothing).
    template scanRawDeps(siteIdx, need: int): tuple[ok: bool,
        deps: seq[int]] =
      ## Backward scan over trace.pcs (D2b, see proof state above):
      ## resolve the top `need` operand slots of the site at trace
      ## position `siteIdx` to their producers. Returns ok=false
      ## (fail open: emit guarded) on anything unprovable: jumps and
      ## jump targets (control merges), returns, item/field access,
      ## tagged producers (unhoisted globals, strings, nil), generic
      ## or inlined calls, emitted discards, unknown opcodes, and the
      ## lookback bound. Raw producers (constants, static int ALU,
      ## non-add lanes and allocation-free intrinsics, neg/floor)
      ## terminate the search: their outputs are raw by construction,
      ## so inputs need no checking. Float-add lanes are transparent
      ## (their slow path is the generic bridge, so their operands are
      ## validated instead). PushL of a loop-carried slot fails (its
      ## encoding is whatever the loop left); PushL of a read-only
      ## slot records a dependency (entry-checked at the end); hoisted
      ## globals are established pure separately and are accepted
      ## without recording. Skipped discards are native no-ops.
      block scanBody:
        var scanOk = true
        var scanNeed: seq[int] = @[]
        for i in 1 .. need: scanNeed.add(-i)
        var scanDeps: seq[int] = @[]
        var sj = siteIdx - 1
        var sGuard = 0
        while scanNeed.len > 0:
          inc sGuard
          if sGuard > 512 or sj < 0:
            scanOk = false
            break
          let spc = trace.pcs[sj]
          let soc = cached.opcodes[spc]
          if soc in {opcJumpFwd, opcJumpBack, opcJumpFwdF, opcJumpFwdT,
              opcReturnVal, opcReturnVoid, opcHalt} or
              spc in labelForTarget:
            scanOk = false
            break
          case soc
          of opcDiscard:
            # Keyed by trace position (emitIdx), like the emission-side
            # recording.
            if sj in skippedDiscards:
              discard
            else:
              # Emitted discards pop real slots (and underflow-guarded
              # ones emit nothing at all): either way the depth model
              # cannot stay exact, so fail open.
              scanOk = false
              break
          of opcPushI, opcPushTrue, opcPushFalse, opcPushF:
            var si = 0
            while si < scanNeed.len:
              if scanNeed[si] == -1: scanNeed.del(si)
              else: inc si
            for i in 0 ..< scanNeed.len: scanNeed[i] += 1
          of opcPushL:
            if -1 in scanNeed:
              var si = 0
              while si < scanNeed.len:
                if scanNeed[si] == -1: scanNeed.del(si)
                else: inc si
              let sidx = cached.getArg1Int(spc).int
              var sPopped = false
              for q in 0 ..< trace.pcs.len:
                if cached.opcodes[trace.pcs[q]] == opcPopL and
                    cached.getArg1Int(trace.pcs[q]).int == sidx:
                  sPopped = true
                  break
              if sPopped:
                # Loop-carried source: unprovable here, fail open.
                scanOk = false
                break
              scanDeps.add(sidx)
            for i in 0 ..< scanNeed.len: scanNeed[i] += 1
          of opcPushG:
            if -1 in scanNeed:
              var si = 0
              while si < scanNeed.len:
                if scanNeed[si] == -1: scanNeed.del(si)
                else: inc si
              let gnm = cached.getArg1Str(spc, cast[Chunk](trace.chunk))
              if not hoistSlot.hasKey(gnm):
                scanOk = false
                break
              # Hoisted slots are established pure (emission-checked
              # pops plus entry re-check): no dependency recorded.
            for i in 0 ..< scanNeed.len: scanNeed[i] += 1
          of opcPushS, opcPushNil, opcGetI, opcSetI, opcGetF, opcSetF,
              opcGetJ, opcGetDyn, opcSetDyn, opcDynOp, opcPatOp:
            scanOk = false
            break
          of opcPopL, opcPopG:
            for i in 0 ..< scanNeed.len: scanNeed[i] -= 1
          of opcIncL, opcDecL, opcNoop:
            discard
          of opcAddI, opcSubI, opcMultI, opcDivI, opcModI, opcLessI,
              opcGreaterI, opcEqI:
            # Static binary int ALU: raw in, raw out — no tag path
            # exists, so the output is raw regardless of inputs.
            var si = 0
            while si < scanNeed.len:
              if scanNeed[si] == -1: scanNeed.del(si)
              else: inc si
            for i in 0 ..< scanNeed.len: scanNeed[i] += 1 - 2
          of opcNegI, opcInvB:
            var si = 0
            while si < scanNeed.len:
              if scanNeed[si] == -1: scanNeed.del(si)
              else: inc si
          of opcAddF, opcSubF, opcMultF, opcDivF, opcEqF, opcLessF,
              opcGreaterF:
            # Static float ALU in traces lowers through the guarded
            # float lane (raw producers on all paths).
            var si = 0
            while si < scanNeed.len:
              if scanNeed[si] == -1: scanNeed.del(si)
              else: inc si
            for i in 0 ..< scanNeed.len: scanNeed[i] += 1 - 2
          of opcNegF:
            var si = 0
            while si < scanNeed.len:
              if scanNeed[si] == -1: scanNeed.del(si)
              else: inc si
          of opcCallD:
            if sj in laneKinds and laneKinds[sj] == 0:
              # Raw lane/intrinsic: output raw by construction.
              var si = 0
              while si < scanNeed.len:
                if scanNeed[si] == -1: scanNeed.del(si)
                else: inc si
              let nA = if sj in callNargs: callNargs[sj] else: 0
              for i in 0 ..< scanNeed.len: scanNeed[i] += 1 - nA
            elif sj in laneKinds:
              # Add lane: transparent (operands validated instead).
              var si = 0
              while si < scanNeed.len:
                if scanNeed[si] == -1: scanNeed.del(si)
                else: inc si
              let nA = if sj in callNargs: callNargs[sj] else: 2
              for i in 0 ..< scanNeed.len: scanNeed[i] += 1 - nA
              for k in 1 .. nA:
                if -k notin scanNeed: scanNeed.add(-k)
            else:
              scanOk = false
              break
          else:
            scanOk = false
            break
          dec sj
        (scanOk, scanDeps)
    template validateUnguarded(): bool =
      ## End-of-walk D2b validation (see proof state above): every
      ## recorded unguarded site must resolve to raw producers, and
      ## every local slot it transitively depends on must hold raw
      ## numerics on every lap (exact entry kind plus raw-producing
      ## pops, verified by backward scan). Hoisted slots are
      ## established separately (emission kind checks plus entry
      ## re-validation) and need no check here. Any doubt returns
      ## false and the whole trace recompiles guarded.
      block validBody:
        var vOk = true
        # Entry kind helper: locals from the recording sample,
        # hoisted from their recorded kinds.
        for (vSite, vArity) in unguardedSites:
          let vScan = scanRawDeps(vSite, vArity)
          if not vScan.ok:
            vOk = false
            break
          for vDep in vScan.deps:
            if vDep >= trace.numLocals:
              # Hoisted: established pure, nothing to do.
              continue
            let vEk = if vDep < trace.initLocalKinds.len:
              trace.initLocalKinds[vDep] else: tyAny.int32
            if vEk != tyInt.int32 and vEk != tyFloat.int32:
              vOk = false
              break
            if vDep in slotPops:
              for vPop in slotPops[vDep]:
                let pScan = scanRawDeps(vPop, 1)
                if not pScan.ok:
                  vOk = false
                  break
                for vPD in pScan.deps:
                  if vPD == vDep:
                    continue
                  if vPD in slotPops:
                    # Loop-carried source: unprovable here.
                    vOk = false
                    break
                  let vPk = if vPD < trace.initLocalKinds.len:
                    trace.initLocalKinds[vPD] else: tyAny.int32
                  if vPk != tyInt.int32 and vPk != tyFloat.int32:
                    vOk = false
                    break
                if not vOk: break
            if not vOk: break
          if not vOk: break
        vOk
    # Phi-merge snapshots for statically completed diamonds, taken at
    # each completion's branch (see completeDiamonds above). Both arms
    # must leave the branch-point state unchanged modulo the taken-path
    # condition pop — i.e. the join observes the same depth, kinds and
    # locals on both runtime paths. Any divergence fails the trace.
    # One-sided expression diamonds (e.g. a ternary whose taken arm was
    # skipped during recording) complete with a value-pushing arm: the
    # fall-through end is the branch state plus one pushed value. Those
    # save the fall end, restart the walk at the branch state (the
    # taken Discard then pops the condition exactly like the
    # interpreter; natively the jump already popped it so the Discard
    # emits nothing), and merge at the rejoin: identical kinds pass
    # through, int/float mixes join as float (every downstream
    # float-kind reader converts raw ints via jitDecodeFloatBits).
    # Anything else fails the trace.
    type MergeSnap = tuple[branch: int, depth: int, kinds: seq[SlotKind],
      locals: seq[SlotKind], rejoin: int, armLen: int,
      armKinds: seq[SlotKind], armLocals: seq[SlotKind], expr: bool]
    var mergeSnaps: seq[MergeSnap] = @[]
    template mergeMatches(sn: MergeSnap): bool =
      ## Join state equals branch state minus the taken-path condition
      ## (same depth, kinds, and locals modulo unknown padding).
      var okM = traceTypeStack.len == sn.depth - 1 and
        traceTypeStack.len == sn.kinds.len - 1 and
        sn.kinds.len == sn.depth
      if okM:
        for i in 0 ..< traceTypeStack.len:
          if traceTypeStack[i] != sn.kinds[i]: okM = false; break
      if okM:
        let nL = max(sn.locals.len, traceLocalTypes.len)
        for i in 0 ..< nL:
          let ka = if i < sn.locals.len: sn.locals[i] else: skUnknown
          let kb = if i < traceLocalTypes.len: traceLocalTypes[i]
            else: skUnknown
          if ka != kb: okM = false; break
      okM
    template exprMatches(sn: MergeSnap): bool =
      ## Fall-through end of a one-sided expression diamond: the branch
      ## state plus exactly one pushed value (the arm result), locals
      ## unchanged. The pushed value kind is checked again against the
      ## taken arm at the rejoin; anything else fails safe.
      var okE = traceTypeStack.len == sn.depth and
        traceTypeStack.len == sn.kinds.len and
        sn.kinds.len == sn.depth
      if okE:
        for i in 0 ..< sn.depth - 1:
          if traceTypeStack[i] != sn.kinds[i]: okE = false; break
      if okE:
        let nL = max(sn.locals.len, traceLocalTypes.len)
        for i in 0 ..< nL:
          let ka = if i < sn.locals.len: sn.locals[i] else: skUnknown
          let kb = if i < traceLocalTypes.len: traceLocalTypes[i]
            else: skUnknown
          if ka != kb: okE = false; break
      okE
    template mergeExprJoin(sn: MergeSnap): bool =
      ## Expression-join rule (restarted diamonds, completed or natural):
      ## the taken arm end must match the saved fall-through end. The
      ## operand stack below the top must be identical; the pushed value
      ## passes through identical, or joins int/float in either order to
      ## float (every downstream float-kind reader converts raw ints via
      ## jitDecodeFloatBits, so both arms stay exact). Locals must match,
      ## except int/float mixes on entry-guarded slots (the back-edge
      ## guard converts temporal flips into side exits, keeping the walk
      ## honest) — those are forced float. Anything else fails the
      ## trace. Mutates the walk kinds on a joined merge. An empty join
      ## stack (statement diamond) skips the top compare.
      var okJ = traceTypeStack.len == sn.armLen and
        traceTypeStack.len == sn.armKinds.len
      if okJ and traceTypeStack.len > 0:
        for i in 0 ..< traceTypeStack.len - 1:
          if traceTypeStack[i] != sn.armKinds[i]: okJ = false; break
      if okJ and traceTypeStack.len > 0:
        let topA = traceTypeStack[^1]
        let topB = sn.armKinds[^1]
        if topA != topB:
          if (topA == skInt and topB == skFloat) or
              (topA == skFloat and topB == skInt):
            traceTypeStack[^1] = skFloat
          else:
            okJ = false
      if okJ:
        let nL = max(sn.armLocals.len, traceLocalTypes.len)
        for i in 0 ..< nL:
          let ka = if i < sn.armLocals.len: sn.armLocals[i]
            else: skUnknown
          let kb = if i < traceLocalTypes.len: traceLocalTypes[i]
            else: skUnknown
          if ka != kb:
            if (ka == skInt and kb == skFloat) or
                (ka == skFloat and kb == skInt):
              if i < trace.initLocalKinds.len and
                  (trace.initLocalKinds[i] == tyInt.int32 or
                   trace.initLocalKinds[i] == tyBool.int32):
                while traceLocalTypes.len <= i:
                  traceLocalTypes.add(skUnknown)
                traceLocalTypes[i] = skFloat
              else:
                okJ = false; break
            else:
              okJ = false; break
      okJ
    block emitOnce:
      try:
        nprologue(jit.a)
        ndefLabel(jit.a, 0)
        # Lap-compaction mark for the fallback back-edge jump (target
        # is the trace start but has no window label of its own).
        if lapSite >= 0 and lapTarget == trace.pcs[0] and
            lapTarget notin labelForTarget:
          nringLapMark(jit.a, cast[pointer](jitRingMarkLap), lapSite)

        var definedLabels: seq[int] = @[]
        # A void CallD consumes its operands natively (like the
        # interpreter's frame truncate) while the interpreter's trailing
        # Discard then pops a live slot below (harmless there: locals
        # regrow on demand). Emitting that Discard natively would pop a
        # live machine slot (or underflow into the saved frame) once per
        # lap, so void calls suppress the immediately following Discard.
        var skipDiscardAt = -1
        # Side-exit stub (back-edge kind guards): defined once per
        # trace after the epilogue; guards jump forward to it.
        var needSideExit = false
        let traceSideLbl = "tgX" & $trace.anchorPc
        for emitIdx, pc in trace.pcs:
          let oc = cached.opcodes[pc]

          # Phi-merge validation for statically completed diamonds.
          # Snapshot at the branch; both the inserted arm's start and
          # the rejoin must show the branch state minus the taken-path
          # condition (statement diamonds) or the expression shape
          # below. Rejoins validate (and pop) before branches push,
          # so adjacent and nested diamonds stack correctly; any
          # disorder or mismatch fails the trace. Natural diamonds
          # (both arms recorded, no insertion) validate through the
          # same snapshots immediately afterwards.
          for (bbi, bnd, rjn) in completeTriples:
            if rjn == emitIdx:
              if mergeSnaps.len == 0 or mergeSnaps[^1].branch != bbi or
                  mergeSnaps[^1].rejoin != rjn:
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
              if mergeSnaps[^1].expr:
                # Restarted expression diamond: join rule with
                # int/float merging (see mergeExprJoin).
                let snE = mergeSnaps.pop()
                if not mergeExprJoin(snE):
                  trace.failKind = tfShape
                  jit.a.execBuf.destroy()
                  return nil
              else:
                if not mergeMatches(mergeSnaps[^1]):
                  trace.failKind = tfShape
                  jit.a.execBuf.destroy()
                  return nil
                discard mergeSnaps.pop()
          for (nbi, nbd, nrn) in naturalTriples:
            if nrn == emitIdx:
              if mergeSnaps.len == 0 or mergeSnaps[^1].branch != nbi or
                  mergeSnaps[^1].rejoin != nrn:
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
              # Natural diamonds always restart (see the bnd hook), so
              # the join rule is the expression one.
              let snN = mergeSnaps.pop()
              if not mergeExprJoin(snN):
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
          for (bbi, bnd, rjn) in completeTriples:
            if bbi == emitIdx:
              mergeSnaps.add((bbi, traceTypeStack.len,
                traceTypeStack[0..^1], traceLocalTypes[0..^1], rjn,
                -1, @[], @[], false))
          for (nbi, nbd, nrn) in naturalTriples:
            if nbi == emitIdx:
              mergeSnaps.add((nbi, traceTypeStack.len,
                traceTypeStack[0..^1], traceLocalTypes[0..^1], nrn,
                -1, @[], @[], true))
          for (bbi, bnd, rjn) in completeTriples:
            if bnd == emitIdx:
              if mergeSnaps.len == 0 or mergeSnaps[^1].branch != bbi or
                  mergeSnaps[^1].rejoin != rjn:
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
              if mergeMatches(mergeSnaps[^1]):
                discard  # statement diamond: the walk continues linearly
              elif exprMatches(mergeSnaps[^1]) and
                  pc in labelForTarget and
                  cached.opcodes[pc] == opcDiscard:
                # One-sided expression diamond (the inserted taken arm
                # starts with the taken-path Discard, which is a jump
                # target so it emits nothing natively): save the
                # fall-through end and restart the walk at the branch
                # state, so the Discard pops the condition exactly like
                # the interpreter. Anything else fails safe.
                var snX = mergeSnaps.pop()
                snX.armLen = traceTypeStack.len
                snX.armKinds = traceTypeStack[0..^1]
                snX.armLocals = traceLocalTypes[0..^1]
                snX.expr = true
                mergeSnaps.add(snX)
                traceTypeStack = snX.kinds[0..^1]
                traceLocalTypes = snX.locals[0..^1]
              else:
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
          for (nbi, nbd, nrn) in naturalTriples:
            if nbd == emitIdx:
              if mergeSnaps.len == 0 or mergeSnaps[^1].branch != nbi or
                  mergeSnaps[^1].rejoin != nrn:
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
              if pc notin labelForTarget or
                  cached.opcodes[pc] != opcDiscard:
                # Structural guarantee from detection (the taken arm
                # starts with the label-silent cond Discard); never
                # silently walk wrong.
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
              # Natural diamond: the walk holds the fall-through end, so
              # always save it and restart at the branch state — the
              # taken Discard then pops the condition exactly like the
              # interpreter (natively the jump already popped it).
              var snN = mergeSnaps.pop()
              snN.armLen = traceTypeStack.len
              snN.armKinds = traceTypeStack[0..^1]
              snN.armLocals = traceLocalTypes[0..^1]
              mergeSnaps.add(snN)
              traceTypeStack = snN.kinds[0..^1]
              traceLocalTypes = snN.locals[0..^1]

          if pc in labelForTarget and labelForTarget[pc] notin definedLabels:
            definedLabels.add(labelForTarget[pc])
            ndefLabel(jit.a, labelForTarget[pc])
            if lapSite >= 0 and pc == lapTarget:
              nringLapMark(jit.a, cast[pointer](jitRingMarkLap), lapSite)

          extendableCase "vmJitNimTraceEmitCase":
            case oc
            of opcPushI:
              npushI(jit.a, cached.getArg1Int(pc).int)
              traceTypeStack.tpush(skInt)
            of opcPushTrue:
              npushTrue(jit.a)
              traceTypeStack.tpush(skBool)
            of opcPushFalse:
              npushFalse(jit.a)
              traceTypeStack.tpush(skBool)
            of opcPushNil:
              npushNil(jit.a, cast[pointer](jitNilTag))
              traceTypeStack.tpush(skRef)
            of opcPushL:
              let tPushIdx = cached.getArg1Int(pc).int
              npushL(jit.a, tPushIdx)
              traceTypeStack.tpush(traceLocalTypes.localKind(tPushIdx))
            of opcPopL:
              let tPopIdx = cached.getArg1Int(pc).int
              npopL(jit.a, tPopIdx)
              # D2b: pop sites define a slot's encoding for later pushes
              # (validated at the end of the walk).
              slotPops.mgetOrPut(tPopIdx, @[]).add(emitIdx)
              while traceLocalTypes.len <= tPopIdx: traceLocalTypes.add(skUnknown)
              traceLocalTypes[tPopIdx] = traceTypeStack.tpop()
            of opcIncL:
              let tIncIdx = cached.getArg1Int(pc).int
              if tIncIdx < traceLocalTypes.len and
                  traceLocalTypes[tIncIdx] == skFloat:
                # Raw inc on a float-bits slot corrupts it (same guard
                # as the method compiler): merged-join floats and other
                # float-kind locals must not take this path.
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
              nincL(jit.a, tIncIdx)
              while traceLocalTypes.len <= tIncIdx: traceLocalTypes.add(skUnknown)
              traceLocalTypes[tIncIdx] = skInt
            of opcDecL:
              let tDecIdx = cached.getArg1Int(pc).int
              if tDecIdx < traceLocalTypes.len and
                  traceLocalTypes[tDecIdx] == skFloat:
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
              ndecL(jit.a, tDecIdx)
              while traceLocalTypes.len <= tDecIdx: traceLocalTypes.add(skUnknown)
              traceLocalTypes[tDecIdx] = skInt
            of opcAddI:
              naddI(jit.a)
              traceTypeStack.tpopN(2)
              traceTypeStack.tpush(skInt)
            of opcSubI:
              nsubI(jit.a)
              traceTypeStack.tpopN(2)
              traceTypeStack.tpush(skInt)
            of opcMultI:
              nmulI(jit.a)
              traceTypeStack.tpopN(2)
              traceTypeStack.tpush(skInt)
            of opcDivI:
              ndivI(jit.a)
              traceTypeStack.tpopN(2)
              traceTypeStack.tpush(skInt)
            of opcModI:
              nmodI(jit.a)
              traceTypeStack.tpopN(2)
              traceTypeStack.tpush(skInt)
            of opcNegI:
              nnegI(jit.a)
              discard traceTypeStack.tpop()
              traceTypeStack.tpush(skInt)
            of opcEqI:
              neqI(jit.a)
              traceTypeStack.tpopN(2)
              traceTypeStack.tpush(skBool)
            of opcLessI:
              nlessI(jit.a)
              traceTypeStack.tpopN(2)
              traceTypeStack.tpush(skBool)
            of opcGreaterI:
              ngreaterI(jit.a)
              traceTypeStack.tpopN(2)
              traceTypeStack.tpush(skBool)
            of opcInvB:
              ninvB(jit.a)
              discard traceTypeStack.tpop()
              traceTypeStack.tpush(skBool)
            of opcGetI:
              let tGetIdxK = traceTypeStack.tpop()
              let tGetArrK = traceTypeStack.tpop()
              traceTypeStack.tpush(skUnknown)
              ngetI(jit.a, jitGetItemSlow,
                tGetArrK.kindToTypeId or (tGetIdxK.kindToTypeId shl 8), pc)
            of opcGetDyn:
              let tGetDynKeyK = traceTypeStack.tpop()
              let tGetDynRecvK = traceTypeStack.tpop()
              traceTypeStack.tpush(skUnknown)
              ngetDyn(jit.a, jitGetDynSlow,
                tGetDynRecvK.kindToTypeId or (tGetDynKeyK.kindToTypeId shl 8), pc,
                cast[pointer](jitBoxByteStr))
            of opcSetI:
              let tSetValK = traceTypeStack.tpop()
              let tSetIdxK = traceTypeStack.tpop()
              let tSetArrK = traceTypeStack.tpop()
              nsetI(jit.a, jitSetItemSlow,
                tSetArrK.kindToTypeId or (tSetIdxK.kindToTypeId shl 8) or
                (tSetValK.kindToTypeId shl 16), pc)
            of opcSetDyn:
              let tSetDynValK = traceTypeStack.tpop()
              let tSetDynKeyK = traceTypeStack.tpop()
              let tSetDynRecvK = traceTypeStack.tpop()
              traceTypeStack.tpush(skUnknown)
              nsetDyn(jit.a, jitSetDynSlow,
                tSetDynRecvK.kindToTypeId or (tSetDynKeyK.kindToTypeId shl 8) or
                (tSetDynValK.kindToTypeId shl 16), pc)
            of opcDynOp:
              let tDynOpId = cached.getArg1Int(pc).int32
              var tDynBK = skInt
              if tDynOpId < dopNeg.int32:
                tDynBK = traceTypeStack.tpop()
              let tDynAK = traceTypeStack.tpop()
              traceTypeStack.tpush(dynOpResultKind(DynOpId(tDynOpId)))
              if tDynOpId == dopAdd.int32 and
                  (tDynAK == skRef or tDynBK == skRef):
                nfloatBinop(jit.a, cast[pointer](jitDynStrAdd),
                  tDynAK.kindToTypeId or (tDynBK.kindToTypeId shl 8))
              elif tDynOpId < dopNeg.int32 and dynIntLaneOp(tDynOpId) and
                  dynIntLaneKindOk(tDynAK.kindToTypeId) and
                  dynIntLaneKindOk(tDynBK.kindToTypeId):
                emitDynOpIntLane(jit.a, tDynOpId,
                  cast[pointer](jitDynOpSlow),
                  tDynAK.kindToTypeId or (tDynBK.kindToTypeId shl 8), pc)
              elif tDynOpId in {dopSub.int32, dopMul.int32, dopDiv.int32,
                  dopLt.int32, dopGt.int32, dopMod.int32}:
                let laneOp = case DynOpId(tDynOpId)
                  of dopSub: 0'i32
                  of dopMul: 1'i32
                  of dopDiv: 2'i32
                  of dopLt: 3'i32
                  of dopMod: 8'i32
                  else: 4'i32
                let laneFn = case DynOpId(tDynOpId)
                  of dopSub: cast[pointer](jitDynOpSub)
                  of dopMul: cast[pointer](jitDynOpMul)
                  of dopDiv: cast[pointer](jitDynOpDiv)
                  of dopLt: cast[pointer](jitDynOpLt)
                  of dopMod: cast[pointer](jitDynOpMod)
                  else: cast[pointer](jitDynOpGt)
                emitDynFloatLane(jit.a, laneOp, laneFn,
                  tDynAK.kindToTypeId or (tDynBK.kindToTypeId shl 8), pc)
              else:
                nDynOp(jit.a, jitDynOpSlow, tDynOpId,
                  tDynAK.kindToTypeId or (tDynBK.kindToTypeId shl 8), pc)
            of opcPatOp:
              let tPatOpId = cached.getArg1Int(pc).int32
              var tPatBK = skInt
              if tPatOpId >= popArrTail.int32:
                tPatBK = traceTypeStack.tpop()
              let tPatAK = traceTypeStack.tpop()
              traceTypeStack.tpush(patOpResultKind(PatOpId(tPatOpId), tPatAK))
              nPatOp(jit.a, jitPatOpSlow, tPatOpId,
                tPatAK.kindToTypeId or (tPatBK.kindToTypeId shl 8), pc)
            of opcGetF:
              let tGetFObjK = traceTypeStack.tpop()
              traceTypeStack.tpush(skUnknown)
              ngetF(jit.a, jitGetFieldSlow, tGetFObjK.kindToTypeId,
                cached.getArg1Int(pc).int, pc)
            of opcSetF:
              let tSetFValK = traceTypeStack.tpop()
              let tSetFObjK = traceTypeStack.tpop()
              nsetF(jit.a, jitSetFieldSlow,
                tSetFObjK.kindToTypeId or (tSetFValK.kindToTypeId shl 8),
                cached.getArg1Int(pc).int, pc)
            of opcPushF:
              npushF(jit.a, cast[int64](cached.getArg1Float(pc)))
              traceTypeStack.tpush(skFloat)
            of opcNegF:
              let tNegFK = traceTypeStack.tpop()
              traceTypeStack.tpush(skFloat)
              callNargs[emitIdx] = 1
              if not forceGuarded and tNegFK == skFloat:
                # D2b: proven float bits — negate the sign bit inline.
                emitRawFloatNeg(jit.a, tyFloat.int32)
                laneKinds[emitIdx] = 0
                unguardedSites.add((emitIdx, 1))
              else:
                nfloatNeg(jit.a, jitFloatNeg, tNegFK.kindToTypeId)
                if tNegFK == skFloat:
                  laneKinds[emitIdx] = 0
            of opcAddF:
              let tAddFBK = traceTypeStack.tpop()
              let tAddFAK = traceTypeStack.tpop()
              traceTypeStack.tpush(skFloat)
              emitDynFloatLane(jit.a, 5, cast[pointer](jitFloatAdd),
                tAddFAK.kindToTypeId or (tAddFBK.kindToTypeId shl 8), pc)
              callNargs[emitIdx] = 2
              laneKinds[emitIdx] = 0
            of opcSubF:
              let tSubFBK = traceTypeStack.tpop()
              let tSubFAK = traceTypeStack.tpop()
              traceTypeStack.tpush(skFloat)
              emitDynFloatLane(jit.a, 0, cast[pointer](jitFloatSub),
                tSubFAK.kindToTypeId or (tSubFBK.kindToTypeId shl 8), pc)
              callNargs[emitIdx] = 2
              laneKinds[emitIdx] = 0
            of opcMultF:
              let tMulFBK = traceTypeStack.tpop()
              let tMulFAK = traceTypeStack.tpop()
              traceTypeStack.tpush(skFloat)
              emitDynFloatLane(jit.a, 1, cast[pointer](jitFloatMul),
                tMulFAK.kindToTypeId or (tMulFBK.kindToTypeId shl 8), pc)
              callNargs[emitIdx] = 2
              laneKinds[emitIdx] = 0
            of opcDivF:
              let tDivFBK = traceTypeStack.tpop()
              let tDivFAK = traceTypeStack.tpop()
              traceTypeStack.tpush(skFloat)
              emitDynFloatLane(jit.a, 2, cast[pointer](jitFloatDiv),
                tDivFAK.kindToTypeId or (tDivFBK.kindToTypeId shl 8), pc)
              callNargs[emitIdx] = 2
              laneKinds[emitIdx] = 0
            of opcEqF:
              let tEqFBK = traceTypeStack.tpop()
              let tEqFAK = traceTypeStack.tpop()
              traceTypeStack.tpush(skBool)
              emitDynFloatLane(jit.a, 6, cast[pointer](jitFloatEq),
                tEqFAK.kindToTypeId or (tEqFBK.kindToTypeId shl 8), pc)
              callNargs[emitIdx] = 2
              laneKinds[emitIdx] = 0
            of opcLessF:
              let tLessFBK = traceTypeStack.tpop()
              let tLessFAK = traceTypeStack.tpop()
              traceTypeStack.tpush(skBool)
              emitDynFloatLane(jit.a, 3, cast[pointer](jitFloatLess),
                tLessFAK.kindToTypeId or (tLessFBK.kindToTypeId shl 8), pc)
              callNargs[emitIdx] = 2
              laneKinds[emitIdx] = 0
            of opcGreaterF:
              let tGreaterFBK = traceTypeStack.tpop()
              let tGreaterFAK = traceTypeStack.tpop()
              traceTypeStack.tpush(skBool)
              emitDynFloatLane(jit.a, 4, cast[pointer](jitFloatGreater),
                tGreaterFAK.kindToTypeId or
                  (tGreaterFBK.kindToTypeId shl 8), pc)
              callNargs[emitIdx] = 2
              laneKinds[emitIdx] = 0
            of opcDiscard:
              if pc == skipDiscardAt:
                # Void-call trailing Discard: already accounted (see above).
                skipDiscardAt = -1
                skippedDiscards[emitIdx] = true
              elif pc in labelForTarget:
                discard traceTypeStack.tpop()  # jump already popped natively
                skippedDiscards[emitIdx] = true
              else:
                # Scope-cleanup discards pop interpreter *local* slots (their
                # values were already consumed into the flat frame by popL);
                # natively only operand slots exist, so pop at most the
                # tracked operand depth. Unconditional pops underflowed the
                # native frame and crashed loops with per-iteration lets.
                let n = cached.getArg1Int(pc).int
                let m = min(n, traceTypeStack.len)
                if m > 0:
                  ndiscard(jit.a, m)
                  traceTypeStack.tpopN(m)
            of opcPushG, opcPopG:
              let ch = cast[Chunk](trace.chunk)
              let gnm = cached.getArg1Str(pc, ch)
              if hoistSlot.hasKey(gnm):
                let hk = kindFromTypeId(hoistKinds[gnm])
                if oc == opcPushG:
                  npushL(jit.a, hoistSlot[gnm])
                  traceTypeStack.tpush(hk)
                else:
                  if traceTypeStack.tpop() != hk:
                    # A write of a different kind into a hoisted slot
                    # breaks the raw-frame invariant the VM relies on
                    # (ints travel raw int64, floats raw bits): drop
                    # hoisting and recompile with plain bridged globals
                    # (retryable — the type sample can differ per
                    # recording window).
                    trace.failKind = tfShape
                    jit.a.execBuf.destroy()
                    needRetry = true
                    break emitOnce
                  npopL(jit.a, hoistSlot[gnm])
              elif oc == opcPushG:
                npushG(jit.a, jitImmortalStr(cached.getArg1Str(pc, ch)),
                  cast[pointer](jitBridgePushG))
                traceTypeStack.tpush(skUnknown)
              else:
                let tPopGKind = traceTypeStack.tpop().kindToTypeId
                npopG(jit.a, jitImmortalStr(cached.getArg1Str(pc, ch)),
                  cast[pointer](jitBridgePopG), tPopGKind)
            of opcPushS:
              let sCh = cast[Chunk](trace.chunk)
              npushS(jit.a, jitImmortalStr(cached.getArg1Str(pc, sCh)),
                cast[pointer](jitBridgePushStr))
              traceTypeStack.tpush(skRef)
            of opcJumpFwd:
              let tgt = jtTargets[pc]
              if tgt >= 0 and tgt in labelForTarget:
                njumpFwd(jit.a, labelForTarget[tgt])
              else:
                discard
            of opcJumpFwdF:
              let tCondK = traceTypeStack.tpop()
              let tgt = jtTargets[pc]
              let tFwdLbl = if tgt >= 0 and tgt in labelForTarget:
                labelForTarget[tgt] else: 1
              # Chained short-circuit re-test (`&&`/`||`): jumping
              # directly to another conditional jump re-tests the same
              # value, so peek instead of popping — popping would make
              # the target test an underflow slot and unbalance the
              # native stack. Anything the peek cannot cover fails safe.
              let tChainF = chainTakeKind(cached, jtTargets, trace.pcs, pc)
              if tChainF == ctkBail:
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
              if tCondK in {skInt, skBool}:
                njumpFwdF(jit.a, tFwdLbl, nil, 0, tChainF == ctkPeek)
              else:
                njumpFwdF(jit.a, tFwdLbl, cast[pointer](jitJumpCond),
                  tCondK.kindToTypeId, tChainF == ctkPeek)
              traceTypeStack.tpush(tCondK)
            of opcJumpFwdT:
              let tCondKT = traceTypeStack.tpop()
              let tgtT = jtTargets[pc]
              let tFwdTLbl = if tgtT >= 0 and tgtT in labelForTarget:
                labelForTarget[tgtT] else: 1
              let tChainT = chainTakeKind(cached, jtTargets, trace.pcs, pc)
              if tChainT == ctkBail:
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
              if tCondKT in {skInt, skBool}:
                njumpFwdT(jit.a, tFwdTLbl, nil, 0, tChainT == ctkPeek)
              else:
                njumpFwdT(jit.a, tFwdTLbl, cast[pointer](jitJumpCond),
                  tCondKT.kindToTypeId, tChainT == ctkPeek)
              traceTypeStack.tpush(tCondKT)
            of opcJumpBack:
              # Native-stack balance: the loop must return the operand
              # stack to zero, or laps accumulate slots (unbounded
              # growth) and the exit teardown pops operands as saved
              # registers (e.g. a void-typed call that still pushes a
              # value). Reject unbalanced loops; recording windows vary,
              # so this stays retryable.
              if traceTypeStack.len != 0:
                trace.failKind = tfShape
                jit.a.execBuf.destroy()
                return nil
              # Snapshot the flow-sensitive walk kinds for the side-exit
              # spill: the entry kinds may no longer decode the live
              # slots if a flip happened (the reason for exiting).
              trace.spillKinds = newSeq[int32](trace.numLocals)
              for sli in 0 ..< trace.numLocals:
                trace.spillKinds[sli] =
                  if sli < traceLocalTypes.len:
                    traceLocalTypes[sli].kindToTypeId
                  else: tyAny.int32
              # Back-edge kind guards (speculative JIT): loop-carried
              # slots must still match the recorded entry kinds every
              # lap. A flip mid-run would run all remaining laps under
              # stale single-pass types, so exit to the interpreter
              # instead (spill + resume at the header). Only int/bool
              # slots are guarded: float handling resolves tags
              # everywhere, and unknown kinds are generic by
              # construction. Hoisted int globals get the same check.
              # Proven slots skip the guard: entry kind == walk kind in
              # a fully validated call-free window means the slot is
              # raw of that kind on every lap, at any magnitude — the
              # magnitude check would trip on legitimate int64 values
              # (e.g. an accumulator past 2^32), so skipping is both
              # faster and more exact. Anything else keeps the guard.
              for gi in 0 ..< trace.numLocals:
                if gi < trace.initLocalKinds.len and
                    (trace.initLocalKinds[gi] == tyInt.int32 or
                     trace.initLocalKinds[gi] == tyBool.int32):
                  var skipGuard = false
                  if traceFullyValidated and not traceHasOpaqueCall and
                      gi < trace.spillKinds.len:
                    if trace.initLocalKinds[gi] == tyInt.int32 and
                        trace.spillKinds[gi] == tyInt.int32:
                      skipGuard = true
                    elif trace.initLocalKinds[gi] == tyBool.int32 and
                        trace.spillKinds[gi] == tyBool.int32:
                      skipGuard = true
                  if skipGuard:
                    when defined(vancodeJitLog):
                      stderr.writeLine("[jit] trace guard skipped slot=",
                        gi)
                  else:
                    ntraceKindGuard(jit.a, gi,
                      trace.initLocalKinds[gi] == tyBool.int32,
                      traceSideLbl, "b" & $pc)
                    needSideExit = true
              for gh in 0 ..< trace.hoistedGlobals.len:
                # Hoisted slots: every PopG site is kind-checked at
                # emission (a mismatch retries unhoisted), so the slot
                # holds the recorded kind on every lap. Int slots keep
                # the magnitude check (skipped like proven locals in a
                # fully validated call-free window); float slots get the
                # genuine-bits guard, which also protects the spill
                # decoder (resolve-first keeps everything else exact).
                let hk = if gh < trace.hoistedKinds.len:
                  trace.hoistedKinds[gh] else: tyInt.int32
                if hk == tyFloat.int32:
                  ntraceKindGuardFloat(jit.a, trace.numLocals + gh,
                    traceSideLbl, "h" & $pc)
                  needSideExit = true
                elif traceFullyValidated and not traceHasOpaqueCall:
                  when defined(vancodeJitLog):
                    stderr.writeLine("[jit] trace guard skipped hoisted=",
                      trace.hoistedGlobals[gh])
                else:
                  ntraceKindGuard(jit.a, trace.numLocals + gh, false,
                    traceSideLbl, "h" & $pc)
                  needSideExit = true
              # Refresh long-lived tagged locals before looping: every host
              # call result consumes a ring slot, so a long trace with churn
              # would wrap the ring and invalidate the entry tags still held
              # in the native frame. Skipped when the body provably roots
              # nothing (traceMayRoot): entry tags then stay live for the
              # whole run and the per-lap bridge + ARC traffic disappears.
              if lapSite >= 0 and jtTargets[pc] == lapTarget:
                # Compact instead of refreshing: releases the lap's
                # ring temporaries (live slot values are collected
                # and re-rooted by the bridge), bounding retention
                # for string-building laps to about a lap of churn.
                nringLapCompact(jit.a, cast[pointer](jitRingCompactLap),
                  lapSite, trace.numLocals)
              elif traceMayRoot:
                for li in 0 ..< trace.numLocals:
                  if li < trace.entryTypes.len and
                      trace.entryTypes[li] notin {tyInt.int32, tyBool.int32,
                        tyFloat.int32}:
                    npushL(jit.a, li)
                    nboxSlot(jit.a, cast[pointer](jitRefreshTag), tyAny.int32)
                    npopL(jit.a, li)
              let tgt = jtTargets[pc]
              if tgt >= 0 and tgt in labelForTarget:
                njumpBack(jit.a, labelForTarget[tgt])
              else:
                njumpBack(jit.a, 0)
            of opcCallD:
              let targetProc = cached.arg2[pc].int
              if targetProc == trace.selfProcId:
                # Whole-proc (function) traces: a direct self-call reuses the
                # operand area as the callee frame, which under-reserves
                # `jitMaxLocal` slots and can stomp live operands when the
                # proc has locals beyond its params. The method compiler owns
                # these procs; reject the trace so this shape stays exact.
                trace.failKind = tfOpcode
                jit.a.execBuf.destroy()
                return nil
              else:
                # Cross-proc call inside a hot loop: same bridge sequence the
                # method compiler uses. The bridge resolves the callee per call
                # and goes direct once the target itself is compiled.
                let callee = resolveCallTargetTrace(vm, trace, cached, pc,
                  targetProc)
                if callee.tp == nil:
                  trace.failKind = tfOpcode
                  jit.a.execBuf.destroy()
                  return nil
                var tCallArgKinds = newSeq[int32](callee.nArgs)
                for k in 0 ..< callee.nArgs:
                  tCallArgKinds[callee.nArgs - 1 - k] =
                    traceTypeStack.tpop().kindToTypeId
                let tCallTypes = jitImmortalTypes(tCallArgKinds)
                # Guarded raw lanes: same contract as the method
                # compiler above — int pairs for `+`/`==`/`!=`, float pairs
                # for `+`/`-`/`*`/`/`/`<`/`>` and `Math.floor`. Placed before
                # the intrinsics so covered sites never emit the per-lap call.
                # All lanes carry x64 and ARM64 backends (in the emitters).
                # The add intrinsic routes float-first (int+int stays int); the float
                # lane records `skFloat` (raw bits never travel under `any`).
                if callee.tp.kind == pkForeign and callee.hasResult and
                    callee.nArgs == 2:
                  if intrinsicBridgeFor(callee.tp.name).fn ==
                      cast[pointer](jitFloatAdd) and
                      dynFloatLaneKindOk(tCallArgKinds[0]) and
                      dynFloatLaneKindOk(tCallArgKinds[1]) and
                      (tCallArgKinds[0] == tyFloat.int32 or
                        tCallArgKinds[1] == tyFloat.int32):
                    callNargs[emitIdx] = 2
                    if not forceGuarded and tCallArgKinds[0] in
                        {tyInt.int32, tyFloat.int32} and
                        tCallArgKinds[1] in {tyInt.int32, tyFloat.int32}:
                      # D2b: operands statically numeric — emit the
                      # unguarded lane (validated at the end of the walk).
                      emitRawFloatLane(jit.a, 5, tCallArgKinds[0],
                        tCallArgKinds[1], pc)
                      laneKinds[emitIdx] = 0
                      unguardedSites.add((emitIdx, 2))
                    else:
                      emitDynAddFloatLane(jit.a, callee.bridgeFn, tCallTypes,
                        callee.procRef, targetProc.int32,
                        tCallArgKinds[0] or (tCallArgKinds[1] shl 8), pc)
                      laneKinds[emitIdx] = 1
                    traceTypeStack.tpush(skFloat)
                    continue
                  if intrinsicBridgeFor(callee.tp.name).fn in
                      [cast[pointer](jitFloatAdd),
                       cast[pointer](jitCmpEq), cast[pointer](jitCmpNe)] and
                      dynIntLaneKindOk(tCallArgKinds[0]) and
                      dynIntLaneKindOk(tCallArgKinds[1]):
                    let dlIntrFn = intrinsicBridgeFor(callee.tp.name).fn
                    let dlCmp = dlIntrFn in [cast[pointer](jitCmpEq),
                      cast[pointer](jitCmpNe)]
                    let dlNe = dlIntrFn == cast[pointer](jitCmpNe)
                    emitDynIntLane(jit.a, dlCmp, dlNe, targetProc.int32,
                      callee.bridgeFn, tCallTypes, callee.procRef,
                      tCallArgKinds[0], tCallArgKinds[1], pc)
                    callNargs[emitIdx] = 2
                    # Int lanes can emit a tagged result on their slow
                    # path (and the eq/ne compare consumes possibly
                    # tagged operands), so they are not raw producers.
                    traceTypeStack.tpush(callee.tp.procResultKind)
                    continue
                  if intrinsicBridgeFor(callee.tp.name).fn in
                      [cast[pointer](jitCmpEq), cast[pointer](jitCmpNe)] and
                      dynFloatLaneKindOk(tCallArgKinds[0]) and
                      dynFloatLaneKindOk(tCallArgKinds[1]) and
                      (tCallArgKinds[0] == tyFloat.int32 or
                        tCallArgKinds[1] == tyFloat.int32):
                    let dlLane = intrinsicLaneFor(callee.tp.name)
                    let dlOp: int32 = dlLane.op
                    let dlFn = dlLane.fn
                    callNargs[emitIdx] = 2
                    if not forceGuarded and tCallArgKinds[0] in
                        {tyInt.int32, tyFloat.int32} and
                        tCallArgKinds[1] in {tyInt.int32, tyFloat.int32}:
                      emitRawFloatLane(jit.a, dlOp, tCallArgKinds[0],
                        tCallArgKinds[1], pc)
                      laneKinds[emitIdx] = 0
                      unguardedSites.add((emitIdx, 2))
                    else:
                      emitDynFloatLane(jit.a, dlOp, dlFn,
                        tCallArgKinds[0] or (tCallArgKinds[1] shl 8), pc)
                      laneKinds[emitIdx] = 0
                    traceTypeStack.tpush(callee.tp.procResultKind)
                    continue
                  if intrinsicLaneFor(callee.tp.name).ok and
                      intrinsicLaneFor(callee.tp.name).op in [0'i32, 1'i32,
                        2'i32, 3'i32, 4'i32] and
                      dynFloatLaneKindOk(tCallArgKinds[0]) and
                      dynFloatLaneKindOk(tCallArgKinds[1]):
                    let dlLane = intrinsicLaneFor(callee.tp.name)
                    let dlOp: int32 = dlLane.op
                    let dlFn = dlLane.fn
                    callNargs[emitIdx] = 2
                    if not forceGuarded and tCallArgKinds[0] in
                        {tyInt.int32, tyFloat.int32} and
                        tCallArgKinds[1] in {tyInt.int32, tyFloat.int32}:
                      emitRawFloatLane(jit.a, dlOp, tCallArgKinds[0],
                        tCallArgKinds[1], pc)
                      laneKinds[emitIdx] = 0
                      unguardedSites.add((emitIdx, 2))
                    else:
                      emitDynFloatLane(jit.a, dlOp, dlFn,
                        tCallArgKinds[0] or (tCallArgKinds[1] shl 8), pc)
                      laneKinds[emitIdx] = 0
                    if dlOp in [3'i32, 4'i32]:
                      traceTypeStack.tpush(skBool)
                    else:
                      traceTypeStack.tpush(skFloat)
                    continue
                # Same allocation-free intrinsics as the method compiler
                # (see intrinsicForCall): a bridged host call per lap
                # costs ~10x an inline float op.
                if callee.tp.kind == pkForeign and callee.hasResult and
                    callee.nArgs == 1 and
                    intrinsicBridgeFor(callee.tp.name).fn ==
                      cast[pointer](jitMathFloor) and
                    tCallArgKinds[0] in {tyInt.int32, tyFloat.int32,
                      tyAny.int32}:
                  callNargs[emitIdx] = 1
                  # D2b-v1 scope: there is no raw floor emitter yet, so
                  # floor stays on the guarded lane (already allocation-
                  # free) and only feeds the bookkeeping.
                  emitDynFloorLane(jit.a, cast[pointer](jitMathFloor),
                    tCallArgKinds[0], pc)
                  laneKinds[emitIdx] = 0
                  traceTypeStack.tpush(skFloat)
                  continue
                if callee.tp.kind == pkForeign and callee.hasResult:
                  let tIntr = intrinsicForCall(callee.tp.name,
                    callee.nArgs, tCallArgKinds)
                  if tIntr.ok:
                    callNargs[emitIdx] = callee.nArgs
                    # D2b: numeric unary/binary intrinsics (neg,
                    # sub/mul/div, cmp/math) are raw producers on
                    # every path — `jitNumCoerce` returns raw double
                    # bits and never a tag. Emit them unguarded when
                    # the operands are statically numeric; negation
                    # gets the dedicated register lane.
                    if not forceGuarded and callee.nArgs == 1 and
                        tIntr.fn == cast[pointer](jitNegNum) and
                        tCallArgKinds[0] in {tyInt.int32, tyFloat.int32}:
                      emitRawFloatNeg(jit.a, tCallArgKinds[0])
                      unguardedSites.add((emitIdx, 1))
                    elif callee.nArgs == 1:
                      nfloatNeg(jit.a, tIntr.fn, tCallArgKinds[0])
                    else:
                      nfloatBinop(jit.a, tIntr.fn,
                        tCallArgKinds[0] or (tCallArgKinds[1] shl 8))
                    laneKinds[emitIdx] = 0
                    traceTypeStack.tpush(tIntr.resKind)
                    continue
                # Inlined leaf user proc (monomorphic inline-cache analog
                # for the single-shape case): a small branch-free native
                # body with no calls of its own emits here instead of
                # bridging per lap — no FillTmpBuf, no foreign dispatch,
                # no Pack. Anything else falls through to the generic
                # bridge below (fail-open: the loop keeps compiling, only
                # this call stays slow). Intrinsic-eligible inner calls
                # inline the same allocation-free way; a ref-typed one
                # falls back to its own bridge inline (never fails the
                # trace). Leaf bodies contain no user calls, so inlining
                # cannot nest or recurse.
                var inlDidInline = false
                if callee.tp != nil and callee.tp.kind == pkNative and
                    callee.tp.chunk != nil and callee.hasResult:
                  let cCached = vm.getCachedOps(callee.tp.chunk)
                  let cOps = cCached.opcodes
                  let cCount = cOps.len
                  if cCount >= 2:
                    var cEnd = cCount
                    while cEnd > 0 and
                        cOps[cEnd-1] in {opcDiscard, opcNoop}:
                      dec cEnd
                    var cFirstRet = -1
                    for cpc in 0 ..< cEnd:
                      if cOps[cpc] in {opcReturnVal, opcReturnVoid}:
                        cFirstRet = cpc
                        break
                    # The body must return a value (its top sits on the
                    # operand stack for the caller); void bodies keep the
                    # generic bridge and its Discard handling.
                    if cFirstRet >= 0 and
                        cOps[cFirstRet] == opcReturnVal:
                      var cStart = 0
                      block inlDeadInit:
                        if cCount < 2 or cOps[0] notin {opcPushS, opcPushI,
                            opcPushF, opcPushTrue, opcPushFalse, opcPushNil}:
                          break inlDeadInit
                        if cOps[1] != opcPopL: break inlDeadInit
                        let initSlot = cCached.getArg1Int(1).int
                        for cpc in 2 ..< cFirstRet:
                          if cOps[cpc] == opcPushL and
                              cCached.getArg1Int(cpc).int == initSlot:
                            break inlDeadInit
                          if cOps[cpc] in {opcIncL, opcDecL} and
                              cCached.getArg1Int(cpc).int == initSlot:
                            break inlDeadInit
                        cStart = 2
                      # Size cap bounds emitted ops (see the method
                      # compiler's inline site).
                      var inlLeafOk = cFirstRet > cStart and
                        cFirstRet - cStart <= maxInlineOps
                      if inlLeafOk:
                        for cpc in cStart ..< cFirstRet:
                          if cOps[cpc] in inlineLeafOps + {opcCallD}:
                            if cOps[cpc] == opcCallD:
                              let ibTgt = resolveCallTarget(vm, callee.tp,
                                cCached, cpc, cCached.arg2[cpc].int)
                              if ibTgt.tp == nil or not ibTgt.hasResult:
                                inlLeafOk = false
                                break
                              # Intrinsic-eligible (pure inline op) or
                              # fast-bridge-eligible (allocation-light
                              # bridge, same as the generic path would
                              # emit). Anything else keeps the bridge.
                              var ibIntr =
                                if ibTgt.tp.kind != pkForeign:
                                  (nil, skUnknown)
                                else:
                                  intrinsicBridgeFor(ibTgt.tp.name)
                              if ibIntr[0] == cast[pointer](jitFloatAdd):
                                ibIntr = (nil, skUnknown)
                              let ibFast = findJitForeignFast(
                                ibTgt.tp.name, ibTgt.nArgs)
                              if ibIntr[0] == nil and ibFast == nil:
                                inlLeafOk = false
                                break
                              if ibIntr[0] != nil:
                                if intrinsicClass(ibTgt.tp.name).arith or
                                    intrinsicClass(ibTgt.tp.name).cmp:
                                  if ibTgt.nArgs != 2:
                                    inlLeafOk = false
                                    break
                                elif intrinsicClass(ibTgt.tp.name).math:
                                  if ibTgt.nArgs != 1:
                                    inlLeafOk = false
                                    break
                                elif intrinsicClass(ibTgt.tp.name).strIdx:
                                  if ibTgt.nArgs != 2:
                                    inlLeafOk = false
                                    break
                                else:
                                  inlLeafOk = false
                                  break
                            continue
                          inlLeafOk = false
                          break
                      if inlLeafOk:
                        # Pop args into the shared inline frame (scratch
                        # past the hoisted region; kinds tracked exactly).
                        for ai in countdown(callee.nArgs - 1, 0):
                          npopL(jit.a, inlineBase + ai)
                        for ai in 0 ..< callee.nArgs:
                          while traceLocalTypes.len <= inlineBase + ai:
                            traceLocalTypes.add(skUnknown)
                          traceLocalTypes[inlineBase + ai] =
                            kindFromTypeId(tCallArgKinds[ai])
                        for cpc in cStart ..< cFirstRet:
                          case cOps[cpc]
                          of opcPushI:
                            npushI(jit.a, cCached.getArg1Int(cpc))
                            traceTypeStack.tpush(skInt)
                          of opcPushTrue:
                            npushTrue(jit.a)
                            traceTypeStack.tpush(skBool)
                          of opcPushFalse:
                            npushFalse(jit.a)
                            traceTypeStack.tpush(skBool)
                          of opcPushNil:
                            npushNil(jit.a, cast[pointer](jitNilTag))
                            traceTypeStack.tpush(skRef)
                          of opcPushS:
                            npushS(jit.a, jitImmortalStr(
                              cCached.getArg1Str(cpc, callee.tp.chunk)),
                              cast[pointer](jitBridgePushStr))
                            traceTypeStack.tpush(skRef)
                          of opcDynOp:
                            let ibOp = cCached.getArg1Int(cpc).int32
                            var ibBK = skInt
                            if ibOp < dopNeg.int32:
                              ibBK = traceTypeStack.tpop()
                            let ibAK = traceTypeStack.tpop()
                            traceTypeStack.tpush(
                              dynOpResultKind(DynOpId(ibOp)))
                            if ibOp < dopNeg.int32 and dynIntLaneOp(ibOp) and
                                dynIntLaneKindOk(ibAK.kindToTypeId) and
                                dynIntLaneKindOk(ibBK.kindToTypeId):
                              emitDynOpIntLane(jit.a, ibOp,
                                cast[pointer](jitDynOpSlow),
                                ibAK.kindToTypeId or
                                (ibBK.kindToTypeId shl 8), cpc, "I" & $pc)
                            elif ibOp in {dopSub.int32, dopMul.int32,
                                dopDiv.int32, dopLt.int32, dopGt.int32,
                                dopMod.int32}:
                              let laneOp = case DynOpId(ibOp)
                                of dopSub: 0'i32
                                of dopMul: 1'i32
                                of dopDiv: 2'i32
                                of dopLt: 3'i32
                                of dopMod: 8'i32
                                else: 4'i32
                              let laneFn = case DynOpId(ibOp)
                                of dopSub: cast[pointer](jitDynOpSub)
                                of dopMul: cast[pointer](jitDynOpMul)
                                of dopDiv: cast[pointer](jitDynOpDiv)
                                of dopLt: cast[pointer](jitDynOpLt)
                                of dopMod: cast[pointer](jitDynOpMod)
                                else: cast[pointer](jitDynOpGt)
                              emitDynFloatLane(jit.a, laneOp, laneFn,
                                ibAK.kindToTypeId or
                                (ibBK.kindToTypeId shl 8), cpc, "I" & $pc)
                            else:
                              nDynOp(jit.a, jitDynOpSlow, ibOp,
                                ibAK.kindToTypeId or
                                (ibBK.kindToTypeId shl 8), cpc)
                          of opcPatOp:
                            let ibOp = cCached.getArg1Int(cpc).int32
                            var ibBK = skInt
                            if ibOp >= popArrTail.int32:
                              ibBK = traceTypeStack.tpop()
                            let ibAK = traceTypeStack.tpop()
                            traceTypeStack.tpush(
                              patOpResultKind(PatOpId(ibOp), ibAK))
                            nPatOp(jit.a, jitPatOpSlow, ibOp,
                              ibAK.kindToTypeId or
                              (ibBK.kindToTypeId shl 8), cpc)
                          of opcPushL:
                            let ibL = cCached.getArg1Int(cpc).int + inlineBase
                            npushL(jit.a, ibL)
                            traceTypeStack.tpush(
                              traceLocalTypes.localKind(ibL))
                          of opcPopL:
                            let ibP = cCached.getArg1Int(cpc).int + inlineBase
                            npopL(jit.a, ibP)
                            while traceLocalTypes.len <= ibP:
                              traceLocalTypes.add(skUnknown)
                            traceLocalTypes[ibP] = traceTypeStack.tpop()
                          of opcIncL:
                            let ibI = cCached.getArg1Int(cpc).int + inlineBase
                            nincL(jit.a, ibI)
                            while traceLocalTypes.len <= ibI:
                              traceLocalTypes.add(skUnknown)
                            traceLocalTypes[ibI] = skInt
                          of opcDecL:
                            let ibD = cCached.getArg1Int(cpc).int + inlineBase
                            ndecL(jit.a, ibD)
                            while traceLocalTypes.len <= ibD:
                              traceLocalTypes.add(skUnknown)
                            traceLocalTypes[ibD] = skInt
                          of opcPushG:
                            let ibGn = cCached.getArg1Str(cpc,
                              callee.tp.chunk)
                            if hoistSlot.hasKey(ibGn):
                              npushL(jit.a, hoistSlot[ibGn])
                              traceTypeStack.tpush(
                                kindFromTypeId(hoistKinds[ibGn]))
                            else:
                              npushG(jit.a, jitImmortalStr(ibGn),
                                cast[pointer](jitBridgePushG))
                              traceTypeStack.tpush(skUnknown)
                          of opcPopG:
                            let ibGn = cCached.getArg1Str(cpc,
                              callee.tp.chunk)
                            if hoistSlot.hasKey(ibGn):
                              # Same kind contract as the trace-level
                              # hoisted PopG: a mismatched write kind
                              # retries the whole compile unhoisted.
                              if traceTypeStack.tpop() !=
                                  kindFromTypeId(hoistKinds[ibGn]):
                                trace.failKind = tfShape
                                jit.a.execBuf.destroy()
                                needRetry = true
                                break emitOnce
                              npopL(jit.a, hoistSlot[ibGn])
                            else:
                              let ibGKind = traceTypeStack.tpop().kindToTypeId
                              npopG(jit.a, jitImmortalStr(ibGn),
                                cast[pointer](jitBridgePopG), ibGKind)
                          of opcAddI:
                            naddI(jit.a)
                            traceTypeStack.tpopN(2)
                            traceTypeStack.tpush(skInt)
                          of opcSubI:
                            nsubI(jit.a)
                            traceTypeStack.tpopN(2)
                            traceTypeStack.tpush(skInt)
                          of opcMultI:
                            nmulI(jit.a)
                            traceTypeStack.tpopN(2)
                            traceTypeStack.tpush(skInt)
                          of opcDivI:
                            ndivI(jit.a)
                            traceTypeStack.tpopN(2)
                            traceTypeStack.tpush(skInt)
                          of opcModI:
                            nmodI(jit.a)
                            traceTypeStack.tpopN(2)
                            traceTypeStack.tpush(skInt)
                          of opcNegI:
                            nnegI(jit.a)
                            discard traceTypeStack.tpop()
                            traceTypeStack.tpush(skInt)
                          of opcEqI:
                            neqI(jit.a)
                            traceTypeStack.tpopN(2)
                            traceTypeStack.tpush(skBool)
                          of opcLessI:
                            nlessI(jit.a)
                            traceTypeStack.tpopN(2)
                            traceTypeStack.tpush(skBool)
                          of opcGreaterI:
                            ngreaterI(jit.a)
                            traceTypeStack.tpopN(2)
                            traceTypeStack.tpush(skBool)
                          of opcInvB:
                            ninvB(jit.a)
                            discard traceTypeStack.tpop()
                            traceTypeStack.tpush(skBool)
                          of opcDiscard:
                            let ibN = cCached.getArg1Int(cpc).int
                            let ibM = min(ibN, traceTypeStack.len)
                            if ibM > 0:
                              ndiscard(jit.a, ibM)
                              traceTypeStack.tpopN(ibM)
                          of opcPushF:
                            npushF(jit.a,
                              cast[int64](cCached.getArg1Float(cpc)))
                            traceTypeStack.tpush(skFloat)
                          of opcNegF:
                            let ibFNK = traceTypeStack.tpop()
                            traceTypeStack.tpush(skFloat)
                            nfloatNeg(jit.a, jitFloatNeg,
                              ibFNK.kindToTypeId)
                          of opcAddF, opcSubF, opcMultF, opcDivF,
                              opcEqF, opcLessF, opcGreaterF:
                            let ibFOp: int32 = case cOps[cpc]
                              of opcAddF: 5
                              of opcSubF: 0
                              of opcMultF: 1
                              of opcDivF: 2
                              of opcEqF: 6
                              of opcLessF: 3
                              else: 4
                            let ibFBFn = case cOps[cpc]
                              of opcAddF: jitFloatAdd
                              of opcSubF: jitFloatSub
                              of opcMultF: jitFloatMul
                              of opcDivF: jitFloatDiv
                              of opcEqF: jitFloatEq
                              of opcLessF: jitFloatLess
                              else: jitFloatGreater
                            let ibFBK = traceTypeStack.tpop()
                            let ibFAK = traceTypeStack.tpop()
                            if cOps[cpc] in {opcEqF, opcLessF, opcGreaterF}:
                              traceTypeStack.tpush(skBool)
                            else:
                              traceTypeStack.tpush(skFloat)
                            emitDynFloatLane(jit.a, ibFOp, ibFBFn,
                              ibFAK.kindToTypeId or
                                (ibFBK.kindToTypeId shl 8), pc, "i" & $cpc)
                          of opcNoop:
                            discard
                          of opcCallD:
                            var ibCal = resolveCallTarget(vm, callee.tp,
                              cCached, cpc, cCached.arg2[cpc].int)
                            if ibCal.tp == nil:
                              jit.a.execBuf.destroy()
                              return nil
                            let ibN = ibCal.nArgs
                            var ibKinds = newSeq[int32](ibN)
                            for ibK in 0 ..< ibN:
                              ibKinds[ibN - 1 - ibK] =
                                traceTypeStack.tpop().kindToTypeId
                            var ibKindOk = true
                            for ibK in ibKinds:
                              if ibK != tyInt.int32 and
                                  ibK != tyBool.int32 and
                                  ibK != tyFloat.int32 and
                                  ibK != tyAny.int32:
                                ibKindOk = false
                            let ibFn = intrinsicBridgeFor(ibCal.tp.name)
                            if not ibKindOk and
                                ibFn.fn == cast[pointer](jitStrCharCodeAt) and
                                ibKinds.len == 2 and
                                ibKinds[0] == tyString.int32 and
                                ibKinds[1] in {tyInt.int32, tyBool.int32,
                                  tyFloat.int32, tyAny.int32}:
                              ibKindOk = true
                            if ibKindOk and ibFn.fn != nil:
                              if ibN == 2 and
                                  intrinsicLaneFor(ibCal.tp.name).ok and
                                  intrinsicLaneFor(ibCal.tp.name).op != 8 and
                                  dynFloatLaneKindOk(ibKinds[0]) and
                                  dynFloatLaneKindOk(ibKinds[1]):
                                let ibOp: int32 =
                                  intrinsicLaneFor(ibCal.tp.name).op
                                emitDynFloatLane(jit.a, ibOp, ibFn.fn,
                                  ibKinds[0] or (ibKinds[1] shl 8), pc,
                                  "i" & $cpc)
                              elif ibN == 2:
                                nfloatBinop(jit.a, ibFn.fn,
                                  ibKinds[0] or (ibKinds[1] shl 8))
                              elif ibFn.fn == cast[pointer](jitMathFloor) and
                                  ibKinds[0] in {tyInt.int32, tyFloat.int32,
                                    tyAny.int32}:
                                emitDynFloorLane(jit.a, ibFn.fn, ibKinds[0],
                                  pc, "i" & $cpc)
                              else:
                                nfloatNeg(jit.a, ibFn.fn, ibKinds[0])
                              traceTypeStack.tpush(ibFn.resKind)
                            else:
                              # Ref-typed operand: exact generic bridge
                              # inline — the trace keeps compiling, only
                              # this inner call stays slow.
                              let ibTypes = jitImmortalTypes(ibKinds)
                              if ibN > 0:
                                emitCallArgsNim(jit.a, ibN)
                                ncallInvokeTyped(jit.a, ibN,
                                  cCached.arg2[cpc].int,
                                  ibCal.bridgeFn, ibTypes, ibCal.procRef)
                                ncallFinish(jit.a, jitCallDropBytes(ibN))
                              else:
                                ncallAlloc(jit.a, 0)
                                ncallInvokeTyped(jit.a, 0,
                                  cCached.arg2[cpc].int,
                                  ibCal.bridgeFn, ibTypes, ibCal.procRef)
                                ncallFinish(jit.a, 0)
                              if ibCal.tp != nil:
                                traceTypeStack.tpush(
                                  ibCal.tp.procResultKind)
                              else:
                                traceTypeStack.tpush(skUnknown)
                          else:
                            # Unreachable when validation is right (every
                            # emitted op passed the leaf gate); fail the
                            # trace instead of dropping an op silently.
                            trace.failKind = tfOpcode
                            jit.a.execBuf.destroy()
                            return nil
                        # Terminal ReturnVal's value and kind sit on top
                        # from the body ops — nothing to emit, and the
                        # frame need is the max over inlined sites.
                        inlineMax = max(inlineMax,
                          maxLocalFor(cCached, callee.tp.paramCount))
                        when defined(vancodeJitLog):
                          stderr.writeLine("[jit] trace inline ",
                            callee.tp.name, " ops=", cFirstRet - cStart)
                        inlDidInline = true
                if inlDidInline:
                  continue
                if not callee.hasResult:
                  # Void call followed by Discard (see above): suppress the
                  # Discard, which has no native analogue.
                  let crossNext = trace.pcs.find(pc) + 1
                  if crossNext < trace.pcs.len and
                      cached.opcodes[trace.pcs[crossNext]] == opcDiscard:
                    skipDiscardAt = trace.pcs[crossNext]
                # Guarded dynamic lanes live before the intrinsic block above
                # (int lanes for `+`/`==`/`!=`, float lanes for `-`/`*`/`/`
                # /`<`/`>`); reaching here means the guards declined, so
                # emit the exact bridge.
                # Hoist bail-out (D2a): a generic bridge call may run
                # user code, which observes the live globals table and
                # would see stale hoisted copies (lane/intrinsic-lowered
                # foreign calls never touch script globals, so only the
                # generic path bails). Retry unhoisted — exact.
                if hoistActive and (callee.tp == nil or
                    callee.tp.kind != pkForeign):
                  trace.failKind = tfShape
                  jit.a.execBuf.destroy()
                  needRetry = true
                  break emitOnce
                # C1 monomorphic direct bridge (same contract as the method
                # compiler): statically no-normalize native callees skip
                # the per-call table lookup, string copy and norm-array
                # zeroing.
                var tGenBridge = callee.bridgeFn
                if callee.tp != nil and callee.tp.kind == pkNative and
                    not callNeedsNormalize(getProcParamKinds(callee.tp),
                      tCallArgKinds):
                  tGenBridge = cast[pointer](jitCallDirectFlatProc)
                if callee.nArgs > 0:
                  emitCallArgsNim(jit.a, callee.nArgs)
                  ncallInvokeTyped(jit.a, callee.nArgs, targetProc,
                    tGenBridge, tCallTypes, callee.procRef)
                  if callee.hasResult:
                    ncallFinish(jit.a, jitCallDropBytes(callee.nArgs))
                  else:
                    ncallFinishVoid(jit.a, jitCallDropBytes(callee.nArgs))
                else:
                  ncallAlloc(jit.a, 0)
                  ncallInvokeTyped(jit.a, 0, targetProc, tGenBridge,
                    tCallTypes, callee.procRef)
                  if callee.hasResult:
                    ncallFinish(jit.a, 0)
                  else:
                    ncallFinishVoid(jit.a, 0)
                if callee.hasResult:
                  traceTypeStack.tpush(callee.tp.procResultKind)
            of opcReturnVal:
              nreturnVal(jit.a)
              discard traceTypeStack.tpop()
            of opcReturnVoid, opcHalt:
              nreturnVoid(jit.a)
            of opcNoop:
              discard
            else:
              trace.failKind = tfOpcode
              jit.a.execBuf.destroy()
              return nil
            discard

        # D2b end-of-walk validation: every unguarded site must resolve
        # to raw producers. Failure destroys the buffer and retries the
        # whole trace guarded (dropping hoisting first when active — a
        # cheaper, still-exact intermediate attempt).
        if not forceGuarded and unguardedSites.len > 0 and
            not validateUnguarded():
          when defined(vancodeJitLog):
            stderr.writeLine("[jit] trace unguarded validation failed")
          trace.failKind = tfShape
          jit.a.execBuf.destroy()
          needGuardedRetry = true
          break emitOnce

        ndefLabel(jit.a, 1)
        ntraceExit(jit.a)
        if needSideExit:
          # Guard-failure landing pad (dead unless a back-edge guard
          # jumps here): record the bailout and tear down. The VM
          # spills the native frame and resumes interpreting at the
          # loop header.
          jit.a.localLabel(traceSideLbl)
          ntraceSideExit(jit.a, cast[pointer](jitTraceSideExitFlag))
        when defined(vancodeJitLog):
          var guardCount = 0
          for gi in 0 ..< trace.numLocals:
            if gi < trace.initLocalKinds.len and
                (trace.initLocalKinds[gi] == tyInt.int32 or
                 trace.initLocalKinds[gi] == tyBool.int32):
              inc guardCount
          stderr.writeLine("[jit] trace guards=", guardCount,
            " kinds=", trace.initLocalKinds)

        var codeBuf = nimJitFinish(jit)
        if codeBuf.length == 0:
          trace.failKind = tfResource
          codeBuf.destroy()
          return nil
        patchSelfCalls(codeBuf, selfHoles)
        jitTrackCodeBuf(codeBuf.mem, codeBuf.length)
        jitTrackNimBuf(codeBuf)
        trace.inlineFrameMax = inlineMax
        when defined(vancodeJitLog):
          var opDump = ""
          for p in trace.pcs: opDump.add " " & $cached.opcodes[p]
          stderr.writeLine("[jit] trace ops:", opDump)
        result = codeBuf.mem
      except DynasmError as e:
        trace.failKind = tfResource
        when defined(vancodeJitLog):
          stderr.writeLine "[jit-nim] trace compile failed: ", e.msg
        jit.a.execBuf.destroy()
        return nil
    if needRetry and hoistActive:
      # A write site did not provably store the recorded kind: recompile
      # the same trace with plain bridged globals instead of failing the
      # loop.
      hoistActive = false
      continue
    if needGuardedRetry and hoistActive:
      # D2b validation failed while hoisting: dropping hoisting first
      # gives the next attempt the best chance (bridged globals stay
      # exact), then guarded as the last resort.
      hoistActive = false
      needGuardedRetry = false
      continue
    if needGuardedRetry and not forceGuarded:
      # D2b: an unguarded site's operands could not be proven raw.
      # Recompile the whole trace through the exact guarded paths (the
      # retry skips unguarded emission and validation, so it always
      # produces code).
      forceGuarded = true
      needGuardedRetry = false
      continue
    return result
