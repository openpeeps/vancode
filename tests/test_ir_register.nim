# IR recording seam tests (IR-1a): `jit/ir_register.nim` records
# register bytecode into IR and verifies structural validity
# (targets, reaching defs, effect classes). No lowering yet.
#
# Run: clue build tests/test_ir_register.nim -d:features.vancode.registerVm

import unittest
import std/[options, tables, sequtils]
import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym]
import ../src/vancode/interpreter/stdlib/syslib
import ../src/vancode/interpreter/stdlib/utils
import ../src/vancode/interpreter/jit/jit
import ../src/vancode/interpreter/jit/compiler
import ../src/vancode/interpreter/jit/jit_values
when defined(features.vancode.registerVm):
  import ../src/vancode/interpreter/jit/ir_register

when not defined(features.vancode.registerVm):
  suite "ir register":
    test "skipped in stack builds":
      skip()
else:
  proc newEnv(file = "irreg"): tuple[script: Script, module: Module,
      chunk: Chunk, gen: CodeGen] =
    let c = newChunk(file)
    let s = newScript(c)
    let m = newModule(file, some(file))
    m.initSystemTypes()
    s.initSystemOps(m)
    let g = initCompiler(s, m, c, nil, nil)
    (s, m, c, g)

  proc mkVar(name: string, typ: string, val: Node): Node =
    let ty = if typ.len == 0: newEmpty() else: newIdent(typ)
    newTree(nkVar, newTree(nkBlock, newIdentDefs([newIdent(name)], ty, val)))

  proc mkFormal(ret: string,
      params: openArray[tuple[name, typ: string]]): Node =
    let r = if ret.len == 0: newEmpty() else: newIdent(ret)
    result = newTree(nkFormalParams, r)
    for (n, t) in params:
      result.add(newIdentDefs([newIdent(n)], newIdent(t), newEmpty()))

  proc mkProcNode(name, ret: string, formal: Node, body: Node): Node =
    newTree(nkProc, newIdent(name), newEmpty(), formal, body)

  proc genAll(e: auto, nodes: seq[Node]): tuple[script: Script, chunk: Chunk] =
    let ast = Ast(sourcePath: "irreg", nodes: nodes)
    e.gen.genScript(ast, none(string))
    (e.script, e.chunk)

  proc capCall(name: string, arg: Node): Node =
    newTree(nkCall, newIdent(name), arg)

  proc sumToProg(): seq[Node] =
    let formal = mkFormal("int", [("n", "int")])
    let body = newTree(nkBlock,
      mkVar("s", "int", newIntLit(0)),
      mkVar("i", "int", newIntLit(1)),
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<="), newIdent("i"), newIdent("n")),
        newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("s"),
            newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
          newTree(nkInfix, newIdent("="), newIdent("i"),
            newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
      newTree(nkReturn, newIdent("s")))
    @[mkProcNode("sumTo", "int", formal, body),
      capCall("cap", newTree(nkCall, newIdent("sumTo"), newIntLit(10)))]

  proc indBody(extra: seq[Node], step: Node): Node =
    var bodyStmts: seq[Node] = @[
      newTree(nkInfix, newIdent("="), newIdent("s"),
        newTree(nkInfix, newIdent("+"), newIdent("s"),
          newTree(nkBracket, newIdent("a"), newIdent("i"))))]
    bodyStmts.add(extra)
    bodyStmts.add(newTree(nkInfix, newIdent("="), newIdent("i"), step))
    newTree(nkBlock,
      mkVar("a", "", newTree(nkArray,
        newIntLit(3), newIntLit(1), newIntLit(2))),
      mkVar("n", "int", newIntLit(1)),
      mkVar("s", "int", newIntLit(0)),
      mkVar("i", "int", newIntLit(0)),
      newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(3)),
        newTree(nkBlock, bodyStmts)),
      newTree(nkReturn, newIdent("s")))

  proc inductionRun(body: Node): tuple[used: int, m: IrModule] =
    let e = newEnv()
    var caps: seq[int64] = @[]
    e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
      proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
    let prog: seq[Node] = @[
      mkProcNode("p", "int", mkFormal("int", []), body),
      capCall("cap", newTree(nkCall, newIdent("p")))]
    discard e.genAll(prog)
    let machine = newVirtualMachine(VMPreferences(
      enableHotCodeDetection: true, hotProcThreshold: 2))
    var procChunk: Chunk = nil
    for pr in e.script.procs:
      if pr.name == "p":
        procChunk = pr.chunk
    check procChunk != nil
    let cached = machine.getCachedOps(procChunk)
    var m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
    var kindRows = newSeq[seq[int]](cached.opcodes.len)
    for i in 0 ..< kindRows.len:
      kindRows[i] = newSeqWith(cached.frameSize, skInt.ord)
    let used = inductionPtr(m, cached, procChunk, cached.frameSize,
      kindRows, @[])
    (used, m)

  suite "ir recording":
    test "effect classes are conservative":
      check irEffectOf(opcRAddI) == iePure
      check irEffectOf(opcRDivI) == ieTrap
      check irEffectOf(opcRModI) == ieTrap
      check irEffectOf(opcRCallD) == ieCall
      check irEffectOf(opcRStoreG) == ieWrite
      check irEffectOf(opcRLoadG) == ieRead
      check irEffectOf(opcRJumpBack) == ieControl
      check irEffectOf(opcRDynOp) == ieUnknown

    test "whole proc records and verifies":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let (scr, mainChunk) = e.genAll(sumToProg())
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      var procChunk: Chunk = nil
      for p in scr.procs:
        if p.name == "sumto":
          procChunk = p.chunk
      check procChunk != nil
      let cached = machine.getCachedOps(procChunk)
      let m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      check m.instrs.len == cached.opcodes.len
      check verifyIr(m).len == 0
      var sawPure = false
      for ins in m.instrs:
        if ins.op == opcRAddI and ins.effect == iePure:
          sawPure = true
          check ins.srcVals.len == 2
          check ins.defVals.len == 1
          check m.values[ins.defVals[0]].defPc == ins.pc
      check sawPure
      discard mainChunk

    test "fragment range records and verifies":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      discard e.genAll(sumToProg())
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      var procChunk: Chunk = nil
      for p in e.script.procs:
        if p.name == "sumto":
          procChunk = p.chunk
      check procChunk != nil
      let cached = machine.getCachedOps(procChunk)
      var topPc = -1
      var backPc = -1
      for pc, oc in cached.opcodes:
        if oc == opcRJumpBack:
          backPc = pc
          topPc = cached.jumpTargets[pc]
      check topPc >= 0 and backPc > topPc
      let m = recordIr(cached, topPc, backPc + 1, cached.frameSize)
      check m.loPc == topPc
      check m.instrs.len == backPc + 1 - topPc
      check verifyIr(m).len == 0

    test "hand-built chunk versions defs":
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      var ch = newChunk("irhand")
      ch.emit(opcRLoadI); ch.emit(0'u16); ch.emit(40'i64)
      ch.emit(opcRLoadI); ch.emit(1'u16); ch.emit(2'i64)
      ch.emit(opcRAddI); ch.emit(2'u16); ch.emit(0'u16); ch.emit(1'u16)
      ch.emit(opcRReturnVal); ch.emit(2'u16)
      let cached = machine.getCachedOps(ch)
      let m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      check verifyIr(m).len == 0
      var addPc = -1
      for ins in m.instrs:
        if ins.op == opcRAddI:
          addPc = ins.pc
          check ins.srcVals.len == 2
          check m.values[ins.srcVals[0]].defPc == 0
          check m.values[ins.srcVals[1]].defPc == 1
          check ins.defSlots == @[2]
      check addPc == 2

    test "markDeadPure marks pure dead defs only":
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      var ch = newChunk("irdce")
      ch.emit(opcRLoadI); ch.emit(0'u16); ch.emit(40'i64)
      ch.emit(opcRAddI); ch.emit(1'u16); ch.emit(0'u16); ch.emit(0'u16)
      ch.emit(opcRLoadI); ch.emit(1'u16); ch.emit(5'i64)
      ch.emit(opcRReturnVal); ch.emit(1'u16)
      let cached = machine.getCachedOps(ch)
      var m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      # r1's add result (pc1) dies at the pc2 overwrite; r0 (pc0) is
      # read by the add; r1 (pc2) is read by the return.
      var liveOut = newSeq[seq[bool]](cached.opcodes.len)
      for i in 0 ..< liveOut.len:
        liveOut[i] = @[false, false, false]
      liveOut[0][0] = true
      liveOut[2][1] = true
      let marked = markDeadPure(m, liveOut, @[])
      check marked == 1
      check m.instrs[1].dead
      check not m.instrs[0].dead
      check not m.instrs[2].dead

    test "foldConsts folds int const chains":
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      var ch = newChunk("irfold")
      ch.emit(opcRLoadI); ch.emit(0'u16); ch.emit(40'i64)
      ch.emit(opcRLoadI); ch.emit(1'u16); ch.emit(2'i64)
      ch.emit(opcRAddI); ch.emit(2'u16); ch.emit(0'u16); ch.emit(1'u16)
      ch.emit(opcRInc); ch.emit(2'u16)
      ch.emit(opcRReturnVal); ch.emit(2'u16)
      let cached = machine.getCachedOps(ch)
      var m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      let folded = foldConsts(m)
      check folded == 2
      check m.instrs[2].hasFold and m.instrs[2].foldVal == 42
      check m.instrs[3].hasFold and m.instrs[3].foldVal == 43
      check not m.instrs[0].hasFold

    test "forwardLoads replicates repeated field reads":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let obj = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("x"), newIntLit(41)))
      let body = newTree(nkBlock,
        mkVar("o", "", obj),
        newTree(nkReturn,
          newTree(nkInfix, newIdent("+"),
            newTree(nkDot, newIdent("o"), newIdent("x")),
            newTree(nkDot, newIdent("o"), newIdent("x")))))
      let prog: seq[Node] = @[
        mkProcNode("getx2", "int", mkFormal("int", []), body),
        capCall("cap", newTree(nkCall, newIdent("getx2")))]
      discard e.genAll(prog)
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      var procChunk: Chunk = nil
      for p in e.script.procs:
        if p.name == "getx2":
          procChunk = p.chunk
      check procChunk != nil
      let cached = machine.getCachedOps(procChunk)
      var m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      var labels: seq[int] = @[]
      for t in cached.jumpTargets:
        if t >= 0 and t notin labels:
          labels.add(t)
      let hits = forwardLoads(m, labels)
      check hits >= 1
      var sawFwd = false
      for ins in m.instrs:
        if ins.op == opcRGetF and ins.fwdFromSlot >= 0:
          sawFwd = true
      check sawFwd
      check verifyIr(m).len == 0

    test "forwardLoads seeds set-to-load only with raw encodings":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let obj = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("x"), newIntLit(0)))
      let body = newTree(nkBlock,
        mkVar("o", "", obj),
        newTree(nkInfix, newIdent("="),
          newTree(nkDot, newIdent("o"), newIdent("x")), newIntLit(41)),
        newTree(nkReturn, newTree(nkDot, newIdent("o"), newIdent("x"))))
      let prog: seq[Node] = @[
        mkProcNode("setget", "int", mkFormal("int", []), body),
        capCall("cap", newTree(nkCall, newIdent("setget")))]
      discard e.genAll(prog)
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      var procChunk: Chunk = nil
      for p in e.script.procs:
        if p.name == "setget":
          procChunk = p.chunk
      check procChunk != nil
      let cached = machine.getCachedOps(procChunk)
      var labels: seq[int] = @[]
      for t in cached.jumpTargets:
        if t >= 0 and t notin labels:
          labels.add(t)
      proc getFwd(ins: IrInstr): bool = ins.fwdFromSlot >= 0
      # Without encoding proofs: no set-to-load forwarding.
      var m0 = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      discard forwardLoads(m0, labels)
      var anyFwd0 = false
      for ins in m0.instrs:
        if ins.op == opcRGetF and ins.getFwd:
          anyFwd0 = true
      check not anyFwd0
      # With the stored value proven raw-int at the SetF pc: the
      # following GetF replicates from the stored slot.
      var m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      var encRows = newSeq[seq[EncodedMask]](cached.opcodes.len)
      for i in 0 ..< encRows.len:
        encRows[i] = newSeq[EncodedMask](cached.frameSize)
      for ins in m.instrs:
        if ins.op == opcRSetF:
          # SetF operand order: srcSlots = [receiver, value].
          encRows[ins.pc][ins.srcSlots[1]] = {efRawInt}
        if ins.op == opcRGetF:
          encRows[ins.pc][ins.defSlots[0]] = {efRawInt, efTaggedInt}
      let hits = forwardLoads(m, labels, encRows)
      check hits >= 1
      var sawFwd = false
      for ins in m.instrs:
        if ins.op == opcRGetF and ins.getFwd:
          sawFwd = true
      check sawFwd
      check verifyIr(m).len == 0

    test "sinkObjects sinks a non-escaping object":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let obj = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("x"), newIntLit(0)))
      let body = newTree(nkBlock,
        mkVar("o", "", obj),
        newTree(nkInfix, newIdent("="),
          newTree(nkDot, newIdent("o"), newIdent("x")), newIntLit(41)),
        newTree(nkReturn, newTree(nkDot, newIdent("o"), newIdent("x"))))
      let prog: seq[Node] = @[
        mkProcNode("setget2", "int", mkFormal("int", []), body),
        capCall("cap", newTree(nkCall, newIdent("setget2")))]
      discard e.genAll(prog)
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      var procChunk: Chunk = nil
      for p in e.script.procs:
        if p.name == "setget2":
          procChunk = p.chunk
      check procChunk != nil
      let cached = machine.getCachedOps(procChunk)
      var m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      let used = sinkObjects(m, cached, cached.frameSize)
      check used >= 1
      var sawInit = false
      for ins in m.instrs:
        if ins.op == opcRConstrObj:
          check ins.sunkInit
          check ins.sinkFields.len == 1
          sawInit = true
        if ins.op in {opcRGetF, opcRSetF}:
          check ins.sinkField >= cached.frameSize
      check sawInit
      check verifyIr(m).len == 0

    test "licmHoist hoists an invariant field load":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let obj = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("x"), newIntLit(7)))
      let prog: seq[Node] = @[
        mkVar("o", "", obj),
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(0)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(100)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"),
                newTree(nkDot, newIdent("o"), newIdent("x")))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("cap", newIdent("s"))]
      let (_, mainChunk) = e.genAll(prog)
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      let cached = machine.getCachedOps(mainChunk)
      var m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      var kindRows = newSeq[seq[int]](cached.opcodes.len)
      for i in 0 ..< kindRows.len:
        kindRows[i] = newSeq[int](cached.frameSize)
      for ins in m.instrs:
        if ins.op == opcRGetF:
          kindRows[ins.pc][ins.defSlots[0]] = skUnknown.ord
      let used = licmHoist(m, cached, mainChunk, cached.frameSize,
        kindRows, @[])
      check used >= 1
      var sawHoist = false
      var sawLoadG = false
      for ins in m.instrs:
        if ins.op == opcRGetF and ins.licmFrom >= cached.frameSize:
          sawHoist = true
        if ins.op == opcRLoadG and ins.licmFrom >= cached.frameSize:
          sawLoadG = true
      check sawHoist
      check sawLoadG
      check m.licmAt.len >= 1
      check verifyIr(m).len == 0

    test "analyzeRanges refines loop counters":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let body = newTree(nkBlock,
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(0)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(100)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"), newIdent("i"))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        newTree(nkReturn, newIdent("s")))
      let prog: seq[Node] = @[
        mkProcNode("count100", "int", mkFormal("int", []), body),
        capCall("cap", newTree(nkCall, newIdent("count100")))]
      discard e.genAll(prog)
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      var procChunk: Chunk = nil
      for p in e.script.procs:
        if p.name == "count100":
          procChunk = p.chunk
      check procChunk != nil
      let cached = machine.getCachedOps(procChunk)
      let m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      let ranges = analyzeRanges(m, cached)
      check ranges.len == m.instrs.len
      var sawLess = false
      var sawBody = false
      for idx, ins in m.instrs:
        if ins.op == opcRLessI and ins.srcSlots.len >= 1:
          sawLess = true
          let iSlot = ins.srcSlots[0]
          check ranges[idx][iSlot].lo == 0
        if ins.op == opcRAddI and ins.pc > 0 and idx + 1 < m.instrs.len and
           m.instrs[idx + 1].op == opcRStoreG:
          discard
        if ins.op == opcRAddI and ins.srcSlots.len >= 2:
          # s += i inside the body: i must be refined by the guard.
          let iSlot = ins.srcSlots[1]
          if ranges[idx][iSlot].hi <= 100:
            sawBody = true
      check sawLess
      check sawBody

    test "elemIntSpec marks int-keyed loads of a global array":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let arrLit = newTree(nkArray,
        newIntLit(3), newIntLit(1), newIntLit(2))
      let prog: seq[Node] = @[
        mkVar("a", "", arrLit),
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(0)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(3)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"),
                newTree(nkBracket, newIdent("a"), newIdent("i")))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("cap", newIdent("s"))]
      let (_, mainChunk) = e.genAll(prog)
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      let cached = machine.getCachedOps(mainChunk)
      var topPc = -1
      var backPc = -1
      for pc, oc in cached.opcodes:
        if oc == opcRJumpBack:
          backPc = pc
          topPc = cached.jumpTargets[pc]
      check topPc >= 0 and backPc > topPc
      var m = recordIr(cached, topPc, backPc + 1, cached.frameSize)
      var kindRows = newSeq[seq[int]](cached.opcodes.len)
      for i in 0 ..< kindRows.len:
        kindRows[i] = newSeqWith(cached.frameSize, skInt.ord)
      let specs = elemIntSpec(m, cached, mainChunk, kindRows)
      check specs.len == 1
      check specs[0].gname.len > 0
      var sawElem = false
      for ins in m.instrs:
        if ins.op == opcRGetI and ins.elemInt:
          sawElem = true
      check sawElem
      check verifyIr(m).len == 0

    test "inductionPtr marks induction-keyed loads":
      let step1 = newTree(nkInfix, newIdent("+"), newIdent("i"),
        newIntLit(1))
      let (used, m) = inductionRun(indBody(@[], step1))
      check used == 3
      var sawLoad = false
      var sawStep = false
      for ins in m.instrs:
        if ins.op in {opcRGetI, opcRGetDyn} and ins.ptrSlot >= 0 and
           ins.ptrBaseSlot >= 0 and ins.ptrEndSlot >= 0:
          sawLoad = true
        if ins.ptrStep == 16:
          sawStep = true
      check sawLoad
      check sawStep
      check m.ptrAt.len >= 1
      check verifyIr(m).len == 0

    test "inductionPtr rejects unproven same-receiver writes":
      let step1 = newTree(nkInfix, newIdent("+"), newIdent("i"),
        newIntLit(1))
      let wri = newTree(nkInfix, newIdent("="),
        newTree(nkBracket, newIdent("a"), newIntLit(0)), newIntLit(99))
      let (used, m) = inductionRun(indBody(@[wri], step1))
      check used == 0
      for ins in m.instrs:
        check ins.ptrSlot < 0

    test "inductionPtr rejects calls in loop":
      let step1 = newTree(nkInfix, newIdent("+"), newIdent("i"),
        newIntLit(1))
      let call = capCall("cap", newIdent("s"))
      let (used, m) = inductionRun(indBody(@[call], step1))
      check used == 0
      for ins in m.instrs:
        check ins.ptrSlot < 0

    test "inductionPtr rejects variable steps":
      # Step operand s changes every lap (s = s + a[i] above), so
      # no constant-step proof exists. (An immutable local such
      # as n here would legitimately fold to its LoadI init.)
      let stepN = newTree(nkInfix, newIdent("+"), newIdent("i"),
        newIdent("s"))
      let (used, m) = inductionRun(indBody(@[], stepN))
      check used == 0
      for ins in m.instrs:
        check ins.ptrSlot < 0

    test "convertSsa converts loop proc with phis and verifies":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      discard e.genAll(sumToProg())
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      var procChunk: Chunk = nil
      for pr in e.script.procs:
        if pr.name == "sumto":
          procChunk = pr.chunk
      check procChunk != nil
      let cached = machine.getCachedOps(procChunk)
      let m = recordIr(cached, 0, cached.opcodes.len, cached.frameSize)
      let (ok, ssa, stats) = convertSsa(m)
      check ok
      check verifySsa(m, ssa).len == 0
      check ssa.phiCount >= 1
      check ssa.entryVals.len == cached.frameSize
      check stats.totalInstrs > 0
      check stats.loopCarried >= 1
      check stats.peakLive >= 1
      var sawDef = false
      for v in ssa.defVal:
        if v >= 0:
          sawDef = true
      check sawDef

    test "convertSsa converts fragment range and verifies":
      let e = newEnv()
      var caps: seq[int64] = @[]
      e.script.addProc(e.module, "cap", @[paramDef("v", ttyInt)], ttyVoid,
        proc (a: StackView, c: int): Value = caps.add(a[0].intVal))
      let arrLit = newTree(nkArray,
        newIntLit(3), newIntLit(1), newIntLit(2))
      let prog: seq[Node] = @[
        mkVar("a", "", arrLit),
        mkVar("s", "int", newIntLit(0)),
        mkVar("i", "int", newIntLit(0)),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(3)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"),
                newTree(nkBracket, newIdent("a"), newIdent("i")))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        capCall("cap", newIdent("s"))]
      let (_, mainChunk) = e.genAll(prog)
      let machine = newVirtualMachine(VMPreferences(
        enableHotCodeDetection: true, hotProcThreshold: 2))
      let cached = machine.getCachedOps(mainChunk)
      var topPc = -1
      var backPc = -1
      for pc, oc in cached.opcodes:
        if oc == opcRJumpBack:
          backPc = pc
          topPc = cached.jumpTargets[pc]
      check topPc >= 0 and backPc > topPc
      let m = recordIr(cached, topPc, backPc + 1, cached.frameSize)
      let (ok, ssa, stats) = convertSsa(m)
      check ok
      check verifySsa(m, ssa).len == 0
      check stats.totalInstrs > 0
      check ssa.phiCount >= 1
