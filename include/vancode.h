/*
 * vancode.h — C embedding API for the vancode runtime.
 *
 * Copyright (c) 2026 OpenPeeps
 *
 * Permission is hereby granted, free of charge, to any person obtaining a
 * copy of this software and associated documentation files (the "Software"),
 * to deal in the Software without restriction, including without limitation
 * the rights to use, copy, modify, merge, publish, distribute, sublicense,
 * and/or sell copies of the Software, and to permit persons to whom the
 * Software is furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included
 * in all copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
 * OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
 * MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
 * IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
 * CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
 * TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
 * SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 *
 * ------------------------------------------------------------------------
 *
 * vancode is a register-based bytecode VM/JIT written in Nim. This header
 * is the stable C ABI of the embeddable library (libvancode): it lets a C
 * (or C++) host create a runtime, build or load code blocks, run them on
 * the interpreter and JIT tiers, and service host/extension calls.
 * Language frontends normally talk to the Nim API instead; this header is
 * for embedders and native addons.
 * Source Code: https://github.com/openpeeps/vancode
 *
 * Values
 * ------
 * Every value crossing this ABI is a `uint64_t` tagged word (NaN-boxed):
 * immediates (int32, double, bool, nil, undefined) live inline in the
 * word, heap values (strings, arrays, objects, functions) are tagged
 * pointers. The value `0` is the empty/invalid sentinel: creators return
 * it on failure and predicates/accessors document `-1`/`0` results for
 * values of the wrong kind. Check kinds with vancode_is_int32 /
 * vancode_is_double / vancode_is_cell before reading a value.
 *
 * Heap values are not rooted automatically. A value returned by a creator
 * (e.g. vancode_string_from_cstr) may be collected at the next allocation
 * unless you keep it alive: push it as a GC root (vancode_push_root),
 * store it in a frame/object/array reachable from a root, or consume it
 * immediately. Runtimes, code blocks, contexts and run states are opaque
 * pointers with matching destroy functions; destroy them before the
 * runtime they belong to.
 *
 * Lifecycle sketch:
 *
 *     vancodeNimMain();                                  // once, at load
 *     VanCodeRuntime *rt = vancode_create_runtime();
 *     ... build code blocks, run them ...
 *     vancode_destroy_runtime(rt);
 *     vancodeNimDestroyGlobals();                        // once, at unload
 *
 * Conventions: functions returning `int` are boolean-style (1 = success /
 * true, 0 = failure / false) unless documented otherwise; `int64_t`
 * getters return -1 on an invalid argument. Unless noted, pointers must
 * be non-NULL and owned by the caller as described per function.
 */

#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ------------------------------------------------------------------------
 * Library initialization
 * ------------------------------------------------------------------------ */

/* Generated Nim runtime initialization for this library build. Call once
 * before creating a runtime (with --nimMainPrefix:vancode these are the
 * symbol names emitted by the Nim compiler). */
void vancodeNimMain(void);

/* Tear down Nim globals. Call once when unloading the library, after the
 * last runtime has been destroyed. */
void vancodeNimDestroyGlobals(void);

/* ------------------------------------------------------------------------
 * Opaque handles
 * ------------------------------------------------------------------------ */

typedef struct VanCodeRuntime VanCodeRuntime;
typedef struct VanCodeCodeBlock VanCodeCodeBlock;
typedef struct VanCodeUnlinkedCode VanCodeUnlinkedCode;
typedef struct VanCodeExecContext VanCodeExecContext;
typedef struct VanCodeRunState VanCodeRunState;

/* ------------------------------------------------------------------------
 * Runtime, garbage collection, and roots
 * ------------------------------------------------------------------------ */

/* Create one owned runtime (heap + module registry + code cache).
 * Returns NULL on failure. */
VanCodeRuntime *vancode_create_runtime(void);

/* Destroy a runtime and everything registered with it. Destroy all code
 * blocks, contexts, and run states belonging to `rt` first. */
void vancode_destroy_runtime(VanCodeRuntime *rt);

/* Run one GC collection. Returns the number of swept cells, or -1 for an
 * invalid runtime. */
int64_t vancode_collect(VanCodeRuntime *rt);

/* Current allocated heap bytes, or -1 for an invalid runtime. */
int64_t vancode_heap_bytes(VanCodeRuntime *rt);

/* Push `v` onto the runtime's explicit root stack so the collector keeps
 * it alive. Returns the root index, or -1 on failure. Pair pushes with
 * pops in LIFO order. */
int64_t vancode_push_root(VanCodeRuntime *rt, uint64_t v);

/* Pop one explicit root and return its value (0 when the stack is empty).
 * The popped value itself is not kept alive by this call. */
uint64_t vancode_pop_root(VanCodeRuntime *rt);

/* ------------------------------------------------------------------------
 * Primitive values
 * ------------------------------------------------------------------------ */

/* Box an int32 immediate. */
uint64_t vancode_make_int32(int32_t v);

/* Box a double immediate. NaN inputs are purified to the canonical NaN
 * encoding so values stay comparable bit-wise where the runtime requires
 * it. */
uint64_t vancode_make_double(double v);

/* Kind predicates: 1 when `v` has the kind, else 0. */
int vancode_is_int32(uint64_t v);
int vancode_is_double(uint64_t v);
int vancode_is_cell(uint64_t v); /* any heap-allocated value */

/* Read an immediate back out. Return 0 / 0.0 when `v` is not of the
 * requested kind; check with the predicates first if that matters. */
int32_t vancode_as_int32(uint64_t v);
double vancode_as_double(uint64_t v);

/* ------------------------------------------------------------------------
 * Instructions and opcodes
 * ------------------------------------------------------------------------ */

