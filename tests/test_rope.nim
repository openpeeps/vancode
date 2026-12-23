# Ported from the legacy interpreter suite (test_rope.nim):
# rope concatenation correctness at the heap level — empty sides,
# operand immutability, length without materializing, deep ropes,
# rope-of-ropes, and non-ASCII bytes. The dyn-op/dynamic-read
# cases from the original live in the host frontend suites (JS
# coercion is an extension-hook concern in the new engine).

import std/[strutils, unittest]

import vancode
import vancode/backend/heap as heap
import vancode/ffi/client as cli

proc rep(s: string, n: int): string =
  for i in 0 ..< n:
    result.add(s)

proc flat(rt: heap.Runtime, v: Value): string =
  ## Materialize and decode (friendly accessor reads ropes too).
  cli.stringVal(heap.flattenString(rt, v))

suite "rope strings":
  test "concat correctness, empty sides, aliasing":
    let rt = heap.newRuntime()
    let frame = allocFrame(rt, 4)
    let a = newStringValueZ(rt, "ab")
    setFrameSlot(frame, 0, a)
    let b = heap.stringConcat(rt, a, newStringValueZ(rt, "cd"))
    setFrameSlot(frame, 1, b)
    check flat(rt, b) == "abcd"
    check flat(rt, heap.stringConcat(rt, newStringValueZ(rt, ""), a)) == "ab"
    check flat(rt, heap.stringConcat(rt, a, newStringValueZ(rt, ""))) == "ab"
    check flat(rt, heap.stringConcat(rt, newStringValueZ(rt, ""),
      newStringValueZ(rt, ""))) == ""
    # Operands are immutable: later concats never disturb earlier ropes.
    let c = heap.stringConcat(rt, a, newStringValueZ(rt, "XY"))
    setFrameSlot(frame, 2, c)
    check flat(rt, c) == "abXY"
    discard collectGarbage(rt)
    check flat(rt, frameSlot(frame, 0)) == "ab"
    check flat(rt, frameSlot(frame, 1)) == "abcd"
    # Flatten is idempotent.
    check flat(rt, frameSlot(frame, 1)) == flat(rt, frameSlot(frame, 1))
    freeFrame(rt, frame)
    destroyRuntime(rt)

  test "byte length answers without materializing":
    let rt = heap.newRuntime()
    let acc = pushRoot(rt, newStringValueZ(rt, ""))
    for i in 0 ..< 5000:
      setRoot(rt, acc, heap.stringConcat(rt, rootAt(rt, acc),
        newStringValueZ(rt, "x")))
    let rope = rootAt(rt, acc)
    check heap.stringLength(rope) == 5000
    check flat(rt, rope).len == 5000
    destroyRuntime(rt)

  test "deep appends stay exact":
    let rt = heap.newRuntime()
    let acc = pushRoot(rt, newStringValueZ(rt, ""))
    var expect = ""
    for i in 0 ..< 20_000:
      let ch = $char(97 + (i mod 26))
      setRoot(rt, acc, heap.stringConcat(rt, rootAt(rt, acc),
        newStringValueZ(rt, ch.cstring)))
      expect.add(ch)
    let rope = rootAt(rt, acc)
    check heap.stringLength(rope) == 20_000
    check flat(rt, rope) == expect
    destroyRuntime(rt)

  test "rope of ropes concatenates structurally":
    let rt = heap.newRuntime()
    let left = pushRoot(rt, newStringValueZ(rt, ""))
    let right = pushRoot(rt, newStringValueZ(rt, ""))
    for i in 0 ..< 300:
      setRoot(rt, left, heap.stringConcat(rt, rootAt(rt, left),
        newStringValueZ(rt, "L")))
      setRoot(rt, right, heap.stringConcat(rt, rootAt(rt, right),
        newStringValueZ(rt, "R")))
    let both = heap.stringConcat(rt, rootAt(rt, left), rootAt(rt, right))
    check heap.stringLength(both) == 600
    check flat(rt, both) == rep("L", 300) & rep("R", 300)
    destroyRuntime(rt)

  test "non-ascii bytes survive concat":
    let rt = heap.newRuntime()
    let acc = pushRoot(rt, newStringValueZ(rt, ""))
    for i in 0 ..< 300:
      setRoot(rt, acc, heap.stringConcat(rt, rootAt(rt, acc),
        newStringValueZ(rt, "\xc3\xa9"))) # é in UTF-8 bytes
    let rope = rootAt(rt, acc)
    check heap.stringLength(rope) == 600
    check heap.stringUnitAt(rope, 0) == 0xC3
    check heap.stringUnitAt(rope, 1) == 0xA9
    check heap.stringUnitAt(rope, 599) == 0xA9
    # Byte-exact content (the friendly accessor decodes Latin-1
    # units to UTF-8, so compare cells, not decoded text, here).
    check heap.stringEquals(rope,
      heap.newStringValueZ(rt, rep("\xc3\xa9", 300).cstring))
    destroyRuntime(rt)

  test "string equality sees through ropes":
    let rt = heap.newRuntime()
    let acc = pushRoot(rt, newStringValueZ(rt, ""))
    for i in 0 ..< 100:
      setRoot(rt, acc, heap.stringConcat(rt, rootAt(rt, acc),
        newStringValueZ(rt, "ab")))
    let rope = rootAt(rt, acc)
    let leaf = newStringValueZ(rt, rep("ab", 100).cstring)
    check heap.stringEquals(rope, leaf)
    check not heap.stringEquals(rope, newStringValueZ(rt, "ab"))
    check heap.stringEquals(newStringValueZ(rt, ""), newStringValueZ(rt, ""))
    check not heap.stringEquals(rope, int32Value(3))
    destroyRuntime(rt)
