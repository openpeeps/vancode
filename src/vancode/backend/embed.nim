# C embed ABI for the vancode core.
#
# This is the boundary for static and shared library builds. Only opaque
# runtime pointers, 64-bit value encodings, C strings, and integer status
# results cross it. No Nim managed types and no Nim exceptions cross the ABI.
#
# Library hosts must call the generated initialization entry point once
# before creating a runtime. With --nimMainPrefix:vancode that symbol is
# `vancodeNimMain`. C hosts should also call `vancodeNimDestroyGlobals`
# during process shutdown if they use the library from multiple runtimes.

import ../abi/value
import ../abi/types
import ./heap
import ./code
import ./vm
import ./runtime

proc toRuntime(p: pointer): Runtime {.inline.} =
  cast[Runtime](p)

proc fromRuntime(rt: Runtime): pointer {.inline.} =
  cast[pointer](rt)

proc vancodeCreateRuntime*(): pointer {.cdecl, exportc: "vancode_create_runtime", dynlib, raises: [].} =
  ## Create one owned runtime. Returns nil on failure.
  try:
    result = fromRuntime(newRuntime())
  except CatchableError:
    result = nil

proc vancodeDestroyRuntime*(rt: pointer) {.cdecl, exportc: "vancode_destroy_runtime", dynlib, raises: [].} =
  ## Destroy a runtime created by `vancode_create_runtime`.
  if rt == nil:
    return
  try:
    destroyRuntime(toRuntime(rt))
  except CatchableError:
    discard

proc vancodeCollect*(rt: pointer): int64 {.cdecl, exportc: "vancode_collect", dynlib, raises: [].} =
  ## Run one collection and return the number of swept cells, or -1.
  if rt == nil:
    return -1
  try:
    result = int64(collectGarbage(toRuntime(rt)).sweptCells)
  except CatchableError:
    result = -1

proc vancodeHeapBytes*(rt: pointer): int64 {.cdecl, exportc: "vancode_heap_bytes", dynlib, raises: [].} =
  ## Return current allocated heap bytes, or -1 for an invalid runtime.
  if rt == nil:
    return -1
  try:
    result = int64(heapStats(toRuntime(rt)).heapBytes)
  except CatchableError:
    result = -1

proc vancodeStringFromCstr*(rt: pointer, s: cstring): uint64 {.cdecl, exportc: "vancode_string_from_cstr", dynlib, raises: [].} =
  ## Create a Latin-1 byte string cell. Returns 0 on failure. The returned
  ## value is not rooted unless the caller pushes it as a root.
  if rt == nil:
    return 0
  bitsOf(newStringValueZ(toRuntime(rt), s))

proc vancodeStringLength*(v: uint64): int64 {.cdecl, exportc: "vancode_string_length", dynlib, raises: [].} =
  ## Return a string cell length, or -1 when `v` is not a string cell.
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellString:
    return -1
  int64(stringLength(value))

proc vancodeStringByteAt*(v: uint64, idx: int64): cint {.cdecl, exportc: "vancode_string_byte_at", dynlib, raises: [].} =
  ## Return one string byte as an unsigned value, or -1 when invalid.
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellString:
    return -1
  if idx < 0 or idx >= int64(stringLength(value)):
    return -1
  cint(uint8(stringByteAt(value, int(idx))))

proc vancodePushRoot*(rt: pointer, v: uint64): int64 {.cdecl, exportc: "vancode_push_root", dynlib, raises: [].} =
  ## Push an explicit root. Returns the root index, or -1 on failure.
  if rt == nil:
    return -1
  int64(pushRoot(toRuntime(rt), fromBits(v)))

proc vancodePopRoot*(rt: pointer): uint64 {.cdecl, exportc: "vancode_pop_root", dynlib, raises: [].} =
  ## Pop one explicit root. Returns 0 when no root exists.
  if rt == nil:
    return 0
  bitsOf(popRoot(toRuntime(rt)))

proc vancodeMakeInt32*(v: int32): uint64 {.cdecl, exportc: "vancode_make_int32", dynlib, raises: [].} =
  bitsOf(int32Value(v))

proc vancodeMakeDouble*(v: float64): uint64 {.cdecl, exportc: "vancode_make_double", dynlib, raises: [].} =
  bitsOf(doubleValue(v))

proc vancodeIsInt32*(v: uint64): cint {.cdecl, exportc: "vancode_is_int32", dynlib, raises: [].} =
  if isInt32(fromBits(v)): 1 else: 0

proc vancodeIsDouble*(v: uint64): cint {.cdecl, exportc: "vancode_is_double", dynlib, raises: [].} =
  if isDouble(fromBits(v)): 1 else: 0

proc vancodeIsCell*(v: uint64): cint {.cdecl, exportc: "vancode_is_cell", dynlib, raises: [].} =
  if isCell(fromBits(v)): 1 else: 0

proc vancodeAsInt32*(v: uint64): int32 {.cdecl, exportc: "vancode_as_int32", dynlib, raises: [].} =
  let value = fromBits(v)
  if isInt32(value): asInt32(value) else: 0

proc vancodeAsDouble*(v: uint64): float64 {.cdecl, exportc: "vancode_as_double", dynlib, raises: [].} =
  let value = fromBits(v)
  if isDouble(value): asDouble(value) else: 0.0

# Code, function, context, and interpreter embed ABI. Opaque pointers own
# state created through these entry points and must be destroyed through
# the matching destroy functions before the runtime is destroyed.

type
  VancodeInstr = object
    op*: uint16
    dst*: int32
    a*: int32
    b*: int32
    imm*: int64
    key*: uint32
    site*: int32
    flags*: uint32

static:
  assert sizeof(VancodeInstr) == 40
  assert offsetof(VancodeInstr, dst) == 4
  assert offsetof(VancodeInstr, imm) == 16
  assert offsetof(VancodeInstr, key) == 24
  assert offsetof(VancodeInstr, flags) == 32
  assert sizeof(Instr) == sizeof(VancodeInstr)
  assert offsetof(Instr, dst) == offsetof(VancodeInstr, dst)
  assert offsetof(Instr, imm) == offsetof(VancodeInstr, imm)
  assert offsetof(Instr, key) == offsetof(VancodeInstr, key)
  assert offsetof(Instr, flags) == offsetof(VancodeInstr, flags)

proc checkEmbedAlloc(p: pointer) {.inline.} =
  if p == nil:
    assert false
    quit(1)

