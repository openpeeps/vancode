#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Generated Nim runtime initialization for this library build. Call once
 * before creating a runtime. With --nimMainPrefix:vancode these are the
 * symbol names emitted by the Nim compiler. */
void vancodeNimMain(void);
void vancodeNimDestroyGlobals(void);

typedef struct VancodeRuntime VancodeRuntime;

VancodeRuntime *vancode_create_runtime(void);
void vancode_destroy_runtime(VancodeRuntime *rt);
int64_t vancode_collect(VancodeRuntime *rt);
int64_t vancode_heap_bytes(VancodeRuntime *rt);

uint64_t vancode_string_from_cstr(VancodeRuntime *rt, const char *s);
int64_t vancode_string_length(uint64_t v);
int vancode_string_byte_at(uint64_t v, int64_t idx);

int64_t vancode_push_root(VancodeRuntime *rt, uint64_t v);
uint64_t vancode_pop_root(VancodeRuntime *rt);

uint64_t vancode_make_int32(int32_t v);
uint64_t vancode_make_double(double v);
int vancode_is_int32(uint64_t v);
int vancode_is_double(uint64_t v);
int vancode_is_cell(uint64_t v);
int32_t vancode_as_int32(uint64_t v);
double vancode_as_double(uint64_t v);

typedef struct VancodeRuntime VancodeRuntime;
typedef struct VancodeCodeBlock VancodeCodeBlock;
typedef struct VancodeUnlinkedCode VancodeUnlinkedCode;
typedef struct VancodeExecContext VancodeExecContext;

typedef struct VancodeInstr {
  uint16_t op;
  int32_t dst;
  int32_t a;
  int32_t b;
  int64_t imm;
  uint32_t key;
  int32_t site;
  uint32_t flags;
} VancodeInstr;

_Static_assert(sizeof(VancodeInstr) == 40, "VancodeInstr size");
_Static_assert(offsetof(VancodeInstr, dst) == 4, "VancodeInstr.dst offset");
_Static_assert(offsetof(VancodeInstr, imm) == 16, "VancodeInstr.imm offset");
_Static_assert(offsetof(VancodeInstr, key) == 24, "VancodeInstr.key offset");
_Static_assert(offsetof(VancodeInstr, flags) == 32, "VancodeInstr.flags offset");

enum {
  VANCODE_OP_NOP = 0,
  VANCODE_OP_LOAD_EMPTY = 1,
  VANCODE_OP_MOVE = 2,
  VANCODE_OP_LOAD_INT32 = 3,
  VANCODE_OP_LOAD_CONST = 4,
  VANCODE_OP_ADD_INT32 = 5,
  VANCODE_OP_SUB_INT32 = 6,
  VANCODE_OP_MUL_INT32 = 7,
  VANCODE_OP_DIV_INT32 = 8,
  VANCODE_OP_MOD_INT32 = 9,
  VANCODE_OP_ADD_NUMBER = 10,
  VANCODE_OP_SUB_NUMBER = 11,
  VANCODE_OP_MUL_NUMBER = 12,
  VANCODE_OP_DIV_NUMBER = 13,
  VANCODE_OP_MOD_NUMBER = 14,
  VANCODE_OP_EQ = 15,
  VANCODE_OP_LT = 16,
  VANCODE_OP_LE = 17,
  VANCODE_OP_GT = 18,
  VANCODE_OP_GE = 19,
  VANCODE_OP_JUMP = 20,
  VANCODE_OP_JUMP_IF_FALSE = 21,
  VANCODE_OP_JUMP_IF_TRUE = 22,
  VANCODE_OP_RETURN = 23,
  VANCODE_OP_THROW = 24,
  VANCODE_OP_LOOP_HINT = 25,
  VANCODE_OP_HALT = 26,
  VANCODE_OP_CALL_HOST = 27,
  VANCODE_OP_GET_LENGTH = 28,
  VANCODE_OP_GET_INDEX = 29,
  VANCODE_OP_SET_INDEX = 30,
  VANCODE_OP_GET_PROPERTY = 31,
  VANCODE_OP_SET_PROPERTY = 32,
  VANCODE_OP_CALL = 33,
  VANCODE_OP_BIT_AND = 34,
  VANCODE_OP_BIT_OR = 35,
  VANCODE_OP_BIT_XOR = 36,
  VANCODE_OP_SHL = 37,
  VANCODE_OP_SHR = 38,
  VANCODE_OP_USHR = 39,
  VANCODE_OP_BIT_NOT = 40,
  VANCODE_OP_EXTENSION = 1000
};

