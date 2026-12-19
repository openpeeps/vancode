# Stack-bytecode suite: skipped in register builds (the register
# backend has no stack opcodes; see tests/test_register.nim).
when not defined(features.vancode.registerVm):
  import unittest
  import std/[options, tables, json, math]
  import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym, policy]
  import ../src/vancode/interpreter/stdlib/syslib
  import ../src/vancode/interpreter/stdlib/utils
  when defined(features.vancode.jit):
    import ../src/vancode/interpreter/jit/jit as jitmod
    import ../src/vancode/interpreter/jit/compiler_nim as cnim

  # Dynamic operators (`opcDynOp`): the `dynBinaryOp`/`dynUnaryOp`
  # semantics are pinned here at value level plus VM level (explicit
  # opcode emission). The gradual-codegen routing behind
  # `-d:features.vancode.dynOps` is pinned by `test_dynflags`
  # (both-sides assertions) and by the Carne frontend suites, which
  # build with gradual types and the flag on.
  #
  # Semantics are the exact ones Carne's deleted host procs (`jsAdd`,
  # `jsSub`, ...) implemented: JS-shaped ToNumber/ToString coercions,
  # strict equality, 32-bit bitwise, float arithmetic.

  proc newEnv(file = "test"): tuple[script: Script, module: Module, chunk: Chunk, gen: CodeGen] =
    let c = newChunk(file)
    let s = newScript(c)
    let m = newModule(file, some(file))
    m.initSystemTypes()
    s.initSystemOps(m)
    let g = initCompiler(s, m, c, nil, nil)
    g.allowExprResult = true
    (s,m,c,g)

  proc run(p: auto, nodes: seq[Node]): Value =
    let ast = Ast(sourcePath:"test", nodes: nodes)
    p.gen.genScript(ast, none(string))
    newVm().interpret(p.script, p.chunk)

  proc mkVar(name: string, typ: string, val: Node): Node =
    let ty = if typ.len==0: newEmpty() else: newIdent(typ)
    let defs = newIdentDefs([newIdent(name)], ty, val)
    newTree(nkVar, newTree(nkBlock, defs))

  proc runDynOp(e: auto, op: DynOpId, a, b: Node): Value =
    ## Emit operands + opcDynOp + halt directly (no flag needed).
    discard e.gen.genExpr(a)
    discard e.gen.genExpr(b)
    block:
      var ch = e.chunk
      ch.emit(opcDynOp)
      ch.emit(op.uint8)
      ch.emit(opcHalt)
    newVm().interpret(e.script, e.chunk)

  proc runDynUn(e: auto, op: DynOpId, a: Node): Value =
    discard e.gen.genExpr(a)
    block:
      var ch = e.chunk
      ch.emit(opcDynOp)
      ch.emit(op.uint8)
      ch.emit(opcHalt)
    newVm().interpret(e.script, e.chunk)

  suite "dynamic binary operators (dynBinaryOp)":
    test "add: int exact, overflow to float, string concat, numeric":
      check dynBinaryOp(dopAdd, initValue(2'i64), initValue(3'i64)).intVal == 5
      let ov = dynBinaryOp(dopAdd, initValue(high(int64)), initValue(1'i64))
      check ov.typeId == tyFloat and ov.floatVal == float(high(int64))
      let cat = dynBinaryOp(dopAdd, initValue("a"), initValue(3'i64))
      check cat.typeId == tyString and strFlat(cat) == "a3"
      let num = dynBinaryOp(dopAdd, initValue(1.5), initValue(2'i64))
      check num.typeId == tyFloat and num.floatVal == 3.5
      let nan = dynBinaryOp(dopAdd, nil, initValue(1'i64))
      check nan.typeId == tyFloat and nan.floatVal != nan.floatVal

    test "sub/mul/div/mod are float JS semantics":
      check dynBinaryOp(dopSub, initValue(5'i64), initValue(2'i64)).floatVal == 3.0
      check dynBinaryOp(dopMul, initValue(3'i64), initValue(2.5)).floatVal == 7.5
      check dynBinaryOp(dopDiv, initValue(7'i64), initValue(2'i64)).floatVal == 3.5
      # truncated remainder keeps the dividend's sign, like JS
      check dynBinaryOp(dopMod, initValue(-7.0), initValue(2.0)).floatVal == -1.0
      check dynBinaryOp(dopMod, initValue(7.0), initValue(-2.0)).floatVal == 1.0
      let mz = dynBinaryOp(dopMod, initValue(7.0), initValue(0.0))
      check mz.floatVal != mz.floatVal

    test "pow exact shortcuts stay float":
      check dynBinaryOp(dopPow, initValue(0'i64), initValue(0'i64)).floatVal == 1.0
      check dynBinaryOp(dopPow, initValue(0'i64), initValue(3'i64)).floatVal == 0.0
      check dynBinaryOp(dopPow, initValue(-1'i64), initValue(3'i64)).floatVal == -1.0
      check dynBinaryOp(dopPow, initValue(2.0), initValue(10.0)).floatVal == 1024.0

    test "strict equality: nil identity, int/float bridge, else false":
      check dynStrictEq(nil, nil)
      check dynStrictEq(Value(typeId: tyNil), nil)
      check not dynStrictEq(nil, initValue(0'i64))
      check dynStrictEq(initValue(1'i64), initValue(1.0))
      check not dynStrictEq(initValue(1'i64), initValue("1"))
      check dynStrictEq(initValue("a"), initValue("a"))
      check not dynStrictEq(initValue("a"), initValue("b"))
      check not dynStrictEq(initValue(0.0/0.0), initValue(0.0/0.0))
      let o = initObject(tyObjectStorage, 0)
      check not dynStrictEq(o, o)
      check dynBinaryOp(dopNe, initValue(1'i64), initValue(2'i64)).boolVal

    test "relational: both strings lexicographic, else numeric, NaN false":
      check dynBinaryOp(dopLt, initValue("a"), initValue("b")).boolVal
      check not dynBinaryOp(dopLt, initValue("b"), initValue("a")).boolVal
      check dynBinaryOp(dopLt, initValue(2'i64), initValue(10'i64)).boolVal
      check not dynBinaryOp(dopLt, nil, initValue(1'i64)).boolVal
      check dynBinaryOp(dopGe, initValue(2.0), initValue(2'i64)).boolVal

    test "bitwise is 32-bit":
      check dynBinaryOp(dopBitAnd, initValue(6'i64), initValue(3'i64)).intVal == 2
      check dynBinaryOp(dopBitOr, initValue(6'i64), initValue(3'i64)).intVal == 7
      check dynBinaryOp(dopBitXor, initValue(6'i64), initValue(3'i64)).intVal == 5
      check dynBinaryOp(dopShl, initValue(1'i64), initValue(33'i64)).intVal == 2
      check dynBinaryOp(dopShr, initValue(-8'i64), initValue(2'i64)).intVal == -2
      check dynBinaryOp(dopUshr, initValue(-1'i64), initValue(0'i64)).intVal == 4294967295'i64
      # ToInt32 wraps through double arithmetic
      check dynBinaryOp(dopBitAnd, initValue(4294967297.0), initValue(3'i64)).intVal == 1

  suite "dynamic unary operators (dynUnaryOp)":
    test "neg/pos ToNumber float, not truthiness, bitnot ToInt32":
      check dynUnaryOp(dopNeg, initValue(3'i64)).floatVal == -3.0
      check dynUnaryOp(dopNeg, initValue("2.5")).floatVal == -2.5
      check dynUnaryOp(dopPos, initValue("4")).floatVal == 4.0
      check dynUnaryOp(dopNot, initValue(0'i64)).boolVal
      check not dynUnaryOp(dopNot, initValue("x")).boolVal
      check dynUnaryOp(dopNot, nil).boolVal
      check dynUnaryOp(dopBitNot, initValue(0'i64)).intVal == -1
      check dynUnaryOp(dopBitNot, initValue(5'i64)).intVal == -6

    test "typeof matrix":
      check dynTypeof(nil) == "undefined"
      check dynTypeof(Value(typeId: tyNil)) == "undefined"
      check dynTypeof(initValue(true)) == "boolean"
      check dynTypeof(initValue(1'i64)) == "number"
      check dynTypeof(initValue(1.5)) == "number"
      check dynTypeof(initValue("s")) == "string"
      check dynTypeof(initObject(tyObjectStorage, 0)) == "object"
      let meta = initObject(tyObjectStorage, 1)
      meta.objectVal = Object(isForeign: false, keys: @["cid"],
        fields: @[initValue(3).toStorage()])
      check dynTypeof(meta) == "function"

  suite "dynamic operator through the VM (opcDynOp)":
    test "explicit opcode binary and unary":
      let e = newEnv("dynopvm")
      let v = e.runDynOp(dopAdd, newIntLit(20), newIntLit(22))
      check v != nil and v.typeId == tyInt and v.intVal == 42
      let e2 = newEnv("dynopup")
      let v2 = e2.runDynUn(dopNeg, newStringLit("2.5"))
      check v2 != nil and v2.typeId == tyFloat and v2.floatVal == -2.5
      let e3 = newEnv("dynopto")
      let v3 = e3.runDynUn(dopTypeof, newBoolLit(true))
      check v3 != nil and v3.typeId == tyString and strFlat(v3) == "boolean"

  when defined(features.vancode.jit):
    suite "dynamic operator under JIT":
      test "hot any-typed loop stays exact (bridge)":
        var lit = newTree(nkArray)
        for i in 0 ..< 500:
          lit.add(newIntLit(i))
        # s += a[i] * 2 with a any-typed: the multiply is a dynop, the
        # read/add stay in their lanes; the trace bridges the dynop.
        let mulNode = newTree(nkDynOp, newIdent("*"),
          newTree(nkBracket, newIdent("a"), newIdent("i")), newIntLit(2))
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(500)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("s"),
              newTree(nkInfix, newIdent("+"), newIdent("s"), mulNode)),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let e = newEnv("dynophot")
        # Flag-off builds fall back to the `*` host call in codegen
        # (generic name first, legacy js* alias second); flag-on
        # builds emit `opcDynOp` and ignore this registration.
        e.script.addProc(e.module, "jsMul",
          @[paramDef("a", ttyAny), paramDef("b", ttyAny)], ttyFloat,
          impl = proc (args: StackView, argc: int): Value =
            if argc < 2: initValue(0.0/0.0)
            else: dynBinaryOp(dopMul, args[0], args[1]))
        e.gen.allowExprResult = true
        let ast2 = Ast(sourcePath: "dynophot", nodes: @[
          mkVar("a", "any", lit),
          mkVar("s", "float", newFloatLit(0.0)),
          mkVar("i", "int", newIntLit(0)),
          loop, newIdent("s")])
        e.gen.genScript(ast2, none(string))
        let prefs = VMPreferences(enableHotCodeDetection: true)
        let vm = newVirtualMachine(prefs)
        vm.installJit()
        vm.prewarmScriptOps(e.script)
        let res = vm.interpret(e.script, e.chunk)
        # sum(i*2 for i in 0..<500) = 2 * (499*500/2), accumulated float
        check res != nil and res.typeId == tyFloat and res.floatVal == 249500.0

    proc buildDynFib(s: Script, file: string, addOp: DynOpId,
        cmpOp: DynOpId = dopLt, baseConst: int64 = 2): Proc =
      ## Hand-built `fib(n) = n <cmp> baseConst ? n : fib(n-1) <addOp> fib(n-2)`
      ## with core dynops where the legacy shape had jsLt/jsSub/jsAdd
      ## host calls (jump layout mirrors codegen for the if-expression).
      var pc = newChunk(file)
      pc.file = file
      let selfName = pc.getString("fibdyn")
      let selfId = s.procs.len.uint16
      pc.emit(opcPushL); pc.emit(0u8)
      pc.emit(opcPushI); pc.emit(baseConst)
      pc.emit(opcDynOp); pc.emit(cmpOp.uint8)
      pc.emit(opcJumpFwdF); let hFalse = pc.emitHole(2)
      pc.emit(opcDiscard); pc.emit(1u8)
      pc.emit(opcPushL); pc.emit(0u8)
      pc.emit(opcJumpFwd); let hEnd = pc.emitHole(2)
      pc.patchHole(hFalse)
      pc.emit(opcDiscard); pc.emit(1u8)
      pc.emit(opcPushL); pc.emit(0u8)
      pc.emit(opcPushI); pc.emit(1i64)
      pc.emit(opcDynOp); pc.emit(dopSub.uint8)
      pc.emit(opcCallD); pc.emit(selfName); pc.emit(selfId)
      pc.emit(opcPushL); pc.emit(0u8)
      pc.emit(opcPushI); pc.emit(2i64)
      pc.emit(opcDynOp); pc.emit(dopSub.uint8)
      pc.emit(opcCallD); pc.emit(selfName); pc.emit(selfId)
      pc.emit(opcDynOp); pc.emit(addOp.uint8)
      pc.patchHole(hEnd)
      pc.emit(opcReturnVal)
      result = Proc(name: "fibdyn", kind: pkNative, chunk: pc,
        paramCount: 1, hasResult: true)
      result.procId = s.procs.len
      s.procs.add(result)

    suite "dynamic fib detector (opcDynOp shape)":
      test "detector matches the dynop shape, rejects near misses":
        let e = newEnv("fibdyn1")
        let p = buildDynFib(e.script, "fibdyn1", dopAdd)
        let vm = newVm()
        vm.importedModules["fibdyn1"] = e.script
        let cached = vm.getCachedOps(p.chunk)
        check cached != nil and cnim.isDynamicFibShape(vm, p, cached)
        # `<= 1` base form also matches (dopLe with constant 1)
        let eLe = newEnv("fibdynle")
        let pLe = buildDynFib(eLe.script, "fibdynle", dopAdd, dopLe, 1)
        let vmLe = newVm()
        vmLe.importedModules["fibdynle"] = eLe.script
        check cnim.isDynamicFibShape(vmLe, pLe,
          vmLe.getCachedOps(pLe.chunk))
        # wrong combining op or wrong comparator: no match
        let eMul = newEnv("fibdynmul")
        let pMul = buildDynFib(eMul.script, "fibdynmul", dopMul)
        let vmMul = newVm()
        vmMul.importedModules["fibdynmul"] = eMul.script
        check not cnim.isDynamicFibShape(vmMul, pMul,
          vmMul.getCachedOps(pMul.chunk))
        let eGt = newEnv("fibdyngt")
        let pGt = buildDynFib(eGt.script, "fibdyngt", dopAdd, dopGt)
        let vmGt = newVm()
        vmGt.importedModules["fibdyngt"] = eGt.script
        check not cnim.isDynamicFibShape(vmGt, pGt,
          vmGt.getCachedOps(pGt.chunk))

      test "guarded iterative fast path installs and stays exact":
        let e = newEnv("fibdyn2")
        let p = buildDynFib(e.script, "fibdyn2", dopAdd)
        let vm = newVirtualMachine(VMPreferences(
          enableHotCodeDetection: true))
        vm.importedModules["fibdyn2"] = e.script
        vm.installJit()
        jitmod.detectRecursiveAndCompile(vm, true)
        require p.jitForeign != nil
        proc call1(n: Value): Value =
          var one = [n]
          p.jitForeign(cast[StackView](addr one[0]), 1)
        check call1(initValue(34)).intVal == 5702887
        check call1(initValue(10)).intVal == 55
        check call1(initValue(-3)).intVal == -3
        # Non-int args skip the fast path; the generic fallback (here:
        # interpretation, since this module admits no method-JIT dynop)
        # still computes exact dynop semantics.
        let asFloat = call1(initValue(10.0))
        check asFloat.typeId == tyFloat and asFloat.floatVal == 55.0
        let asStr = call1(initValue("10"))
        check asStr.typeId == tyFloat and asStr.floatVal == 55.0

    proc dynHost(op: DynOpId): ForeignProc =
      ## Flags-off fallback host body (delegates to the shared semantics).
      result = proc (args: StackView, argc: int): Value =
        if argc < 2: initValue(0) else: dynBinaryOp(op, args[0], args[1])

    proc registerDynHosts(e: auto) =
      for (nm, op, rt) in [("jsShr", dopShr, ttyInt), ("jsShl", dopShl, ttyInt),
          ("jsUShr", dopUshr, ttyInt), ("jsBitAnd", dopBitAnd, ttyInt),
          ("jsBitOr", dopBitOr, ttyInt), ("jsBitXor", dopBitXor, ttyInt),
          ("jsEq", dopEq, ttyBool), ("jsNe", dopNe, ttyBool),
          ("jsMod", dopMod, ttyFloat)]:
        e.script.addProc(e.module, nm,
          @[paramDef("a", ttyAny), paramDef("b", ttyAny)], rt,
          impl = dynHost(op))

    test "int lane ops stay exact in a hot loop (trace)":
      proc dyn(op: string, a, b: Node): Node =
        newTree(nkDynOp, newIdent(op), a, b)
      var stmts: seq[Node] = @[]
      for (opname, k) in [(">>", 2), ("&", 7), ("|", 16), ("^", 255),
          ("<<", 1), (">>>", 2)]:
        stmts.add(newTree(nkInfix, newIdent("="), newIdent("acc"),
          newTree(nkInfix, newIdent("+"), newIdent("acc"),
            dyn(opname, newIdent("i"), newIntLit(k)))))
      stmts.add(newTree(nkInfix, newIdent("="), newIdent("acc"),
        newTree(nkInfix, newIdent("+"), newIdent("acc"),
          dyn("%", newIdent("i"), newIntLit(7)))))
      stmts.add(newTree(nkIf, dyn("==", newIdent("i"), newIntLit(150)),
        newTree(nkBlock, newTree(nkInfix, newIdent("="), newIdent("acc"),
          newTree(nkInfix, newIdent("+"), newIdent("acc"), newIntLit(1))))))
      stmts.add(newTree(nkIf, dyn("!=", newIdent("i"), newIntLit(151)),
        newTree(nkBlock, newTree(nkInfix, newIdent("="), newIdent("acc"),
          newTree(nkInfix, newIdent("+"), newIdent("acc"), newIntLit(1))))))
      stmts.add(newTree(nkInfix, newIdent("="), newIdent("i"),
        newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))
      let loop = newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(200)),
        newTree(nkBlock, stmts))
      let e = newEnv("dynintlane")
      registerDynHosts(e)
      e.gen.allowExprResult = true
      let ast = Ast(sourcePath: "dynintlane", nodes: @[
        mkVar("acc", "float", newFloatLit(0.0)),
        mkVar("i", "int", newIntLit(0)),
        loop,
        newIdent("acc")])
      e.gen.genScript(ast, none(string))
      let prefs = VMPreferences(enableHotCodeDetection: true)
      let vm = newVirtualMachine(prefs)
      vm.installJit()
      vm.prewarmScriptOps(e.script)
      let res = vm.interpret(e.script, e.chunk)
      var exp = 0.0
      for i in 0 ..< 200:
        exp += float((i shr 2) + (i and 7) + (i or 16) + (i xor 255) +
          (i shl 1) + (i shr 2) + (i mod 7))
        if i == 150: exp += 1.0
        if i != 151: exp += 1.0
      check res != nil and res.typeId == tyFloat and res.floatVal == exp

    test "int lane stays exact in a method-compiled proc":
      proc dyn(op: string, a, b: Node): Node =
        newTree(nkDynOp, newIdent(op), a, b)
      proc mkFormal(ret: string,
          params: openArray[tuple[name, typ: string]]): Node =
        let r = if ret.len == 0: newEmpty() else: newIdent(ret)
        result = newTree(nkFormalParams, r)
        for (n, t) in params:
          result.add(newIdentDefs([newIdent(n)], newIdent(t), newEmpty()))
      proc mkProcNode(name, ret: string, formal, body: Node): Node =
        newTree(nkProc, newIdent(name), newEmpty(), formal, body)
      let fBody = newTree(nkBlock,
        newTree(nkVar, newTree(nkBlock, newIdentDefs(
          [newIdent("a")], newIdent("int"), newIntLit(0)))),
        newTree(nkVar, newTree(nkBlock, newIdentDefs(
          [newIdent("i")], newIdent("int"), newIntLit(0)))),
        newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIdent("n")),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("a"),
              newTree(nkInfix, newIdent("+"), newIdent("a"),
                dyn("&", dyn(">>", newIdent("i"), newIntLit(1)),
                  newIntLit(15)))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1))))),
        newTree(nkReturn, newIdent("a")))
      let fNode = mkProcNode("f", "int",
        mkFormal("int", [("n", "int")]), fBody)
      let caller = newTree(nkWhile,
        newTree(nkInfix, newIdent("<"), newIdent("k"), newIntLit(30)),
        newTree(nkBlock,
          newTree(nkInfix, newIdent("="), newIdent("total"),
            newTree(nkInfix, newIdent("+"), newIdent("total"),
              newTree(nkCall, newIdent("f"), newIntLit(100)))),
          newTree(nkInfix, newIdent("="), newIdent("k"),
            newTree(nkInfix, newIdent("+"), newIdent("k"), newIntLit(1)))))
      let e = newEnv("dynintmeth")
      registerDynHosts(e)
      e.gen.allowExprResult = true
      let ast = Ast(sourcePath: "dynintmeth", nodes: @[
        fNode,
        mkVar("total", "int", newIntLit(0)),
        mkVar("k", "int", newIntLit(0)),
        caller,
        newIdent("total")])
      e.gen.genScript(ast, none(string))
      let prefs = VMPreferences(enableHotCodeDetection: true)
      let vm = newVirtualMachine(prefs)
      vm.installJit()
      vm.prewarmScriptOps(e.script)
      let res = vm.interpret(e.script, e.chunk)
      var perCall = 0'i64
      for i in 0 ..< 100:
        perCall += int64((i shr 1) and 15)
      check res != nil and res.typeId == tyInt and
        res.intVal == perCall * 30

    test "float lane mod stays exact in a hot loop (trace)":
      proc runMod(divisor: Node): Value =
        let e = newEnv("dynmodlane")
        registerDynHosts(e)
        e.gen.allowExprResult = true
        let loop = newTree(nkWhile,
          newTree(nkInfix, newIdent("<"), newIdent("i"), newIntLit(200)),
          newTree(nkBlock,
            newTree(nkInfix, newIdent("="), newIdent("acc"),
              newTree(nkInfix, newIdent("+"), newIdent("acc"),
                newTree(nkDynOp, newIdent("%"), newIdent("x"), divisor))),
            newTree(nkInfix, newIdent("="), newIdent("x"),
              newTree(nkInfix, newIdent("+"), newIdent("x"),
                newFloatLit(0.37))),
            newTree(nkInfix, newIdent("="), newIdent("i"),
              newTree(nkInfix, newIdent("+"), newIdent("i"), newIntLit(1)))))
        let ast = Ast(sourcePath: "dynmodlane", nodes: @[
          mkVar("acc", "float", newFloatLit(0.0)),
          mkVar("x", "float", newFloatLit(0.5)),
          mkVar("i", "int", newIntLit(0)),
          loop,
          newIdent("acc")])
        e.gen.genScript(ast, none(string))
        let prefs = VMPreferences(enableHotCodeDetection: true)
        let vm = newVirtualMachine(prefs)
        vm.installJit()
        vm.prewarmScriptOps(e.script)
        vm.interpret(e.script, e.chunk)
      var exp = 0.0
      var xx = 0.5
      for i in 0 ..< 200:
        exp += xx - trunc(xx / 7.0) * 7.0
        xx += 0.37
      let res = runMod(newFloatLit(7.0))
      check res != nil and res.typeId == tyFloat and res.floatVal == exp
      let nanRes = runMod(newFloatLit(0.0))
      check nanRes != nil and nanRes.typeId == tyFloat and
        nanRes.floatVal != nanRes.floatVal
else:
  when isMainModule:
    echo "skipped in register mode"
