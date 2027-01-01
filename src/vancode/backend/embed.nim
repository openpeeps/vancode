## C embed ABI for the vancode core.
##
## This is the boundary for static and shared library builds. Only opaque
## runtime pointers, 64-bit value encodings, C strings, and integer status
## results cross it. No Nim managed types and no Nim exceptions cross the ABI.
##
## Library hosts must call the generated initialization entry point once
## before creating a runtime. With --nimMainPrefix:vancode that symbol is
## `vancodeNimMain`. C hosts should also call `vancodeNimDestroyGlobals`
## during process shutdown if they use the library from multiple runtimes.

import ../abi/value
import ../abi/types
import ../abi/instr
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

proc vancodeSetGcMode*(rt: pointer, kind: int64,
    arenaThresholdBytes: int64): cint {.cdecl, exportc: "vancode_set_gc_mode", dynlib, raises: [].} =
  ## Select the lifetime policy (0 = mark-sweep, 1 = arena) before the
  ## first heap allocation; `arenaThresholdBytes` 0 selects the
  ## default finite cutoff in arena mode. Returns 1 when applied.
  if rt == nil or kind < 0 or kind > 1:
    return 0
  try:
    result = if setGcMode(toRuntime(rt), GcKind(kind),
      int(arenaThresholdBytes)): 1 else: 0
  except CatchableError:
    result = 0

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

## C ABI: box an int32 immediate.
proc vancodeMakeInt32*(v: int32): uint64 {.cdecl, exportc: "vancode_make_int32", dynlib, raises: [].} =
  bitsOf(int32Value(v))

## C ABI: box a double immediate (NaNs purified).
proc vancodeMakeDouble*(v: float64): uint64 {.cdecl, exportc: "vancode_make_double", dynlib, raises: [].} =
  bitsOf(doubleValue(v))

## C ABI: 1 when `v` is an int32 immediate, else 0.
proc vancodeIsInt32*(v: uint64): cint {.cdecl, exportc: "vancode_is_int32", dynlib, raises: [].} =
  if isInt32(fromBits(v)): 1 else: 0

## C ABI: 1 when `v` is a double immediate, else 0.
proc vancodeIsDouble*(v: uint64): cint {.cdecl, exportc: "vancode_is_double", dynlib, raises: [].} =
  if isDouble(fromBits(v)): 1 else: 0

## C ABI: 1 when `v` is a heap cell, else 0.
proc vancodeIsCell*(v: uint64): cint {.cdecl, exportc: "vancode_is_cell", dynlib, raises: [].} =
  if isCell(fromBits(v)): 1 else: 0

## C ABI: read an int32 immediate (0 when not one).
proc vancodeAsInt32*(v: uint64): int32 {.cdecl, exportc: "vancode_as_int32", dynlib, raises: [].} =
  let value = fromBits(v)
  if isInt32(value): asInt32(value) else: 0

## C ABI: read a double immediate (0.0 when not one).
proc vancodeAsDouble*(v: uint64): float64 {.cdecl, exportc: "vancode_as_double", dynlib, raises: [].} =
  let value = fromBits(v)
  if isDouble(value): asDouble(value) else: 0.0

# Code, function, context, and interpreter embed ABI. Opaque pointers own
# state created through these entry points and must be destroyed through
# the matching destroy functions before the runtime is destroyed.

type
  VanCodeInstr = object
    op*: uint16
    dst*: int32
    a*: int32
    b*: int32
    imm*: int64
    key*: uint32
    site*: int32
    flags*: uint32

static:
  assert sizeof(VanCodeInstr) == 40
  assert offsetof(VanCodeInstr, dst) == 4
  assert offsetof(VanCodeInstr, imm) == 16
  assert offsetof(VanCodeInstr, key) == 24
  assert offsetof(VanCodeInstr, flags) == 32
  assert sizeof(Instr) == sizeof(VanCodeInstr)
  assert offsetof(Instr, dst) == offsetof(VanCodeInstr, dst)
  assert offsetof(Instr, imm) == offsetof(VanCodeInstr, imm)
  assert offsetof(Instr, key) == offsetof(VanCodeInstr, key)
  assert offsetof(Instr, flags) == offsetof(VanCodeInstr, flags)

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

