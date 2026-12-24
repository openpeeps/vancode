/*
 * imgfilter.c — image filter kernel embedded in a C host via vancode.h.
 *
 * A real-world embedding shape, not a scripting language: the host owns
 * the framebuffer and the files, and vancode owns the per-pixel math.
 * The host hand-builds one bytecode kernel (contrast + brightness +
 * clamp over an RGB byte frame), links it once, and re-runs it per
 * frame through vancode_execute_function. The first frames run on the
 * interpreter and Baseline tiers; repeated calls tier the kernel up to
 * the optimizing JIT, which the per-frame timings at the end show.
 * The host verifies the first frame against its own reference filter
 * and writes it out as imgfilter.ppm (binary P6) for inspection.
 *
 * Build and run from the repo root (after building dist/libvancode):
 *   cc -Iinclude -O2 examples/imgfilter.c dist/libvancode.dylib -o imgfilter_c
 *   ./imgfilter_c
 *
 * The Nim twin of this example is examples/imgfilter.nim; both build
 * the identical instruction stream below.
 *
 * Kernel: process(pixels, contrast_q8, brightness) -> pixels
 *   for each byte v in pixels:
 *     v = ((v - 128) * contrast_q8 >> 8) + 128 + brightness
 *     clamp v to [0, 255]
 *     pixels[i] = v
 *
 * Frame slots:
 *   0 pixels     1 contrast   2 brightness   3 i        4 len
 *   5 v          6 t          7 const 128    8 const 0  9 const 255
 *  10 const 8   11 const 1   12 cond
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "vancode.h"

#define IMG_W 320
#define IMG_H 240
#define FRAMES 30
#define CONTRAST_Q8 280 /* 1.09x in Q8 fixed point */
#define BRIGHTNESS 24

enum {
  S_PIXELS = 0,
  S_CONTRAST = 1,
  S_BRIGHT = 2,
  S_I = 3,
  S_LEN = 4,
  S_V = 5,
  S_T = 6,
  S_K128 = 7,
  S_K0 = 8,
  S_K255 = 9,
  S_K8 = 10,
  S_K1 = 11,
  S_COND = 12,
  FRAME_SIZE = 13
};

/* Tiny bytecode builder: appends one instruction, returns its pc.
 * Jump instructions are emitted with a placeholder immediate and
 * patched once the target pc is known. */
static VanCodeInstr code[64];
static int ncode;

static int emit(uint16_t op, int32_t dst, int32_t a, int32_t b, int64_t imm) {
  code[ncode] = (VanCodeInstr){
      .op = op, .dst = dst, .a = a, .b = b,
      .imm = imm, .key = 0, .site = ncode, .flags = 0};
  return ncode++;
}

static void patch(int pc, int target) { code[pc].imm = target; }

static void build_kernel(void) {
  emit(VANCODE_OP_LOAD_INT32, S_I, -1, -1, 0);
  emit(VANCODE_OP_GET_LENGTH, S_LEN, S_PIXELS, -1, 0);
  emit(VANCODE_OP_LOAD_INT32, S_K128, -1, -1, 128);
  emit(VANCODE_OP_LOAD_INT32, S_K0, -1, -1, 0);
  emit(VANCODE_OP_LOAD_INT32, S_K255, -1, -1, 255);
  emit(VANCODE_OP_LOAD_INT32, S_K8, -1, -1, 8);
  emit(VANCODE_OP_LOAD_INT32, S_K1, -1, -1, 1);

  int header = ncode;
  emit(VANCODE_OP_LOOP_HINT, -1, -1, -1, 1);
  emit(VANCODE_OP_LT, S_COND, S_I, S_LEN, 0);
  int jf_exit = emit(VANCODE_OP_JUMP_IF_FALSE, -1, S_COND, -1, -1);

  emit(VANCODE_OP_GET_INDEX, S_V, S_PIXELS, S_I, 0);
  /* Typed int32 opcodes: Baseline and the optimizing tier both
   * have guarded int fast paths for them (operands here are always
   * int32-tagged bytes and small constants, so guards always hit).
   * SHR converts its operand via ToInt32. */
  emit(VANCODE_OP_SUB_INT32, S_T, S_V, S_K128, 0);
  emit(VANCODE_OP_MUL_INT32, S_T, S_T, S_CONTRAST, 0);
  emit(VANCODE_OP_SHR, S_T, S_T, S_K8, 0);
  emit(VANCODE_OP_ADD_INT32, S_V, S_T, S_K128, 0);
  emit(VANCODE_OP_ADD_INT32, S_V, S_V, S_BRIGHT, 0);

  emit(VANCODE_OP_LT, S_COND, S_V, S_K0, 0);
  int jf_high = emit(VANCODE_OP_JUMP_IF_FALSE, -1, S_COND, -1, -1);
  emit(VANCODE_OP_MOVE, S_V, S_K0, -1, 0);
  int j_store = emit(VANCODE_OP_JUMP, -1, -1, -1, -1);

  int high_check = ncode;
  emit(VANCODE_OP_GT, S_COND, S_V, S_K255, 0);
  int jf_store = emit(VANCODE_OP_JUMP_IF_FALSE, -1, S_COND, -1, -1);
  emit(VANCODE_OP_MOVE, S_V, S_K255, -1, 0);

  int store = ncode;
  emit(VANCODE_OP_SET_INDEX, S_V, S_PIXELS, S_I, 0);
  emit(VANCODE_OP_ADD_INT32, S_I, S_I, S_K1, 0);
  emit(VANCODE_OP_JUMP, -1, -1, -1, header);

  patch(jf_exit, ncode);
  patch(jf_high, high_check);
  patch(jf_store, store);
  patch(j_store, store);
  emit(VANCODE_OP_RETURN, -1, S_PIXELS, -1, 0);
}