/* One bytecode instruction. The layout is part of the ABI (40 bytes,
 * statically asserted below): `unlinked` code stores arrays of these and
 * `vancode_create_unlinked` copies them. Operand meaning per opcode:
 * `dst` is the destination frame slot (-1 = none), `a`/`b` are source
 * frame slots (or a slot base for calls), `imm` is the immediate operand
 * (literal value, jump target pc, argument count, or constant index,
 * depending on the opcode), `key` is an interned-string key id used by
 * property/global operations, `site` is the instruction's own pc (set by
 * the creator; used for feedback/profile sites), and `flags` carries
 * opcode modifiers (e.g. instrFlagThisBeforeArgs on calls). */
typedef struct VanCodeInstr {
  uint16_t op;    /* VANCODE_OP_* opcode id */
  int32_t dst;    /* destination slot, or -1 */
  int32_t a;      /* first source slot / slot base */
  int32_t b;      /* second source slot */
  int64_t imm;    /* immediate: literal, jump target, argc, or const idx */
  uint32_t key;   /* interned key id (see vancode_intern_key) */
  int32_t site;   /* feedback site id (normally the instruction pc) */
  uint32_t flags; /* opcode modifier flags */
} VanCodeInstr;

_Static_assert(sizeof(VanCodeInstr) == 40, "VanCodeInstr size");
_Static_assert(offsetof(VanCodeInstr, dst) == 4, "VanCodeInstr.dst offset");
_Static_assert(offsetof(VanCodeInstr, imm) == 16, "VanCodeInstr.imm offset");
_Static_assert(offsetof(VanCodeInstr, key) == 24, "VanCodeInstr.key offset");
_Static_assert(offsetof(VanCodeInstr, flags) == 32, "VanCodeInstr.flags offset");

/* Core opcode ids. Ids >= 1000 are reserved for host-extension opcodes
 * dispatched to the extension hook (see VanCodeExtensionFn); the core
 * instruction set ends at VANCODE_OP_EXTENSION. */
enum {
  /* constants and data movement */
  VANCODE_OP_NOP = 0,
  VANCODE_OP_LOAD_EMPTY = 1,
  VANCODE_OP_MOVE = 2,
  VANCODE_OP_LOAD_INT32 = 3,
  VANCODE_OP_LOAD_CONST = 4,

  /* int32 arithmetic (fast path; numeric ops below coerce) */
  VANCODE_OP_ADD_INT32 = 5,
  VANCODE_OP_SUB_INT32 = 6,
  VANCODE_OP_MUL_INT32 = 7,
  VANCODE_OP_DIV_INT32 = 8,
  VANCODE_OP_MOD_INT32 = 9,

  /* numeric arithmetic (int32/double coercion per operand kinds) */
  VANCODE_OP_ADD_NUMBER = 10,
  VANCODE_OP_SUB_NUMBER = 11,
  VANCODE_OP_MUL_NUMBER = 12,
  VANCODE_OP_DIV_NUMBER = 13,
  VANCODE_OP_MOD_NUMBER = 14,

  /* comparisons (result is a bool immediate) */
  VANCODE_OP_EQ = 15,
  VANCODE_OP_LT = 16,
  VANCODE_OP_LE = 17,
  VANCODE_OP_GT = 18,
  VANCODE_OP_GE = 19,

  /* control flow; jump targets are absolute pc values in `imm` */
  VANCODE_OP_JUMP = 20,
  VANCODE_OP_JUMP_IF_FALSE = 21,
  VANCODE_OP_JUMP_IF_TRUE = 22,
  VANCODE_OP_RETURN = 23,
  VANCODE_OP_THROW = 24,
  VANCODE_OP_LOOP_HINT = 25, /* imm = tier-charge amount for OSR checks */
  VANCODE_OP_HALT = 26,

  /* calls, indexing, and properties */
  VANCODE_OP_CALL_HOST = 27, /* host hook call; callee slot holds host id */
  VANCODE_OP_GET_LENGTH = 28,
  VANCODE_OP_GET_INDEX = 29,
  VANCODE_OP_SET_INDEX = 30,
  VANCODE_OP_GET_PROPERTY = 31, /* property key in `key` */
  VANCODE_OP_SET_PROPERTY = 32,
  VANCODE_OP_CALL = 33,

  /* bitwise operations (int32 operands) */
  VANCODE_OP_BIT_AND = 34,
  VANCODE_OP_BIT_OR = 35,
  VANCODE_OP_BIT_XOR = 36,
  VANCODE_OP_SHL = 37,
  VANCODE_OP_SHR = 38,
  VANCODE_OP_USHR = 39,
  VANCODE_OP_BIT_NOT = 40,
  VANCODE_OP_NE = 41,
  VANCODE_OP_IS_NUMBER = 42,

  /* define an accessor property: a.key := {get: b, set: dst}; the key
   * is the baked `key` when instruction flag bit 0 is set, else the
   * key value lives in slot `imm`. An undefined getter/setter slot
   * means "absent side" (redefinition keeps the previous side). */
  VANCODE_OP_DEFINE_ACCESSOR = 43,
  VANCODE_OP_NEG_NUMBER = 44,
  VANCODE_OP_NOT = 45,
  VANCODE_OP_TYPEOF = 46,