## C ABI: intern a NUL-terminated key string (0 on failure).
proc vancodeInternKey*(rt: pointer, s: cstring): uint64 {.cdecl, exportc: "vancode_intern_key", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    result = uint64(uint32(internKeyZ(toRuntime(rt), s)))
  except CatchableError:
    result = 0

## C ABI: id of the empty shape.
proc vancodeEmptyShape*(rt: pointer): uint64 {.cdecl, exportc: "vancode_empty_shape", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    result = uint64(emptyShape(toRuntime(rt)))
  except CatchableError:
    result = 0

## C ABI: shape with `key` appended to `parent` (cached).
proc vancodeTransitionShape*(rt: pointer, parent: uint64, key: uint64): uint64 {.cdecl, exportc: "vancode_transition_shape", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    result = uint64(transitionShape(toRuntime(rt), uint32(parent), KeyId(uint32(key))))
  except CatchableError:
    result = 0

## C ABI: new object with `shapeId` (0 on failure).
proc vancodeNewObject*(rt: pointer, shapeId: uint64): uint64 {.cdecl, exportc: "vancode_new_object", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    result = bitsOf(newObjectValue(toRuntime(rt), uint32(shapeId)))
  except CatchableError:
    result = 0

## C ABI: add/replace a property; returns the updated object (0 on failure).
proc vancodeObjectAddProperty*(rt: pointer, obj: uint64, key: uint64, value: uint64): uint64 {.cdecl, exportc: "vancode_object_add_property", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    result = bitsOf(objectAddProperty(toRuntime(rt), fromBits(obj), KeyId(uint32(key)), fromBits(value)))
  except CatchableError:
    result = 0

## C ABI: bind an `opCustom` identifier name to a generic
## behavior kind (0 = entry-this load). Register-once per
## runtime; returns 1 when the binding applies.
proc vancodeRegisterCustomOp*(rt: pointer, name: cstring,
    kind: int64): cint {.cdecl, exportc: "vancode_register_custom_op", dynlib, raises: [].} =
  if rt == nil or name == nil:
    return 0
  try:
    let runtime = toRuntime(rt)
    let key = internKeyZ(runtime, name)
    result = if registerCustomOp(runtime, key, CustomOpKind(kind)): 1 else: 0
  except CatchableError:
    result = 0

proc createUnlinkedImpl(instrs: ptr UncheckedArray[VanCodeInstr],
    count: int64, paramCount: int64, frameSize: int64,
    nameKey: uint64, isAsync: int64,
    locs: ptr UncheckedArray[uint64], locCount: int64,
    sourcePath: cstring): pointer =
  ## Shared body for the unlinked-code C entries (with/without the
  ## per-instruction loc table and source path).
  if count < 0 or paramCount < 0 or frameSize < 0 or locCount < 0:
    return nil
  if count > 0 and instrs == nil:
    return nil
  if locCount > 0 and locs == nil:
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
      int(frameSize), KeyId(uint32(nameKey)), isAsync != 0, locs,
      int(locCount), if sourcePath == nil: "" else: $sourcePath))
    if tmp != nil:
      dealloc(cast[pointer](tmp))
  except CatchableError:
    result = nil

proc vancodeCreateUnlinked*(instrs: ptr UncheckedArray[VanCodeInstr],
    count: int64, paramCount: int64, frameSize: int64,
    nameKey: uint64, isAsync: int64 = 0): pointer {.cdecl, exportc: "vancode_create_unlinked", dynlib, raises: [].} =
  ## Copy a C instruction array into owned unlinked code metadata.
  createUnlinkedImpl(instrs, count, paramCount, frameSize, nameKey,
    isAsync, nil, 0, nil)

proc vancodeCreateUnlinkedLoc*(instrs: ptr UncheckedArray[VanCodeInstr],
    count: int64, paramCount: int64, frameSize: int64,
    nameKey: uint64, isAsync: int64,
    locs: ptr UncheckedArray[uint64], locCount: int64,
    sourcePath: cstring): pointer {.cdecl, exportc: "vancode_create_unlinked_loc", dynlib, raises: [].} =
  ## Like `vancode_create_unlinked`, plus a per-instruction packed
  ## `(ln shl 32) or col` loc table (parallel to `instrs`) and the
  ## originating source path, for runtime error context.
  createUnlinkedImpl(instrs, count, paramCount, frameSize, nameKey,
    isAsync, locs, locCount, sourcePath)

## C ABI: destroy unlinked code (nil-safe).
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

## C ABI: destroy a code block (nil-safe; runtime may be nil).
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

## C ABI: create/fetch a runtime module with `globalCount` slots (1 = success).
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

## C ABI: read a module global slot (1 + `outValue` written on success).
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

## C ABI: write a module global slot (1 on success).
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

## C ABI: module namespace object value (0 when none/unknown).
proc vancodeModuleNamespace*(rt: pointer, moduleId: uint64): uint64 {.cdecl,
    exportc: "vancode_module_namespace", dynlib, raises: [].} =
  if rt == nil:
    return 0
  let module = findRuntimeModule(toRuntime(rt), uint32(moduleId))
  if module == nil:
    return 0
  bitsOf(moduleNamespace(module))

## C ABI: link the module namespace object (1 on success).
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

## C ABI: module init-state byte (-1 when unknown).
proc vancodeModuleInitState*(rt: pointer, moduleId: uint64): cint {.cdecl,
    exportc: "vancode_module_init_state", dynlib, raises: [].} =
  if rt == nil:
    return -1
  let module = findRuntimeModule(toRuntime(rt), uint32(moduleId))
  if module == nil:
    return -1
  cint(moduleInitState(module))

## C ABI: set the module init-state byte (1 on success).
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

## C ABI: registered code block by id (nil when absent).
proc vancodeFindCodeBlock*(rt: pointer, id: uint64): pointer {.cdecl, exportc: "vancode_find_codeblock", dynlib, raises: [].} =
  if rt == nil:
    return nil
  try:
    result = cast[pointer](findCodeBlock(toRuntime(rt), uint32(id)))
  except CatchableError:
    result = nil

## C ABI: function value for a code block + captured env (0 on failure).
proc vancodeNewFunction*(rt: pointer, cb: pointer, env: uint64): uint64 {.cdecl, exportc: "vancode_new_function", dynlib, raises: [].} =
  if rt == nil or cb == nil:
    return 0
  try:
    result = bitsOf(newFunctionForCode(toRuntime(rt), toCodeBlock(cb), fromBits(env)))
  except CatchableError:
    result = 0

## C ABI: code block behind a function value (nil when not compiled code).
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

## C ABI: drive the interpreter on a context; returns a `VANCODE_RUN_*` status.
proc vancodeRunInterpreter*(ctxPtr: pointer, maxSteps: int64): int32 {.cdecl, exportc: "vancode_run_interpreter", dynlib.} =
  if ctxPtr == nil:
    return runError
  try:
    let limit = if maxSteps > 0: int(maxSteps) else: 1000000
    result = runInterpreter(toContext(ctxPtr), limit)
  except CatchableError:
    result = runError

## C ABI: current `VANCODE_RUN_*` status of a context.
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

## C ABI: declared parameter count of a script function value
## (-1 when not a script function cell).
proc vancodeFunctionParamCount*(rt: pointer, fnBits: uint64): int64 {.cdecl, exportc: "vancode_function_param_count", dynlib, raises: [].} =
  if rt == nil:
    return -1
  try:
    let runtime = toRuntime(rt)
    let cb = codeBlockOfFunction(runtime, fromBits(fnBits))
    if cb == nil or cb.unlinked == nil:
      return -1
    int64(cb.unlinked.paramCount)
  except CatchableError:
    -1

proc vancodeFunctionName*(rt: pointer, fnBits: uint64, buf: pointer,
    cap: int64): int64 {.cdecl, exportc: "vancode_function_name", dynlib, raises: [].} =
  ## C ABI: declared name of a script function value (from its code
  ## block's interned name key). Copies up to `cap` bytes into `buf`
  ## (either may be null/0 to query) and returns the full byte
  ## length, or 0 when the function is anonymous/not a script cell.
  if rt == nil:
    return 0
  try:
    let runtime = toRuntime(rt)
    let cb = codeBlockOfFunction(runtime, fromBits(fnBits))
    if cb == nil or cb.unlinked == nil or cb.unlinked.nameKey == KeyId(0):
      return 0
    let total = int64(keyLength(runtime, cb.unlinked.nameKey))
    if buf != nil and cap > 0:
      let n = min(cap, total)
      let dst = cast[ptr UncheckedArray[char]](buf)
      for i in 0 ..< int(n):
        dst[i] = keyByteAt(runtime, cb.unlinked.nameKey, i)
    total
  except CatchableError:
    0

proc vancodeContextParamCount*(ctxPtr: pointer): int64 {.cdecl, exportc: "vancode_context_param_count", dynlib, raises: [].} =
  ## Declared parameter count of the context's code (-1 without).
  if ctxPtr == nil:
    return -1
  let ctx = toContext(ctxPtr)
  if ctx.code == nil or ctx.code.unlinked == nil:
    return -1
  int64(ctx.code.unlinked.paramCount)

proc vancodeContextFrameSize*(ctxPtr: pointer): int64 {.cdecl, exportc: "vancode_context_frame_size", dynlib, raises: [].} =
  ## Canonical frame size of the context's code (-1 without).
  if ctxPtr == nil:
    return -1
  let ctx = toContext(ctxPtr)
  if ctx.code == nil or ctx.code.unlinked == nil:
    return -1
  int64(ctx.code.unlinked.frameSize)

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

## C ABI: current pc of a context.
proc vancodeContextPc*(ctxPtr: pointer): int64 {.cdecl, exportc: "vancode_context_pc", dynlib, raises: [].} =
  if ctxPtr == nil:
    return -1
  int64(toContext(ctxPtr).pc)

## C ABI: packed source location `(ln shl 32) or col` for instruction
## `pc` of a context's code (0 when the frontend recorded none or the
## pc is out of range; a pc past the loc table clamps to its last
## entry).
proc vancodeContextLoc*(ctxPtr: pointer, pc: int64): uint64 {.cdecl, exportc: "vancode_context_loc", dynlib, raises: [].} =
  if ctxPtr == nil or pc < 0:
    return 0
  let ctx = toContext(ctxPtr)
  if ctx.code == nil or ctx.code.unlinked == nil:
    return 0
  let locs = ctx.code.unlinked.locs
  let n = ctx.code.unlinked.locCount
  if locs == nil or n <= 0:
    return 0
  locs[min(int(pc), n - 1)]

## C ABI: source path of a context's code. Copies up to `cap` bytes
## into `buf` (either may be null/0 to query) and returns the full
## byte length (0 when unknown).
proc vancodeContextSource*(ctxPtr: pointer, buf: pointer,
    cap: int64): int64 {.cdecl, exportc: "vancode_context_source", dynlib, raises: [].} =
  if ctxPtr == nil:
    return 0
  let ctx = toContext(ctxPtr)
  if ctx.code == nil or ctx.code.unlinked == nil:
    return 0
  let path = ctx.code.unlinked.sourcePath
  if path.len == 0:
    return 0
  if buf != nil and cap > 0:
    let n = min(cap, int64(path.len))
    let dst = cast[ptr UncheckedArray[char]](buf)
    for i in 0 ..< int(n):
      dst[i] = path[i]
  int64(path.len)

## C ABI: current result value of a context.
proc vancodeContextResult*(ctxPtr: pointer): uint64 {.cdecl, exportc: "vancode_context_result", dynlib, raises: [].} =
  if ctxPtr == nil:
    return 0
  bitsOf(toContext(ctxPtr).result)

## C ABI: write a frame slot (1 on success, 0 out of range).
proc vancodeSetFrameSlot*(ctxPtr: pointer, idx: int64, v: uint64): cint {.cdecl, exportc: "vancode_set_frame_slot", dynlib, raises: [].} =
  if ctxPtr == nil:
    return 0
  let ctx = toContext(ctxPtr)
  if ctx.frame == nil or idx < 0 or idx >= int64(ctx.frame.count):
    return 0
  ctx.frame.slots[int(idx)] = fromBits(v)
  1

## C ABI: read a frame slot (0 when out of range).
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

## C ABI: create a run state for a runtime (nil on failure).
proc vancodeCreateRunState*(rt: pointer): pointer {.cdecl, exportc: "vancode_create_run_state", dynlib, raises: [].} =
  if rt == nil:
    return nil
  try:
    result = cast[pointer](newVanCodeRunState(toRuntime(rt)))
  except CatchableError:
    result = nil

## C ABI: destroy a run state (nil-safe).
proc vancodeDestroyRunState*(state: pointer) {.cdecl, exportc: "vancode_destroy_run_state", dynlib, raises: [].} =
  if state == nil:
    return
  try:
    destroyVanCodeRunState(cast[VanCodeRunState](state))
  except CatchableError:
    discard

## C ABI: install the intrinsic-classifier hook on a run state.
proc vancodeSetHostIntrinsic*(state: pointer,
    fn: HostIntrinsicProc) {.cdecl, exportc: "vancode_set_host_intrinsic",
    dynlib, raises: [].} =
  if state == nil:
    return
  try:
    setHostIntrinsic(cast[VanCodeRunState](state), fn)
  except CatchableError:
    discard

## C ABI: install the ctx-carrying fast-entry resolver hook on a run state.
proc vancodeSetHostResolve2*(state: pointer,
    fn: HostResolveProc2) {.cdecl, exportc: "vancode_set_host_resolve2",
    dynlib, raises: [].} =
  if state == nil:
    return
  try:
    setHostResolve2(cast[VanCodeRunState](state), fn)
  except CatchableError:
    discard

proc vancodeSetStringAddConcat*(state: pointer, enabled: cint) {.cdecl, exportc: "vancode_set_string_add_concat", dynlib, raises: [].} =
  ## Language policy: treat opAddNumber on two string cells as concatenation.
  if state == nil:
    return
  setStringAddConcat(cast[VanCodeRunState](state), enabled != 0)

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
    let res = executeVanCode(cast[VanCodeRunState](state), codeBlock,
      int(codeBlock.unlinked.frameSize), ext, host, resolve, hookCtx)
    if outResult != nil:
      outResult[] = bitsOf(res.result)
    result = res.status
  except Exception:
    result = runError

## C ABI: byte string from an explicit-length buffer (0 on failure, not rooted).
proc vancodeStringFromBytes*(rt: pointer, data: pointer,
    length: int64): uint64 {.cdecl, exportc: "vancode_string_from_bytes", dynlib, raises: [].} =
  if rt == nil or length < 0 or (length > 0 and data == nil):
    return 0
  let p = if length > 0: cast[ptr UncheckedArray[char]](data) else: nil
  bitsOf(newStringValue(toRuntime(rt), p, int(length)))

## C ABI: UTF-16 string cell from code units (0 on failure, not rooted).
proc vancodeStringFromUtf16*(rt: pointer, units: pointer,
    length: int64): uint64 {.cdecl, exportc: "vancode_string_from_utf16", dynlib, raises: [].} =
  if rt == nil or length < 0 or (length > 0 and units == nil):
    return 0
  let p = if length > 0: cast[ptr UncheckedArray[uint16]](units) else: nil
  bitsOf(newStringUtf16(toRuntime(rt), p, int(length)))

## C ABI: code unit at `idx`, or -1 when invalid.
proc vancodeStringUnitAt*(v: uint64, idx: int64): cint {.cdecl, exportc: "vancode_string_unit_at", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellString:
    return -1
  if idx < 0 or idx >= int64(stringLength(value)):
    return -1
  cint(stringUnitAt(value, int(idx)))

## C ABI: string encoding id (1 = Latin-1, 2 = UTF-16, -1 = not a string).
proc vancodeStringEncoding*(v: uint64): cint {.cdecl, exportc: "vancode_string_encoding", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellString:
    return -1
  cint(stringEncoding(value))

## C ABI: content equality of two string cells (1/0).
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

proc vancodeStringCopyUtf8*(rt: pointer, v: uint64, outData: pointer,
    cap: int64): int64 {.cdecl, exportc: "vancode_string_copy_utf8", dynlib, raises: [].} =
  ## Decoded UTF-8 length of a string value (ropes flattened, lone
  ## surrogates become U+FFFD); writes the bytes when `outData` fits
  ## `cap`. Null `outData` just reports the needed length. -1 when
  ## `v` is not a string.
  if rt == nil:
    return -1
  try:
    let value = fromBits(v)
    if not isCell(value) or kindOfCell(value) != cellString:
      return -1
    let r = toRuntime(rt)
    let need = copyStringUtf8(r, value, nil, 0)
    if outData != nil and cap >= int64(need):
      discard copyStringUtf8(r, value,
        cast[ptr UncheckedArray[char]](outData), int(cap))
    result = int64(need)
  except CatchableError:
    result = -1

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

## C ABI: new array with `capacity` element room (0 on failure).
proc vancodeNewArray*(rt: pointer, capacity: int64): uint64 {.cdecl, exportc: "vancode_new_array", dynlib, raises: [].} =
  if rt == nil or capacity < 0:
    return 0
  try:
    result = bitsOf(newArrayValue(toRuntime(rt), int(capacity)))
  except CatchableError:
    result = 0

## C ABI: array element count (-1 when not an array).
proc vancodeArrayLength*(v: uint64): int64 {.cdecl, exportc: "vancode_array_length", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray:
    return -1
  int64(arrayLength(value))

## C ABI: element at `idx` (0 when out of range).
proc vancodeArrayGet*(v: uint64, idx: int64): uint64 {.cdecl, exportc: "vancode_array_get", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray:
    return 0
  if idx < 0 or idx >= int64(arrayLength(value)):
    return 0
  bitsOf(arrayGet(value, int(idx)))

## C ABI: write element `idx`, growing as needed (1 on success).
proc vancodeArraySet*(v: uint64, idx: int64, val: uint64): cint {.cdecl, exportc: "vancode_array_set", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray:
    return 0
  if idx < 0 or idx >= int64(arrayLength(value)):
    return 0
  arraySet(value, int(idx), fromBits(val))
  1

## C ABI: append an element (1 on success).
proc vancodeArrayPush*(v: uint64, val: uint64): cint {.cdecl, exportc: "vancode_array_push", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray:
    return 0
  arrayPush(value, fromBits(val))
  1

## C ABI: remove/return the last element (0 when empty).
proc vancodeArrayPop*(v: uint64): uint64 {.cdecl, exportc: "vancode_array_pop", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray:
    return 0
  bitsOf(arrayPop(value))

## C ABI: set the logical array length (1 on success).
proc vancodeArraySetLength*(v: uint64, newLen: int64): cint {.cdecl, exportc: "vancode_array_set_length", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArray or newLen < 0:
    return 0
  arraySetLength(value, int(newLen))
  1

## C ABI: new ArrayBuffer of `byteLen` zero bytes (0 on failure).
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

## C ABI: owning Uint8Array copying bytes from `data` (0 on failure).
proc vancodeNewUint8ArrayFromBytes*(rt: pointer, data: pointer, len: int64,
    clamped: cint): uint64 {.cdecl, exportc: "vancode_new_uint8_array_from_bytes", dynlib, raises: [].} =
  if rt == nil or len < 0 or (len > 0 and data == nil):
    return 0
  try:
    result = bitsOf(newUint8ArrayFromBytes(toRuntime(rt),
      cast[ptr UncheckedArray[byte]](data), int(len), clamped != 0))
  except CatchableError:
    result = 0

## C ABI: ArrayBuffer byte length (-1 when not a buffer).
proc vancodeArrayBufferLength*(v: uint64): int64 {.cdecl, exportc: "vancode_array_buffer_length", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellArrayBuffer:
    return -1
  int64(arrayBufferLength(value))

## C ABI: byte length of a Uint8Array view or ArrayBuffer.
proc vancodeBytesLength*(v: uint64): int64 {.cdecl, exportc: "vancode_bytes_length", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return -1
  int64(bytesLength(value))

## C ABI: byte at `idx` of a view/buffer (-1 out of range).
proc vancodeBytesGet*(v: uint64, idx: int64): int64 {.cdecl, exportc: "vancode_bytes_get", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return -1
  if idx < 0 or idx >= int64(bytesLength(value)):
    return -1
  int64(bytesGet(value, int(idx)))

## C ABI: write a byte of a view/buffer (1 on success).
proc vancodeBytesSet*(v: uint64, idx: int64, val: cint): cint {.cdecl, exportc: "vancode_bytes_set", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return 0
  if idx < 0 or idx >= int64(bytesLength(value)):
    return 0
  bytesSet(value, int(idx), uint8(val))
  1

## C ABI: backing buffer of a view (the value itself for buffers).
proc vancodeBytesBuffer*(v: uint64): uint64 {.cdecl, exportc: "vancode_bytes_buffer", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return 0
  bitsOf(bytesBuffer(value))

## C ABI: view byte offset within its buffer.
proc vancodeBytesByteOffset*(v: uint64): int64 {.cdecl, exportc: "vancode_bytes_byte_offset", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellUint8Array:
    return -1
  int64(bytesByteOffset(value))

## C ABI: clamped-indexing flag of a view (1/0).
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

## C ABI: copy bytes from `src` into a view (1 on success).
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

## C ABI: new RegExp cell from pattern value + flags (0 on failure).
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

## C ABI: pattern string of a RegExp (0 when not one).
proc vancodeRegexPattern*(v: uint64): uint64 {.cdecl, exportc: "vancode_regex_pattern", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellRegExp:
    return 0
  bitsOf(regexPattern(value))

## C ABI: flag bitmask of a RegExp.
proc vancodeRegexFlags*(v: uint64): int64 {.cdecl, exportc: "vancode_regex_flags", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellRegExp:
    return -1
  int64(regexFlags(value))

## C ABI: `lastIndex` cursor of a RegExp.
proc vancodeRegexLastIndex*(v: uint64): int64 {.cdecl, exportc: "vancode_regex_last_index", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellRegExp:
    return -1
  regexLastIndex(value)

## C ABI: set a RegExp's `lastIndex` (1 on success).
proc vancodeSetRegexLastIndex*(v: uint64, n: int64): cint {.cdecl, exportc: "vancode_set_regex_last_index", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellRegExp:
    return 0
  setRegexLastIndex(value, n)
  1

## C ABI: new DataView over a buffer window (0 on failure).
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

## C ABI: backing buffer of a DataView (0 when not one).
proc vancodeDataviewBuffer*(v: uint64): uint64 {.cdecl, exportc: "vancode_dataview_buffer", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellDataView:
    return 0
  bitsOf(dataviewBuffer(value))

## C ABI: window offset of a DataView.
proc vancodeDataviewByteOffset*(v: uint64): int64 {.cdecl, exportc: "vancode_dataview_byte_offset", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellDataView:
    return -1
  int64(dataviewByteOffset(value))

## C ABI: window length of a DataView.
proc vancodeDataviewByteLength*(v: uint64): int64 {.cdecl, exportc: "vancode_dataview_byte_length", dynlib, raises: [].} =
  let value = fromBits(v)
  if not isCell(value) or kindOfCell(value) != cellDataView:
    return -1
  int64(dataviewByteLength(value))

## C ABI: prototype-chain property lookup (1 + `outValue` when found).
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

## C ABI: own-property lookup (1 + `outValue` when found).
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

## C ABI: raw object slot by offset (0 when out of range).
proc vancodeObjectGet*(obj: uint64, idx: int64): uint64 {.cdecl, exportc: "vancode_object_get", dynlib, raises: [].} =
  let value = fromBits(obj)
  if not isCell(value) or kindOfCell(value) != cellObject:
    return 0
  if idx < 0 or idx >= int64(objectSlotCount(value)):
    return 0
  bitsOf(objectGet(value, int(idx)))

## C ABI: raw object slot write (1 on success).
proc vancodeObjectSet*(obj: uint64, idx: int64, val: uint64): cint {.cdecl, exportc: "vancode_object_set", dynlib, raises: [].} =
  let value = fromBits(obj)
  if not isCell(value) or kindOfCell(value) != cellObject:
    return 0
  if idx < 0 or idx >= int64(objectSlotCount(value)):
    return 0
  objectSet(value, int(idx), fromBits(val))
  1

## C ABI: define (or replace) an accessor property. Returns the
## object bits (0 when `obj` is not an object cell).
proc vancodeObjectDefineAccessor*(rt: pointer, obj: uint64, key: uint64,
    getter: uint64, setter: uint64): uint64 {.cdecl, exportc: "vancode_object_define_accessor", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    let value = fromBits(obj)
    if not isCell(value) or kindOfCell(value) != cellObject:
      return 0
    bitsOf(objectDefineAccessor(toRuntime(rt), value, KeyId(uint32(key)),
      fromBits(getter), fromBits(setter)))
  except CatchableError:
    0

## C ABI: convert an own accessor property back to a data property
## holding undefined (1 when converted, 0 otherwise).
proc vancodeObjectClearAccessor*(rt: pointer, obj: uint64, key: uint64): cint {.cdecl, exportc: "vancode_object_clear_accessor", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    let value = fromBits(obj)
    if not isCell(value) or kindOfCell(value) != cellObject:
      return 0
    if objectClearAccessor(toRuntime(rt), value, KeyId(uint32(key))): 1 else: 0
  except CatchableError:
    0

proc accessorQuery(rt: pointer, obj: uint64, key: uint64,
    outGet: ptr uint64, outSet: ptr uint64, walk: bool): cint =
  if rt == nil or outGet == nil or outSet == nil:
    return 0
  try:
    let runtime = toRuntime(rt)
    let value = fromBits(obj)
    if not isCell(value) or kindOfCell(value) != cellObject:
      return 0
    let desc = if walk:
        objectLookupAccessor(runtime, value, KeyId(uint32(key)))
      else:
        objectOwnAccessor(runtime, value, KeyId(uint32(key)))
    if not desc.found:
      return 0
    if desc.isAccessor:
      outGet[] = bitsOf(desc.get)
      outSet[] = bitsOf(desc.set)
      return 2
    outGet[] = bitsOf(undefinedValue())
    outSet[] = bitsOf(undefinedValue())
    1
  except CatchableError:
    0

## C ABI: own-property accessor descriptor (0 absent, 1 data,
## 2 accessor; the out params are written for 1 and 2).
proc vancodeObjectAccessor*(rt: pointer, obj: uint64, key: uint64,
    outGet: ptr uint64, outSet: ptr uint64): cint {.cdecl, exportc: "vancode_object_accessor", dynlib, raises: [].} =
  accessorQuery(rt, obj, key, outGet, outSet, false)

## C ABI: prototype-walking accessor descriptor (same codes).
proc vancodeObjectLookupAccessor*(rt: pointer, obj: uint64, key: uint64,
    outGet: ptr uint64, outSet: ptr uint64): cint {.cdecl, exportc: "vancode_object_lookup_accessor", dynlib, raises: [].} =
  accessorQuery(rt, obj, key, outGet, outSet, true)

## C ABI: set/clear the hidden-from-host-enumeration bit of an own
## property (1 when the key exists, 0 otherwise).
proc vancodeObjectSetSlotHidden*(rt: pointer, obj: uint64, key: uint64,
    hidden: cint): cint {.cdecl, exportc: "vancode_object_set_slot_hidden", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    let value = fromBits(obj)
    if not isCell(value) or kindOfCell(value) != cellObject:
      return 0
    if objectSetSlotHidden(toRuntime(rt), value, KeyId(uint32(key)),
        hidden != 0): 1 else: 0
  except CatchableError:
    0

## C ABI: prototype-walking slot-kind lookup (-1 when absent,
## else the kind byte: bit 0 accessor, bit 1 hidden, bit 2
## non-writable, bit 3 non-configurable).
proc vancodeObjectLookupSlotKind*(rt: pointer, obj: uint64,
    key: uint64): int64 {.cdecl, exportc: "vancode_object_lookup_slot_kind", dynlib, raises: [].} =
  if rt == nil:
    return -1
  try:
    let value = fromBits(obj)
    if not isCell(value) or kindOfCell(value) != cellObject:
      return -1
    let found = objectLookupSlotKind(toRuntime(rt), value,
      KeyId(uint32(key)))
    if found.found: int64(found.kind) else: -1
  except CatchableError:
    -1

## C ABI: replace an own property's slot kind byte (1 when the key
## exists, 0 otherwise).
proc vancodeObjectSetSlotKind*(rt: pointer, obj: uint64, key: uint64,
    kind: int64): cint {.cdecl, exportc: "vancode_object_set_slot_kind", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    let value = fromBits(obj)
    if not isCell(value) or kindOfCell(value) != cellObject:
      return 0
    if objectSetSlotKind(toRuntime(rt), value, KeyId(uint32(key)),
        uint8(kind)): 1
    else: 0
  except CatchableError:
    0

## C ABI: set/clear the sealed flag of an object's shape (1 on
## objects, 0 otherwise).
proc vancodeObjectSetSealed*(rt: pointer, obj: uint64,
    sealed: cint): cint {.cdecl, exportc: "vancode_object_set_sealed", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    let value = fromBits(obj)
    if objectSetSealed(toRuntime(rt), value, sealed != 0): 1 else: 0
  except CatchableError:
    0

## C ABI: whether the object's shape is sealed (0 for non-objects).
proc vancodeObjectIsSealed*(rt: pointer, obj: uint64): cint {.cdecl, exportc: "vancode_object_is_sealed", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    let value = fromBits(obj)
    if objectIsSealed(toRuntime(rt), value): 1 else: 0
  except CatchableError:
    0

## C ABI: whether the object is frozen (sealed with every slot
## non-configurable and every data slot non-writable).
proc vancodeObjectIsFrozen*(rt: pointer, obj: uint64): cint {.cdecl, exportc: "vancode_object_is_frozen", dynlib, raises: [].} =
  if rt == nil:
    return 0
  try:
    let value = fromBits(obj)
    if objectIsFrozen(toRuntime(rt), value): 1 else: 0
  except CatchableError:
    0

## C ABI: slot kind byte of a shape slot (0 = plain data, bit 0
## accessor, bit 1 hidden; -1 when invalid).
proc vancodeShapeSlotKind*(rt: pointer, shapeId: uint64, idx: int64): int64 {.cdecl, exportc: "vancode_shape_slot_kind", dynlib, raises: [].} =
  if rt == nil:
    return -1
  try:
    result = int64(shapeSlotKind(toRuntime(rt), uint32(shapeId), int(idx)))
  except CatchableError:
    result = -1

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

## C ABI: shape id of an object (0 when not an object).
proc vancodeObjectShapeId*(obj: uint64): uint64 {.cdecl, exportc: "vancode_object_shape_id", dynlib, raises: [].} =
  let value = fromBits(obj)
  if not isCell(value) or kindOfCell(value) != cellObject:
    return 0
  uint64(objectShapeId(value))

## C ABI: slot count of an object's shape.
proc vancodeObjectSlotCount*(obj: uint64): int64 {.cdecl, exportc: "vancode_object_slot_count", dynlib, raises: [].} =
  let value = fromBits(obj)
  if not isCell(value) or kindOfCell(value) != cellObject:
    return -1
  int64(objectSlotCount(value))

## C ABI: slot offset of `key` in an object's shape (-1 absent).
proc vancodeObjectOffsetOfKey*(rt: pointer, obj: uint64, key: uint64): int64 {.cdecl, exportc: "vancode_object_offset_of_key", dynlib, raises: [].} =
  if rt == nil:
    return -1
  try:
    result = int64(objectOffsetOfKey(toRuntime(rt), fromBits(obj), KeyId(uint32(key))))
  except CatchableError:
    result = -1

## C ABI: prototype value linked from a shape (0 = none/raw empty).
proc vancodeShapePrototype*(rt: pointer, shapeId: uint64): uint64 {.cdecl, exportc: "vancode_shape_prototype", dynlib, raises: [].} =
  if rt == nil:
    return 0
  bitsOf(shapePrototype(toRuntime(rt), uint32(shapeId)))

## C ABI: number of keys in a shape.
proc vancodeShapeKeyCount*(rt: pointer, shapeId: uint64): int64 {.cdecl, exportc: "vancode_shape_key_count", dynlib, raises: [].} =
  if rt == nil:
    return -1
  let shape = shapeOf(toRuntime(rt), uint32(shapeId))
  if shape == nil:
    return -1
  int64(shapeSlotCount(shape))

## C ABI: key id at shape slot `idx` (0 out of range).
proc vancodeShapeKeyAt*(rt: pointer, shapeId: uint64, idx: int64): uint64 {.cdecl, exportc: "vancode_shape_key_at", dynlib, raises: [].} =
  if rt == nil or idx < 0:
    return 0
  let shape = shapeOf(toRuntime(rt), uint32(shapeId))
  if shape == nil or idx >= int64(shapeSlotCount(shape)):
    return 0
  uint64(uint32(shapeKeyAt(shape, int(idx))))

## C ABI: byte length of a key's name (-1 invalid).
proc vancodeKeyLength*(rt: pointer, key: uint64): int64 {.cdecl, exportc: "vancode_key_length", dynlib, raises: [].} =
  if rt == nil:
    return -1
  try:
    result = int64(keyLength(toRuntime(rt), KeyId(uint32(key))))
  except CatchableError:
    result = -1

## C ABI: byte of a key's name (-1 invalid).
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

## C ABI: bulk copy of a key's name bytes; returns the full length
## (-1 invalid). Null `outData` just reports the length.
proc vancodeKeyCopyBytes*(rt: pointer, key: uint64, outData: pointer,
    cap: int64): int64 {.cdecl, exportc: "vancode_key_copy_bytes", dynlib, raises: [].} =
  if rt == nil:
    return -1
  try:
    let r = toRuntime(rt)
    let k = KeyId(uint32(key))
    let need = keyCopyBytes(r, k, nil, 0)
    if outData != nil and cap >= int64(need):
      discard keyCopyBytes(r, k,
        cast[ptr UncheckedArray[char]](outData), int(cap))
    result = int64(need)
  except CatchableError:
    result = -1

## C ABI: intern a key from explicit byte length (0 on failure).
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
    maxSteps: int64, isNew: int32, outResult: ptr uint64): int32 {.cdecl, exportc: "vancode_call_function", dynlib.} =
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
      if maxSteps > 0: int(maxSteps) else: 100_000_000,
      isNewTarget = isNew != 0)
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
    let res = executeFunctionValue(cast[VanCodeRunState](state),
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
    let res = executeFunctionSuspended(cast[VanCodeRunState](state),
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
    let res = resumeSuspended(cast[VanCodeRunState](state), handle,
      if mode == 1 or mode == 2: int32(mode) else: 0'i32,
      fromBits(valueBits), ext, host,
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
    setAsyncHooks(cast[VanCodeRunState](state), hookCtx, mint, settle,
      suspended)
    1
  except Exception:
    0
