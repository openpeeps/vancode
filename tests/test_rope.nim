import unittest
import std/strutils

proc rep(s: string, n: int): string =
  for i in 0 ..< n:
    result.add(s)
import ../src/vancode/interpreter/value

suite "rope strings":
  test "concat correctness, empty sides, aliasing":
    let a = initValue("ab")
    let b = strConcatValues(a, initValue("cd"))
    check strFlat(b) == "abcd"
    check strFlat(strConcatValues(initValue(""), a)) == "ab"
    check strFlat(strConcatValues(a, initValue(""))) == "ab"
    check strFlat(strConcatValues(initValue(""), initValue(""))) == ""
    # operands are immutable: later concats never disturb earlier ropes
    let c = strConcatValues(a, initValue("XY"))
    check strFlat(c) == "abXY"
    check strFlat(a) == "ab"
    check strFlat(b) == "abcd"
    # flatten is idempotent
    check strFlat(b) == strFlat(b)

  test "byte length answers without materializing":
    var acc = initValue("")
    for i in 0 ..< 5000:
      acc = strConcatValues(acc, initValue("x"))
    check strByteLen(acc) == 5000
    check acc.stringVal.depth <= 256
    check strFlat(acc).len == 5000

  test "deep appends flatten past the depth cap and stay exact":
    var acc = initValue("")
    var expect = ""
    for i in 0 ..< 100_000:
      let ch = $char(97 + (i mod 26))
      acc = strConcatValues(acc, initValue(ch))
      expect.add(ch)
    check strByteLen(acc) == 100_000
    check strFlat(acc) == expect

  test "rope of ropes concatenates structurally":
    var left = initValue("")
    var right = initValue("")
    for i in 0 ..< 300:
      left = strConcatValues(left, initValue("L"))
      right = strConcatValues(right, initValue("R"))
    let both = strConcatValues(left, right)
    check strByteLen(both) == 600
    check strFlat(both) == rep("L", 300) & rep("R", 300)

  test "dynops and dynamic reads see through ropes":
    var acc = initValue("")
    for i in 0 ..< 1000:
      acc = dynBinaryOp(dopAdd, acc, initValue("ab"))
    check acc.typeId == tyString
    check strByteLen(acc) == 2000
    check dynStrictEq(acc, initValue(rep("ab", 1000)))
    let lenV = dynGetProp(acc, initValue("length"))
    check lenV != nil and lenV.intVal == 2000
    let at5 = dynGetProp(acc, initValue(5))
    check at5 != nil and strFlat(at5) == "b"
    let lt = dynBinaryOp(dopLt, acc, initValue(rep("ab", 1000) & "c"))
    check lt != nil and lt.boolVal

  test "non-ascii runes survive concat and rune indexing":
    var acc = initValue("")
    for i in 0 ..< 300:
      acc = strConcatValues(acc, initValue("\xc3\xa9")) # é
    check strByteLen(acc) == 600
    check strRuneLen(acc) == 300
    let at7 = dynGetProp(acc, initValue(7))
    check at7 != nil and strFlat(at7) == "\xc3\xa9"
    let metaLen = dynGetProp(acc, initValue("length"))
    check metaLen != nil and metaLen.intVal == 300

  test "strByteAt reads in place with bounds":
    var acc = initValue("")
    for i in 0 ..< 1000:
      acc = strConcatValues(acc, initValue("ab"))
    check strByteAt(acc, 0) == 'a'
    check strByteAt(acc, 5) == 'b'
    check strByteAt(acc, 1999) == 'b'
    check strByteAt(acc, 2000) == '\0'
    check strByteAt(acc, -1) == '\0'
    check strByteAt(nil, 0) == '\0'
    # byte reads do not disturb the rope for later materialization
    check strFlat(acc) == rep("ab", 1000)

  test "dynStrCharCodeAt mirrors host semantics":
    let abc = initValue("abc")
    check dynStrCharCodeAt(abc, initValue(0)).intVal == 97
    check dynStrCharCodeAt(abc, initValue(2)).intVal == 99
    check dynStrCharCodeAt(abc, initValue(1.9)).intVal == 98
    check dynStrCharCodeAt(abc, initValue("1")).intVal == 98
    check dynStrCharCodeAt(abc, nil).intVal == 97
    let oob = dynStrCharCodeAt(abc, initValue(3))
    check oob.typeId == tyFloat and oob.floatVal != oob.floatVal
    let neg = dynStrCharCodeAt(abc, initValue(-1))
    check neg.typeId == tyFloat and neg.floatVal != neg.floatVal
    check dynStrCharCodeAt(nil, initValue(0)) == nil
    check dynStrCharCodeAt(initValue(123), initValue(0)).intVal == 49
    check dynStrCharCodeAt(initValue(true), initValue(0)).intVal == 116
    var rope = initValue("")
    for i in 0 ..< 1000:
      rope = strConcatValues(rope, initValue("ab"))
    check dynStrCharCodeAt(rope, initValue(5)).intVal == 98
    check dynStrCharCodeAt(initValue("a\195\169bc"),
      initValue(1)).intVal == 233

  test "strEqLit compares without materializing":
    let leaf = initValue("length")
    check strEqLit(leaf, "length")
    check not strEqLit(leaf, "len")
    check not strEqLit(leaf, "")
    var rope = initValue("")
    for i in 0 ..< 100:
      rope = strConcatValues(rope, initValue("ab"))
    check strEqLit(rope, rep("ab", 100))
    check not strEqLit(rope, "ab")
    check strEqLit(initValue(""), "")
    check not strEqLit(nil, "length")
    check not strEqLit(Value(typeId: tyString), "")
    check not strEqLit(initValue(3), "length")

  test "nil buffer reads as empty everywhere":
    let weird = Value(typeId: tyString)
    check strFlat(weird) == ""
    check strByteLen(weird) == 0
    check strFlat(strConcatValues(weird, initValue("x"))) == "x"
    check strFlat(strConcatValues(initValue("x"), weird)) == "x"
    check not dynTruthy(weird)
    check dynStrictEq(weird, initValue(""))