  /* fused compare-and-branch: jump to pc in `dst` when the relation
   * holds; immediate forms carry float64 bits of the bound in `imm`.
   * Statically-numeric operands only by construction. */
  VANCODE_OP_JUMP_IF_LT_IMM = 47,
  VANCODE_OP_JUMP_IF_LE_IMM = 48,
  VANCODE_OP_JUMP_IF_GT_IMM = 49,
  VANCODE_OP_JUMP_IF_GE_IMM = 50,
  VANCODE_OP_JUMP_IF_EQ_IMM = 51,
  VANCODE_OP_JUMP_IF_NE_IMM = 52,
  VANCODE_OP_JUMP_IF_LT = 53,
  VANCODE_OP_JUMP_IF_LE = 54,
  VANCODE_OP_JUMP_IF_GT = 55,
  VANCODE_OP_JUMP_IF_GE = 56,
  VANCODE_OP_JUMP_IF_EQ = 57,
  VANCODE_OP_JUMP_IF_NE = 58,

  /* number arithmetic with immediate right operand (float64 bits
   * in `imm`); semantics mirror the register-register forms */
  VANCODE_OP_ADD_NUMBER_IMM = 59,
  VANCODE_OP_SUB_NUMBER_IMM = 60,
  VANCODE_OP_MUL_NUMBER_IMM = 61,
  VANCODE_OP_DIV_NUMBER_IMM = 62,
  VANCODE_OP_MOD_NUMBER_IMM = 63,

  /* marker: first host-extension opcode id */
  VANCODE_OP_EXTENSION = 1000
};

/* Run statuses returned by the execution entry points. */
enum {
  VANCODE_RUN_RUNNING = 0,         /* still executing */
  VANCODE_RUN_DONE = 1,            /* halted without a result value */
  VANCODE_RUN_RETURN = 2,          /* finished; result is in the out slot */
  VANCODE_RUN_UNCAUGHT_THROW = 3,  /* finished by a throw; out holds it */
  VANCODE_RUN_ERROR = 4,           /* hard runtime error (bad operands...) */
  VANCODE_RUN_TIER_CHECK = 5,      /* budget spent; call again to resume */
  VANCODE_RUN_UNHANDLED_OP = 6,    /* no hook handled an extension opcode */
  VANCODE_RUN_SUSPENDED = 7        /* parked at an await (async) */
};

/* Result codes for host-call hooks (VanCodeHostCallFn and host-function
 * cells). The extension hook uses the first two only: nonzero = handled,
 * 0 = unhandled. */
enum {
  VANCODE_HOST_UNHANDLED = 0, /* hook declined; caller tries the next path */
  VANCODE_HOST_HANDLED = 1,   /* success; *out_value has been written */
  VANCODE_HOST_THROW = 2      /* throw *out_value in script code */
};

/* ------------------------------------------------------------------------
 * Strings
 * ------------------------------------------------------------------------ */

/* Create a Latin-1 byte string from a NUL-terminated buffer. Returns 0 on
 * failure; the result is not rooted (see the file header). */
uint64_t vancode_string_from_cstr(VanCodeRuntime *rt, const char *s);

/* Create a byte string from an explicit-length buffer (may contain NULs
 * and non-UTF8 bytes). Returns 0 on failure. */
uint64_t vancode_string_from_bytes(VanCodeRuntime *rt, const void *data,
                                   int64_t length);

/* Create a UTF-16 string cell from 16-bit code units. */
uint64_t vancode_string_from_utf16(VanCodeRuntime *rt, const uint16_t *units,
                                   int64_t length);

/* String length in bytes/code units per encoding, or -1 when `v` is not
 * a string cell. Length answers without flattening rope strings. */
int64_t vancode_string_length(uint64_t v);

/* One raw byte of a Latin-1 string (0..255), or -1 when invalid. */
int vancode_string_byte_at(uint64_t v, int64_t idx);

/* One code unit of any string encoding, or -1 when invalid. */
int vancode_string_unit_at(uint64_t v, int64_t idx);

/* String encoding id: 1 = Latin-1 bytes, 2 = UTF-16 units, -1 = not a
 * string cell (as reported by vancode_string_encoding on the
 * unflattened cell). */
int vancode_string_encoding(uint64_t v);

/* Content equality (1/0), seeing through rope structure. */
int vancode_string_equals(uint64_t a, uint64_t b);

/* Rope concatenation: O(1), does not copy either operand. Returns 0 when
 * either operand is not a string cell. */
uint64_t vancode_string_concat(VanCodeRuntime *rt, uint64_t a, uint64_t b);

/* Materialize a (possibly rope) string into a flat cell of the same
 * encoding. Returns `v` unchanged when already flat. */
uint64_t vancode_string_flatten(VanCodeRuntime *rt, uint64_t v);

/* Single-unit string cell for `unit` (Latin-1 byte or UTF-16 unit). */
uint64_t vancode_string_char(VanCodeRuntime *rt, int32_t unit);

/* Numeric code unit at `idx` (for host intrinsics), or -1 when invalid. */
int vancode_string_char_code_at(VanCodeRuntime *rt, uint64_t v, int64_t idx);

/* One-unit string cell at `idx`, or 0 when invalid. */
uint64_t vancode_string_char_at(VanCodeRuntime *rt, uint64_t v, int64_t idx);

/* ------------------------------------------------------------------------
 * Objects, shapes, and keys
 * ------------------------------------------------------------------------
 * Objects are records laid out by a shape: an immutable list of property
 * keys (interned ids) in slot order. Adding a property transitions the
 * object to a derived shape; shapes are cached per (parent, key) pair so
 * objects with the same history share layout and inline caches hit. */

/* Intern a NUL-terminated string as a property/global key. Key ids are
 * runtime-scoped and stable for the runtime's lifetime. */
uint64_t vancode_intern_key(VanCodeRuntime *rt, const char *s);

/* Intern a key from explicit byte length (may contain NULs). */
uint64_t vancode_intern_key_bytes(VanCodeRuntime *rt, const void *data,
                                  int64_t length);

/* Byte length of a key's name, or -1 when `key` is not a key cell. */
int64_t vancode_key_length(VanCodeRuntime *rt, uint64_t key);

