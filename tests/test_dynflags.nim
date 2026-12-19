import unittest
import std/[options, tables, strutils]
import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym]
import ../src/vancode/interpreter/stdlib/syslib
import ../src/vancode/interpreter/stdlib/utils
when defined(features.vancode.jit):
  import ../src/vancode/interpreter/jit/jit as jitmod

when defined(features.vancode.registerVm):
  const opcGetF = opcRGetF
  const opcSetF = opcRSetF
  const opcGetDyn = opcRGetDyn

# Regression tests for the compile-time feature flags
# `features.vancode.dynGetField`, `features.vancode.disableUFCS` and
# `features.vancode.discardAny`.
# `clue test` cannot pass `--features`, so these assert both sides:
# legacy behavior by default, flag behavior when compiled with
# `-d:features.vancode.<flag>` (plus `-d:features.vancode.gradualTypes`) via
# direct `nim c`. Keep both sides green when touching codegen fallbacks.

proc newEnv(file="dynflags"): tuple[script: Script, module: Module, chunk: Chunk, gen: CodeGen] =
  let c = newChunk(file)
  let s = newScript(c)
  let m = newModule(file, some(file))
  m.initSystemTypes()
  s.initSystemOps(m)
  let g = initCompiler(s, m, c, nil, nil)
  when compiles(g.withStrictTypes(false)):
    discard g.withStrictTypes(false)
  (s, m, c, g)

proc mkVar(name, typ: string, val: Node): Node =
  let ty = if typ.len == 0: newEmpty() else: newIdent(typ)
  newTree(nkVar, newTree(nkBlock, newIdentDefs([newIdent(name)], ty, val)))

proc mkFormal(ret: string, params: openArray[tuple[name, typ: string]]): Node =
  let r = if ret.len == 0: newEmpty() else: newIdent(ret)
  result = newTree(nkFormalParams, r)
  for (n, t) in params: result.add(newIdentDefs([newIdent(n)], newIdent(t), newEmpty()))

proc mkProcNode(name, ret: string, formal: Node, body: Node): Node =
  newTree(nkProc, newIdent(name), newEmpty(), formal, body)

proc runMain(nodes: seq[Node]): Value =
  let e = newEnv("dynflags")
  e.gen.allowExprResult = true
  let ast = Ast(sourcePath: "dynflags", nodes: nodes)
  e.gen.genScript(ast, none(string))
  let prefs = VMPreferences(enableHotCodeDetection: true)
  let vm = newVirtualMachine(prefs)
  when defined(features.vancode.jit):
    vm.installJit()
  vm.prewarmScriptOps(e.script)
  vm.interpret(e.script, e.chunk)

proc runFileMode(nodes: seq[Node]): Value =
  ## File-mode runner (`carne run` shape, completions discarded): the
  ## only mode where a leaked statement value surfaces as the result.
  let e = newEnv("dynflags")
  e.gen.allowExprResult = false
  let ast = Ast(sourcePath: "dynflags", nodes: nodes)
  e.gen.genScript(ast, none(string))
  let prefs = VMPreferences(enableHotCodeDetection: false)
  let vm = newVirtualMachine(prefs)
  vm.interpret(e.script, e.chunk)

