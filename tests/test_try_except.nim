# Generic exception engine tests (try/catch/finally opcodes, defect
# conversion, control-flow passthrough, opt-in stack traces).
#
# Built with raw opcodes (no frontend): TryBegin/Throw/End plus a
# raising foreign proc stand in for any language's `throw`/`try`.

import std/[options, strutils]
import unittest
import ../src/vancode/interpreter/[ast, chunk, value, sym, vm]

proc raiseBoom(args: StackView, argc: int): Value =
  raise newException(CatchableError, "kaboom")

type TestControl = object of VmControlError

proc raiseControl(args: StackView, argc: int): Value =
  raise newException(TestControl, "stop")

proc foreignProc(script: Script, name: string,
    impl: ForeignProc): uint16 =
  ## Register a zero-arg foreign proc, return its procId.
  script.procs.add(Proc(name: name, kind: pkForeign, foreign: impl,
    paramCount: 0, hasResult: true))
  (script.procs.len - 1).uint16

when defined(features.vancode.registerVm):
  # Hand-emitted stack-bytecode suite: skipped in register mode
  # (register equivalents live in tests/test_register.nim).
  suite "register mode":
    test "stack hand-emit suite skipped":
      skip()
else:
  suite "exception engine":
    test "explicit throw is caught by the top handler":
      var main = newChunk("t1")
      let script = newScript(main)
      main.emit(opcTryBegin)
      let toCatch = main.emitHole(2)
      main.emit(opcPushS)
      main.emit(main.getString("boom"))
      main.emit(opcThrow)
      main.emit(opcTryEnd)
      main.emit(opcJumpFwd)
      let toEnd = main.emitHole(2)
      main.patchHole(toCatch)
      # catch body is empty: the thrown value stays on top for completion.
      main.patchHole(toEnd)
      main.emit(opcHalt)
      let vm = newVm()
      let res = vm.interpret(script, main)
      check res.typeId == tyString
      check strFlat(res) == "boom"

    test "converted host defect is caught as its message":
      var main = newChunk("t2")
      let script = newScript(main)
      let boomId = foreignProc(script, "boom", raiseBoom)
      main.emit(opcTryBegin)
      let toCatch = main.emitHole(2)
      main.emit(opcCallD)
      main.emit(main.getString("t2"))
      main.emit(boomId)
      main.emit(opcTryEnd)
      main.emit(opcJumpFwd)
      let toEnd = main.emitHole(2)
      main.patchHole(toCatch)
      main.patchHole(toEnd)
      main.emit(opcHalt)
      let vm = newVm()
      let res = vm.interpret(script, main)
      check res.typeId == tyString
      check strFlat(res) == "kaboom"

    test "control-flow errors are never converted":
      var main = newChunk("t3")
      let script = newScript(main)
      let stopId = foreignProc(script, "stop", raiseControl)
      main.emit(opcTryBegin)
      let toCatch = main.emitHole(2)
      main.emit(opcCallD)
      main.emit(main.getString("t3"))
      main.emit(stopId)
      main.emit(opcTryEnd)
      main.emit(opcJumpFwd)
      let toEnd = main.emitHole(2)
      main.patchHole(toCatch)
      main.emit(opcDiscard)
      main.emit(1'u8)
      main.patchHole(toEnd)
      main.emit(opcHalt)
      let vm = newVm()
      var raised = ""
      try:
        discard vm.interpret(script, main)
      except TestControl as e:
        raised = e.msg
      check raised == "stop"

    test "uncaught throw carries no trace unless enabled":
      var main = newChunk("t4")
      let script = newScript(main)
      main.emit(opcPushS)
      main.emit(main.getString("deep"))
      main.emit(opcThrow)
      main.emit(opcHalt)
      let vm = newVm()
      var msg = ""
      try:
        discard vm.interpret(script, main)
      except CatchableError as e:
        msg = e.msg
      check msg == "deep"
      check "at " notin msg

    test "opt-in trace captures frames and suffixes uncaught errors":
      var callee = newChunk("trace")
      callee.emit(opcPushS)
      callee.emit(callee.getString("x"))
      callee.emit(opcThrow)
      callee.emit(opcHalt)
      var main = newChunk("trace")
      let script = newScript(main)
      script.procs.add(Proc(name: "inner", kind: pkNative,
        chunk: callee, paramCount: 0, hasResult: true))
      let innerId = uint16(script.procs.len - 1)
      main.emit(opcCallD)
      main.emit(main.getString("trace"))
      main.emit(innerId)
      main.emit(opcHalt)
      let vm = newVirtualMachine(VMPreferences(captureStackTraces: true))
      var msg = ""
      try:
        discard vm.interpret(script, main)
      except CatchableError as e:
        msg = e.msg
      check "at inner" in msg
      check "at main" in msg
      check vm.lastTrace.len >= 2
      check vm.lastTrace[0].procName == "inner"

    test "defect hook customizes the handler value":
      var main = newChunk("t6")
      let script = newScript(main)
      let boomId = foreignProc(script, "boom", raiseBoom)
      main.emit(opcTryBegin)
      let toCatch = main.emitHole(2)
      main.emit(opcCallD)
      main.emit(main.getString("t6"))
      main.emit(boomId)
      main.emit(opcTryEnd)
      main.emit(opcJumpFwd)
      let toEnd = main.emitHole(2)
      main.patchHole(toCatch)
      main.patchHole(toEnd)
      main.emit(opcHalt)
      let vm = newVm()
      vm.onDefectValue = proc (name, msg: string): Value =
        initValue("hooked:" & name & ":" & msg)
      let res = vm.interpret(script, main)
      check res.typeId == tyString
      check strFlat(res) == "hooked:Error:kaboom"

    test "routed-error hook observes each caught value":
      var main = newChunk("t7")
      let script = newScript(main)
      main.emit(opcTryBegin)
      let toCatch = main.emitHole(2)
      main.emit(opcPushS)
      main.emit(main.getString("boom"))
      main.emit(opcThrow)
      main.emit(opcTryEnd)
      main.emit(opcJumpFwd)
      let toEnd = main.emitHole(2)
      main.patchHole(toCatch)
      main.emit(opcDiscard)
      main.emit(1'u8)
      main.patchHole(toEnd)
      main.emit(opcHalt)
      let vm = newVm()
      var seen: seq[string] = @[]
      vm.onRoutedError = proc (v: Value) =
        if v != nil and v.typeId == tyString and v.stringVal != nil:
          seen.add(strFlat(v))
      discard vm.interpret(script, main)
      check seen == @["boom"]

    test "caught cross-frame throw keeps inner frames":
      # Locks the capture-before-truncation order in unwindToHandler:
      # the handler lives in main but the throw site is in the callee.
      var callee = newChunk("trace")
      callee.emit(opcPushS)
      callee.emit(callee.getString("x"))
      callee.emit(opcThrow)
      callee.emit(opcHalt)
      var main = newChunk("trace")
      let script = newScript(main)
      script.procs.add(Proc(name: "inner", kind: pkNative,
        chunk: callee, paramCount: 0, hasResult: true))
      let innerId = uint16(script.procs.len - 1)
      main.emit(opcTryBegin)
      let toCatch = main.emitHole(2)
      main.emit(opcCallD)
      main.emit(main.getString("trace"))
      main.emit(innerId)
      main.emit(opcTryEnd)
      main.emit(opcJumpFwd)
      let toEnd = main.emitHole(2)
      main.patchHole(toCatch)
      main.emit(opcDiscard)
      main.emit(1'u8)
      main.patchHole(toEnd)
      main.emit(opcHalt)
      let vm = newVirtualMachine(VMPreferences(captureStackTraces: true))
      discard vm.interpret(script, main)
      check vm.lastTrace.len >= 2
      check vm.lastTrace[0].procName == "inner"
      check vm.lastTrace[^1].procName == "main"