/* One byte of a key's name (0..255), or -1 when invalid. */
int vancode_key_byte_at(VanCodeRuntime *rt, uint64_t key, int64_t idx);

/* The empty shape (no properties). */
uint64_t vancode_empty_shape(VanCodeRuntime *rt);

/* Shape obtained by appending `key` to `parent` (cached; returns the
 * parent unchanged when the key is already present). */
uint64_t vancode_transition_shape(VanCodeRuntime *rt, uint64_t parent,
                                  uint64_t key);

/* New empty object with the given shape id. */
uint64_t vancode_new_object(VanCodeRuntime *rt, uint64_t shape_id);

/* New object whose prototype is `proto` (0 = no prototype chain). */
uint64_t vancode_new_object_with_prototype(VanCodeRuntime *rt,
                                           uint64_t proto);

/* Add (or replace) a property, transitioning the object's shape.
 * Returns the updated object value (objects are mutated in place when
 * the shape already has the slot). */
uint64_t vancode_object_add_property(VanCodeRuntime *rt, uint64_t obj,
                                     uint64_t key, uint64_t value);

/* Generic behaviors a host can bind to an opCustom identifier
 * (register-once per runtime). New kinds append at the end. */
typedef enum VanCodeCustomOpKind {
  VANCODE_CUSTOM_ENTRY_THIS = 0 /* dst := current call's receiver */
} VanCodeCustomOpKind;

/* Bind an opCustom identifier name to a generic behavior kind.
 * Returns 1 when the binding applies (new or already matching),
 * 0 on a conflicting rebind or bad arguments. */
int vancode_register_custom_op(VanCodeRuntime *rt, const char *name,
                               int64_t kind);

/* Set an object's prototype, preserving its own slots. Returns 1 on
 * success, 0 when `obj` is not an object cell. */
int vancode_set_object_prototype(VanCodeRuntime *rt, uint64_t obj,
                                 uint64_t proto);

/* Property lookup following the prototype chain. Returns 1 and writes
 * *out_value when found, else 0. */
int vancode_object_lookup(VanCodeRuntime *rt, uint64_t obj, uint64_t key,
                          uint64_t *out_value);

/* Own-property lookup only (no prototype walk). */
int vancode_object_lookup_own(VanCodeRuntime *rt, uint64_t obj, uint64_t key,
                              uint64_t *out_value);

/* Raw slot access by offset (shape-relative). Out-of-range reads return
 * 0; writes return 1 on success, 0 when out of range. */
uint64_t vancode_object_get(uint64_t obj, int64_t idx);
int vancode_object_set(uint64_t obj, int64_t idx, uint64_t val);

/* Define (or replace) an accessor property with the given
 * getter/setter pair (either may be the undefined value). Returns
 * the object value (0 when `obj` is not an object cell). Reads and
 * writes through the property invoke the accessor in every tier. */
uint64_t vancode_object_define_accessor(VanCodeRuntime *rt, uint64_t obj,
                                        uint64_t key, uint64_t getter,
                                        uint64_t setter);

/* Convert an own accessor property back to a data property holding
 * undefined. Returns 1 when converted, 0 otherwise. */
int vancode_object_clear_accessor(VanCodeRuntime *rt, uint64_t obj,
                                  uint64_t key);

/* Accessor descriptor queries. Return 0 = absent, 1 = data property,
 * 2 = accessor (then *out_get / *out_set hold the pair; written for
 * 1 as well, as undefined values). The lookup variant walks the
 * prototype chain; the first found property decides. */
int vancode_object_accessor(VanCodeRuntime *rt, uint64_t obj, uint64_t key,
                            uint64_t *out_get, uint64_t *out_set);
int vancode_object_lookup_accessor(VanCodeRuntime *rt, uint64_t obj,
                                   uint64_t key, uint64_t *out_get,
                                   uint64_t *out_set);

/* Set/clear the hidden-from-host-enumeration bit of an own property
 * (guest frontends map this to their non-enumerable attribute).
 * Returns 1 when the key exists, 0 otherwise. */
int vancode_object_set_slot_hidden(VanCodeRuntime *rt, uint64_t obj,
                                   uint64_t key, int hidden);

/* Slot kind byte of a shape slot: 0 = plain data, bit 0 = accessor,
 * bit 1 = hidden, bit 2 = non-writable data, bit 3 =
 * non-configurable. Returns -1 when invalid. */
int64_t vancode_shape_slot_kind(VanCodeRuntime *rt, uint64_t shape_id,
                                int64_t idx);

/* Prototype-walking slot-kind lookup for a key (-1 when absent). */
int64_t vancode_object_lookup_slot_kind(VanCodeRuntime *rt, uint64_t obj,
                                        uint64_t key);

/* Replace an own property's slot kind byte. Returns 1 when the key
 * exists, 0 otherwise. */
int vancode_object_set_slot_kind(VanCodeRuntime *rt, uint64_t obj,
                                 uint64_t key, int64_t kind);

/* Set/clear the sealed flag on an object's shape (sealed shapes
 * reject new properties). Returns 1 on objects, 0 otherwise. */
int vancode_object_set_sealed(VanCodeRuntime *rt, uint64_t obj,
                              int sealed);

/* Whether the object's shape is sealed (0 for non-objects). */
int vancode_object_is_sealed(VanCodeRuntime *rt, uint64_t obj);

/* Whether the object is frozen: sealed, every slot
 * non-configurable, every data slot non-writable. */
int vancode_object_is_frozen(VanCodeRuntime *rt, uint64_t obj);

/* Shape id of an object (0 when `obj` is not an object cell). */
uint64_t vancode_object_shape_id(uint64_t obj);