enum {
  VANCODE_RUN_RUNNING = 0,
  VANCODE_RUN_DONE = 1,
  VANCODE_RUN_RETURN = 2,
  VANCODE_RUN_UNCAUGHT_THROW = 3,
  VANCODE_RUN_ERROR = 4,
  VANCODE_RUN_TIER_CHECK = 5,
  VANCODE_RUN_UNHANDLED_OP = 6,
  VANCODE_RUN_SUSPENDED = 7
};

uint64_t vancode_intern_key(VancodeRuntime *rt, const char *s);
uint64_t vancode_empty_shape(VancodeRuntime *rt);
uint64_t vancode_transition_shape(VancodeRuntime *rt, uint64_t parent, uint64_t key);
uint64_t vancode_new_object(VancodeRuntime *rt, uint64_t shape_id);
uint64_t vancode_object_add_property(VancodeRuntime *rt, uint64_t obj,
                                    uint64_t key, uint64_t value);

VancodeUnlinkedCode *vancode_create_unlinked(const VancodeInstr *instrs,
                                           int64_t count,
                                           int64_t param_count,
                                           int64_t frame_size,
                                           uint64_t name_key,
                                           int64_t is_async);
void vancode_destroy_unlinked(VancodeUnlinkedCode *code);

VancodeCodeBlock *vancode_create_codeblock(VancodeRuntime *rt, uint64_t id,
                                         VancodeUnlinkedCode *unlinked,
                                         const uint64_t *constants,
                                         int64_t constant_count);
void vancode_destroy_codeblock(VancodeRuntime *rt, VancodeCodeBlock *cb);
VancodeCodeBlock *vancode_find_codeblock(VancodeRuntime *rt, uint64_t id);

uint64_t vancode_new_function(VancodeRuntime *rt, VancodeCodeBlock *cb,
                             uint64_t env);
VancodeCodeBlock *vancode_function_codeblock(VancodeRuntime *rt, uint64_t v);

typedef int (*VancodeHostCallFn)(void *hook_ctx, VancodeRuntime *rt,
                                uint64_t callee, uint64_t *args,
                                int32_t argc, uint64_t *out_value);
typedef int (*VancodeExtensionFn)(void *hook_ctx, VancodeRuntime *rt,
                                 void *exec_ctx, const VancodeInstr *instr,
                                 uint64_t *out_value);

VancodeExecContext *vancode_create_context(VancodeRuntime *rt,
                                         VancodeCodeBlock *cb, int32_t pc,
                                         uint64_t callee, uint64_t this_value,
                                         int32_t argc, int32_t return_pc);
void vancode_destroy_context(VancodeExecContext *ctx);
int32_t vancode_run_interpreter(VancodeExecContext *ctx, int64_t max_steps);
/* Host reentrancy: current context inside hooks + function-value calls. */
typedef struct VancodeRunState VancodeRunState;
VancodeExecContext *vancode_current_context(VancodeRuntime *rt);
int32_t vancode_call_function(VancodeExecContext *ctx, uint64_t fn,
                             uint64_t *args, int64_t argc,
                             uint64_t this_value, int64_t max_steps,
                             uint64_t *out_result);
int32_t vancode_execute_function(VancodeRunState *state, uint64_t fn,
                                uint64_t *args, int64_t argc,
                                uint64_t this_value, int64_t max_steps,
                                void *hook_ctx, VancodeExtensionFn ext,
                                VancodeHostCallFn host,
                                void *resolve, uint64_t *out_result);
/* Async/coroutine suspension: minted promise values, settlement, and
 * parked-tree resumption (status 7 = VANCODE_RUN_SUSPENDED). */
typedef int (*VancodeAsyncMintFn)(void *hook_ctx, VancodeRuntime *rt,
                                 uint64_t *out_value);
typedef int (*VancodeAsyncSettleFn)(void *hook_ctx, VancodeRuntime *rt,
                                   uint64_t promise, int32_t rejected,
                                   uint64_t val);
