## Host-side Nim bindings to the vancode native library C ABI.
##
## This module is part of the Nim library layer (host memory manager). It
## loads `libvancode.dylib` / `.so` / `.dll` and exposes Nim-friendly wrappers
## around the C ABI. The backend implementation is not imported.

import std/[macros, os, unicode]
import ../abi/value, ../abi/types, ../abi/instr

macro vcLibPath(rel: untyped): untyped =
  ## Resolve the shared library path at compile time: walk up from
  ## this file's directory to the first ancestor containing
  ## `dist/<rel>`. The checkout layout (`src/vancode/ffi/`) and the
  ## installed layout (`vancode/ffi/`, srcDir hoisted to the package
  ## root) put `dist/` at different depths, so a fixed parent count
  ## misses one of them. Falls back to the historical
  ## four-parents-up location when nothing is built yet.
  let relStr = rel.strVal
  var dir = currentSourcePath().parentDir
  var fallback = dir
  for i in 0 ..< 3:
    fallback = fallback.parentDir
  result = newLit(fallback / relStr)
  for i in 0 ..< 8:
    let cand = dir / relStr
    if fileExists(cand):
      result = newLit(cand)
      break
    let up = dir.parentDir
    if up == dir:
      break
    dir = up

const
  vancodeLibPath {.strdefine.} =
    when defined(macosx):
      vcLibPath("dist/libvancode.dylib")
    elif defined(windows):
      vcLibPath("dist/libvancode.dll")
    else:
      vcLibPath("dist/libvancode.so")

## Link-mode pragma for the C ABI imports below. Default: each import
## carries `vcLib` (shared backend library loaded at
## runtime). `-d:vancodeStaticLink`: the pragma expands to nothing and
## the symbols resolve from the main executable, for hosts that compile
## `vancode/backend/embed` in-process (single binary, no sidecar). A
## Nim `--app:staticlib` backend cannot link into a Nim host (duplicate
## Nim runtime symbols), so in-process is the static shape for Nim
## embedders; `ensureInit` below skips the library entry point there.
when defined(vancodeStaticLink):
  macro vcLib(node: untyped): untyped =
    result = node
else:
  macro vcLib(node: untyped): untyped =
    result = node
    for i in 0 ..< result.len:
      if result[i].kind == nnkPragma:
        result[i].add(newTree(nnkExprColonExpr,
          ident("dynlib"), ident("vancodeLibPath")))
        break