/* Number of slots in the object's shape. */
int64_t vancode_object_slot_count(uint64_t obj);

/* Slot offset of `key` in the object's shape, or -1 when absent. */
int64_t vancode_object_offset_of_key(VanCodeRuntime *rt, uint64_t obj,
                                     uint64_t key);

/* Prototype shape linked from `shape_id` (0 = none). */
uint64_t vancode_shape_prototype(VanCodeRuntime *rt, uint64_t shape_id);

/* Number of keys in a shape. */
int64_t vancode_shape_key_count(VanCodeRuntime *rt, uint64_t shape_id);

/* Key id at slot `idx` of a shape (0 when out of range). */
uint64_t vancode_shape_key_at(VanCodeRuntime *rt, uint64_t shape_id,
                              int64_t idx);

/* ------------------------------------------------------------------------
 * Arrays, typed arrays, RegExp, and DataView (host data accessors)
 * ------------------------------------------------------------------------ */

/* New array cell with room for `capacity` elements (length starts 0). */
uint64_t vancode_new_array(VanCodeRuntime *rt, int64_t capacity);

/* Element count, or -1 when `v` is not an array cell. */
int64_t vancode_array_length(uint64_t v);

/* Element at `idx`, or 0 when out of range. */
uint64_t vancode_array_get(uint64_t v, int64_t idx);

/* Write element `idx` (grows as needed). 1 on success, 0 on failure. */
int vancode_array_set(uint64_t v, int64_t idx, uint64_t val);

/* Append `val`. 1 on success, 0 on failure. */
int vancode_array_push(uint64_t v, uint64_t val);

/* Remove and return the last element (0 when empty). */
uint64_t vancode_array_pop(uint64_t v);

/* Set the logical length (truncates, or extends with empty slots). */
int vancode_array_set_length(uint64_t v, int64_t new_len);

/* New resizable byte buffer of `byte_len` zero bytes. */
uint64_t vancode_new_array_buffer(VanCodeRuntime *rt, int64_t byte_len);

/* New Uint8Array view over `buffer` starting at `byte_offset` for
 * `length` bytes. `clamped` (nonzero) enables JS-style clamped indexing
 * semantics in the host runtime. */
uint64_t vancode_new_uint8_array(VanCodeRuntime *rt, uint64_t buffer,
                                 int64_t byte_offset, int64_t length,
                                 int clamped);

/* New Uint8Array owning a copy of `len` bytes from `data`. */
uint64_t vancode_new_uint8_array_from_bytes(VanCodeRuntime *rt,
                                            const void *data, int64_t len,
                                            int clamped);

/* Byte length of an ArrayBuffer cell, -1 when `v` is not one. */
int64_t vancode_array_buffer_length(uint64_t v);

/* Length of a Uint8Array view; plain byte length for ArrayBuffers. */
int64_t vancode_bytes_length(uint64_t v);

/* Byte at `idx` of a Uint8Array/ArrayBuffer, or -1 when out of range. */
int64_t vancode_bytes_get(uint64_t v, int64_t idx);

/* Write a byte; 1 on success, 0 when out of range. */
int vancode_bytes_set(uint64_t v, int64_t idx, int val);

/* The ArrayBuffer backing a Uint8Array view (0 for plain buffers). */
uint64_t vancode_bytes_buffer(uint64_t v);

/* Byte offset of a view within its buffer. */
int64_t vancode_bytes_byte_offset(uint64_t v);

/* Whether the view uses clamped indexing (see vancode_new_uint8_array). */
int vancode_bytes_clamped(uint64_t v);

/* Copy the view's bytes into `dst` (caller provides `length` bytes).
 * Returns 1 on success, 0 on failure. */
int vancode_bytes_copy_to(uint64_t v, void *dst, int64_t len);

/* Copy `len` bytes from `src` into the view. 1 on success, 0 on failure. */
int vancode_bytes_copy_from(uint64_t v, const void *src, int64_t len);

/* New RegExp cell from a pattern string value and flags bitmask. */
uint64_t vancode_new_regexp(VanCodeRuntime *rt, uint64_t pattern, int flags);

/* Pattern string value of a RegExp cell (0 when `v` is not one). */
uint64_t vancode_regex_pattern(uint64_t v);

/* Flags bitmask of a RegExp cell. */
int64_t vancode_regex_flags(uint64_t v);

/* lastIndex cursor of a RegExp cell. */
int64_t vancode_regex_last_index(uint64_t v);

/* Set the lastIndex cursor. 1 on success, 0 when `v` is not a RegExp. */
int vancode_set_regex_last_index(uint64_t v, int64_t n);

/* New DataView over `buffer` at a byte offset/length window. */
uint64_t vancode_new_data_view(VanCodeRuntime *rt, uint64_t buffer,
                               int64_t byte_offset, int64_t byte_length);

/* Backing buffer of a DataView (0 when `v` is not one). */
uint64_t vancode_dataview_buffer(uint64_t v);

/* Window offset/length of a DataView within its buffer. */
int64_t vancode_dataview_byte_offset(uint64_t v);
int64_t vancode_dataview_byte_length(uint64_t v);

/* ------------------------------------------------------------------------
 * Code blocks, modules, and functions
 * ------------------------------------------------------------------------ */

/* Create an unlinked code object from an instruction array. The array is
 * copied; the caller keeps ownership of `instrs`. `param_count` is the
 * number of leading frame slots bound to call arguments, `frame_size`
 * the total slot count of the frame, `name_key` an interned key naming
 * the function (0 = anonymous), and `is_async` nonzero for coroutine
 * code. Returns NULL on failure. */