typedef int (*VancodeSuspendedFn)(void *hook_ctx, VancodeRuntime *rt,
                                 void *suspended_ctx);
int vancode_set_async_hooks(VancodeRunState *state, void *hook_ctx,
                           VancodeAsyncMintFn mint,
                           VancodeAsyncSettleFn settle,
                           VancodeSuspendedFn suspended);
int32_t vancode_execute_function_suspended(VancodeRunState *state,
                                          uint64_t fn, uint64_t *args,
                                          int64_t argc,
                                          uint64_t this_value,
                                          int64_t max_steps,
                                          void *hook_ctx,
                                          VancodeExtensionFn ext,
                                          VancodeHostCallFn host,
                                          void *resolve,
                                          uint64_t *out_result,
                                          uint64_t *out_handle);
int32_t vancode_resume_suspended(VancodeRunState *state, uint64_t handle,
                                int64_t mode, uint64_t value,
                                int64_t max_steps, void *hook_ctx,
                                VancodeExtensionFn ext,
                                VancodeHostCallFn host, void *resolve,
                                uint64_t *out_result,
                                uint64_t *out_handle);
int vancode_destroy_suspended(uint64_t handle);
int32_t vancode_context_status(VancodeExecContext *ctx);
int vancode_suspend_context(VancodeExecContext *ctx, int64_t dst_slot);
uint64_t vancode_context_async_promise(VancodeExecContext *ctx);
uint64_t vancode_context_this(VancodeExecContext *ctx);
uint64_t vancode_new_object_with_prototype(VancodeRuntime *rt,
                                          uint64_t proto);
int64_t vancode_context_argc(VancodeExecContext *ctx);
int64_t vancode_frame_count(VancodeExecContext *ctx);
int64_t vancode_context_pc(VancodeExecContext *ctx);
uint64_t vancode_context_result(VancodeExecContext *ctx);
int vancode_set_frame_slot(VancodeExecContext *ctx, int64_t idx, uint64_t v);
uint64_t vancode_frame_slot(VancodeExecContext *ctx, int64_t idx);
uint64_t *vancode_frame_slots(VancodeExecContext *ctx);
void vancode_set_hook_context(VancodeExecContext *ctx, void *hook_ctx);
void vancode_set_call_host(VancodeExecContext *ctx, VancodeHostCallFn fn);
void vancode_set_extension(VancodeExecContext *ctx, VancodeExtensionFn fn);

/* Full execution state and JIT-aware execution. */
typedef struct VancodeRunState VancodeRunState;
typedef int (*VancodeHostFastFn)(VancodeRuntime *rt, uint64_t *args,
                                int32_t argc, uint64_t *out_value);
typedef VancodeHostFastFn (*VancodeHostResolveFn)(void *hook_ctx,
                                                VancodeRuntime *rt,
                                                uint64_t callee,
                                                int32_t argc);
/* Pure numeric intrinsics the optimizing tier can lower inline. */
enum {
  VANCODE_HI_NONE = 0,
  VANCODE_HI_FLOOR_DOUBLE = 1,
  VANCODE_HI_CEIL_DOUBLE = 2,
  VANCODE_HI_ABS_DOUBLE = 3,
  VANCODE_HI_SQRT_DOUBLE = 4,
  VANCODE_HI_STRING_CHAR_CODE_AT = 5,
  VANCODE_HI_STRING_CHAR_AT = 6
};
typedef int32_t (*VancodeHostIntrinsicFn)(void *hook_ctx, VancodeRuntime *rt,
                                         uint64_t callee, int32_t argc);
void vancode_set_host_intrinsic(VancodeRunState *state,
                               VancodeHostIntrinsicFn fn);
void vancode_set_string_add_concat(VancodeRunState *state, int enabled);

VancodeRunState *vancode_create_run_state(VancodeRuntime *rt);
void vancode_destroy_run_state(VancodeRunState *state);
int32_t vancode_execute(VancodeRunState *state, VancodeCodeBlock *cb,
                       void *hook_ctx, VancodeExtensionFn ext,
                       VancodeHostCallFn host, VancodeHostResolveFn resolve,
                       uint64_t *out_result);

/* Host accessors for strings, arrays, objects, shapes, keys, and frames. */
uint64_t vancode_string_from_bytes(VancodeRuntime *rt, const void *data,
                                  int64_t length);
