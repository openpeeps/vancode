# imgfilter.nim — image filter kernel embedded in a Nim host via the
# vancode C ABI (ffi/client, which mirrors include/vancode.h over
# libvancode).
#
# A real-world embedding shape, not a scripting language: the host owns
# the framebuffer and the files, and vancode owns the per-pixel math.
# The host hand-builds one bytecode kernel (contrast + brightness +
# clamp over an RGB byte frame), links it once, and re-runs it per
# frame through executeFunction. The first frames run on the
# interpreter and Baseline tiers; repeated calls tier the kernel up to
# the optimizing JIT, which the per-frame timings at the end show.
# The host verifies the first frame against its own reference filter
# and writes it out as imgfilter.ppm (binary P6) for inspection.
#
#   clue build examples/imgfilter.nim && ./imgfilter
#
# (needs dist/libvancode.dylib built first; ffi/client resolves it
# relative to the repository layout)
#
# The C twin of this example is examples/imgfilter.c; both build the
# identical instruction stream below.
#
# Kernel: process(pixels, contrast_q8, brightness) -> pixels
#   for each byte v in pixels:
#     v = ((v - 128) * contrast_q8 >> 8) + 128 + brightness
#     clamp v to [0, 255]
#     pixels[i] = v
#
# Frame slots:
#   0 pixels     1 contrast   2 brightness   3 i        4 len
#   5 v          6 t          7 const 128    8 const 0  9 const 255
#  10 const 8   11 const 1   12 cond

import std/[os, times]

import ../src/vancode/abi/[instr, types, value]
import ../src/vancode/backend/[code as bcode, heap as bheap]
import ../src/vancode/ffi/client

const
  ImgW = 320
  ImgH = 240
  Frames = 30
  ContrastQ8 = 280 ## 1.09x in Q8 fixed point.
  Brightness = 24

  sPixels = 0
  sContrast = 1
  sBright = 2
  sI = 3
  sLen = 4
  sV = 5
  sT = 6
  sK128 = 7
  sK0 = 8
  sK255 = 9
  sK8 = 10
  sK1 = 11
  sCond = 12
  frameSize = 13

# Tiny bytecode builder: appends one instruction, returns its pc.
# Jump instructions are emitted with a placeholder immediate and
# patched once the target pc is known.
var code: seq[Instr]