VanCodeUnlinkedCode *vancode_create_unlinked(const VanCodeInstr *instrs,
                                             int64_t count,
                                             int64_t param_count,
                                             int64_t frame_size,
                                             uint64_t name_key,
                                             int64_t is_async);

/* Destroy an unlinked code object not yet linked into a code block. */
void vancode_destroy_unlinked(VanCodeUnlinkedCode *code);

/* Link `unlinked` into a runtime code block under `id`, with the given
 * constant pool (`constants` are value words, copied). The code block
 * takes ownership of `unlinked`. Returns NULL on failure. */
VanCodeCodeBlock *vancode_create_codeblock(VanCodeRuntime *rt, uint64_t id,
                                           VanCodeUnlinkedCode *unlinked,
                                           const uint64_t *constants,
                                           int64_t constant_count);

/* Destroy a code block (and its compiled JIT code, if any). */
void vancode_destroy_codeblock(VanCodeRuntime *rt, VanCodeCodeBlock *cb);

/* Look up a registered code block by id (NULL when unknown). */
VanCodeCodeBlock *vancode_find_codeblock(VanCodeRuntime *rt, uint64_t id);

/* Create a function value bound to code block `cb`. `env` is the closure
 * environment value captured for the function (0 = none). */
uint64_t vancode_new_function(VanCodeRuntime *rt, VanCodeCodeBlock *cb,
                              uint64_t env);

/* Code block behind a function value (NULL when `v` is not a function
 * cell with code). */
VanCodeCodeBlock *vancode_function_codeblock(VanCodeRuntime *rt, uint64_t v);

/* --- Runtime modules ---------------------------------------------------
 * Configured modules give code blocks isolated global storage: each
 * module owns a globals array plus a GC-traced namespace object, and
 * its init function runs against that state. `module_id` is the host's
 * own id space; code blocks created per module register into it. */

/* Create (or fetch) the runtime module `module_id` with `global_count`
 * global slots. 1 on success, 0 on failure. */
int vancode_create_module(VanCodeRuntime *rt, uint64_t module_id,
                          int64_t global_count);

/* Read/write one module global slot by index. 1 on success (reads write
 * *out_value), 0 when the module or index is out of range. */
int vancode_module_get_global(VanCodeRuntime *rt, uint64_t module_id,
                              int64_t idx, uint64_t *out_value);
int vancode_module_set_global(VanCodeRuntime *rt, uint64_t module_id,
                              int64_t idx, uint64_t value);

/* The module's GC-traced namespace object (0 when the module is unknown
 * or no namespace has been linked yet). */
uint64_t vancode_module_namespace(VanCodeRuntime *rt, uint64_t module_id);

/* Link `value` as the module's namespace object. 1 on success. */
int vancode_set_module_namespace(VanCodeRuntime *rt, uint64_t module_id,
                                 uint64_t value);

/* Module init lifecycle state byte (-1 when the module is unknown).
 * Host loaders typically use 0 = fresh, 1 = initializing, 2 = done,
 * 3 = failed to make module init idempotent and reentrant-safe. */
int vancode_module_init_state(VanCodeRuntime *rt, uint64_t module_id);

/* Set the module init state (any byte 0..255). 1 on success. */
int vancode_set_module_init_state(VanCodeRuntime *rt, uint64_t module_id,
                                  int state);

/* Like vancode_create_codeblock, but bound to runtime module
 * `module_id` (which must exist). Returns NULL on failure. */
VanCodeCodeBlock *vancode_create_codeblock_in_module(VanCodeRuntime *rt,
                                                     uint64_t module_id,
                                                     uint64_t id,
                                                     VanCodeUnlinkedCode *unlinked,
                                                     const uint64_t *constants,
                                                     int64_t constant_count);

/* --- Host-function cells (native addons) ------------------------------- */

/* Entry point of a host-function cell: a native function script code can
 * call like a compiled function. Same result contract as
 * VanCodeHostCallFn (VANCODE_HOST_* codes); `args` may be NULL when
 * `argc` is 0. */
typedef int (*VanCodeHostFunctionFn)(void *host_ctx, VanCodeRuntime *rt,
                                     uint64_t this_value, uint64_t *args,
                                     int32_t argc, uint64_t *out_value);

/* Create a callable host-function cell wrapping `host_fn` with the
 * opaque `host_ctx` pointer (echoed back on every call). Returns 0 on
 * failure. One cell per export; create a fresh cell (or per-runtime
 * exports object) per runtime as needed. */
uint64_t vancode_new_host_function(VanCodeRuntime *rt, void *host_ctx,
                                   VanCodeHostFunctionFn host_fn);

/* ------------------------------------------------------------------------
 * Execution contexts and the interpreter
 * ------------------------------------------------------------------------
 * A context is one activation: code block + frame + pc + operand state.
 * Nested script calls chain contexts (parent.child); the interpreter
 * drives the chain. Host hooks may reenter the VM from inside a run
 * (see vancode_current_context / vancode_call_function). */

/* Callbacks for operations the core VM does not implement (host calls
 * and extension opcodes). `hook_ctx` is the opaque pointer registered
 * with the context/run state. Return VANCODE_HOST_HANDLED (1) with
 * *out_value written, VANCODE_HOST_THROW (2) to throw *out_value in
 * script code, or VANCODE_HOST_UNHANDLED (0) to decline. For the
 * extension hook any nonzero return means "handled". */
typedef int (*VanCodeHostCallFn)(void *hook_ctx, VanCodeRuntime *rt,
                                 uint64_t callee, uint64_t *args,
                                 int32_t argc, uint64_t *out_value);
typedef int (*VanCodeExtensionFn)(void *hook_ctx, VanCodeRuntime *rt,
                                  void *exec_ctx, const VanCodeInstr *instr,
                                  uint64_t *out_value);