proc toUnlinked(p: pointer): ptr UnlinkedCode {.inline.} =
  cast[ptr UnlinkedCode](p)

proc toCodeBlock(p: pointer): CodeBlock {.inline.} =
  cast[CodeBlock](p)

proc toContext(p: pointer): ExecContext {.inline.} =
  cast[ExecContext](p)

proc vancodeInternKey*(rt: pointer, s: cstring): uint64 {.cdecl, exportc: "vancode_intern_key", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    result = uint64(uint32(internKeyZ(toRuntime(rt), s)))
  except CatchableError:
    result = 0

proc vancodeEmptyShape*(rt: pointer): uint64 {.cdecl, exportc: "vancode_empty_shape", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    result = uint64(emptyShape(toRuntime(rt)))
  except CatchableError:
    result = 0

proc vancodeTransitionShape*(rt: pointer, parent: uint64, key: uint64): uint64 {.cdecl, exportc: "vancode_transition_shape", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    result = uint64(transitionShape(toRuntime(rt), uint32(parent), KeyId(uint32(key))))
  except CatchableError:
    result = 0

proc vancodeNewObject*(rt: pointer, shapeId: uint64): uint64 {.cdecl, exportc: "vancode_new_object", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    result = bitsOf(newObjectValue(toRuntime(rt), uint32(shapeId)))
  except CatchableError:
    result = 0

proc vancodeObjectAddProperty*(rt: pointer, obj: uint64, key: uint64, value: uint64): uint64 {.cdecl, exportc: "vancode_object_add_property", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    result = bitsOf(objectAddProperty(toRuntime(rt), fromBits(obj), KeyId(uint32(key)), fromBits(value)))
  except CatchableError:
    result = 0

proc vancodeCreateUnlinked*(instrs: ptr UncheckedArray[VancodeInstr],
    count: int64, paramCount: int64, frameSize: int64,
    nameKey: uint64, isAsync: int64 = 0): pointer {.cdecl, exportc: "vancode_create_unlinked", dynlib, raises: [].} =
  ## Copy a C instruction array into owned unlinked code metadata.
  if count < 0 or paramCount < 0 or frameSize < 0:
    return nil
  if count > 0 and instrs == nil:
    return nil
  try:
    var tmp: ptr UncheckedArray[Instr] = nil
    if count > 0:
      let mem = alloc0(int(count) * sizeof(Instr))
      checkEmbedAlloc(mem)
      tmp = cast[ptr UncheckedArray[Instr]](mem)
      for i in 0 ..< int(count):
        tmp[i].op = OpcodeId(instrs[i].op)
        tmp[i].dst = instrs[i].dst
        tmp[i].a = instrs[i].a
        tmp[i].b = instrs[i].b
        tmp[i].imm = instrs[i].imm
        tmp[i].key = KeyId(instrs[i].key)
        tmp[i].site = instrs[i].site
        tmp[i].flags = instrs[i].flags
    result = cast[pointer](newUnlinkedCode(tmp, int(count), int(paramCount),
      int(frameSize), KeyId(uint32(nameKey)), isAsync != 0))
    if tmp != nil:
      dealloc(cast[pointer](tmp))
  except CatchableError:
    result = nil

proc vancodeDestroyUnlinked*(code: pointer) {.cdecl, exportc: "vancode_destroy_unlinked", dynlib, raises: [].} =
  if code == nil:
    return
  try:
    destroyUnlinkedCode(toUnlinked(code))
  except CatchableError:
    discard

proc vancodeCreateCodeBlock*(rt: pointer, id: uint64, unlinked: pointer,
    constants: ptr UncheckedArray[uint64], constantCount: int64): pointer {.cdecl, exportc: "vancode_create_codeblock", dynlib, raises: [].} =
  ## Create and register a code block. Constants are copied and registered
  ## as a GC root range owned by the block.
  if rt == nil or unlinked == nil or constantCount < 0:
    return nil
  if constantCount > 0 and constants == nil:
    return nil
  try:
    var tmp: ptr UncheckedArray[Value] = nil
    if constantCount > 0:
      let mem = alloc0(int(constantCount) * sizeof(Value))
      checkEmbedAlloc(mem)
      tmp = cast[ptr UncheckedArray[Value]](mem)
      for i in 0 ..< int(constantCount):
        tmp[i] = fromBits(constants[i])
    let runtime = toRuntime(rt)
    let cb = newCodeBlock(uint32(id), toUnlinked(unlinked), tmp,
      int(constantCount), runtime)
    discard registerCodeBlockWithRuntime(runtime, cb)
    if tmp != nil:
      dealloc(cast[pointer](tmp))
    result = cast[pointer](cb)
  except CatchableError:
    result = nil

proc vancodeDestroyCodeBlock*(rt: pointer, cb: pointer) {.cdecl, exportc: "vancode_destroy_codeblock", dynlib, raises: [].} =
  if cb == nil:
    return
  try:
    if rt == nil:
      destroyCodeBlock(toCodeBlock(cb))
    else:
      destroyCodeBlock(toCodeBlock(cb), toRuntime(rt))
  except CatchableError:
    discard

proc vancodeCreateModule*(rt: pointer, moduleId: uint64,
    globalCount: int64): cint {.cdecl, exportc: "vancode_create_module",
    dynlib, raises: [].} =
  if rt == nil or globalCount < 0 or globalCount > int64(high(int32)):
    return 0
  try:
    discard ensureRuntimeModule(toRuntime(rt), uint32(moduleId),
      int(globalCount))
    result = 1
  except CatchableError:
    result = 0

proc vancodeModuleGetGlobal*(rt: pointer, moduleId: uint64, idx: int64,
    outValue: ptr uint64): cint {.cdecl,
    exportc: "vancode_module_get_global", dynlib, raises: [].} =
  if rt == nil or outValue == nil or idx < 0 or idx > int64(high(int32)):
    return 0
  let module = findRuntimeModule(toRuntime(rt), uint32(moduleId))
  if module == nil or idx >= int64(module.globalCount):
    return 0
  outValue[] = bitsOf(module.globals[int(idx)])
  1

proc vancodeModuleSetGlobal*(rt: pointer, moduleId: uint64, idx: int64,
    value: uint64): cint {.cdecl, exportc: "vancode_module_set_global",
    dynlib, raises: [].} =
  if rt == nil or idx < 0 or idx > int64(high(int32)):
    return 0
  let module = findRuntimeModule(toRuntime(rt), uint32(moduleId))
  if module == nil or idx >= int64(module.globalCount):
    return 0
  module.globals[int(idx)] = fromBits(value)
  1

proc vancodeModuleNamespace*(rt: pointer, moduleId: uint64): uint64 {.cdecl,
    exportc: "vancode_module_namespace", dynlib, raises: [].} =
  if rt == nil:
    return 0
  let module = findRuntimeModule(toRuntime(rt), uint32(moduleId))
  if module == nil:
    return 0
  bitsOf(moduleNamespace(module))

proc vancodeSetModuleNamespace*(rt: pointer, moduleId: uint64,
    value: uint64): cint {.cdecl, exportc: "vancode_set_module_namespace",
    dynlib, raises: [].} =
  if rt == nil:
    return 0
  let module = findRuntimeModule(toRuntime(rt), uint32(moduleId))
  if module == nil:
    return 0
  setModuleNamespace(module, fromBits(value))
  1

proc vancodeModuleInitState*(rt: pointer, moduleId: uint64): cint {.cdecl,
    exportc: "vancode_module_init_state", dynlib, raises: [].} =
  if rt == nil:
    return -1
  let module = findRuntimeModule(toRuntime(rt), uint32(moduleId))
  if module == nil:
    return -1
  cint(moduleInitState(module))

proc vancodeSetModuleInitState*(rt: pointer, moduleId: uint64,
    state: cint): cint {.cdecl, exportc: "vancode_set_module_init_state",
    dynlib, raises: [].} =
  if rt == nil or state < 0 or state > 255:
    return 0
  let module = findRuntimeModule(toRuntime(rt), uint32(moduleId))
  if module == nil:
    return 0
  setModuleInitState(module, uint8(state))
  1

proc vancodeCreateCodeBlockInModule*(rt: pointer, moduleId: uint64,
    id: uint64, unlinked: pointer, constants: ptr UncheckedArray[uint64],
    constantCount: int64): pointer {.cdecl,
    exportc: "vancode_create_codeblock_in_module", dynlib, raises: [].} =
  ## Create and register a code block bound to an isolated runtime module.
  if rt == nil or unlinked == nil or constantCount < 0:
    return nil
  if constantCount > 0 and constants == nil:
    return nil
  try:
    let runtime = toRuntime(rt)
    let module = findRuntimeModule(runtime, uint32(moduleId))
    if module == nil:
      return nil
    var tmp: ptr UncheckedArray[Value] = nil
    if constantCount > 0:
      let mem = alloc0(int(constantCount) * sizeof(Value))
      checkEmbedAlloc(mem)
      tmp = cast[ptr UncheckedArray[Value]](mem)
      for i in 0 ..< int(constantCount):
        tmp[i] = fromBits(constants[i])
    let cb = newCodeBlock(uint32(id), toUnlinked(unlinked), tmp,
      int(constantCount), runtime, module)
    discard registerCodeBlockWithRuntime(runtime, cb)
    if tmp != nil:
      dealloc(cast[pointer](tmp))
    result = cast[pointer](cb)
  except CatchableError:
    result = nil

proc vancodeFindCodeBlock*(rt: pointer, id: uint64): pointer {.cdecl, exportc: "vancode_find_codeblock", dynlib, raises: [].} =
  if rt == nil:
    return nil
  try:
    result = cast[pointer](findCodeBlock(toRuntime(rt), uint32(id)))
  except CatchableError:
    result = nil

proc vancodeNewFunction*(rt: pointer, cb: pointer, env: uint64): uint64 {.cdecl, exportc: "vancode_new_function", dynlib, raises: [].} =
  if rt == nil or cb == nil:
    return 0
  try:
    result = bitsOf(newFunctionForCode(toRuntime(rt), toCodeBlock(cb), fromBits(env)))
  except CatchableError:
    result = 0

proc vancodeFunctionCodeBlock*(rt: pointer, v: uint64): pointer {.cdecl, exportc: "vancode_function_codeblock", dynlib, raises: [].} =
  if rt == nil:
    return nil
  try:
    result = cast[pointer](codeBlockOfFunction(toRuntime(rt), fromBits(v)))
  except CatchableError:
    result = nil

proc vancodeCreateContext*(rt: pointer, cb: pointer, pc: int32,
    callee: uint64, thisValue: uint64, argc: int32,
    returnPc: int32): pointer {.cdecl, exportc: "vancode_create_context", dynlib, raises: [].} =
  ## Create an execution context and allocate its frame from the code
  ## block frame size. The context owns the frame.
  if rt == nil or cb == nil:
    return nil
  try:
    let runtime = toRuntime(rt)
    let codeBlock = toCodeBlock(cb)
    if codeBlock == nil or codeBlock.unlinked == nil:
      return nil
    let frame = allocFrame(runtime, int(codeBlock.unlinked.frameSize))
    result = cast[pointer](newExecContext(runtime, codeBlock, frame, pc,
      fromBits(callee), fromBits(thisValue), argc, returnPc))
  except CatchableError:
    result = nil

proc vancodeDestroyContext*(ctxPtr: pointer) {.cdecl, exportc: "vancode_destroy_context", dynlib, raises: [].} =
  ## Destroy a context created by `vancode_create_context`, including its
  ## owned frame and any retained child contexts.
  if ctxPtr == nil:
    return
  try:
    let ctx = toContext(ctxPtr)
    let frame = ctx.frame
    let runtime = ctx.rt
    destroyExecContextTree(ctx)
    if frame != nil and runtime != nil:
      freeFrame(runtime, frame)
  except CatchableError:
    discard

proc vancodeRunInterpreter*(ctxPtr: pointer, maxSteps: int64): int32 {.cdecl, exportc: "vancode_run_interpreter", dynlib.} =
  if ctxPtr == nil:
    return runError
  try:
    let limit = if maxSteps > 0: int(maxSteps) else: 1000000
    result = runInterpreter(toContext(ctxPtr), limit)
  except CatchableError:
    result = runError

proc vancodeContextStatus*(ctxPtr: pointer): int32 {.cdecl, exportc: "vancode_context_status", dynlib, raises: [].} =
  if ctxPtr == nil:
    return runError
  toContext(ctxPtr).status

proc vancodeContextThis*(ctxPtr: pointer): uint64 {.cdecl, exportc: "vancode_context_this", dynlib, raises: [].} =
  ## The `this` value of the context's current call (empty bits
  ## outside a call frame).
  if ctxPtr == nil:
    return 0
  bitsOf(toContext(ctxPtr).thisValue)

proc vancodeNewObjectWithPrototype*(rt: pointer,
    protoBits: uint64): uint64 {.cdecl, exportc: "vancode_new_object_with_prototype", dynlib, raises: [].} =
  ## New object whose shape prototype is `protoBits` (a plain object
  ## when the prototype is empty/undefined).
  if rt == nil:
    return 0
  try:
    let r = toRuntime(rt)
    let proto = fromBits(protoBits)
    if isEmpty(proto) or isUndefined(proto):
      bitsOf(newObjectValue(r))
    else:
      bitsOf(newObjectValue(r, shapeWithPrototype(r, emptyShape(r),
        proto)))
  except CatchableError:
    0

proc vancodeNewHostFunction*(rt: pointer, hostCtx: pointer,
    hostFn: pointer): uint64 {.cdecl, exportc: "vancode_new_host_function",
    dynlib, raises: [].} =
  ## Create a callable host-function cell (native addon exports).
  if rt == nil or hostFn == nil:
    return 0
  try:
    result = bitsOf(newHostFunctionValue(toRuntime(rt), hostCtx, hostFn))
  except CatchableError:
    result = 0

proc vancodeSuspendContext*(ctxPtr: pointer, dstSlot: int64): cint {.cdecl, exportc: "vancode_suspend_context", dynlib, raises: [].} =
  ## Park the context at an await point: record the destination
  ## slot and flip the status so the interpreter loop unwinds to
  ## its driver, which preserves the tree for later resumption.
  if ctxPtr == nil:
    return 0
  let ctx = toContext(ctxPtr)
  ctx.awaitDst = int32(dstSlot)
  ctx.status = runSuspended
  1

proc vancodeContextArgc*(ctxPtr: pointer): int64 {.cdecl, exportc: "vancode_context_argc", dynlib, raises: [].} =
  ## Actual argument count of the context's call (for `arguments`).
  if ctxPtr == nil:
    return 0
  int64(toContext(ctxPtr).argc)

proc vancodeFrameCount*(ctxPtr: pointer): int64 {.cdecl, exportc: "vancode_frame_count", dynlib, raises: [].} =
  ## Slot count of the context's frame (0 without a frame).
  if ctxPtr == nil:
    return 0
  let ctx = toContext(ctxPtr)
  if ctx.frame == nil:
    return 0
  int64(ctx.frame.count)

proc vancodeContextAsyncPromise*(ctxPtr: pointer): uint64 {.cdecl, exportc: "vancode_context_async_promise", dynlib, raises: [].} =
  ## The promise-like value minted for an async root context
  ## (empty bits for ordinary contexts).
  if ctxPtr == nil:
    return 0
  bitsOf(toContext(ctxPtr).asyncPromise)

proc vancodeContextPc*(ctxPtr: pointer): int64 {.cdecl, exportc: "vancode_context_pc", dynlib, raises: [].} =
  if ctxPtr == nil:
    return -1
  int64(toContext(ctxPtr).pc)

proc vancodeContextResult*(ctxPtr: pointer): uint64 {.cdecl, exportc: "vancode_context_result", dynlib, raises: [].} =
  if ctxPtr == nil:
    return 0
  bitsOf(toContext(ctxPtr).result)

proc vancodeSetFrameSlot*(ctxPtr: pointer, idx: int64, v: uint64): cint {.cdecl, exportc: "vancode_set_frame_slot", dynlib, raises: [].} =
  if ctxPtr == nil:
    return 0
  let ctx = toContext(ctxPtr)
  if ctx.frame == nil or idx < 0 or idx >= int64(ctx.frame.count):
    return 0
  ctx.frame.slots[int(idx)] = fromBits(v)
  1

proc vancodeFrameSlot*(ctxPtr: pointer, idx: int64): uint64 {.cdecl, exportc: "vancode_frame_slot", dynlib, raises: [].} =
  if ctxPtr == nil:
    return 0
  let ctx = toContext(ctxPtr)
  if ctx.frame == nil or idx < 0 or idx >= int64(ctx.frame.count):
    return 0
  bitsOf(ctx.frame.slots[int(idx)])

proc vancodeSetHookContext*(ctxPtr: pointer, hookCtx: pointer) {.cdecl, exportc: "vancode_set_hook_context", dynlib, raises: [].} =
  ## Set the opaque context passed as the first argument to host and
  ## extension hooks for this execution context.
  if ctxPtr == nil:
    return
  toContext(ctxPtr).hookCtx = hookCtx

proc vancodeSetCallHost*(ctxPtr: pointer, fn: HostCallProc) {.cdecl, exportc: "vancode_set_call_host", dynlib, raises: [].} =
  ## Install the host-call hook for `opCallHost` instructions.
  if ctxPtr == nil:
    return
  toContext(ctxPtr).hooks.callHost = fn

proc vancodeSetExtension*(ctxPtr: pointer, fn: ExtensionProc) {.cdecl, exportc: "vancode_set_extension", dynlib, raises: [].} =
  ## Install the language-extension hook for `opExtension` and for core
  ## operations the interpreter delegates to the adapter.
  if ctxPtr == nil:
    return
  toContext(ctxPtr).hooks.execExtension = fn

# ---------------------------------------------------------------------------
# Full execution, run state, and host-accessor ABI used by FFI hosts.
# ---------------------------------------------------------------------------

proc vancodeCreateRunState*(rt: pointer): pointer {.cdecl, exportc: "vancode_create_run_state", dynlib, raises: [].} =
  if rt == nil:
    return nil
  try:
    result = cast[pointer](newVancodeRunState(toRuntime(rt)))
  except CatchableError:
    result = nil

proc vancodeDestroyRunState*(state: pointer) {.cdecl, exportc: "vancode_destroy_run_state", dynlib, raises: [].} =
  if state == nil:
    return
  try:
    destroyVancodeRunState(cast[VancodeRunState](state))
  except CatchableError:
    discard

proc vancodeSetHostIntrinsic*(state: pointer,
    fn: HostIntrinsicProc) {.cdecl, exportc: "vancode_set_host_intrinsic",
    dynlib, raises: [].} =
  if state == nil:
    return
  try:
    setHostIntrinsic(cast[VancodeRunState](state), fn)
  except CatchableError:
    discard

proc vancodeSetStringAddConcat*(state: pointer, enabled: cint) {.cdecl, exportc: "vancode_set_string_add_concat", dynlib, raises: [].} =
  ## Language policy: treat opAddNumber on two string cells as concatenation.
  if state == nil:
    return
  setStringAddConcat(cast[VancodeRunState](state), enabled != 0)

proc vancodeExecute*(state: pointer, cb: pointer, hookCtx: pointer,
    ext: ExtensionProc, host: HostCallProc, resolve: HostResolveProc,
    outResult: ptr uint64): int32 {.cdecl, exportc: "vancode_execute", dynlib, raises: [].} =
  ## Run a top-level code block with the interpreter and JIT tiers.
  if state == nil or cb == nil:
    return runError
  try:
    let codeBlock = toCodeBlock(cb)
    if codeBlock == nil or codeBlock.unlinked == nil:
      return runError
    let res = executeVancode(cast[VancodeRunState](state), codeBlock,
      int(codeBlock.unlinked.frameSize), ext, host, resolve, hookCtx)
    if outResult != nil:
      outResult[] = bitsOf(res.result)
    result = res.status
  except Exception:
    result = runError

proc vancodeStringFromBytes*(rt: pointer, data: pointer,
    length: int64): uint64 {.cdecl, exportc: "vancode_string_from_bytes", dynlib, raises: [].} =
  if rt == nil or length < 0 or (length > 0 and data == nil):
    return 0
  let p = if length > 0: cast[ptr UncheckedArray[char]](data) else: nil
  bitsOf(newStringValue(toRuntime(rt), p, int(length)))

proc vancodeStringFromUtf16*(rt: pointer, units: pointer,
    length: int64): uint64 {.cdecl, exportc: "vancode_string_from_utf16", dynlib, raises: [].} =
  if rt == nil or length < 0 or (length > 0 and units == nil):
    return 0
  let p = if length > 0: cast[ptr UncheckedArray[uint16]](units) else: nil
  bitsOf(newStringUtf16(toRuntime(rt), p, int(length)))

proc vancodeStringUnitAt*(v: uint64, idx: int64): cint {.cdecl, exportc: "vancode_string_unit_at", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellString:
    return -1
  if idx < 0 or idx >= int64(stringLength(value)):
    return -1
  cint(stringUnitAt(value, int(idx)))

proc vancodeStringEncoding*(v: uint64): cint {.cdecl, exportc: "vancode_string_encoding", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellString:
    return -1
  cint(stringEncoding(value))

proc vancodeStringEquals*(a, b: uint64): cint {.cdecl, exportc: "vancode_string_equals", dynlib, raises: [].} =
  if stringEquals(fromBits(a), fromBits(b)): 1 else: 0

proc vancodeStringConcat*(rt: pointer, a, b: uint64): uint64 {.cdecl, exportc: "vancode_string_concat", dynlib, raises: [].} =
  ## Concatenate two string cells, returning a rope when both are non-empty.
  if rt == nil:
    return 0
  let va = fromBits(a)
  let vb = fromBits(b)
  if not isCell(va) or kindOfCell(va) != cellString or
      not isCell(vb) or kindOfCell(vb) != cellString:
    return 0
  bitsOf(stringConcat(toRuntime(rt), va, vb))

proc vancodeStringFlatten*(rt: pointer, v: uint64): uint64 {.cdecl, exportc: "vancode_string_flatten", dynlib, raises: [].} =
  ## Materialize a rope string into a flat cell and return the flat value.
  if rt == nil:
    return 0
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellString:
    return 0
  bitsOf(flattenString(toRuntime(rt), value))

proc vancodeStringChar*(rt: pointer, unit: int32): uint64 {.cdecl, exportc: "vancode_string_char", dynlib, raises: [].} =
  ## Return a cached one-code-unit string cell.
  if rt == nil or unit < 0 or unit > 0xFFFF:
    return 0
  bitsOf(singleCharString(toRuntime(rt), unit))

proc vancodeStringCharCodeAt*(rt: pointer, v: uint64, idx: int64): cint {.cdecl, exportc: "vancode_string_char_code_at", dynlib, raises: [].} =
  ## Flatten `v` and return the code unit at `idx`, or -1 when out of range.
  if rt == nil:
    return -1
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellString:
    return -1
  if idx < 0 or idx >= int64(stringLength(value)):
    return -1
  let flat = flattenString(toRuntime(rt), value)
  cint(stringUnitAt(flat, int(idx)))

proc vancodeStringCharAt*(rt: pointer, v: uint64, idx: int64): uint64 {.cdecl, exportc: "vancode_string_char_at", dynlib, raises: [].} =
  ## Flatten `v` and return the one-code-unit string at `idx`, or 0 when
  ## out of range.
  if rt == nil:
    return 0
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellString:
    return 0
  if idx < 0 or idx >= int64(stringLength(value)):
    return 0
  let flat = flattenString(toRuntime(rt), value)
  bitsOf(singleCharString(toRuntime(rt), stringUnitAt(flat, int(idx))))

proc vancodeFrameSlots*(ctxPtr: pointer): pointer {.cdecl, exportc: "vancode_frame_slots", dynlib, raises: [].} =
  ## Return the raw slot array of an execution context's frame.
  if ctxPtr == nil:
    return nil
  let ctx = toContext(ctxPtr)
  if ctx.frame == nil or ctx.frame.slots == nil:
    return nil
  cast[pointer](ctx.frame.slots)

proc vancodeNewArray*(rt: pointer, capacity: int64): uint64 {.cdecl, exportc: "vancode_new_array", dynlib, raises: [].} =
  if rt == nil or capacity < 0:
    return 0
  try:
    result = bitsOf(newArrayValue(toRuntime(rt), int(capacity)))
  except CatchableError:
    result = 0

proc vancodeArrayLength*(v: uint64): int64 {.cdecl, exportc: "vancode_array_length", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray:
    return -1
  int64(arrayLength(value))

proc vancodeArrayGet*(v: uint64, idx: int64): uint64 {.cdecl, exportc: "vancode_array_get", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray:
    return 0
  if idx < 0 or idx >= int64(arrayLength(value)):
    return 0
  bitsOf(arrayGet(value, int(idx)))

proc vancodeArraySet*(v: uint64, idx: int64, val: uint64): cint {.cdecl, exportc: "vancode_array_set", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray:
    return 0
  if idx < 0 or idx >= int64(arrayLength(value)):
    return 0
  arraySet(value, int(idx), fromBits(val))
  1

proc vancodeArrayPush*(v: uint64, val: uint64): cint {.cdecl, exportc: "vancode_array_push", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray:
    return 0
  arrayPush(value, fromBits(val))
  1

proc vancodeArrayPop*(v: uint64): uint64 {.cdecl, exportc: "vancode_array_pop", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray:
    return 0
  bitsOf(arrayPop(value))

proc vancodeArraySetLength*(v: uint64, newLen: int64): cint {.cdecl, exportc: "vancode_array_set_length", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray or newLen < 0:
    return 0
  arraySetLength(value, int(newLen))
  1

proc vancodeNewArrayBuffer*(rt: pointer, byteLen: int64): uint64 {.cdecl, exportc: "vancode_new_array_buffer", dynlib, raises: [].} =
  if rt == nil or byteLen < 0:
    return 0
  try:
    result = bitsOf(newArrayBufferValue(toRuntime(rt), int(byteLen)))
  except CatchableError:
    result = 0

proc vancodeNewUint8Array*(rt: pointer, buffer: uint64, byteOffset: int64,
    length: int64, clamped: cint): uint64 {.cdecl, exportc: "vancode_new_uint8_array", dynlib, raises: [].} =
  ## View over an ArrayBuffer cell; 0 when bounds or buffer kind fail.
  if rt == nil or length < 0 or byteOffset < 0:
    return 0
  let buf = fromBits(buffer)
  if not isCell(buf) or kindOfCell(buf) != cellArrayBuffer:
    return 0
  if byteOffset + length > int64(arrayBufferLength(buf)):
    return 0
  try:
    result = bitsOf(newUint8ArrayValue(toRuntime(rt), buf, int(byteOffset),
      int(length), clamped != 0))
  except CatchableError:
    result = 0

proc vancodeNewUint8ArrayFromBytes*(rt: pointer, data: pointer, len: int64,
    clamped: cint): uint64 {.cdecl, exportc: "vancode_new_uint8_array_from_bytes", dynlib, raises: [].} =
  if rt == nil or len < 0 or (len > 0 and data == nil):
    return 0
  try:
    result = bitsOf(newUint8ArrayFromBytes(toRuntime(rt),
      cast[ptr UncheckedArray[byte]](data), int(len), clamped != 0))
  except CatchableError:
    result = 0

proc vancodeArrayBufferLength*(v: uint64): int64 {.cdecl, exportc: "vancode_array_buffer_length", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArrayBuffer:
    return -1
  int64(arrayBufferLength(value))

proc vancodeBytesLength*(v: uint64): int64 {.cdecl, exportc: "vancode_bytes_length", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return -1
  int64(bytesLength(value))

proc vancodeBytesGet*(v: uint64, idx: int64): int64 {.cdecl, exportc: "vancode_bytes_get", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return -1
  if idx < 0 or idx >= int64(bytesLength(value)):
    return -1
  int64(bytesGet(value, int(idx)))

proc vancodeBytesSet*(v: uint64, idx: int64, val: cint): cint {.cdecl, exportc: "vancode_bytes_set", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return 0
  if idx < 0 or idx >= int64(bytesLength(value)):
    return 0
  bytesSet(value, int(idx), uint8(val))
  1

proc vancodeBytesBuffer*(v: uint64): uint64 {.cdecl, exportc: "vancode_bytes_buffer", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return 0
  bitsOf(bytesBuffer(value))

proc vancodeBytesByteOffset*(v: uint64): int64 {.cdecl, exportc: "vancode_bytes_byte_offset", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return -1
  int64(bytesByteOffset(value))

proc vancodeBytesClamped*(v: uint64): cint {.cdecl, exportc: "vancode_bytes_clamped", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return -1
  if bytesClamped(value): 1 else: 0

proc vancodeBytesCopyTo*(v: uint64, dst: pointer, len: int64): cint {.cdecl, exportc: "vancode_bytes_copy_to", dynlib, raises: [].} =
  ## Copy the view's bytes into caller storage (`len` must equal the
  ## view length).
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return 0
  if len < 0 or len != int64(bytesLength(value)) or
      (len > 0 and dst == nil):
    return 0
  if len > 0:
    copyMem(dst, cast[pointer](bytesDataPtr(value)), len)
  1

proc vancodeBytesCopyFrom*(v: uint64, src: pointer, len: int64): cint {.cdecl, exportc: "vancode_bytes_copy_from", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return 0
  if len < 0 or len != int64(bytesLength(value)) or
      (len > 0 and src == nil):
    return 0
  if len > 0:
    copyMem(cast[pointer](bytesDataPtr(value)), src, len)
  1

proc vancodeNewRegExp*(rt: pointer, pattern: uint64,
    flags: cint): uint64 {.cdecl, exportc: "vancode_new_regexp", dynlib, raises: [].} =
  if rt == nil:
    return 0
  let pat = fromBits(pattern)
  if not isCell(pat) or kindOfCell(pat) != cellString:
    return 0
  try:
    result = bitsOf(newRegExpValue(toRuntime(rt), pat, uint8(flags)))
  except CatchableError:
    result = 0

proc vancodeRegexPattern*(v: uint64): uint64 {.cdecl, exportc: "vancode_regex_pattern", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellRegExp:
    return 0
  bitsOf(regexPattern(value))

proc vancodeRegexFlags*(v: uint64): int64 {.cdecl, exportc: "vancode_regex_flags", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellRegExp:
    return -1
  int64(regexFlags(value))

proc vancodeRegexLastIndex*(v: uint64): int64 {.cdecl, exportc: "vancode_regex_last_index", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellRegExp:
    return -1
  regexLastIndex(value)

proc vancodeSetRegexLastIndex*(v: uint64, n: int64): cint {.cdecl, exportc: "vancode_set_regex_last_index", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellRegExp:
    return 0
  setRegexLastIndex(value, n)
  1

proc vancodeNewDataView*(rt: pointer, buffer: uint64, byteOffset: int64,
    byteLength: int64): uint64 {.cdecl, exportc: "vancode_new_data_view", dynlib, raises: [].} =
  if rt == nil or byteOffset < 0 or byteLength < 0:
    return 0
  let buf = fromBits(buffer)
  if not isCell(buf) or kindOfCell(buf) != cellArrayBuffer:
    return 0
  if byteOffset + byteLength > int64(arrayBufferLength(buf)):
    return 0
  try:
    result = bitsOf(newDataViewValue(toRuntime(rt), buf, int(byteOffset),
      int(byteLength)))
  except CatchableError:
    result = 0

proc vancodeDataviewBuffer*(v: uint64): uint64 {.cdecl, exportc: "vancode_dataview_buffer", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellDataView:
    return 0
  bitsOf(dataviewBuffer(value))

proc vancodeDataviewByteOffset*(v: uint64): int64 {.cdecl, exportc: "vancode_dataview_byte_offset", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellDataView:
    return -1
  int64(dataviewByteOffset(value))

proc vancodeDataviewByteLength*(v: uint64): int64 {.cdecl, exportc: "vancode_dataview_byte_length", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellDataView:
    return -1
  int64(dataviewByteLength(value))

proc vancodeObjectLookup*(rt: pointer, obj: uint64, key: uint64,
    outValue: ptr uint64): cint {.cdecl, exportc: "vancode_object_lookup", dynlib, raises: [].} =
  if rt == nil or outValue == nil:
    return 0
  try:
    let found = objectLookup(toRuntime(rt), fromBits(obj), KeyId(uint32(key)))
    if found.found:
      outValue[] = bitsOf(found.value)
      return 1
    outValue[] = bitsOf(undefinedValue())
    0
  except CatchableError:
    0

proc vancodeObjectLookupOwn*(rt: pointer, obj: uint64, key: uint64,
    outValue: ptr uint64): cint {.cdecl, exportc: "vancode_object_lookup_own", dynlib, raises: [].} =
  if rt == nil or outValue == nil:
    return 0
  try:
    let found = objectLookupOwn(toRuntime(rt), fromBits(obj), KeyId(uint32(key)))
    if found.found:
      outValue[] = bitsOf(found.value)
      return 1
    outValue[] = bitsOf(undefinedValue())
    0
  except CatchableError:
    0

proc vancodeObjectGet*(obj: uint64, idx: int64): uint64 {.cdecl, exportc: "vancode_object_get", dynlib, raises: [].} =
  let value = fromBits(obj)
  if not isCell(value) or kindOfCell(value) != cellObject:
    return 0
  if idx < 0 or idx >= int64(objectSlotCount(value)):
    return 0
  bitsOf(objectGet(value, int(idx)))

proc vancodeObjectSet*(obj: uint64, idx: int64, val: uint64): cint {.cdecl, exportc: "vancode_object_set", dynlib, raises: [].} =
  let value = fromBits(obj)
  if not isCell(value) or kindOfCell(value) != cellObject:
    return 0
  if idx < 0 or idx >= int64(objectSlotCount(value)):
    return 0
  objectSet(value, int(idx), fromBits(val))
  1

proc vancodeSetObjectPrototype*(rt: pointer, obj: uint64,
    proto: uint64): cint {.cdecl, exportc: "vancode_set_object_prototype",
    dynlib, raises: [].} =
  ## Set an object's shape prototype, preserving its own slots.
  if rt == nil:
    return 0
  try:
    let value = fromBits(obj)
    if not isCell(value) or kindOfCell(value) != cellObject:
      return 0
    setObjectPrototype(toRuntime(rt), value, fromBits(proto))
    result = 1
  except CatchableError:
    result = 0

proc vancodeObjectShapeId*(obj: uint64): uint64 {.cdecl, exportc: "vancode_object_shape_id", dynlib, raises: [].} =
  let value = fromBits(obj)
  if not isCell(value) or kindOfCell(value) != cellObject:
    return 0
  uint64(objectShapeId(value))

proc vancodeObjectSlotCount*(obj: uint64): int64 {.cdecl, exportc: "vancode_object_slot_count", dynlib, raises: [].} =
  let value = fromBits(obj)
  if not isCell(value) or kindOfCell(value) != cellObject:
    return -1
  int64(objectSlotCount(value))

proc vancodeObjectOffsetOfKey*(rt: pointer, obj: uint64, key: uint64): int64 {.cdecl, exportc: "vancode_object_offset_of_key", dynlib, raises: [].} =
  if rt == nil:
    return -1
  try:
    result = int64(objectOffsetOfKey(toRuntime(rt), fromBits(obj), KeyId(uint32(key))))
  except CatchableError:
    result = -1

proc vancodeShapePrototype*(rt: pointer, shapeId: uint64): uint64 {.cdecl, exportc: "vancode_shape_prototype", dynlib, raises: [].} =
  if rt == nil:
    return 0
  bitsOf(shapePrototype(toRuntime(rt), uint32(shapeId)))

proc vancodeShapeKeyCount*(rt: pointer, shapeId: uint64): int64 {.cdecl, exportc: "vancode_shape_key_count", dynlib, raises: [].} =
  if rt == nil:
    return -1
  let shape = shapeOf(toRuntime(rt), uint32(shapeId))
  if shape == nil:
    return -1
  int64(shapeSlotCount(shape))

proc vancodeShapeKeyAt*(rt: pointer, shapeId: uint64, idx: int64): uint64 {.cdecl, exportc: "vancode_shape_key_at", dynlib, raises: [].} =
  if rt == nil or idx < 0:
    return 0
  let shape = shapeOf(toRuntime(rt), uint32(shapeId))
  if shape == nil or idx >= int64(shapeSlotCount(shape)):
    return 0
  uint64(uint32(shapeKeyAt(shape, int(idx))))

proc vancodeKeyLength*(rt: pointer, key: uint64): int64 {.cdecl, exportc: "vancode_key_length", dynlib, raises: [].} =
  if rt == nil:
    return -1
  try:
    result = int64(keyLength(toRuntime(rt), KeyId(uint32(key))))
  except CatchableError:
    result = -1

proc vancodeKeyByteAt*(rt: pointer, key: uint64, idx: int64): cint {.cdecl, exportc: "vancode_key_byte_at", dynlib, raises: [].} =
  if rt == nil or idx < 0:
    return -1
  try:
    let k = KeyId(uint32(key))
    if idx >= int64(keyLength(toRuntime(rt), k)):
      return -1
    cint(uint8(keyByteAt(toRuntime(rt), k, int(idx))))
  except CatchableError:
    -1

proc vancodeInternKeyBytes*(rt: pointer, data: pointer, length: int64): uint64 {.cdecl, exportc: "vancode_intern_key_bytes", dynlib, raises: [].} =
  if rt == nil or length < 0 or (length > 0 and data == nil):
    return 0
  try:
    let p = if length > 0: cast[ptr UncheckedArray[char]](data) else: nil
    result = uint64(uint32(internKey(toRuntime(rt), p, int(length))))
  except CatchableError:
    result = 0

proc vancodeCurrentContext*(rt: pointer): pointer {.cdecl, exportc: "vancode_current_context", dynlib, raises: [].} =
  ## The exec context currently executing on this thread for `rt`
  ## (the caller context inside host hooks), or nil outside a run.
  if rt == nil:
    return nil
  try:
    result = cast[pointer](currentExecContext(toRuntime(rt)))
  except CatchableError:
    result = nil

proc vancodeCallFunction*(ctxPtr: pointer, fnBits: uint64,
    argsBits: pointer, argc: int64, thisBits: uint64,
    maxSteps: int64, outResult: ptr uint64): int32 {.cdecl, exportc: "vancode_call_function", dynlib.} =
  ## Invoke a function value reentrantly from a host hook running on
  ## `ctxPtr` (see `vancode_current_context`). Returns the run status;
  ## on `runUncaughtThrow` (3) `outResult` holds the thrown value.
  if ctxPtr == nil:
    return runError
  try:
    let ctx = toContext(ctxPtr)
    var args: seq[Value] = @[]
    if argsBits != nil and argc > 0:
      let arr = cast[ptr UncheckedArray[uint64]](argsBits)
      for i in 0 ..< int(argc):
        args.add(fromBits(arr[i]))
    let (result, status) = callFunctionValue(ctx, fromBits(fnBits),
      args, fromBits(thisBits),
      if maxSteps > 0: int(maxSteps) else: 100_000_000)
    if outResult != nil:
      outResult[] = bitsOf(result)
    status
  except CatchableError:
    runError

proc vancodeExecuteFunction*(state: pointer, fnBits: uint64,
    argsBits: pointer, argc: int64, thisBits: uint64,
    maxSteps: int64, hookCtx: pointer,
    ext: ExtensionProc, host: HostCallProc, resolve: HostResolveProc,
    outResult: ptr uint64): int32 {.cdecl, exportc: "vancode_execute_function", dynlib.} =
  ## Invoke a function value out-of-VM on a fresh top-level context
  ## (event loops and embedded drivers). Returns the run status; on
  ## `runUncaughtThrow` (3) `outResult` holds the thrown value.
  if state == nil:
    return runError
  try:
    var args: seq[Value] = @[]
    if argsBits != nil and argc > 0:
      let arr = cast[ptr UncheckedArray[uint64]](argsBits)
      for i in 0 ..< int(argc):
        args.add(fromBits(arr[i]))
    let res = executeFunctionValue(cast[VancodeRunState](state),
      fromBits(fnBits), args, fromBits(thisBits), ext, host, resolve,
      hookCtx, if maxSteps > 0: int(maxSteps) else: 0)
    if outResult != nil:
      outResult[] = bitsOf(res.result)
    res.status
  except Exception:
    runError

proc vancodeExecuteFunctionSuspended*(state: pointer, fnBits: uint64,
    argsBits: pointer, argc: int64, thisBits: uint64,
    maxSteps: int64, hookCtx: pointer,
    ext: ExtensionProc, host: HostCallProc, resolve: HostResolveProc,
    outResult: ptr uint64, outHandle: ptr uint64): int32 {.cdecl,
    exportc: "vancode_execute_function_suspended", dynlib.} =
  ## Like `vancode_execute_function`, plus the parked-tree handle in
  ## `outHandle` when the status is `runSuspended` (0 otherwise).
  if state == nil:
    return runError
  try:
    var args: seq[Value] = @[]
    if argsBits != nil and argc > 0:
      let arr = cast[ptr UncheckedArray[uint64]](argsBits)
      for i in 0 ..< int(argc):
        args.add(fromBits(arr[i]))
    let res = executeFunctionSuspended(cast[VancodeRunState](state),
      fromBits(fnBits), args, fromBits(thisBits), ext, host, resolve,
      hookCtx, if maxSteps > 0: int(maxSteps) else: 0)
    if outResult != nil:
      outResult[] = bitsOf(res.result)
    if outHandle != nil:
      outHandle[] = res.handle
    res.status
  except Exception:
    runError

proc vancodeResumeSuspended*(state: pointer, handle: uint64,
    mode: int64, valueBits: uint64, maxSteps: int64, hookCtx: pointer,
    ext: ExtensionProc, host: HostCallProc, resolve: HostResolveProc,
    outResult: ptr uint64, outHandle: ptr uint64): int32 {.cdecl,
    exportc: "vancode_resume_suspended", dynlib.} =
  ## Drive one segment of a parked async root. `mode` 0 delivers the
  ## awaited value, 1 unwinds it as the rejection. `outHandle`
  ## re-keys the tree when it parks again (0 on terminal statuses).
  if state == nil or handle == 0:
    return runError
  try:
    let res = resumeSuspended(cast[VancodeRunState](state), handle,
      if mode != 0: 1'i32 else: 0'i32, fromBits(valueBits), ext, host,
      resolve, hookCtx, if maxSteps > 0: int(maxSteps) else: 0)
    if outResult != nil:
      outResult[] = bitsOf(res.result)
    if outHandle != nil:
      outHandle[] = res.handle
    res.status
  except Exception:
    runError

proc vancodeDestroySuspended*(handle: uint64): cint {.cdecl,
    exportc: "vancode_destroy_suspended", dynlib.} =
  ## Release a parked async root without settling it.
  try:
    destroySuspended(handle)
    1
  except Exception:
    0

proc vancodeSetAsyncHooks*(state: pointer, hookCtx: pointer,
    mint: AsyncMintProc, settle: AsyncSettleProc,
    suspended: SuspendedProc): cint {.cdecl,
    exportc: "vancode_set_async_hooks", dynlib.} =
  ## Register the async-function hooks for a run state (see
  ## `setAsyncHooks`). Returns 1 when registered, 0 for nil state.
  if state == nil:
    return 0
  try:
    setAsyncHooks(cast[VancodeRunState](state), hookCtx, mint, settle,
      suspended)
    1
  except Exception:
    0