uint64_t vancode_string_from_utf16(VancodeRuntime *rt, const uint16_t *units,
                                  int64_t length);
int vancode_string_unit_at(uint64_t v, int64_t idx);
int vancode_string_encoding(uint64_t v);
int vancode_string_equals(uint64_t a, uint64_t b);
uint64_t vancode_string_concat(VancodeRuntime *rt, uint64_t a, uint64_t b);
uint64_t vancode_string_flatten(VancodeRuntime *rt, uint64_t v);
uint64_t vancode_string_char(VancodeRuntime *rt, int32_t unit);
int vancode_string_char_code_at(VancodeRuntime *rt, uint64_t v, int64_t idx);
uint64_t vancode_string_char_at(VancodeRuntime *rt, uint64_t v, int64_t idx);

uint64_t vancode_new_array(VancodeRuntime *rt, int64_t capacity);
int64_t vancode_array_length(uint64_t v);
uint64_t vancode_array_get(uint64_t v, int64_t idx);
int vancode_array_set(uint64_t v, int64_t idx, uint64_t val);
int vancode_array_push(uint64_t v, uint64_t val);
uint64_t vancode_array_pop(uint64_t v);
int vancode_array_set_length(uint64_t v, int64_t new_len);
uint64_t vancode_new_array_buffer(VancodeRuntime *rt, int64_t byte_len);
uint64_t vancode_new_uint8_array(VancodeRuntime *rt, uint64_t buffer,
                                int64_t byte_offset, int64_t length,
                                int clamped);
uint64_t vancode_new_uint8_array_from_bytes(VancodeRuntime *rt,
                                           const void *data, int64_t len,
                                           int clamped);
int64_t vancode_array_buffer_length(uint64_t v);
int64_t vancode_bytes_length(uint64_t v);
int64_t vancode_bytes_get(uint64_t v, int64_t idx);
int vancode_bytes_set(uint64_t v, int64_t idx, int val);
uint64_t vancode_bytes_buffer(uint64_t v);
int64_t vancode_bytes_byte_offset(uint64_t v);
int vancode_bytes_clamped(uint64_t v);
int vancode_bytes_copy_to(uint64_t v, void *dst, int64_t len);
int vancode_bytes_copy_from(uint64_t v, const void *src, int64_t len);
uint64_t vancode_new_regexp(VancodeRuntime *rt, uint64_t pattern, int flags);
uint64_t vancode_regex_pattern(uint64_t v);
int64_t vancode_regex_flags(uint64_t v);
int64_t vancode_regex_last_index(uint64_t v);
int vancode_set_regex_last_index(uint64_t v, int64_t n);
uint64_t vancode_new_data_view(VancodeRuntime *rt, uint64_t buffer,
                              int64_t byte_offset, int64_t byte_length);
uint64_t vancode_dataview_buffer(uint64_t v);
int64_t vancode_dataview_byte_offset(uint64_t v);
int64_t vancode_dataview_byte_length(uint64_t v);

int vancode_object_lookup(VancodeRuntime *rt, uint64_t obj, uint64_t key,
                         uint64_t *out_value);
int vancode_object_lookup_own(VancodeRuntime *rt, uint64_t obj, uint64_t key,
                             uint64_t *out_value);
uint64_t vancode_object_get(uint64_t obj, int64_t idx);
int vancode_object_set(uint64_t obj, int64_t idx, uint64_t val);
uint64_t vancode_object_shape_id(uint64_t obj);
int64_t vancode_object_slot_count(uint64_t obj);
int64_t vancode_object_offset_of_key(VancodeRuntime *rt, uint64_t obj,
                                    uint64_t key);
uint64_t vancode_shape_prototype(VancodeRuntime *rt, uint64_t shape_id);
int64_t vancode_shape_key_count(VancodeRuntime *rt, uint64_t shape_id);
uint64_t vancode_shape_key_at(VancodeRuntime *rt, uint64_t shape_id, int64_t idx);
int64_t vancode_key_length(VancodeRuntime *rt, uint64_t key);
int vancode_key_byte_at(VancodeRuntime *rt, uint64_t key, int64_t idx);
uint64_t vancode_intern_key_bytes(VancodeRuntime *rt, const void *data,
                                 int64_t length);

#ifdef __cplusplus
}
#endif