/* Create a fresh activation of `cb` starting at `pc`, with `argc`
 * leading arguments already placed in frame slots 0..argc-1 by the
 * caller via the returned context's frame (or zero-filled by the
 * runtime: missing parameters read as undefined). `callee` is the
 * function value being executed (0 for top-level code), `this_value`
 * its receiver, and `return_pc` the pc to resume in the caller, or -1
 * for a top-level run. */
VanCodeExecContext *vancode_create_context(VanCodeRuntime *rt,
                                           VanCodeCodeBlock *cb, int32_t pc,
                                           uint64_t callee,
                                           uint64_t this_value,
                                           int32_t argc, int32_t return_pc);

/* Destroy a context and its frame. */
void vancode_destroy_context(VanCodeExecContext *ctx);

/* Run the interpreter on `ctx` for at most `max_steps` instructions
 * (0 or negative = the default budget). Returns a VANCODE_RUN_* status;
 * on VANCODE_RUN_TIER_CHECK, call again to resume where it stopped. */
int32_t vancode_run_interpreter(VanCodeExecContext *ctx, int64_t max_steps);

/* --- Host reentrancy ---------------------------------------------------- */

/* The context currently executing on this thread for `rt` (valid inside
 * host/extension hooks), or NULL outside a run. */
VanCodeExecContext *vancode_current_context(VanCodeRuntime *rt);

/* Invoke a function value reentrantly from a host hook running inside
 * `ctx` (same hooks/hook_ctx as the parent). Arguments are copied into
 * the child frame; missing parameters read as undefined. Returns the
 * run status; on VANCODE_RUN_UNCAUGHT_THROW, *out_result holds the
 * thrown value for the host to convert into its throw channel. */
int32_t vancode_call_function(VanCodeExecContext *ctx, uint64_t fn,
                              uint64_t *args, int64_t argc,
                              uint64_t this_value, int64_t max_steps,
                              uint64_t *out_result);

/* --- Context accessors (used by hooks and embed drivers) --------------- */

int32_t vancode_context_status(VanCodeExecContext *ctx);
int64_t vancode_context_argc(VanCodeExecContext *ctx);
int64_t vancode_frame_count(VanCodeExecContext *ctx);
int64_t vancode_context_pc(VanCodeExecContext *ctx);
uint64_t vancode_context_result(VanCodeExecContext *ctx);
uint64_t vancode_context_this(VanCodeExecContext *ctx);
uint64_t vancode_context_async_promise(VanCodeExecContext *ctx);

/* Park the context at an await point: the value in slot `dst_slot`
 * becomes the context result and the run reports VANCODE_RUN_SUSPENDED
 * for later resumption. Returns 1 on success. */
int vancode_suspend_context(VanCodeExecContext *ctx, int64_t dst_slot);

/* Frame slot read/write by index. Writes return 1 on success, 0 when
 * out of range; reads return 0 out of range. */
int vancode_set_frame_slot(VanCodeExecContext *ctx, int64_t idx, uint64_t v);
uint64_t vancode_frame_slot(VanCodeExecContext *ctx, int64_t idx);

/* Pointer to the frame's slot array (valid until the context is
 * destroyed or resizes; hooks use it to read argument blocks in place
 * without copying). */
uint64_t *vancode_frame_slots(VanCodeExecContext *ctx);

/* Actual argument count of the context's call, its declared
 * parameter count, and its code's canonical frame size (for
 * `arguments` materialization: extras beyond the parameter count
 * live in frame slots [frame_size, frame_size + argc - param_count)).
 * Param count / frame size are -1 without a linked code block. */
/* Declared parameter count of a script function value (-1 when the
 * value is not a script function cell). */
int64_t vancode_function_param_count(VanCodeRuntime *rt, uint64_t fn);

int64_t vancode_context_argc(VanCodeExecContext *ctx);
int64_t vancode_context_param_count(VanCodeExecContext *ctx);
int64_t vancode_context_frame_size(VanCodeExecContext *ctx);

/* Slot count of the context's frame allocation (canonical frame
 * size plus any argument extras; 0 without a frame). */
int64_t vancode_frame_count(VanCodeExecContext *ctx);

/* Attach the host's opaque hook context and callbacks to a context.
 * NULL clears/unsets the respective hook. */
void vancode_set_hook_context(VanCodeExecContext *ctx, void *hook_ctx);
void vancode_set_call_host(VanCodeExecContext *ctx, VanCodeHostCallFn fn);
void vancode_set_extension(VanCodeExecContext *ctx, VanCodeExtensionFn fn);

/* ------------------------------------------------------------------------
 * Run state and JIT-aware execution
 * ------------------------------------------------------------------------
 * A run state bundles the JIT thread state and hook configuration for
 * executing code blocks. Prefer these entry points over driving the
 * interpreter manually: they tier hot code up to Baseline and the
 * optimizing compiler automatically. */

/* Fast-path host entry resolved per callee by the resolve hook: same
 * contract as VanCodeHostCallFn minus hook_ctx/callee. */
typedef int (*VanCodeHostFastFn)(VanCodeRuntime *rt, uint64_t *args,
                                 int32_t argc, uint64_t *out_value);

/* Resolve a host-callable value to its fast entry for the JIT inline
 * cache. Return NULL when no fast entry exists (the generic host-call
 * hook handles the call instead). */
typedef VanCodeHostFastFn (*VanCodeHostResolveFn)(void *hook_ctx,
                                                  VanCodeRuntime *rt,
                                                  uint64_t callee,
                                                  int32_t argc);

/* Pure numeric/string intrinsics the optimizing tier can lower inline
 * instead of calling. The hook reports which intrinsic (if any) a
 * callee value denotes. */