suite "compile-time feature flags (dynGetField / disableUFCS)":
  test "unknown field resolves by name with dynGetField, slot 0 without":
    when not defined(features.vancode.gradualTypes):
      skip()
    else:
      let obj = newTree(nkObjectStorage, newTree(nkColon, newIdent("a"), newIntLit(1)))
      # Statically-typed object receiver with an unknown key.
      let resObj = runMain(@[
        mkVar("o", "", obj),
        newTree(nkDot, newIdent("o"), newIdent("b"))])
      # `any`-typed receiver with an unknown key (the JS-shape path).
      let resAny = runMain(@[
        mkVar("o", "any", obj),
        newTree(nkDot, newIdent("o"), newIdent("b"))])
      when defined(features.vancode.dynGetField):
        check resObj == nil
        check resAny == nil
      else:
        check resObj.typeId == tyInt
        check resObj.intVal == 1
        check resAny.typeId == tyInt
        check resAny.intVal == 1

  test "UFCS binds same-named proc unless disableUFCS":
    when not defined(features.vancode.gradualTypes):
      skip()
    else:
      let formal = mkFormal("string", [("o", "any")])
      let body = newTree(nkBlock, newTree(nkReturn, newStringLit("hi")))
      let procDef = mkProcNode("getName", "string", formal, body)
      let obj = newTree(nkObjectStorage, newTree(nkColon, newIdent("a"), newIntLit(1)))
      # Bare field: UFCS calls `getName(o)`; flagged builds read the field.
      let resBare = runMain(@[
        procDef,
        mkVar("o", "any", obj),
        newTree(nkDot, newIdent("o"), newIdent("getName"))])
      # Method call: UFCS calls `getName(o)`; flagged builds take the
      # generic dynamic-method path (slot 0, like other unknown methods).
      let resCall = runMain(@[
        procDef,
        mkVar("o", "any", obj),
        newTree(nkDot, newIdent("o"), newTree(nkCall, newIdent("getName")))])
      when defined(features.vancode.disableUFCS):
        when defined(features.vancode.dynGetField):
          check resBare == nil
        else:
          check resBare.typeId == tyInt
          check resBare.intVal == 1
        check resCall.typeId == tyInt
        check resCall.intVal == 1
      else:
        check resBare.typeId == tyString
        check strFlat(resBare) == "hi"
        check resCall.typeId == tyString
        check strFlat(resCall) == "hi"

  test "bare any-typed statements discard with discardAny, leak without":
    when not defined(features.vancode.gradualTypes):
      skip()
    else:
      let obj = newTree(nkObjectStorage, newTree(nkColon, newIdent("a"), newIntLit(1)))
      # A direct call to an `any`-returning proc as a bare statement (the
      # same shape as dynamic dispatch: statically `any`, value pushed).
      let res = runFileMode(@[
        mkVar("o", "any", obj),
        newTree(nkCall, newIdent("sysGetField"), newIdent("o"),
          newStringLit("a"))])
      when defined(features.vancode.discardAny):
        check res.typeId == tyNil
      else:
        check res.typeId == tyInt
        check res.intVal == 1

  test "unknown field stores via SetDyn with dynSetField, dropped without":
    when not defined(features.vancode.gradualTypes):
      skip()
    else:
      let obj = newTree(nkObjectStorage, newTree(nkColon, newIdent("a"), newIntLit(1)))
      # `o.b = 2` on a statically-known object with an unknown key, then
      # read it back through a dynamic bracket (always `opcGetDyn` in
      # gradual mode, with or without the flag).
      let res = runMain(@[
        mkVar("o", "", obj),
        newTree(nkInfix, newIdent("="),
          newTree(nkDot, newIdent("o"), newIdent("b")), newIntLit(2)),
        newTree(nkBracket, newIdent("o"), newStringLit("b"))])
      when defined(features.vancode.dynSetField):
        check res != nil and res.typeId == tyInt and res.intVal == 2
      else:
        check res == nil or res.typeId == tyNil

  test "array growth stores via SetDyn with dynSetField":
    when not defined(features.vancode.gradualTypes):
      skip()
    else:
      var lit = newTree(nkArray)
      lit.add(newIntLit(10))
      let res = runMain(@[
        mkVar("a", "", lit),
        newTree(nkInfix, newIdent("="),
          newTree(nkBracket, newIdent("a"), newIntLit(2)), newIntLit(30)),
        newTree(nkBracket, newIdent("a"), newStringLit("length"))])
      when defined(features.vancode.dynSetField):
        check res != nil and res.typeId == tyInt and res.intVal == 3
      else:
        # Legacy `opcSetI` cannot grow: the out-of-range store is a
        # shape-dependent defect there, so only the flag side pins a
        # value (the frontend suites pin it exactly).
        check true

  test "undeclared reads throw with strictUndeclared, degrade without":
    when not defined(features.vancode.gradualTypes):
      skip()
    else:
      when defined(features.vancode.strictUndeclared):
        expect(CodeGenError):
          discard runMain(@[newIdent("nope")])
        expect(CodeGenError):
          discard runMain(@[newTree(nkCall, newIdent("nope"))])
      else:
        check runMain(@[newIdent("nope")]) == nil

  test "dynop emits opcDynOp with dynOps, errors without host fallback":
    when not defined(features.vancode.gradualTypes):
      skip()
    else:
      let mul = newTree(nkDynOp, newIdent("*"), newIntLit(3), newIntLit(4))
      when defined(features.vancode.dynOps):
        let res = runMain(@[mul])
        check res != nil and res.typeId == tyFloat and res.floatVal == 12.0
        let tof = runMain(@[newTree(nkDynOp, newIdent("typeof"), newIntLit(1))])
        check tof != nil and tof.typeId == tyString and strFlat(tof) == "number"
      else:
        # No `jsMul` host proc in this bare env: clear error, not a
        # silently stranded operand.
        expect(CodeGenError):
          discard runMain(@[mul])
      # Unknown operator names error in both modes.
      expect(CodeGenError):
        discard runMain(@[newTree(nkDynOp, newIdent("??"),
          newIntLit(1), newIntLit(2))])

  test "patop emits opcPatOp with patOps, errors without host fallback":
    when not defined(features.vancode.gradualTypes):
      skip()
    else:
      let root = newTree(nkPatOp, newIdent("patRootArr"), newStringLit("ab"))
      when defined(features.vancode.patOps):
        let res = runMain(@[root])
        check res != nil and res.typeId == tyString and strFlat(res) == "ab"
        let tail = runMain(@[newTree(nkPatOp, newIdent("arrTail"),
          newTree(nkArray, newIntLit(1), newIntLit(2)), newIntLit(1))])
        check tail != nil and tail.typeId == tyArrayObject and
          tail.objectVal.fields.len == 1 and
          tail.objectVal.fields[0].toValue().intVal == 2
      else:
        expect(CodeGenError):
          discard runMain(@[root])
      expect(CodeGenError):
        discard runMain(@[newTree(nkPatOp, newIdent("nope"), newIntLit(1))])

  test "gradual object field reads use static GetF, decay on reshape":
    # Known-field reads on a literal-shaped local take the static
    # slot in gradual mode too (writes always did); assigning a
    # differently-shaped object decays the variable to `any` so
    # later reads resolve by name instead of the baked slot.
    when not defined(features.vancode.gradualTypes) or
        not defined(features.vancode.dynGetField):
      skip()
    else:
      proc runProc(name: string, body: Node): tuple[v: Value, ops: seq[Opcode]] =
        let e = newEnv("dynobj")
        e.gen.allowExprResult = true
        let formal = mkFormal("any", [])
        let p = mkProcNode(name, "any", formal, body)
        let ast = Ast(sourcePath: "dynobj", nodes: @[
          p, newTree(nkCall, newIdent(name))])
        e.gen.genScript(ast, none(string))
        let vm = newVm()
        let v = vm.interpret(e.script, e.chunk)
        var theProc: Proc = nil
        for pr in e.script.procs:
          if pr.name.toLowerAscii() == name.toLowerAscii():
            theProc = pr
        check theProc != nil
        (v, vm.getCachedOps(theProc.chunk).opcodes)
      let litXY = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("x"), newIntLit(1)),
        newTree(nkColon, newIdent("y"), newIntLit(2)))
      let litYX = newTree(nkObjectStorage,
        newTree(nkColon, newIdent("y"), newIntLit(5)),
        newTree(nkColon, newIdent("x"), newIntLit(7)))
      let dotX = newTree(nkDot, newIdent("p"), newIdent("x"))
      # f(): read-modify-write a known field: static slots both ways.
      let (fv, fops) = runProc("ff", newTree(nkBlock,
        newTree(nkVar, newTree(nkBlock,
          newIdentDefs([newIdent("p")], newEmpty(), litXY))),
        newTree(nkInfix, newIdent("="),
          newTree(nkDot, newIdent("p"), newIdent("x")),
          newTree(nkInfix, newIdent("+"),
            newTree(nkDot, newIdent("p"), newIdent("x")), newIntLit(1))),
        newTree(nkReturn, newTree(nkDot, newIdent("p"), newIdent("x")))))
      check fv != nil and fv.typeId == tyInt and fv.intVal == 2
      check opcGetF in fops and opcSetF in fops
      check opcGetDyn notin fops
      # g(): reshape reassignment decays to dynamic reads.
      let (gv, gops) = runProc("gg", newTree(nkBlock,
        newTree(nkVar, newTree(nkBlock,
          newIdentDefs([newIdent("p")], newEmpty(), litXY))),
        newTree(nkInfix, newIdent("="), newIdent("p"), litYX),
        newTree(nkReturn, newTree(nkDot, newIdent("p"), newIdent("x")))))
      check gv != nil and gv.typeId == tyInt and gv.intVal == 7
      check opcGetDyn in gops