/* Procedural test frame: horizontal gradient, vertical gradient, and
 * a diagonal ramp per RGB channel. */
static int pristine_byte(int idx) {
  int px = idx / 3;
  int x = px % IMG_W;
  int y = px / IMG_W;
  switch (idx % 3) {
    case 0: return x * 255 / (IMG_W - 1);
    case 1: return y * 255 / (IMG_H - 1);
    default: return (x + y) % 256;
  }
}

/* Host-side reference implementation of the kernel. */
static int ref_pixel(int v) {
  v = ((v - 128) * CONTRAST_Q8 >> 8) + 128 + BRIGHTNESS;
  if (v < 0) return 0;
  if (v > 255) return 255;
  return v;
}

/* Kernel results may be int32 or double values depending on the tier
 * that ran them; read either numeric kind. */
static int pixel_value(uint64_t v) {
  if (vancode_is_int32(v)) return vancode_as_int32(v);
  if (vancode_is_double(v)) return (int)vancode_as_double(v);
  return -1;
}

static double now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1000.0 + ts.tv_nsec / 1e6;
}

static void die(const char *msg) {
  fprintf(stderr, "imgfilter: %s\n", msg);
  exit(1);
}

int main(void) {
  const int64_t npx = (int64_t)IMG_W * IMG_H * 3;

  vancodeNimMain();
  VanCodeRuntime *rt = vancode_create_runtime();
  VanCodeRunState *state = vancode_create_run_state(rt);
  if (rt == NULL || state == NULL) die("create runtime/run state failed");

  build_kernel();
  VanCodeUnlinkedCode *unlinked = vancode_create_unlinked(
      code, ncode, 3 /* param_count */, FRAME_SIZE, 0, 0);
  VanCodeCodeBlock *cb = vancode_create_codeblock(rt, 9001, unlinked, NULL, 0);
  if (unlinked == NULL || cb == NULL) die("create code block failed");
  uint64_t fn = vancode_new_function(rt, cb, 0);
  if (fn == 0) die("create function value failed");

  /* Heap values are not rooted automatically: keep the pixel array
   * alive for the whole run with an explicit GC root. */
  uint64_t pixels = vancode_new_array(rt, npx);
  if (pixels == 0 || vancode_push_root(rt, pixels) < 0) {
    die("create pixel array failed");
  }
  for (int64_t i = 0; i < npx; i++) {
    if (!vancode_array_push(pixels, vancode_make_int32(pristine_byte((int)i)))) {
      die("fill pixel array failed");
    }
  }

  uint64_t args[3] = {pixels, vancode_make_int32(CONTRAST_Q8),
                      vancode_make_int32(BRIGHTNESS)};
  double first_ms = 0, second_ms = 0, last_ms = 0;
  for (int frame = 0; frame < FRAMES; frame++) {
    uint64_t out = 0;
    double t0 = now_ms();
    int32_t status = vancode_execute_function(
        state, fn, args, 3, 0, 0, NULL, NULL, NULL, NULL, &out);
    double dt = now_ms() - t0;
    if (status != VANCODE_RUN_RETURN) die("kernel run failed");
    if (frame == 0) first_ms = dt;
    if (frame == 1) second_ms = dt;
    last_ms = dt;
    if (frame == 0) {
      /* Verify frame 0 against the host reference, then dump it. */
      int mismatches = 0;
      for (int64_t i = 0; i < npx; i++) {
        int got = pixel_value(vancode_array_get(pixels, i));
        if (got != ref_pixel(pristine_byte((int)i))) mismatches++;
      }
      printf("frame 0 verified against host reference: %d mismatches\n",
             mismatches);
      FILE *f = fopen("imgfilter.ppm", "wb");
      if (f == NULL) die("cannot open imgfilter.ppm for writing");
      fprintf(f, "P6\n%d %d\n255\n", IMG_W, IMG_H);
      for (int64_t i = 0; i < npx; i++) {
        unsigned char b = (unsigned char)pixel_value(
            vancode_array_get(pixels, i));
        fputc(b, f);
      }
      fclose(f);
      printf("wrote imgfilter.ppm\n");
    }
  }
  printf("frame 0: %.2f ms (interpreter/Baseline)\n", first_ms);
  printf("frame 1: %.2f ms\n", second_ms);
  printf("frame %d: %.2f ms (optimized)\n", FRAMES - 1, last_ms);

  vancode_pop_root(rt);
  vancode_destroy_run_state(state);
  vancode_destroy_codeblock(rt, cb);
  vancode_destroy_runtime(rt);
  vancodeNimDestroyGlobals();
  return 0;
}