proc emit(op: OpcodeId, dst, a, b: int32, imm: int64): int32 =
  result = int32(code.len)
  code.add Instr(op: op, dst: dst, a: a, b: b, imm: imm, key: KeyId(0),
    site: result, flags: 0'u32)

proc patch(pc, target: int32) =
  code[int(pc)].imm = int64(target)

proc buildKernel() =
  discard emit(opLoadInt32, sI, -1, -1, 0)
  discard emit(opGetLength, sLen, sPixels, -1, 0)
  discard emit(opLoadInt32, sK128, -1, -1, 128)
  discard emit(opLoadInt32, sK0, -1, -1, 0)
  discard emit(opLoadInt32, sK255, -1, -1, 255)
  discard emit(opLoadInt32, sK8, -1, -1, 8)
  discard emit(opLoadInt32, sK1, -1, -1, 1)

  let header = int32(code.len)
  discard emit(opLoopHint, -1, -1, -1, 1)
  discard emit(opLt, sCond, sI, sLen, 0)
  let jfExit = emit(opJumpIfFalse, -1, sCond, -1, -1)

  discard emit(opGetIndex, sV, sPixels, sI, 0)
  # Typed int32 opcodes: Baseline and the optimizing tier both
  # have guarded int fast paths for them (operands here are always
  # int32-tagged bytes and small constants, so guards always hit).
  # SHR converts its operand via ToInt32.
  discard emit(opSubInt32, sT, sV, sK128, 0)
  discard emit(opMulInt32, sT, sT, sContrast, 0)
  discard emit(opShr, sT, sT, sK8, 0)
  discard emit(opAddInt32, sV, sT, sK128, 0)
  discard emit(opAddInt32, sV, sV, sBright, 0)

  discard emit(opLt, sCond, sV, sK0, 0)
  let jfHigh = emit(opJumpIfFalse, -1, sCond, -1, -1)
  discard emit(opMove, sV, sK0, -1, 0)
  let jStore = emit(opJump, -1, -1, -1, -1)

  let highCheck = int32(code.len)
  discard emit(opGt, sCond, sV, sK255, 0)
  let jfStore = emit(opJumpIfFalse, -1, sCond, -1, -1)
  discard emit(opMove, sV, sK255, -1, 0)

  let store = int32(code.len)
  discard emit(opSetIndex, sV, sPixels, sI, 0)
  discard emit(opAddInt32, sI, sI, sK1, 0)
  discard emit(opJump, -1, -1, -1, int64(header))

  patch(jfExit, int32(code.len))
  patch(jfHigh, highCheck)
  patch(jfStore, store)
  patch(jStore, store)
  discard emit(opReturn, -1, sPixels, -1, 0)

proc pristineByte(idx: int): int =
  ## Procedural test frame: horizontal gradient, vertical gradient,
  ## and a diagonal ramp per RGB channel.
  let px = idx div 3
  let x = px mod ImgW
  let y = px div ImgW
  case idx mod 3
  of 0: x * 255 div (ImgW - 1)
  of 1: y * 255 div (ImgH - 1)
  else: (x + y) mod 256

proc refPixel(v: int): int =
  ## Host-side reference implementation of the kernel.
  result = ashr((v - 128) * ContrastQ8, 8) + 128 + Brightness
  if result < 0:
    result = 0
  elif result > 255:
    result = 255

proc pixelValue(v: Value): int =
  ## Kernel results may be int32 or double values depending on the
  ## tier that ran them; read either numeric kind.
  if isInt32(v):
    result = int(asInt32(v))
  elif isDouble(v):
    result = int(asDouble(v))
  else:
    result = -1

when isMainModule:
  let npx = ImgW * ImgH * 3

  let rt = client.newRuntime()
  let state = client.createRunState(rt)
  if rt == nil or state == nil:
    quit("imgfilter: create runtime/run state failed")

  buildKernel()
  let unlinked = client.createUnlinked(cast[pointer](addr code[0]),
    int64(code.len), 3, frameSize, 0, false)
  let cb = client.createCodeBlock(rt, 9001, unlinked, nil, 0)
  if unlinked == nil or cb == nil:
    quit("imgfilter: create code block failed")
  let fn = bcode.newFunctionForCode(cast[bheap.Runtime](rt),
    cast[bcode.CodeBlock](cb))
  if isEmpty(fn):
    quit("imgfilter: create function value failed")

  # Heap values are not rooted automatically: keep the pixel array
  # alive for the whole run with an explicit GC root.
  let pixels = client.newArrayValue(rt, npx)
  if isEmpty(pixels) or client.pushRoot(rt, pixels) < 0:
    quit("imgfilter: create pixel array failed")
  for i in 0 ..< npx:
    client.arrayPush(pixels, int32Value(int32(pristineByte(i))))

  let args = [pixels, int32Value(ContrastQ8), int32Value(Brightness)]
  var firstMs, secondMs, lastMs: float
  for frame in 0 ..< Frames:
    let t0 = cpuTime()
    let (outVal, status) = client.executeFunction(state, fn, args)
    let dt = (cpuTime() - t0) * 1000.0
    if status != runReturn:
      quit("imgfilter: kernel run failed with status " & $status)
    if frame == 0:
      firstMs = dt
      # Verify frame 0 against the host reference, then dump it.
      var mismatches = 0
      for i in 0 ..< npx:
        if pixelValue(client.arrayGet(pixels, i)) != refPixel(pristineByte(i)):
          inc mismatches
      echo "frame 0 verified against host reference: ",
        mismatches, " mismatches"
      var f = open("imgfilter.ppm", fmWrite)
      f.write("P6\n" & $ImgW & " " & $ImgH & "\n255\n")
      for i in 0 ..< npx:
        f.write(chr(pixelValue(client.arrayGet(pixels, i))))
      f.close()
      echo "wrote imgfilter.ppm"
      discard outVal
    if frame == 1:
      secondMs = dt
    lastMs = dt
  echo "frame 0: ", firstMs, " ms (interpreter/Baseline)"
  echo "frame 1: ", secondMs, " ms"
  echo "frame ", Frames - 1, ": ", lastMs, " ms (optimized)"

  discard client.popRoot(rt)
  client.destroyRunState(state)
  client.destroyCodeBlock(rt, cb)
  client.destroyRuntime(rt)