enum {
  VANCODE_HI_NONE = 0,
  VANCODE_HI_FLOOR_DOUBLE = 1,
  VANCODE_HI_CEIL_DOUBLE = 2,
  VANCODE_HI_ABS_DOUBLE = 3,
  VANCODE_HI_SQRT_DOUBLE = 4,
  VANCODE_HI_STRING_CHAR_CODE_AT = 5,
  VANCODE_HI_STRING_CHAR_AT = 6,
  VANCODE_HI_ROUND_DOUBLE = 7, /* round(x), half away from zero (C round) */
  VANCODE_HI_TRUNC_DOUBLE = 8 /* trunc(x), toward zero */
};

/* Classify a callee value as a VANCODE_HI_* intrinsic (VANCODE_HI_NONE
 * when it is not one). */
typedef int32_t (*VanCodeHostIntrinsicFn)(void *hook_ctx, VanCodeRuntime *rt,
                                          uint64_t callee, int32_t argc);

/* Create/destroy a run state bound to `rt`. */
VanCodeRunState *vancode_create_run_state(VanCodeRuntime *rt);
void vancode_destroy_run_state(VanCodeRunState *state);

/* Install the intrinsic classifier hook (NULL clears it). */
void vancode_set_host_intrinsic(VanCodeRunState *state,
                                VanCodeHostIntrinsicFn fn);

/* Enable (nonzero) the optimizing tier's string-concat fast path for
 * `+` on two strings handled by the extension hook (the builder/rope
 * lowering). Hook code must still produce string results. */
void vancode_set_string_add_concat(VanCodeRunState *state, int enabled);

/* Execute a top-level code block with interpreter + JIT tiers. `ext`,
 * `host`, and `resolve` may be NULL; `hook_ctx` is echoed to them. On
 * VANCODE_RUN_RETURN / VANCODE_RUN_UNCAUGHT_THROW, *out_result (when
 * non-NULL) receives the result/thrown value. */
int32_t vancode_execute(VanCodeRunState *state, VanCodeCodeBlock *cb,
                        void *hook_ctx, VanCodeExtensionFn ext,
                        VanCodeHostCallFn host, VanCodeHostResolveFn resolve,
                        uint64_t *out_result);

/* Invoke a function value out-of-VM on a fresh top-level context (event
 * loops and embedded drivers). `args`/`argc` pass leading parameters.
 * On VANCODE_RUN_UNCAUGHT_THROW, *out_result holds the thrown value. */
int32_t vancode_execute_function(VanCodeRunState *state, uint64_t fn,
                                 uint64_t *args, int64_t argc,
                                 uint64_t this_value, int64_t max_steps,
                                 void *hook_ctx, VanCodeExtensionFn ext,
                                 VanCodeHostCallFn host,
                                 void *resolve, uint64_t *out_result);

/* --- Async/coroutine suspension -----------------------------------------
 * Async functions run in segments: at an await the context parks
 * (VANCODE_RUN_SUSPENDED) under a host-minted promise value, and the
 * host later resumes it with vancode_resume_suspended. Settlement is
 * reported through the settle hook exactly once per promise. */

/* Mint a fresh promise value (written to *out_value; nonzero return =
 * success). The runtime stores it on the suspended context tree. */
typedef int (*VanCodeAsyncMintFn)(void *hook_ctx, VanCodeRuntime *rt,
                                  uint64_t *out_value);

/* Settle a promise: `rejected` nonzero means `val` is the rejection
 * reason, else the fulfillment value. */
typedef int (*VanCodeAsyncSettleFn)(void *hook_ctx, VanCodeRuntime *rt,
                                    uint64_t promise, int32_t rejected,
                                    uint64_t val);

/* Notified with the parked context tree (as void*) when a coroutine
 * suspends and detaches; the host keeps the handle from
 * vancode_execute_function_suspended to resume or destroy it. */
typedef int (*VanCodeSuspendedFn)(void *hook_ctx, VanCodeRuntime *rt,
                                  void *suspended_ctx);

/* Attach async hooks to a run state. All three are required for async
 * execution on that state; returns 1 on success. */
int vancode_set_async_hooks(VanCodeRunState *state, void *hook_ctx,
                            VanCodeAsyncMintFn mint,
                            VanCodeAsyncSettleFn settle,
                            VanCodeSuspendedFn suspended);

/* Like vancode_execute_function, but the run may suspend: *out_handle
 * (when non-NULL) receives an opaque resume handle while suspended. */
int32_t vancode_execute_function_suspended(VanCodeRunState *state,
                                           uint64_t fn, uint64_t *args,
                                           int64_t argc,
                                           uint64_t this_value,
                                           int64_t max_steps,
                                           void *hook_ctx,
                                           VanCodeExtensionFn ext,
                                           VanCodeHostCallFn host,
                                           void *resolve,
                                           uint64_t *out_result,
                                           uint64_t *out_handle);

/* Resume a suspended coroutine by handle. `mode` selects how the await
 * completes: 0 = resume with `value` as the await result, 1 = throw
 * `value` at the await point. Returns the next run status; a fresh
 * *out_handle is written when the coroutine suspends again. */
int32_t vancode_resume_suspended(VanCodeRunState *state, uint64_t handle,
                                 int64_t mode, uint64_t value,
                                 int64_t max_steps, void *hook_ctx,
                                 VanCodeExtensionFn ext,
                                 VanCodeHostCallFn host, void *resolve,
                                 uint64_t *out_result,
                                 uint64_t *out_handle);

/* Destroy a suspended coroutine tree by handle (1 on success). */
int vancode_destroy_suspended(uint64_t handle);

#ifdef __cplusplus
}
#endif