type
  Runtime* = pointer
    ## Opaque native runtime handle (C `VanCodeRuntime*`).
  ExtensionProc* = proc(ctx: pointer, rt: Runtime, execCtx: pointer,
      instr: ptr Instr, outValue: ptr Value): cint {.cdecl.}
    ## Extension-opcode hook: nonzero = handled (`*outValue` written),
    ## 0 = unhandled. Mirrors the backend hook table.
  HostCallProc* = proc(ctx: pointer, rt: Runtime, callee: Value,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint {.cdecl.}
    ## Generic host-call hook (`VANCODE_HOST_*` result codes).
  HostFastProc* = proc(rt: Runtime, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.cdecl.}
    ## Resolved fast host entry for JIT inline caches (no ctx/callee).
  HostResolveProc* = proc(ctx: pointer, rt: Runtime, callee: Value,
      argc: int32): HostFastProc {.cdecl.}
    ## Resolve a host-callable value to a fast entry (nil = generic path).
  HostFastProc2* = proc(ctx: pointer, rt: Runtime,
      args: ptr UncheckedArray[Value], argc: int32,
      outValue: ptr Value): cint {.cdecl.}
    ## Fast host entry with an opaque context pointer (stored in the
    ## call site's inline cache alongside the entry pointer).
  HostResolveProc2* = proc(ctx: pointer, rt: Runtime, callee: Value,
      argc: int32, outCtx: ptr pointer): HostFastProc2 {.cdecl.}
    ## Resolve a host-callable value to a ctx-carrying fast entry.
    ## On success `*outCtx` receives the entry's context (may be nil).
  HostIntrinsic* = distinct int32
    ## Pure-intrinsic classification of a callee (`hi*` constants).
  HostIntrinsicProc* = proc(ctx: pointer, rt: Runtime, callee: Value,
      argc: int32): HostIntrinsic {.cdecl.}
    ## Classify a callee value as a pure intrinsic (`hiNone` = not one).
  AsyncMintProc* = proc(ctx: pointer, rt: Runtime,
    outValue: ptr Value): cint {.cdecl.}
    ## Mirror of the backend async hook types (see backend/vm.nim).
  AsyncSettleProc* = proc(ctx: pointer, rt: Runtime, promise: Value,
    rejected: int32, val: Value): cint {.cdecl.}
  SuspendedProc* = proc(ctx: pointer, rt: Runtime,
    suspended: pointer): cint {.cdecl.}

const
  hiNone* = HostIntrinsic(0)
    ## Not a pure intrinsic.
  hiFloorDouble* = HostIntrinsic(1)
    ## `floor(x: double): double`.
  hiCeilDouble* = HostIntrinsic(2)
    ## `ceil(x: double): double`.
  hiAbsDouble* = HostIntrinsic(3)
    ## `abs(x: double): double`.
  hiSqrtDouble* = HostIntrinsic(4)
    ## `sqrt(x: double): double`.
  hiStringCharCodeAt* = HostIntrinsic(5)
    ## `charCodeAt(s, idx): int` on a string cell.
  hiStringCharAt* = HostIntrinsic(6)
    ## `charAt(s, idx): string` (one-unit cell).
  hiRoundDouble* = HostIntrinsic(7)
    ## `round(x: double): double`, half away from zero (C `round`).
  hiTruncDouble* = HostIntrinsic(8)
    ## `trunc(x: double): double`, toward zero.

## `==` for intrinsic classifications (raw comparison).
proc `==`*(a, b: HostIntrinsic): bool {.inline.} =
  int32(a) == int32(b)

proc vancodeNimMain() {.importc, cdecl, vcLib, raises: [].}
proc vancodeNimDestroyGlobals() {.importc, cdecl, vcLib,
  raises: [].}

proc vancodeCreateRuntime(): pointer {.importc: "vancode_create_runtime",
  cdecl, vcLib, raises: [].}
proc vancodeDestroyRuntime(rt: pointer) {.importc: "vancode_destroy_runtime",
  cdecl, vcLib, raises: [].}
proc vancodeSetGcMode(rt: pointer, kind: int64,
    arenaThresholdBytes: int64): cint {.importc: "vancode_set_gc_mode",
  cdecl, vcLib, raises: [].}
proc vancodeCreateRunState(rt: pointer): pointer {.importc: "vancode_create_run_state",
  cdecl, vcLib, raises: [].}
proc vancodeSetHostIntrinsic(state: pointer, fn: pointer) {.importc: "vancode_set_host_intrinsic",
  cdecl, vcLib, raises: [].}
proc vancodeSetHostResolve2(state: pointer, fn: pointer) {.importc: "vancode_set_host_resolve2",
  cdecl, vcLib, raises: [].}
proc vancodeSetStringAddConcat(state: pointer, enabled: cint) {.importc: "vancode_set_string_add_concat",
  cdecl, vcLib, raises: [].}
proc vancodeDestroyRunState(state: pointer) {.importc: "vancode_destroy_run_state",
  cdecl, vcLib, raises: [].}
proc vancodeExecuteRaw(state, cb, hookCtx, ext, host, resolve: pointer,
  outResult: ptr uint64): int32 {.importc: "vancode_execute", cdecl,
  vcLib, raises: [].}
proc vancodeCurrentContext(rt: pointer): pointer {.importc: "vancode_current_context",
  cdecl, vcLib, raises: [].}
proc vancodeCallFunction(ctxPtr: pointer, fnBits: uint64,
  argsBits: pointer, argc: int64, thisBits: uint64,
  maxSteps: int64, isNew: int32, outResult: ptr uint64): int32 {.importc: "vancode_call_function",
  cdecl, vcLib, raises: [].}
proc vancodeExecuteFunction(state: pointer, fnBits: uint64,
  argsBits: pointer, argc: int64, thisBits: uint64,
  maxSteps: int64, hookCtx: pointer,
  ext: ExtensionProc, host: HostCallProc, resolve: HostResolveProc,
  outResult: ptr uint64): int32 {.importc: "vancode_execute_function",
  cdecl, vcLib, raises: [].}
proc vancodeExecuteFunctionSuspended(state: pointer, fnBits: uint64,
  argsBits: pointer, argc: int64, thisBits: uint64,
  maxSteps: int64, hookCtx: pointer,
  ext: ExtensionProc, host: HostCallProc, resolve: HostResolveProc,
  outResult: ptr uint64, outHandle: ptr uint64): int32 {.importc: "vancode_execute_function_suspended",
  cdecl, vcLib, raises: [].}
proc vancodeResumeSuspended(state: pointer, handle: uint64,
  mode: int64, valueBits: uint64, maxSteps: int64, hookCtx: pointer,
  ext: ExtensionProc, host: HostCallProc, resolve: HostResolveProc,
  outResult: ptr uint64, outHandle: ptr uint64): int32 {.importc: "vancode_resume_suspended",
  cdecl, vcLib, raises: [].}
proc vancodeDestroySuspended(handle: uint64): cint {.importc: "vancode_destroy_suspended",
  cdecl, vcLib, raises: [].}
proc vancodeSetAsyncHooks(state: pointer, hookCtx: pointer,
  mint: pointer, settle: pointer, suspended: pointer): cint {.importc: "vancode_set_async_hooks",
  cdecl, vcLib, raises: [].}

proc vancodeCreateUnlinked(instrs: pointer, count, paramCount, frameSize: int64,
  nameKey: uint64, isAsync: int64): pointer {.importc: "vancode_create_unlinked", cdecl,
  vcLib, raises: [].}
proc vancodeCreateUnlinkedLoc(instrs: pointer, count, paramCount, frameSize: int64,
  nameKey: uint64, isAsync: int64, locs: pointer, locCount: int64,
  sourcePath: cstring): pointer {.importc: "vancode_create_unlinked_loc", cdecl,
  vcLib, raises: [].}
proc vancodeContextPc(ctx: pointer): int64 {.importc: "vancode_context_pc",
  cdecl, vcLib, raises: [].}
proc vancodeContextLoc(ctx: pointer, pc: int64): uint64 {.importc: "vancode_context_loc",
  cdecl, vcLib, raises: [].}
proc vancodeContextSource(ctx: pointer, buf: pointer,
  cap: int64): int64 {.importc: "vancode_context_source", cdecl, vcLib,
  raises: [].}
proc vancodeDestroyUnlinked(code: pointer) {.importc: "vancode_destroy_unlinked",
  cdecl, vcLib, raises: [].}
proc vancodeCreateCodeBlock(rt: pointer, id: uint64, unlinked: pointer,
  constants: pointer, constantCount: int64): pointer {.importc: "vancode_create_codeblock",
  cdecl, vcLib, raises: [].}
proc vancodeDestroyCodeBlock(rt: pointer, cb: pointer) {.importc: "vancode_destroy_codeblock",
  cdecl, vcLib, raises: [].}
proc vancodeCreateModule(rt: pointer, moduleId: uint64,
  globalCount: int64): cint {.importc: "vancode_create_module",
  cdecl, vcLib, raises: [].}
proc vancodeModuleGetGlobal(rt: pointer, moduleId: uint64, idx: int64,
  outValue: ptr uint64): cint {.importc: "vancode_module_get_global",
  cdecl, vcLib, raises: [].}
proc vancodeModuleSetGlobal(rt: pointer, moduleId: uint64, idx: int64,
  value: uint64): cint {.importc: "vancode_module_set_global",
  cdecl, vcLib, raises: [].}
proc vancodeModuleNamespace(rt: pointer, moduleId: uint64): uint64 {.importc: "vancode_module_namespace",
  cdecl, vcLib, raises: [].}
proc vancodeSetModuleNamespace(rt: pointer, moduleId: uint64,
  value: uint64): cint {.importc: "vancode_set_module_namespace",
  cdecl, vcLib, raises: [].}
proc vancodeModuleInitState(rt: pointer, moduleId: uint64): cint {.importc: "vancode_module_init_state",
  cdecl, vcLib, raises: [].}
proc vancodeSetModuleInitState(rt: pointer, moduleId: uint64,
  state: cint): cint {.importc: "vancode_set_module_init_state",
  cdecl, vcLib, raises: [].}
proc vancodeCreateCodeBlockInModule(rt: pointer, moduleId: uint64,
  id: uint64, unlinked: pointer, constants: pointer,
  constantCount: int64): pointer {.importc: "vancode_create_codeblock_in_module",
  cdecl, vcLib, raises: [].}

proc vancodeStringFromCstr(rt: pointer, s: cstring): uint64 {.importc: "vancode_string_from_cstr",
  cdecl, vcLib, raises: [].}
proc vancodeStringFromBytes(rt: pointer, data: pointer, length: int64): uint64 {.importc: "vancode_string_from_bytes",
  cdecl, vcLib, raises: [].}
proc vancodeStringFromUtf16(rt: pointer, units: pointer, length: int64): uint64 {.importc: "vancode_string_from_utf16",
  cdecl, vcLib, raises: [].}
proc vancodeStringLength(v: uint64): int64 {.importc: "vancode_string_length",
  cdecl, vcLib, raises: [].}
proc vancodeStringUnitAt(v: uint64, idx: int64): cint {.importc: "vancode_string_unit_at",
  cdecl, vcLib, raises: [].}
proc vancodeStringEncoding(v: uint64): cint {.importc: "vancode_string_encoding",
  cdecl, vcLib, raises: [].}
proc vancodeStringEquals(a, b: uint64): cint {.importc: "vancode_string_equals",
  cdecl, vcLib, raises: [].}
proc vancodeStringConcat(rt: pointer, a, b: uint64): uint64 {.importc: "vancode_string_concat",
  cdecl, vcLib, raises: [].}
proc vancodeStringFlatten(rt: pointer, v: uint64): uint64 {.importc: "vancode_string_flatten",
  cdecl, vcLib, raises: [].}
proc vancodeStringCopyUtf8(rt: pointer, v: uint64, outData: pointer,
    cap: int64): int64 {.importc: "vancode_string_copy_utf8",
  cdecl, vcLib, raises: [].}
proc vancodeStringChar(rt: pointer, unit: int32): uint64 {.importc: "vancode_string_char",
  cdecl, vcLib, raises: [].}
proc vancodeStringCharCodeAt(rt: pointer, v: uint64, idx: int64): cint {.importc: "vancode_string_char_code_at",
  cdecl, vcLib, raises: [].}
proc vancodeStringCharAt(rt: pointer, v: uint64, idx: int64): uint64 {.importc: "vancode_string_char_at",
  cdecl, vcLib, raises: [].}
proc vancodeFrameSlots(ctx: pointer): pointer {.importc: "vancode_frame_slots",
  cdecl, vcLib, raises: [].}

proc vancodePushRoot(rt: pointer, v: uint64): int64 {.importc: "vancode_push_root",
  cdecl, vcLib, raises: [].}
proc vancodePopRoot(rt: pointer): uint64 {.importc: "vancode_pop_root",
  cdecl, vcLib, raises: [].}
proc vancodeCollect(rt: pointer): int64 {.importc: "vancode_collect",
  cdecl, vcLib, raises: [].}

proc vancodeInternKeyBytes(rt: pointer, data: pointer, length: int64): uint64 {.importc: "vancode_intern_key_bytes",
  cdecl, vcLib, raises: [].}
proc vancodeEmptyShape(rt: pointer): uint64 {.importc: "vancode_empty_shape",
  cdecl, vcLib, raises: [].}
proc vancodeTransitionShape(rt: pointer, parent: uint64, key: uint64): uint64 {.importc: "vancode_transition_shape",
  cdecl, vcLib, raises: [].}
proc vancodeNewObject(rt: pointer, shapeId: uint64): uint64 {.importc: "vancode_new_object",
  cdecl, vcLib, raises: [].}
proc vancodeObjectAddProperty(rt: pointer, obj, key, value: uint64): uint64 {.importc: "vancode_object_add_property",
  cdecl, vcLib, raises: [].}
proc vancodeRegisterCustomOp(rt: pointer, name: cstring,
    kind: int64): cint {.importc: "vancode_register_custom_op",
  cdecl, vcLib, raises: [].}
proc vancodeObjectLookup(rt: pointer, obj, key: uint64, outValue: ptr uint64): cint {.importc: "vancode_object_lookup",
  cdecl, vcLib, raises: [].}
proc vancodeObjectLookupOwn(rt: pointer, obj, key: uint64, outValue: ptr uint64): cint {.importc: "vancode_object_lookup_own",
  cdecl, vcLib, raises: [].}
proc vancodeObjectGet(obj: uint64, idx: int64): uint64 {.importc: "vancode_object_get",
  cdecl, vcLib, raises: [].}
proc vancodeObjectSet(obj: uint64, idx: int64, val: uint64): cint {.importc: "vancode_object_set",
  cdecl, vcLib, raises: [].}
proc vancodeObjectDefineAccessor(rt: pointer, obj, key, getter, setter: uint64): uint64 {.importc: "vancode_object_define_accessor",
  cdecl, vcLib, raises: [].}
proc vancodeObjectClearAccessor(rt: pointer, obj, key: uint64): cint {.importc: "vancode_object_clear_accessor",
  cdecl, vcLib, raises: [].}
proc vancodeObjectAccessor(rt: pointer, obj, key: uint64,
    outGet, outSet: ptr uint64): cint {.importc: "vancode_object_accessor",
  cdecl, vcLib, raises: [].}
proc vancodeObjectLookupAccessor(rt: pointer, obj, key: uint64,
    outGet, outSet: ptr uint64): cint {.importc: "vancode_object_lookup_accessor",
  cdecl, vcLib, raises: [].}
proc vancodeObjectSetSlotHidden(rt: pointer, obj, key: uint64,
    hidden: cint): cint {.importc: "vancode_object_set_slot_hidden",
  cdecl, vcLib, raises: [].}
proc vancodeShapeSlotKind(rt: pointer, shapeId: uint64, idx: int64): int64 {.importc: "vancode_shape_slot_kind",
  cdecl, vcLib, raises: [].}
proc vancodeObjectLookupSlotKind(rt: pointer, obj, key: uint64): int64 {.importc: "vancode_object_lookup_slot_kind",
  cdecl, vcLib, raises: [].}
proc vancodeObjectSetSlotKind(rt: pointer, obj, key: uint64,
    kind: int64): cint {.importc: "vancode_object_set_slot_kind",
  cdecl, vcLib, raises: [].}
proc vancodeObjectSetSealed(rt: pointer, obj: uint64,
    sealed: cint): cint {.importc: "vancode_object_set_sealed",
  cdecl, vcLib, raises: [].}
proc vancodeObjectIsSealed(rt: pointer, obj: uint64): cint {.importc: "vancode_object_is_sealed",
  cdecl, vcLib, raises: [].}
proc vancodeObjectIsFrozen(rt: pointer, obj: uint64): cint {.importc: "vancode_object_is_frozen",
  cdecl, vcLib, raises: [].}
proc vancodeSetObjectPrototype(rt: pointer, obj, proto: uint64): cint {.importc: "vancode_set_object_prototype",
  cdecl, vcLib, raises: [].}
proc vancodeObjectShapeId(obj: uint64): uint64 {.importc: "vancode_object_shape_id",
  cdecl, vcLib, raises: [].}
proc vancodeObjectSlotCount(obj: uint64): int64 {.importc: "vancode_object_slot_count",
  cdecl, vcLib, raises: [].}
proc vancodeObjectOffsetOfKey(rt: pointer, obj, key: uint64): int64 {.importc: "vancode_object_offset_of_key",
  cdecl, vcLib, raises: [].}
proc vancodeShapePrototype(rt: pointer, shapeId: uint64): uint64 {.importc: "vancode_shape_prototype",
  cdecl, vcLib, raises: [].}
proc vancodeShapeKeyCount(rt: pointer, shapeId: uint64): int64 {.importc: "vancode_shape_key_count",
  cdecl, vcLib, raises: [].}
proc vancodeShapeKeyAt(rt: pointer, shapeId: uint64, idx: int64): uint64 {.importc: "vancode_shape_key_at",
  cdecl, vcLib, raises: [].}
proc vancodeKeyLength(rt: pointer, key: uint64): int64 {.importc: "vancode_key_length",
  cdecl, vcLib, raises: [].}
proc vancodeKeyByteAt(rt: pointer, key: uint64, idx: int64): cint {.importc: "vancode_key_byte_at",
  cdecl, vcLib, raises: [].}
proc vancodeKeyCopyBytes(rt: pointer, key: uint64, outData: pointer,
    cap: int64): int64 {.importc: "vancode_key_copy_bytes",
  cdecl, vcLib, raises: [].}

proc vancodeNewArray(rt: pointer, capacity: int64): uint64 {.importc: "vancode_new_array",
  cdecl, vcLib, raises: [].}
proc vancodeArrayLength(v: uint64): int64 {.importc: "vancode_array_length",
  cdecl, vcLib, raises: [].}
proc vancodeArrayGet(v: uint64, idx: int64): uint64 {.importc: "vancode_array_get",
  cdecl, vcLib, raises: [].}
proc vancodeArraySet(v: uint64, idx: int64, val: uint64): cint {.importc: "vancode_array_set",
  cdecl, vcLib, raises: [].}
proc vancodeArrayPush(v: uint64, val: uint64): cint {.importc: "vancode_array_push",
  cdecl, vcLib, raises: [].}
proc vancodeArrayPop(v: uint64): uint64 {.importc: "vancode_array_pop",
  cdecl, vcLib, raises: [].}
proc vancodeArraySetLength(v: uint64, newLen: int64): cint {.importc: "vancode_array_set_length",
  cdecl, vcLib, raises: [].}

proc vancodeNewArrayBuffer(rt: pointer, byteLen: int64): uint64 {.importc: "vancode_new_array_buffer",
  cdecl, vcLib, raises: [].}
proc vancodeNewUint8Array(rt: pointer, buffer: uint64, byteOffset: int64,
  length: int64, clamped: cint): uint64 {.importc: "vancode_new_uint8_array",
  cdecl, vcLib, raises: [].}
proc vancodeNewUint8ArrayFromBytes(rt: pointer, data: pointer, len: int64,
  clamped: cint): uint64 {.importc: "vancode_new_uint8_array_from_bytes",
  cdecl, vcLib, raises: [].}
proc vancodeArrayBufferLength(v: uint64): int64 {.importc: "vancode_array_buffer_length",
  cdecl, vcLib, raises: [].}
proc vancodeBytesLength(v: uint64): int64 {.importc: "vancode_bytes_length",
  cdecl, vcLib, raises: [].}
proc vancodeBytesGet(v: uint64, idx: int64): int64 {.importc: "vancode_bytes_get",
  cdecl, vcLib, raises: [].}
proc vancodeBytesSet(v: uint64, idx: int64, val: cint): cint {.importc: "vancode_bytes_set",
  cdecl, vcLib, raises: [].}
proc vancodeBytesBuffer(v: uint64): uint64 {.importc: "vancode_bytes_buffer",
  cdecl, vcLib, raises: [].}
proc vancodeBytesByteOffset(v: uint64): int64 {.importc: "vancode_bytes_byte_offset",
  cdecl, vcLib, raises: [].}
proc vancodeBytesClamped(v: uint64): cint {.importc: "vancode_bytes_clamped",
  cdecl, vcLib, raises: [].}
proc vancodeBytesCopyTo(v: uint64, dst: pointer, len: int64): cint {.importc: "vancode_bytes_copy_to",
  cdecl, vcLib, raises: [].}
proc vancodeBytesCopyFrom(v: uint64, src: pointer, len: int64): cint {.importc: "vancode_bytes_copy_from",
  cdecl, vcLib, raises: [].}
proc vancodeNewRegExp(rt: pointer, pattern: uint64,
  flags: cint): uint64 {.importc: "vancode_new_regexp",
  cdecl, vcLib, raises: [].}
proc vancodeRegexPattern(v: uint64): uint64 {.importc: "vancode_regex_pattern",
  cdecl, vcLib, raises: [].}
proc vancodeRegexFlags(v: uint64): int64 {.importc: "vancode_regex_flags",
  cdecl, vcLib, raises: [].}
proc vancodeRegexLastIndex(v: uint64): int64 {.importc: "vancode_regex_last_index",
  cdecl, vcLib, raises: [].}
proc vancodeSetRegexLastIndex(v: uint64, n: int64): cint {.importc: "vancode_set_regex_last_index",
  cdecl, vcLib, raises: [].}
proc vancodeNewDataView(rt: pointer, buffer: uint64, byteOffset: int64,
  byteLength: int64): uint64 {.importc: "vancode_new_data_view",
  cdecl, vcLib, raises: [].}
proc vancodeDataviewBuffer(v: uint64): uint64 {.importc: "vancode_dataview_buffer",
  cdecl, vcLib, raises: [].}
proc vancodeDataviewByteOffset(v: uint64): int64 {.importc: "vancode_dataview_byte_offset",
  cdecl, vcLib, raises: [].}
proc vancodeDataviewByteLength(v: uint64): int64 {.importc: "vancode_dataview_byte_length",
  cdecl, vcLib, raises: [].}

proc vancodeFrameSlot(ctx: pointer, idx: int64): uint64 {.importc: "vancode_frame_slot",
  cdecl, vcLib, raises: [].}
proc vancodeSetFrameSlot(ctx: pointer, idx: int64, v: uint64): cint {.importc: "vancode_set_frame_slot",
  cdecl, vcLib, raises: [].}

var initialized = false

proc ensureInit() =
  if not initialized:
    when not defined(vancodeStaticLink):
      # In-process hosts (`-d:vancodeStaticLink` with
      # `vancode/backend/embed` compiled into the main program) get
      # Nim module initialization from their own main; there is no
      # separate library entry point to call.
      vancodeNimMain()
    initialized = true

## Create a native runtime (initializes the library on first use).
proc newRuntime*(): Runtime =
  ensureInit()
  result = vancodeCreateRuntime()

## Destroy a native runtime and everything registered with it.
proc destroyRuntime*(rt: Runtime) =
  if rt != nil:
    vancodeDestroyRuntime(rt)

## Select the lifetime policy right after `newRuntime`, before any
## allocation (`arenaThresholdBytes` 0 = default finite cutoff in
## arena mode). Returns false when the runtime is stale for selection.
proc setGcMode*(rt: Runtime, kind: GcKind,
    arenaThresholdBytes: int = 0): bool =
  if rt == nil:
    return false
  vancodeSetGcMode(rt, int64(kind), int64(arenaThresholdBytes)) != 0

## Create a byte string from `len` chars at `data` (result not rooted).
proc newStringValue*(rt: Runtime, data: ptr UncheckedArray[char],
    len: int): Value =
  let p = if len > 0: cast[pointer](data) else: nil
  fromBits(vancodeStringFromBytes(rt, p, int64(len)))

## Create a Latin-1 string from a NUL-terminated `s` (result not rooted).
proc newStringValueZ*(rt: Runtime, s: cstring): Value =
  fromBits(vancodeStringFromCstr(rt, s))

## Create a UTF-16 string cell from `len` code units (result not rooted).
proc newStringUtf16*(rt: Runtime, units: ptr UncheckedArray[uint16],
    len: int): Value =
  let p = if len > 0: cast[pointer](units) else: nil
  fromBits(vancodeStringFromUtf16(rt, p, int64(len)))

proc hostStringValue*(rt: Runtime, s: string): Value =
  ## Encode a host UTF-8 string as a vancode string cell: Latin-1 bytes
  ## when every rune fits, UTF-16 code units otherwise.
  if s.len == 0:
    return newStringValue(rt, nil, 0)
  var rs: seq[int32] = @[]
  for r in runes(s):
    rs.add(int32(r))
  var latin = true
  for r in rs:
    if r > 255:
      latin = false
      break
  if latin:
    var bytes = ""
    for r in rs:
      bytes.add(char(r))
    return newStringValue(rt, cast[ptr UncheckedArray[char]](addr bytes[0]),
      bytes.len)
  var units: seq[uint16] = @[]
  for r in rs:
    if r <= 0xFFFF:
      units.add(uint16(r))
    else:
      let v = r - 0x10000
      units.add(uint16(0xD800 + (v shr 10)))
      units.add(uint16(0xDC00 + (v and 0x3FF)))
  newStringUtf16(rt, cast[ptr UncheckedArray[uint16]](addr units[0]),
    units.len)

## String length without flattening (bytes for Latin-1, units for UTF-16); -1 when not a string.
proc stringLength*(v: Value): int =
  int(vancodeStringLength(bitsOf(v)))

## Code unit at `idx`, or -1 when out of range/invalid.
proc stringUnitAt*(v: Value, idx: int): int32 =
  int32(vancodeStringUnitAt(bitsOf(v), int64(idx)))

## String encoding id (1 = Latin-1, 2 = UTF-16, -1 = not a string).
proc stringEncoding*(v: Value): uint8 =
  uint8(vancodeStringEncoding(bitsOf(v)))

## Content equality, seeing through rope structure.
proc stringEquals*(a, b: Value): bool =
  vancodeStringEquals(bitsOf(a), bitsOf(b)) != 0

## Rope concatenation of two strings (result not rooted).
proc stringConcat*(rt: Runtime, a, b: Value): Value =
  fromBits(vancodeStringConcat(rt, bitsOf(a), bitsOf(b)))

## Materialize a rope string into a flat cell.
proc flattenString*(rt: Runtime, v: Value): Value =
  fromBits(vancodeStringFlatten(rt, bitsOf(v)))

## Single-unit string cell for `unit`.
proc stringChar*(rt: Runtime, unit: int32): Value =
  fromBits(vancodeStringChar(rt, unit))

## Numeric code unit at `idx`, or -1 when invalid.
proc stringCharCodeAt*(rt: Runtime, v: Value, idx: int64): int32 =
  int32(vancodeStringCharCodeAt(rt, bitsOf(v), idx))

## Single-unit string cell at `idx` (empty value when invalid).
proc stringCharAt*(rt: Runtime, v: Value, idx: int64): Value =
  fromBits(vancodeStringCharAt(rt, bitsOf(v), idx))

proc stringVal*(v: Value): string =
  ## Friendly string projection (legacy `stringVal` shape): the
  ## flat UTF-8 text of a string cell, ropes included. "" for
  ## non-string values. Needs no runtime handle.
  if not isCell(v) or kindOfCell(v) != cellString:
    return ""
  let n = stringLength(v)
  var i = 0
  while i < n:
    var cp = stringUnitAt(v, i)
    if cp in 0xD800'i32 .. 0xDBFF'i32 and i + 1 < n:
      let lo = stringUnitAt(v, i + 1)
      if lo in 0xDC00'i32 .. 0xDFFF'i32:
        cp = 0x10000 + ((cp - 0xD800) shl 10) + (lo - 0xDC00)
        inc i
      else:
        cp = 0xFFFD
    elif cp in 0xD800'i32 .. 0xDFFF'i32:
      cp = 0xFFFD
    result.add(toUTF8(Rune(cp)))
    inc i

proc tryStringVal*(v: Value): tuple[ok: bool, s: string] =
  ## Checked string projection: `ok` false for non-string cells
  ## (`stringVal` yields "" in that case).
  if isCell(v) and kindOfCell(v) == cellString:
    (true, stringVal(v))
  else:
    (false, "")

## Raw frame slot array of an execution-context pointer (hook use; do not free).
proc frameSlots*(ctx: pointer): ptr UncheckedArray[Value] =
  cast[ptr UncheckedArray[Value]](vancodeFrameSlots(ctx))

proc vancodeSuspendContext(ctx: pointer, dstSlot: int64): cint {.importc: "vancode_suspend_context",
  cdecl, vcLib, raises: [].}
proc vancodeContextAsyncPromise(ctx: pointer): uint64 {.importc: "vancode_context_async_promise",
  cdecl, vcLib, raises: [].}

proc suspendContext*(ctx: pointer, dstSlot: int32): bool =
  ## Park `ctx` at an await point (see backend `vancode_suspend_context`).
  ctx != nil and vancodeSuspendContext(ctx, int64(dstSlot)) != 0

proc contextAsyncPromise*(ctx: pointer): Value =
  ## Promise-like value minted for an async root context (empty for
  ## ordinary contexts).
  if ctx == nil: emptyValue() else: fromBits(vancodeContextAsyncPromise(ctx))

proc vancodeContextThis(ctx: pointer): uint64 {.importc: "vancode_context_this",
  cdecl, vcLib, raises: [].}
proc vancodeNewObjectWithPrototype(rt: pointer,
  protoBits: uint64): uint64 {.importc: "vancode_new_object_with_prototype",
  cdecl, vcLib, raises: [].}
proc vancodeNewHostFunction(rt: pointer, hostCtx: pointer,
  hostFn: pointer): uint64 {.importc: "vancode_new_host_function",
  cdecl, vcLib, raises: [].}

proc contextThis*(ctx: pointer): Value =
  ## The `this` value of the context's current call.
  if ctx == nil: emptyValue() else: fromBits(vancodeContextThis(ctx))

proc newObjectWithPrototype*(rt: Runtime, proto: Value): Value =
  ## New object with `proto` as its shape prototype (plain object
  ## when `proto` is empty/undefined).
  if rt == nil: emptyValue()
  else: fromBits(vancodeNewObjectWithPrototype(rt, bitsOf(proto)))

proc newHostFunctionValue*(rt: Runtime, hostCtx: pointer,
    hostFn: pointer): Value =
  ## New callable host-function cell (native addon exports). The
  ## host proc must stay valid for the run's lifetime.
  if rt == nil or hostFn == nil: emptyValue()
  else: fromBits(vancodeNewHostFunction(rt, hostCtx, hostFn))

proc vancodeContextArgc(ctx: pointer): int64 {.importc: "vancode_context_argc",
  cdecl, vcLib, raises: [].}
proc vancodeFunctionParamCount(rt: pointer, fn: uint64): int64 {.importc: "vancode_function_param_count",
  cdecl, vcLib, raises: [].}
proc vancodeFunctionName(rt: pointer, fn: uint64, buf: pointer,
  cap: int64): int64 {.importc: "vancode_function_name",
  cdecl, vcLib, raises: [].}
proc vancodeContextParamCount(ctx: pointer): int64 {.importc: "vancode_context_param_count",
  cdecl, vcLib, raises: [].}
proc vancodeContextFrameSize(ctx: pointer): int64 {.importc: "vancode_context_frame_size",
  cdecl, vcLib, raises: [].}
proc vancodeFrameCount(ctx: pointer): int64 {.importc: "vancode_frame_count",
  cdecl, vcLib, raises: [].}

proc contextArgc*(ctx: pointer): int =
  ## Actual argument count of the context's call (`arguments.length`).
  if ctx == nil: 0 else: int(vancodeContextArgc(ctx))

proc contextParamCount*(ctx: pointer): int =
  ## Declared parameter count of the context's code (-1 without).
  if ctx == nil: -1 else: int(vancodeContextParamCount(ctx))

proc functionParamCount*(rt: Runtime, fn: Value): int =
  ## Declared parameter count of a script function value
  ## (-1 when not a script function cell).
  if rt == nil: -1 else: int(vancodeFunctionParamCount(rt, bitsOf(fn)))

proc functionName*(rt: Runtime, fn: Value): string =
  ## Declared name of a script function value ("" when anonymous
  ## or not a script function cell).
  if rt == nil:
    return ""
  let total = vancodeFunctionName(rt, bitsOf(fn), nil, 0)
  if total <= 0:
    return ""
  result = newString(int(total))
  discard vancodeFunctionName(rt, bitsOf(fn), addr result[0], total)

proc contextFrameSize*(ctx: pointer): int =
  ## Canonical frame size of the context's code (-1 without).
  if ctx == nil: -1 else: int(vancodeContextFrameSize(ctx))

proc frameCount*(ctx: pointer): int =
  ## Slot count of the context's frame.
  if ctx == nil: 0 else: int(vancodeFrameCount(ctx))

proc internKey*(rt: Runtime, data: ptr UncheckedArray[char],
    len: int): KeyId =
  KeyId(uint32(vancodeInternKeyBytes(rt, cast[pointer](data), int64(len))))

## Intern a NUL-terminated key string.
proc internKeyZ*(rt: Runtime, s: cstring): KeyId =
  var len = 0
  if s != nil:
    while cast[ptr UncheckedArray[char]](s)[len] != '\0':
      inc len
  internKey(rt, cast[ptr UncheckedArray[char]](s), len)

## New array value with room for `capacity` elements.
proc newArrayValue*(rt: Runtime, capacity: int): Value =
  fromBits(vancodeNewArray(rt, int64(capacity)))

## Element count, or -1 when not an array.
proc arrayLength*(v: Value): int =
  int(vancodeArrayLength(bitsOf(v)))

## Element at `idx` (empty value when out of range).
proc arrayGet*(v: Value, idx: int): Value =
  fromBits(vancodeArrayGet(bitsOf(v), int64(idx)))

## Write element `idx`, growing as needed; true on success.
proc arraySet*(v: Value, idx: int, value: Value) =
  discard vancodeArraySet(bitsOf(v), int64(idx), bitsOf(value))

## Append a value; true on success.
proc arrayPush*(v: Value, value: Value) =
  discard vancodeArrayPush(bitsOf(v), bitsOf(value))

## Remove and return the last element (empty when none).
proc arrayPop*(v: Value): Value =
  fromBits(vancodeArrayPop(bitsOf(v)))

## Set the logical length; true on success.
proc arraySetLength*(v: Value, newLen: int) =
  discard vancodeArraySetLength(bitsOf(v), int64(newLen))

## True when `v` is an ArrayBuffer cell.
proc isArrayBufferValue*(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellArrayBuffer

proc isBytesValue*(v: Value): bool {.inline.} =
  ## True for uint8 typed array views (Uint8Array and clamped).
  isCell(v) and kindOfCell(v) == cellUint8Array

proc newArrayBufferValue*(rt: Runtime, byteLen: int): Value =
  fromBits(vancodeNewArrayBuffer(rt, int64(byteLen)))

## Byte length of an ArrayBuffer, or -1 when not one.
proc arrayBufferLength*(v: Value): int =
  int(vancodeArrayBufferLength(bitsOf(v)))

## New Uint8Array view over `buffer` at offset/length (`clamped` selects clamped indexing).
proc newUint8ArrayValue*(rt: Runtime, buffer: Value, byteOffset: int,
    length: int, clamped: bool = false): Value =
  fromBits(vancodeNewUint8Array(rt, bitsOf(buffer), int64(byteOffset),
    int64(length), if clamped: 1 else: 0))

## New owning Uint8Array copying `len` bytes from `data`.
proc uint8ArrayFromBytes*(rt: Runtime, data: pointer, len: int,
    clamped: bool = false): Value =
  let p = if len > 0: data else: nil
  fromBits(vancodeNewUint8ArrayFromBytes(rt, p, int64(len),
    if clamped: 1 else: 0))

proc uint8ArrayFromString*(rt: Runtime, s: string,
    clamped: bool = false): Value =
  ## Typed array owning a copy of the string bytes.
  if s.len == 0:
    return uint8ArrayFromBytes(rt, nil, 0, clamped)
  uint8ArrayFromBytes(rt, cast[pointer](addr s[0]), s.len, clamped)

## Byte length of a Uint8Array view (or ArrayBuffer).
proc bytesLength*(v: Value): int =
  int(vancodeBytesLength(bitsOf(v)))

## Byte at `idx`, or -1 when out of range.
proc bytesGet*(v: Value, idx: int): int =
  int(vancodeBytesGet(bitsOf(v), int64(idx)))

## Write a byte; true on success.
proc bytesSet*(v: Value, idx: int, byteVal: uint8) =
  discard vancodeBytesSet(bitsOf(v), int64(idx), int32(byteVal))

## Backing ArrayBuffer of a view (the value itself for buffers).
proc bytesBuffer*(v: Value): Value =
  fromBits(vancodeBytesBuffer(bitsOf(v)))

## Byte offset of a view within its buffer.
proc bytesByteOffset*(v: Value): int =
  int(vancodeBytesByteOffset(bitsOf(v)))

## Whether the view uses clamped indexing.
proc bytesClamped*(v: Value): bool =
  vancodeBytesClamped(bitsOf(v)) != 0

proc bytesToString*(v: Value): string =
  ## Copy the view bytes into a host string (-1 length when `v` is
  ## not a typed array view).
  let n = bytesLength(v)
  if n < 0:
    return ""
  result = newString(n)
  if n > 0:
    discard vancodeBytesCopyTo(bitsOf(v), cast[pointer](addr result[0]),
      int64(n))

## True when `v` is a RegExp cell.
proc isRegExpValue*(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellRegExp

## New RegExp from pattern string value and flags bitmask.
proc newRegExpValue*(rt: Runtime, pattern: Value, flags: uint8): Value =
  fromBits(vancodeNewRegExp(rt, bitsOf(pattern), int32(flags)))

## Pattern string value of a RegExp (empty when not one).
proc regexPattern*(v: Value): Value =
  fromBits(vancodeRegexPattern(bitsOf(v)))

## Flags bitmask of a RegExp.
proc regexFlags*(v: Value): int =
  int(vancodeRegexFlags(bitsOf(v)))

## `lastIndex` cursor of a RegExp.
proc regexLastIndex*(v: Value): int64 =
  vancodeRegexLastIndex(bitsOf(v))

## Set a RegExp's `lastIndex`; true on success.
proc setRegexLastIndex*(v: Value, n: int64) =
  discard vancodeSetRegexLastIndex(bitsOf(v), n)

## True when `v` is a DataView cell.
proc isDataViewValue*(v: Value): bool {.inline.} =
  isCell(v) and kindOfCell(v) == cellDataView

## New DataView over `buffer` at a byte offset/length window.
proc newDataViewValue*(rt: Runtime, buffer: Value, byteOffset: int,
    byteLength: int): Value =
  fromBits(vancodeNewDataView(rt, bitsOf(buffer), int64(byteOffset),
    int64(byteLength)))

## Backing buffer of a DataView (empty when not one).
proc dataviewBuffer*(v: Value): Value =
  fromBits(vancodeDataviewBuffer(bitsOf(v)))

## Window offset of a DataView.
proc dataviewByteOffset*(v: Value): int =
  int(vancodeDataviewByteOffset(bitsOf(v)))

## Window length of a DataView.
proc dataviewByteLength*(v: Value): int =
  int(vancodeDataviewByteLength(bitsOf(v)))

proc setBytes*(v: Value, data: pointer, len: int, offset: int = 0): bool =
  ## Copy host bytes into the view starting at `offset` (the whole
  ## range must fit; false otherwise).
  let n = bytesLength(v)
  if n < 0 or offset < 0 or len < 0 or offset + len > n:
    return false
  let src = cast[ptr UncheckedArray[byte]](data)
  for i in 0 ..< len:
    bytesSet(v, offset + i, src[i])
  true

## The empty (no-properties) shape id.
proc emptyShape*(rt: Runtime): uint32 =
  uint32(vancodeEmptyShape(rt))

## Shape with `key` appended to `parent` (cached).
proc transitionShape*(rt: Runtime, parent: uint32, key: KeyId): uint32 =
  uint32(vancodeTransitionShape(rt, uint64(parent), uint64(uint32(key))))

## New object with the given shape id.
proc newObjectValue*(rt: Runtime, shapeId: uint32 = 0): Value =
  fromBits(vancodeNewObject(rt, uint64(shapeId)))

## Bind an `opCustom` identifier name to a generic behavior
## kind on this runtime (register-once; true when the binding
## applies). Call before executing code that uses the op.
proc registerCustomOp*(rt: Runtime, name: string,
    kind: CustomOpKind): bool =
  rt != nil and vancodeRegisterCustomOp(rt, name.cstring,
    int64(kind)) != 0

## Add/replace a property (transitions shape); returns the updated object.
proc objectAddProperty*(rt: Runtime, obj: Value, key: KeyId,
    value: Value): Value =
  fromBits(vancodeObjectAddProperty(rt, bitsOf(obj), uint64(uint32(key)),
    bitsOf(value)))

## Prototype-chain property lookup; true and `outValue` written when found.
proc objectLookup*(rt: Runtime, obj: Value,
    key: KeyId): tuple[value: Value, found: bool] =
  var outBits: uint64 = 0
  let ok = vancodeObjectLookup(rt, bitsOf(obj), uint64(uint32(key)),
    addr outBits)
  (fromBits(outBits), ok != 0)

## Own-property lookup without the prototype walk.
proc objectLookupOwn*(rt: Runtime, obj: Value,
    key: KeyId): tuple[value: Value, found: bool] =
  var outBits: uint64 = 0
  let ok = vancodeObjectLookupOwn(rt, bitsOf(obj), uint64(uint32(key)),
    addr outBits)
  (fromBits(outBits), ok != 0)

## Define (or replace) an accessor property with the given
## getter/setter pair (either may be undefined); returns the object
## (empty when `obj` is not an object cell).
proc objectDefineAccessor*(rt: Runtime, obj: Value, key: KeyId,
    getter: Value, setter: Value): Value =
  fromBits(vancodeObjectDefineAccessor(rt, bitsOf(obj),
    uint64(uint32(key)), bitsOf(getter), bitsOf(setter)))

## Convert an own accessor property back to a data property holding
## undefined; true when converted.
proc objectClearAccessor*(rt: Runtime, obj: Value, key: KeyId): bool =
  vancodeObjectClearAccessor(rt, bitsOf(obj), uint64(uint32(key))) != 0

## Own-property accessor descriptor: code 0 = absent, 1 = data,
## 2 = accessor (the getter/setter are valid for 2).
proc objectAccessorOwn*(rt: Runtime, obj: Value,
    key: KeyId): tuple[code: int32, get: Value, set: Value] =
  var g: uint64 = 0
  var s: uint64 = 0
  let code = vancodeObjectAccessor(rt, bitsOf(obj), uint64(uint32(key)),
    addr g, addr s)
  (code, fromBits(g), fromBits(s))

## Prototype-walking accessor descriptor (same codes as the own
## variant; the first found property decides).
proc objectLookupAccessor*(rt: Runtime, obj: Value,
    key: KeyId): tuple[code: int32, get: Value, set: Value] =
  var g: uint64 = 0
  var s: uint64 = 0
  let code = vancodeObjectLookupAccessor(rt, bitsOf(obj),
    uint64(uint32(key)), addr g, addr s)
  (code, fromBits(g), fromBits(s))

## Set/clear the hidden-from-host-enumeration bit of an own
## property; false when the key is absent.
proc objectSetSlotHidden*(rt: Runtime, obj: Value, key: KeyId,
    hidden: bool): bool =
  vancodeObjectSetSlotHidden(rt, bitsOf(obj), uint64(uint32(key)),
    if hidden: 1.cint else: 0.cint) != 0

## Slot kind byte of a shape slot (0 = plain data, bit 0 accessor,
## bit 1 hidden, bit 2 non-writable, bit 3 non-configurable;
## -1 when invalid).
proc shapeSlotKind*(rt: Runtime, shapeId: uint32, idx: int): int =
  int(vancodeShapeSlotKind(rt, uint64(shapeId), int64(idx)))

## Prototype-walking slot-kind lookup (-1 when absent, else the
## kind byte of the first found property).
proc objectLookupSlotKind*(rt: Runtime, obj: Value, key: KeyId): int =
  int(vancodeObjectLookupSlotKind(rt, bitsOf(obj), uint64(uint32(key))))

## Replace an own property's slot kind byte; false when absent.
proc objectSetSlotKind*(rt: Runtime, obj: Value, key: KeyId,
    kind: int): bool =
  vancodeObjectSetSlotKind(rt, bitsOf(obj), uint64(uint32(key)),
    int64(kind)) != 0

## Set/clear the sealed flag on an object's shape.
proc objectSetSealed*(rt: Runtime, obj: Value, sealed: bool): bool =
  vancodeObjectSetSealed(rt, bitsOf(obj),
    if sealed: 1.cint else: 0.cint) != 0

## Whether the object's shape is sealed (no new properties).
proc objectIsSealed*(rt: Runtime, obj: Value): bool =
  vancodeObjectIsSealed(rt, bitsOf(obj)) != 0

## Whether the object is frozen (sealed, all slots
## non-configurable, all data slots non-writable).
proc objectIsFrozen*(rt: Runtime, obj: Value): bool =
  vancodeObjectIsFrozen(rt, bitsOf(obj)) != 0

## Raw object slot by offset (empty when out of range).
proc objectGet*(v: Value, idx: int): Value =
  fromBits(vancodeObjectGet(bitsOf(v), int64(idx)))

## Raw object slot write; true on success.
proc objectSet*(v: Value, idx: int, value: Value) =
  discard vancodeObjectSet(bitsOf(v), int64(idx), bitsOf(value))

proc setObjectPrototype*(rt: Runtime, obj: Value, proto: Value) =
  ## Replace an object's shape prototype, preserving its own slots.
  if rt != nil:
    discard vancodeSetObjectPrototype(rt, bitsOf(obj), bitsOf(proto))

## Shape id of an object value (0 when not an object).
proc objectShapeId*(v: Value): uint32 =
  uint32(vancodeObjectShapeId(bitsOf(v)))

## Number of slots in the object's shape.
proc objectSlotCount*(v: Value): int =
  int(vancodeObjectSlotCount(bitsOf(v)))

## Slot offset of `key` in the object's shape, or -1.
proc objectOffsetOfKey*(rt: Runtime, obj: Value, key: KeyId): int =
  int(vancodeObjectOffsetOfKey(rt, bitsOf(obj), uint64(uint32(key))))

## Prototype shape linked from `shapeId` (0 = none).
proc shapePrototype*(rt: Runtime, shapeId: uint32): Value =
  fromBits(vancodeShapePrototype(rt, uint64(shapeId)))

## Number of keys in a shape.
proc shapeKeyCount*(rt: Runtime, shapeId: uint32): int =
  int(vancodeShapeKeyCount(rt, uint64(shapeId)))

## Key id at slot `idx` of a shape (0 when out of range).
proc shapeKeyAt*(rt: Runtime, shapeId: uint32, idx: int): KeyId =
  KeyId(uint32(vancodeShapeKeyAt(rt, uint64(shapeId), int64(idx))))

## Byte length of a key's name, or -1 when invalid.
proc keyLength*(rt: Runtime, key: KeyId): int =
  int(vancodeKeyLength(rt, uint64(uint32(key))))

## Byte of a key's name, or -1 when invalid.
proc keyByteAt*(rt: Runtime, key: KeyId, idx: int): char =
  char(uint8(vancodeKeyByteAt(rt, uint64(uint32(key)), int64(idx))))

## Decoded flat UTF-8 text of a string value in one backend pass
## (ropes flattened backend-side; lone surrogates become U+FFFD).
## "" for non-string values.
proc stringCopyUtf8*(rt: Runtime, v: Value): string =
  let need = vancodeStringCopyUtf8(rt, bitsOf(v), nil, 0)
  if need <= 0:
    return ""
  result = newString(int(need))
  discard vancodeStringCopyUtf8(rt, bitsOf(v),
    cast[pointer](addr result[0]), need)

## Bulk copy of a key's name bytes. "" for invalid keys.
proc keyCopyBytes*(rt: Runtime, key: KeyId): string =
  let need = vancodeKeyCopyBytes(rt, uint64(uint32(key)), nil, 0)
  if need <= 0:
    return ""
  result = newString(int(need))
  discard vancodeKeyCopyBytes(rt, uint64(uint32(key)),
    cast[pointer](addr result[0]), need)

## Frame slot read by index (empty value when out of range).
proc frameSlot*(ctx: pointer, idx: int): Value =
  fromBits(vancodeFrameSlot(ctx, int64(idx)))

## Frame slot write by index; true on success.
proc setFrameSlot*(ctx: pointer, idx: int, v: Value) =
  discard vancodeSetFrameSlot(ctx, int64(idx), bitsOf(v))

# Host-side wrappers used by the module loader.

## Create a JIT run state bound to `rt`.
proc createRunState*(rt: Runtime): pointer =
  vancodeCreateRunState(rt)

## Install the intrinsic-classifier hook on a run state.
proc setHostIntrinsic*(state: pointer, fn: pointer) =
  if state != nil:
    vancodeSetHostIntrinsic(state, fn)

## Install the ctx-carrying fast-entry resolver hook on a run state.
proc setHostResolve2*(state: pointer, fn: pointer) =
  if state != nil:
    vancodeSetHostResolve2(state, fn)

## Enable/disable the string-add concat fast path on a run state.
proc setStringAddConcat*(state: pointer, enabled: bool) =
  if state != nil:
    vancodeSetStringAddConcat(state, if enabled: 1.cint else: 0.cint)

## Destroy a run state.
proc destroyRunState*(state: pointer) =
  if state != nil:
    vancodeDestroyRunState(state)

## Create unlinked code from an instruction array (copied).
proc createUnlinked*(instrs: pointer, count, paramCount, frameSize: int64,
    nameKey: uint64 = 0, isAsync: bool = false): pointer =
  vancodeCreateUnlinked(instrs, count, paramCount, frameSize, nameKey,
    if isAsync: 1'i64 else: 0'i64)

## Create unlinked code with a per-instruction packed `(ln shl 32) or
## col` loc table and source path (copied); callers without locs use
## `createUnlinked`.
proc createUnlinkedLoc*(instrs: pointer, count, paramCount, frameSize: int64,
    nameKey: uint64, isAsync: bool, locs: seq[uint64],
    sourcePath: string): pointer =
  let locPtr = if locs.len > 0: cast[pointer](addr locs[0]) else: nil
  vancodeCreateUnlinkedLoc(instrs, count, paramCount, frameSize, nameKey,
    if isAsync: 1'i64 else: 0'i64, locPtr, int64(locs.len),
    if sourcePath.len > 0: sourcePath.cstring else: nil.cstring)

## Current instruction pc of a context (-1 without).
proc contextPc*(ctx: pointer): int =
  if ctx == nil: -1 else: int(vancodeContextPc(ctx))

## Packed `(ln shl 32) or col` source location recorded for
## instruction `pc` of a context's code (0 = none recorded).
proc contextLocPacked*(ctx: pointer, pc: int): uint64 =
  if ctx == nil: 0'u64 else: vancodeContextLoc(ctx, int64(pc))

## Unpacked `(ln, col)` for instruction `pc` of a context's code
## (`(0, 0)` when no location was recorded).
proc contextLocAt*(ctx: pointer, pc: int): tuple[ln, col: int] =
  let packed = contextLocPacked(ctx, pc)
  (int(uint32(packed shr 32)), int(uint32(packed and 0xFFFF_FFFF'u64)))

## Source path of a context's code ("" when unknown).
proc contextSourcePath*(ctx: pointer): string =
  if ctx == nil:
    return ""
  let total = vancodeContextSource(ctx, nil, 0)
  if total <= 0:
    return ""
  result = newString(int(total))
  discard vancodeContextSource(ctx, addr result[0], total)

## Source location of a context's current instruction: its code's
## source path plus the `(ln, col)` recorded for the context pc.
proc contextLoc*(ctx: pointer): tuple[path: string, ln, col: int] =
  if ctx == nil:
    return ("", 0, 0)
  let (ln, col) = contextLocAt(ctx, contextPc(ctx))
  (contextSourcePath(ctx), ln, col)

## Destroy an unlinked code object.
proc destroyUnlinked*(code: pointer) =
  if code != nil:
    vancodeDestroyUnlinked(code)

## Link unlinked code into a code block with a constant pool.
proc createCodeBlock*(rt: Runtime, id: uint64, unlinked: pointer,
    constants: pointer, constantCount: int64): pointer =
  vancodeCreateCodeBlock(rt, id, unlinked, constants, constantCount)

## Link unlinked code into a code block bound to a runtime module.
proc createCodeBlockInModule*(rt: Runtime, moduleId: uint64, id: uint64,
    unlinked: pointer, constants: pointer, constantCount: int64): pointer =
  vancodeCreateCodeBlockInModule(rt, moduleId, id, unlinked, constants,
    constantCount)

## Create (or fetch) a runtime module with `globalCount` global slots; true on success.
proc createModule*(rt: Runtime, moduleId: uint64, globalCount: int): bool =
  rt != nil and vancodeCreateModule(rt, moduleId, int64(globalCount)) != 0

## Read a module global slot; true (and `outValue` written) on success.
proc moduleGetGlobal*(rt: Runtime, moduleId: uint64,
    idx: int): tuple[value: Value, ok: bool] =
  if rt == nil or idx < 0:
    return (emptyValue(), false)
  var outBits: uint64 = 0
  let ok = vancodeModuleGetGlobal(rt, moduleId, int64(idx), addr outBits)
  (fromBits(outBits), ok != 0)

## Write a module global slot; true on success.
proc moduleSetGlobal*(rt: Runtime, moduleId: uint64, idx: int,
    value: Value): bool =
  rt != nil and idx >= 0 and
    vancodeModuleSetGlobal(rt, moduleId, int64(idx), bitsOf(value)) != 0

## The module's GC-traced namespace object (empty when none/linked unknown).
proc moduleNamespace*(rt: Runtime, moduleId: uint64): Value =
  if rt == nil: emptyValue()
  else: fromBits(vancodeModuleNamespace(rt, moduleId))

## Link `value` as the module's namespace object; true on success.
proc setModuleNamespace*(rt: Runtime, moduleId: uint64, value: Value): bool =
  rt != nil and
    vancodeSetModuleNamespace(rt, moduleId, bitsOf(value)) != 0

## Module init-state byte, or -1 when the module is unknown.
proc moduleInitState*(rt: Runtime, moduleId: uint64): int =
  if rt == nil: -1
  else: int(vancodeModuleInitState(rt, moduleId))

## Set the module init-state byte; true on success.
proc setModuleInitState*(rt: Runtime, moduleId: uint64, state: int): bool =
  rt != nil and state >= 0 and state <= 255 and
    vancodeSetModuleInitState(rt, moduleId, cint(state)) != 0

## Destroy a code block (and its JIT code).
proc destroyCodeBlock*(rt: Runtime, cb: pointer) =
  if rt != nil and cb != nil:
    vancodeDestroyCodeBlock(rt, cb)

## Push a GC root; returns the root index (-1 on failure).
proc pushRoot*(rt: Runtime, v: Value): int =
  int(vancodePushRoot(rt, bitsOf(v)))

## Pop one GC root and return its value (empty when none).
proc popRoot*(rt: Runtime): Value =
  fromBits(vancodePopRoot(rt))

proc collectGarbage*(rt: Runtime): int64 =
  ## Force a collection and return the number of swept cells.
  if rt == nil: 0
  else: vancodeCollect(rt)

## Raw execute entry on a run state with explicit hook pointers (loader use).
proc executeRaw*(state, cb, hookCtx, ext, host, resolve: pointer,
    outResult: ptr uint64): int32 =
  vancodeExecuteRaw(state, cb, hookCtx, ext, host, resolve, outResult)

proc currentExecContext*(rt: Runtime): pointer =
  ## Opaque exec-context handle for the run active on this thread
  ## (inside host hooks), or nil outside a run. Pair with
  ## `callFunction` for host-to-guest reentrant calls.
  if rt == nil:
    nil
  else:
    vancodeCurrentContext(rt)

proc callFunction*(rt: Runtime, fn: Value, args: openArray[Value],
    thisValue: Value = emptyValue(), maxSteps: int64 = 0,
    isNewTarget: bool = false):
    tuple[result: Value, status: int32] =
  ## Invoke a function value from a host hook running on `rt`'s
  ## active context (see `currentExecContext`). Returns the run
  ## status; on `runUncaughtThrow` the result holds the thrown
  ## value. Outside a run (no current context) returns `runError`.
  let ctx = currentExecContext(rt)
  if ctx == nil:
    return (emptyValue(), runError)
  var argBits: seq[uint64] = @[]
  for a in args:
    argBits.add(bitsOf(a))
  var outBits: uint64 = 0
  let status = vancodeCallFunction(ctx, bitsOf(fn),
    if argBits.len > 0: addr argBits[0] else: nil,
    int64(argBits.len), bitsOf(thisValue), maxSteps,
    if isNewTarget: 1'i32 else: 0'i32, addr outBits)
  (fromBits(outBits), status)

proc executeFunction*(state: pointer, fn: Value, args: openArray[Value],
    thisValue: Value = emptyValue(), maxSteps: int64 = 0,
    hookCtx: pointer = nil, ext: ExtensionProc = nil,
    host: HostCallProc = nil, resolve: HostResolveProc = nil):
    tuple[result: Value, status: int32] =
  ## Invoke a function value out-of-VM on a fresh top-level context
  ## (event loops, embedded drivers) with the caller's hooks.
  if state == nil:
    return (emptyValue(), runError)
  var argBits: seq[uint64] = @[]
  for a in args:
    argBits.add(bitsOf(a))
  var outBits: uint64 = 0
  let status = vancodeExecuteFunction(state, bitsOf(fn),
    if argBits.len > 0: addr argBits[0] else: nil,
    int64(argBits.len), bitsOf(thisValue), maxSteps, hookCtx, ext,
    host, resolve, addr outBits)
  (fromBits(outBits), status)

proc executeFunctionPtr*(state: pointer, fn: Value,
    args: ptr UncheckedArray[Value], argc: int32,
    thisValue: Value = emptyValue(), maxSteps: int64 = 0,
    hookCtx: pointer = nil, ext: ExtensionProc = nil,
    host: HostCallProc = nil, resolve: HostResolveProc = nil):
    tuple[result: Value, status: int32] =
  ## Pointer+argc variant of `executeFunction` (no intermediate
  ## seq allocation; args are read synchronously by the callee
  ## frame fill, and Value is layout-identical to its bits).
  if state == nil:
    return (emptyValue(), runError)
  var outBits: uint64 = 0
  let status = vancodeExecuteFunction(state, bitsOf(fn),
    if argc > 0: cast[pointer](args) else: nil,
    int64(argc), bitsOf(thisValue), maxSteps, hookCtx, ext,
    host, resolve, addr outBits)
  (fromBits(outBits), status)

proc executeFunctionSuspended*(state: pointer, fn: Value,
    args: openArray[Value], thisValue: Value = emptyValue(),
    maxSteps: int64 = 0,
    hookCtx: pointer = nil, ext: ExtensionProc = nil,
    host: HostCallProc = nil, resolve: HostResolveProc = nil):
    tuple[result: Value, status: int32, handle: uint64] =
  ## `executeFunction` plus the parked-tree handle (`runSuspended`
  ## status only; 0 otherwise). Async functions report their minted
  ## promise as `result`.
  if state == nil:
    return (emptyValue(), runError, 0'u64)
  var argBits: seq[uint64] = @[]
  for a in args:
    argBits.add(bitsOf(a))
  var outBits: uint64 = 0
  var outHandle: uint64 = 0
  let status = vancodeExecuteFunctionSuspended(state, bitsOf(fn),
    if argBits.len > 0: addr argBits[0] else: nil,
    int64(argBits.len), bitsOf(thisValue), maxSteps, hookCtx, ext,
    host, resolve, addr outBits, addr outHandle)
  (fromBits(outBits), status, outHandle)

proc resumeSuspended*(state: pointer, handle: uint64,
    mode: int32, v: Value, maxSteps: int64 = 0,
    hookCtx: pointer = nil, ext: ExtensionProc = nil,
    host: HostCallProc = nil, resolve: HostResolveProc = nil):
    tuple[result: Value, status: int32, handle: uint64] =
  ## Drive one segment of a parked async root. `mode` 0 delivers
  ## `v` as the awaited value; 1 unwinds it as the rejection;
  ## 2 unwinds it as a generator return completion.
  ## Re-parks return the (same) handle with `runSuspended`.
  if state == nil or handle == 0:
    return (emptyValue(), runError, 0'u64)
  var outBits: uint64 = 0
  var outHandle: uint64 = 0
  let status = vancodeResumeSuspended(state, handle, int64(mode),
    bitsOf(v), maxSteps, hookCtx, ext, host, resolve, addr outBits,
    addr outHandle)
  (fromBits(outBits), status, outHandle)

proc destroySuspended*(handle: uint64) =
  ## Release a parked async root without settling it.
  if handle != 0:
    discard vancodeDestroySuspended(handle)

proc setAsyncHooks*(state: pointer, hookCtx: pointer,
    mint: AsyncMintProc, settle: AsyncSettleProc,
    suspended: SuspendedProc): bool =
  ## Register the async-function hooks for a run state. All three
  ## procs must be plain cdecl function pointers (no captures).
  if state == nil:
    return false
  vancodeSetAsyncHooks(state, hookCtx, cast[pointer](mint),
    cast[pointer](settle), cast[pointer](suspended)) != 0
