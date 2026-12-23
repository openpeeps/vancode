# Generic AST lowering for the vancode runtime.
#
# `VancodeCodeGen` walks the extensible vancode AST and emits vancode
# `Instr` programs into `CodeBlock`s, with the slot allocator, constant
# pool, closure capture analysis, and control-flow lowering shared by
# every language frontend. Language-specific lowering plugs in at
# compile time through Voodoo guard anchors (`vancodeExprGuard`,
# `vancodeStmtGuard`, `vancodeCallGuard`, `vancodeBinaryGuard`,
# `vancodeUnaryGuard`); frontends register branches with
# `extendCaseStmt` and inject helper procs with
# `extendModule "vancode/codegen.nim"`, exactly like old VanCode wires
# inject into the stack/register backends. When no branch is
# registered for a guard, the generic lowering below applies.

import std/[tables]
import pkg/voodoo/extensibles
import ../abi/value
import ../abi/types
import ../abi/instr
import ./ast
import ./compiler
import ./symbols

type
  LoopFrame = object
    continuePc: int
    breaks: seq[int]

  VancodeCodeGen* = ref object
    ctx: CompilerContext
    module: Module
    script: Script
    instrs: seq[Instr]
    consts: seq[ConstDesc]
    env: Table[string, int]
    nextSlot: int
    maxSlot: int
    freeSlots: seq[int]
    resultSlot: int
    capturedNames: seq[string]
    envSlot: int
    loops: seq[LoopFrame]
    exprTargets: seq[int]
    varNames: seq[string]
      ## Names declared with `var` in this function scope: JS `var`
      ## hoists past blocks, so block-scope env restore keeps them.

proc unsupported(node: Node, what: string) =
  raise newException(ValueError, "vancode codegen: unsupported " & what &
    " (node kind " & $node.kind & ")")

proc allocSlot(gen: VancodeCodeGen): int =
  if gen.freeSlots.len > 0:
    result = gen.freeSlots.pop()
  else:
    result = gen.nextSlot
    inc gen.nextSlot
  if result + 1 > gen.maxSlot:
    gen.maxSlot = result + 1

proc allocBlock(gen: VancodeCodeGen, n: int): int =
  result = gen.nextSlot
  gen.nextSlot += n
  if gen.nextSlot > gen.maxSlot:
    gen.maxSlot = gen.nextSlot

proc freeSlot(gen: VancodeCodeGen, slot: int) =
  if slot >= 0:
    gen.freeSlots.add(slot)

proc freeBlock(gen: VancodeCodeGen, base: int, n: int) =
  for i in 0 ..< n:
    gen.freeSlots.add(base + i)

proc emit(gen: VancodeCodeGen, op: OpcodeId, dst: int32, a: int32, b: int32,
    imm: int64 = 0, key: KeyId = KeyId(0),
    flags: uint32 = 0): int {.discardable.} =
  result = gen.instrs.len
  gen.instrs.add(Instr(op: op, dst: dst, a: a, b: b, imm: imm, key: key,
    site: int32(result), flags: flags))

proc patchJump(gen: VancodeCodeGen, pc: int, target: int) =
  gen.instrs[pc].imm = int64(target)

proc addConstant(gen: VancodeCodeGen, desc: ConstDesc): int =
  result = gen.consts.len
  gen.consts.add(desc)

proc internName(gen: VancodeCodeGen, name: string): KeyId =
  internKey(gen.ctx, name)

proc globalSlotFor(gen: VancodeCodeGen, name: string): int =
  if gen.module != nil:
    int(moduleGlobalSlot(gen.module, name))
  else:
    globalSlot(gen.ctx, name)

proc identOf(node: Node): string =
  if node == nil:
    return ""
  if node.kind == nkIdent:
    return node.ident
  if node.kind == nkPostfix and node.len == 2 and
      node[0].kind == nkIdent and node[0].ident == "*" and
      node[1].kind == nkIdent:
    return node[1].ident
  ""

proc exportedIdent(node: Node): bool =
  node != nil and node.kind == nkPostfix and node.len == 2 and
    node[0].kind == nkIdent and node[0].ident == "*"

proc procNameOf(node: Node): string =
  if node != nil and node.len > 0: identOf(node[0]) else: ""

proc newVancodeCodeGen(ctx: CompilerContext, params: seq[string] = @[],
    capturedNames: seq[string] = @[], module: Module = nil,
    script: Script = nil): VancodeCodeGen =
  result = VancodeCodeGen(ctx: ctx, module: module, script: script,
    instrs: @[], consts: @[], env: initTable[string, int](),
    nextSlot: 0, maxSlot: 0, freeSlots: @[], resultSlot: -1,
    capturedNames: capturedNames, envSlot: -1,
    loops: @[], exprTargets: @[], varNames: @[])
  for i, name in params:
    result.env[name] = i
  result.nextSlot = params.len
  result.maxSlot = params.len
  result.resultSlot = result.allocSlot()
  if capturedNames.len > 0:
    result.envSlot = result.allocSlot()

proc finishCompiler(gen: VancodeCodeGen, paramCount: int,
    isAsync: bool = false): uint32 =
  let id = allocateCodeId(gen.ctx)
  let moduleId = if gen.module != nil: gen.module.id else: 0'u32
  let fn = CompiledFunction(
    id: id,
    moduleId: moduleId,
    paramCount: paramCount,
    frameSize: gen.maxSlot,
    instrs: gen.instrs,
    constants: gen.consts,
    isAsync: isAsync)
  addFunction(gen.ctx, fn)
  result = id

proc targetSlot(gen: VancodeCodeGen): int =
  if gen.exprTargets.len > 0: gen.exprTargets[^1] else: gen.resultSlot

proc compileExpr(gen: VancodeCodeGen, node: Node): int
proc isExprStatement(node: Node): bool
proc compileStmt(gen: VancodeCodeGen, node: Node, scriptLevel: bool = false)
proc compileStmtList(gen: VancodeCodeGen, stmts: seq[Node], scriptLevel: bool = false)
proc keyNameOf(node: Node): string
proc resolveQualifiedVar(gen: VancodeCodeGen, node: Node): Sym
proc resolveQualifiedProc(gen: VancodeCodeGen, node: Node, argc: int): Sym
proc emitLoadConst(gen: VancodeCodeGen, dst: int, v: Value)
proc emitLoadStringConst(gen: VancodeCodeGen, dst: int, s: string)

# Frontend injection points (Voodoo): language modules register
# declarations at "VancodeCodeGenForwardDecl" and helper procs/consts
# through `extendModule "vancode/codegen.nim"`, expanded here so the
# generic lowering below can call them and guards can intercept
# language-specific shapes.
injectCodeAt("VancodeCodeGenForwardDecl")
injectExtendedModule()

proc emitLoadConst(gen: VancodeCodeGen, dst: int, v: Value) =
  let idx = gen.addConstant(ConstDesc(kind: ckBits, bits: bitsOf(v)))
  gen.emit(opLoadConst, int32(dst), -1, -1, int64(idx))

proc emitLoadStringConst(gen: VancodeCodeGen, dst: int, s: string) =
  let idx = gen.addConstant(ConstDesc(kind: ckString, str: s))
  gen.emit(opLoadConst, int32(dst), -1, -1, int64(idx))

proc addName(list: var seq[string], name: string) =
  if name notin list:
    list.add(name)

proc procParamsOf(node: Node): seq[string] =
  result = @[]
  if node.len < 3:
    return
  let formal = node[2]
  for i in 1 ..< formal.len:
    let defs = formal[i]
    if defs.len > 0 and identOf(defs[0]).len > 0:
      result.add(identOf(defs[0]))

proc procBodyOf(node: Node): Node =
  if node.len > 3: node[3] else: ast.newEmpty()

proc bodyNodesOf(body: Node): seq[Node] =
  if body.kind == nkBlock: body.children else: @[body]

proc childNodesOf(n: Node): seq[Node] =
  if n.kind in {nkEmpty, nkBool, nkInt, nkFloat, nkString, nkRegex, nkIdent,
      nkVarTy, nkNil, nkDocComment}:
    @[]
  else:
    n.children

proc walkDeclared(n: Node, acc: var seq[string]) =
  case n.kind
  of nkProc, nkCoroutine:
    let name = procNameOf(n)
    if name.len > 0:
      addName(acc, name)
  of nkIdentDefs:
    if n.len >= 3 and n[^1].kind != nkEmpty:
      for i in 0 ..< n.len - 2:
        let name = identOf(n[i])
        if name.len > 0:
          addName(acc, name)
    elif n.len >= 1 and identOf(n[0]).len > 0:
      addName(acc, identOf(n[0]))
  of nkTry:
    for ch in childNodesOf(n):
      walkDeclared(ch, acc)
    if n.len > 1 and identOf(n[1]).len > 0:
      addName(acc, identOf(n[1]))
  of nkEmpty..nkIdent:
    discard
  else:
    for ch in childNodesOf(n):
      walkDeclared(ch, acc)

proc declaredInScope(nodes: seq[Node]): seq[string] =
  result = @[]
  for n in nodes:
    walkDeclared(n, result)

proc walkFree(n: Node, bound: Table[string, bool], acc: var seq[string]) =
  case n.kind
  of nkProc, nkCoroutine:
    var inner = bound
    for p in procParamsOf(n):
      inner[p] = true
    for d in declaredInScope(bodyNodesOf(procBodyOf(n))):
      inner[d] = true
    if n.len > 0 and n[0].kind == nkIdent:
      inner[n[0].ident] = true
    walkFree(procBodyOf(n), inner, acc)
  of nkIdentDefs:
    if n.len >= 3 and n[^1].kind != nkEmpty:
      walkFree(n[^1], bound, acc)
  of nkDot:
    if n.len > 0:
      walkFree(n[0], bound, acc)
  of nkColon:
    if n.len > 1:
      walkFree(n[1], bound, acc)
  of nkTry:
    if n.len > 0:
      walkFree(n[0], bound, acc)
    if n.len > 2:
      var catchBound = bound
      if n.len > 1 and n[1].kind == nkIdent:
        catchBound[n[1].ident] = true
      walkFree(n[2], catchBound, acc)
    if n.len > 3:
      walkFree(n[3], bound, acc)
  of nkEmpty..nkIdent:
    if n.kind == nkIdent and n.ident notin bound:
      addName(acc, n.ident)
  else:
    for ch in childNodesOf(n):
      walkFree(ch, bound, acc)

proc referencedFree(node: Node, bound: Table[string, bool]): seq[string] =
  result = @[]
  walkFree(node, bound, result)

proc walkNestedFree(n: Node, bound: Table[string, bool], acc: var seq[string]) =
  case n.kind
  of nkProc, nkCoroutine:
    var inner = bound
    for p in procParamsOf(n):
      inner[p] = true
    for d in declaredInScope(bodyNodesOf(procBodyOf(n))):
      inner[d] = true
    if n.len > 0 and n[0].kind == nkIdent:
      inner[n[0].ident] = true
    let freeInner = referencedFree(procBodyOf(n), inner)
    for name in freeInner:
      addName(acc, name)
  of nkTry:
    if n.len > 0:
      walkNestedFree(n[0], bound, acc)
    if n.len > 2:
      var catchBound = bound
      if n.len > 1 and n[1].kind == nkIdent:
        catchBound[n[1].ident] = true
      walkNestedFree(n[2], catchBound, acc)
    if n.len > 3:
      walkNestedFree(n[3], bound, acc)
  of nkIdentDefs:
    if n.len >= 3 and n[^1].kind != nkEmpty:
      walkNestedFree(n[^1], bound, acc)
  of nkDot:
    if n.len > 0:
      walkNestedFree(n[0], bound, acc)
  of nkColon:
    if n.len > 1:
      walkNestedFree(n[1], bound, acc)
  of nkEmpty..nkIdent:
    discard
  else:
    for ch in childNodesOf(n):
      walkNestedFree(ch, bound, acc)

proc nestedFreeRefs(nodes: seq[Node], params: seq[string]): seq[string] =
  # `params` are deliberately not seeded into the bound set: a name bound
  # by the enclosing function (param or local) but free in a nested
  # function is exactly what the caller looks for in the result. Only
  # intermediate scopes on the path to the nested function (catch
  # params) are bound; shadowing by the nested function's own
  # params/locals is handled inside `walkNestedFree`.
  discard params
  result = @[]
  var bound = initTable[string, bool]()
  for n in nodes:
    walkNestedFree(n, bound, result)

proc compileFunctionCode(gen: VancodeCodeGen, node: Node): uint32 =
  # nkProc(name, generic=empty, formal, body)
  let params = procParamsOf(node)
  let body = procBodyOf(node)
  let bodyNodes = bodyNodesOf(body)
  let declaredInner = declaredInScope(bodyNodes)
  var boundInner = initTable[string, bool]()
  for p in params:
    boundInner[p] = true
  for d in declaredInner:
    boundInner[d] = true
  if procNameOf(node).len > 0:
    boundInner[procNameOf(node)] = true
  let freeInner = referencedFree(body, boundInner)
  var capturesCreation: seq[string] = @[]
  for name in freeInner:
    if name in gen.env or name in gen.capturedNames:
      addName(capturesCreation, name)
  let nestedRefs = nestedFreeRefs(bodyNodes, params)
  var calleeCaptured: seq[string] = @[]
  for name in declaredInner:
    if name in nestedRefs:
      addName(calleeCaptured, name)
  for name in params:
    if name in nestedRefs:
      addName(calleeCaptured, name)
  for name in capturesCreation:
    addName(calleeCaptured, name)
  let cc = newVancodeCodeGen(gen.ctx, params, calleeCaptured, gen.module,
    gen.script)
  if cc.envSlot >= 0:
    cc.emit(opNewEnvScope, int32(cc.envSlot), -1, -1)
    for name in params:
      if name in calleeCaptured:
        cc.emit(opStoreCapture, int32(cc.env[name]),
          int32(cc.envSlot), -1, 0, cc.internName(name))
  if body.kind == nkBlock:
    cc.compileStmtList(body.children, false)
  else:
    cc.compileStmt(body, false)
  cc.emit(opLoadEmpty, int32(cc.resultSlot), -1, -1)
  cc.emit(opReturn, -1, int32(cc.resultSlot), -1)
  result = cc.finishCompiler(params.len, node.kind == nkCoroutine)

proc emitNewFunction(gen: VancodeCodeGen, node: Node,
    fnIdOut: ptr uint32 = nil): int =
  let fnId = gen.compileFunctionCode(node)
  if fnIdOut != nil:
    fnIdOut[] = fnId
  result = gen.allocSlot()
  let envArg = if gen.envSlot >= 0: int32(gen.envSlot) else: -1'i32
  gen.emit(opNewFunction, int32(result), envArg, -1, int64(fnId))

proc declareVar(gen: VancodeCodeGen, name: string, init: Node,
    scriptLevel: bool, exported: bool = false) =
  if scriptLevel:
    let key = gen.internName(name)
    var slot: int
    if gen.module != nil:
      slot = int(moduleGlobalSlot(gen.module, name))
      let existing = gen.module.sym(name)
      if existing == nil or existing.kind notin skVars:
        let sym = newSym(skVar, name)
        sym.owner = gen.module
        sym.exported = exported
        sym.varSlot = int32(slot)
        sym.varMutable = true
        discard gen.module.addVariable(sym, name)
    else:
      slot = globalSlotFor(gen, name)
    var valueSlot: int
    if init != nil:
      valueSlot = gen.compileExpr(init)
    else:
      valueSlot = gen.allocSlot()
      gen.emit(opLoadEmpty, int32(valueSlot), -1, -1)
    gen.emit(opStoreGlobal, int32(valueSlot), int32(slot), -1, 0, key)
    gen.freeSlot(valueSlot)
    # A script-level declaration shadows any block-local of the same
    # name from here on (ident reads check `env` before globals).
    if name in gen.env:
      gen.env.del(name)
  elif name in gen.capturedNames:
    var valueSlot: int
    if init != nil:
      valueSlot = gen.compileExpr(init)
    else:
      valueSlot = gen.allocSlot()
      gen.emit(opLoadEmpty, int32(valueSlot), -1, -1)
    gen.emit(opStoreCapture, int32(valueSlot), int32(gen.envSlot), -1, 0,
      gen.internName(name))
    gen.freeSlot(valueSlot)
  else:
    var slot: int
    if name in gen.env:
      slot = gen.env[name]
    else:
      slot = gen.nextSlot
      inc gen.nextSlot
      if gen.nextSlot > gen.maxSlot:
        gen.maxSlot = gen.nextSlot
      gen.env[name] = slot
    if init != nil:
      let valueSlot = gen.compileExpr(init)
      gen.emit(opMove, int32(slot), int32(valueSlot), -1)
      gen.freeSlot(valueSlot)
    else:
      gen.emit(opLoadEmpty, int32(slot), -1, -1)

proc compileIdentDefs(gen: VancodeCodeGen, node: Node, scriptLevel: bool,
    isVar = false) =
  if node.len < 2:
    unsupported(node, "identdefs")
  var initNode: Node = nil
  if node.len >= 3 and node[^1].kind != nkEmpty:
    initNode = node[^1]
  # Bare declarators arrive as (name, Empty, Empty): the type slot
  # is empty and there is no initializer, so exactly one name.
  let nameCount =
    if initNode != nil: node.len - 2
    elif node.len >= 2 and node[1].kind == nkEmpty: 1
    else: node.len - 1
  for i in 0 ..< nameCount:
    let name = identOf(node[i])
    if name.len == 0:
      unsupported(node, "identdefs name")
    if isVar and name notin gen.varNames:
      gen.varNames.add(name)
    gen.declareVar(name, initNode, scriptLevel, exportedIdent(node[i]))

proc compileProcDecl(gen: VancodeCodeGen, node: Node, scriptLevel: bool) =
  let name = procNameOf(node)
  if scriptLevel and gen.module != nil:
    let key = gen.internName(name)
    let slot = int(moduleGlobalSlot(gen.module, name))
    let sym = newSym(skProc, name)
    sym.owner = gen.module
    sym.exported = node.len > 0 and exportedIdent(node[0])
    sym.varSlot = int32(slot)
    discard gen.module.addCallable(sym, name)
    var fnId: uint32 = 0
    let tmp = gen.emitNewFunction(node, addr fnId)
    sym.procId = fnId
    gen.emit(opStoreGlobal, int32(tmp), int32(slot), -1, 0, key)
    gen.freeSlot(tmp)
    return
  var fnId: uint32 = 0
  let tmp = gen.emitNewFunction(node, addr fnId)
  if scriptLevel:
    let key = gen.internName(name)
    let slot = gen.globalSlotFor(name)
    gen.emit(opStoreGlobal, int32(tmp), int32(slot), -1, 0, key)
  elif name in gen.capturedNames:
    gen.emit(opStoreCapture, int32(tmp), int32(gen.envSlot), -1, 0,
      gen.internName(name))
  else:
    var slot: int
    if name in gen.env:
      slot = gen.env[name]
    else:
      slot = gen.nextSlot
      inc gen.nextSlot
      if gen.nextSlot > gen.maxSlot:
        gen.maxSlot = gen.nextSlot
      gen.env[name] = slot
    gen.emit(opMove, int32(slot), int32(tmp), -1)
  gen.freeSlot(tmp)

proc selectVarSym(module: Module, name: string): Sym =
  if module == nil:
    return nil
  let s = module.sym(name)
  if s == nil:
    return nil
  if s.kind in skVars:
    return s
  if s.kind == skProc and s.varSlot >= 0:
    return s
  if s.kind == skChoice:
    for ch in s.choices:
      if ch.kind in skVars or (ch.kind == skProc and ch.varSlot >= 0):
        return ch
  nil

proc selectProcSym(module: Module, name: string, argc: int): Sym =
  if module == nil:
    return nil
  let s = module.sym(name)
  if s == nil:
    return nil
  if s.kind in skCallable:
    if s.params.len == argc or s.params.len >= argc:
      return s
    return nil
  if s.kind == skChoice:
    var fallback: Sym = nil
    for ch in s.choices:
      if ch.kind in skCallable:
        if fallback == nil:
          fallback = ch
        if ch.params.len == argc:
          return ch
    when vancodeDynamic:
      return fallback
    else:
      return nil
  nil

proc emitLoadSym(gen: VancodeCodeGen, sym: Sym, dest: int) =
  if sym == nil:
    return
  if sym.owner != nil and sym.owner != gen.module:
    gen.emit(opLoadModuleGlobal, int32(dest), int32(sym.varSlot), -1,
      int64(sym.owner.id))
    return
  let slot = if sym.varSlot >= 0: int(sym.varSlot)
    else: gen.globalSlotFor(sym.name)
  gen.emit(opLoadGlobal, int32(dest), int32(slot), -1, 0,
    gen.internName(sym.name))

proc emitStoreSym(gen: VancodeCodeGen, sym: Sym, valueSlot: int) =
  if sym == nil:
    return
  if sym.owner != nil and sym.owner != gen.module:
    gen.emit(opStoreModuleGlobal, int32(valueSlot), int32(sym.varSlot),
      -1, int64(sym.owner.id))
    return
  let slot = if sym.varSlot >= 0: int(sym.varSlot)
    else: gen.globalSlotFor(sym.name)
  gen.emit(opStoreGlobal, int32(valueSlot), int32(slot), -1, 0,
    gen.internName(sym.name))

proc emitLoadNamed(gen: VancodeCodeGen, name: string, dest: int) =
  let sym = selectVarSym(gen.module, name)
  if sym != nil:
    gen.emitLoadSym(sym, dest)
    return
  let slot = gen.globalSlotFor(name)
  gen.emit(opLoadGlobal, int32(dest), int32(slot), -1, 0,
    gen.internName(name))

proc emitStoreNamed(gen: VancodeCodeGen, name: string, valueSlot: int) =
  let sym = selectVarSym(gen.module, name)
  if sym != nil:
    gen.emitStoreSym(sym, valueSlot)
    return
  let slot = gen.globalSlotFor(name)
  gen.emit(opStoreGlobal, int32(valueSlot), int32(slot), -1, 0,
    gen.internName(name))

proc compileAssignment(gen: VancodeCodeGen, target: Node, valueNode: Node): int =
  let valueSlot = gen.compileExpr(valueNode)
  let targetName = identOf(target)
  if targetName.len > 0:
    if targetName in gen.capturedNames:
      gen.emit(opStoreCapture, int32(valueSlot), int32(gen.envSlot), -1, 0,
        gen.internName(targetName))
    elif targetName in gen.env:
      gen.emit(opMove, int32(gen.env[targetName]), int32(valueSlot), -1)
    else:
      when not vancodeDynamic:
        if gen.module != nil and selectVarSym(gen.module, targetName) == nil:
          raise newException(ValueError, "undeclared identifier: " &
            targetName)
      gen.emitStoreNamed(targetName, valueSlot)
    return valueSlot
  if target.kind == nkDot and target.len == 2:
    let qualified = resolveQualifiedVar(gen, target)
    if qualified != nil:
      gen.emitStoreSym(qualified, valueSlot)
      return valueSlot
    let base = gen.compileExpr(target[0])
    let key = gen.internName(target[1].ident)
    gen.emit(opSetProperty, int32(valueSlot), int32(base), -1, 0, key)
    gen.freeSlot(base)
    return valueSlot
  if target.kind == nkBracket and target.len == 2:
    let base = gen.compileExpr(target[0])
    let index = gen.compileExpr(target[1])
    gen.emit(opSetIndex, int32(valueSlot), int32(base), int32(index))
    gen.freeSlot(index)
    gen.freeSlot(base)
    return valueSlot
  unsupported(target, "assignment target")

proc compileBinary(gen: VancodeCodeGen, op: string, left: Node, right: Node): int =
  var handled = false
  extendableCase "vancodeBinaryGuard":
    case true
    of false: discard
    else: discard
  if handled:
    return result
  let core = case op
    of "+": opAddNumber
    of "-": opSubNumber
    of "*": opMulNumber
    of "/": opDivNumber
    of "%": opModNumber
    of "<": opLt
    of "<=": opLe
    of ">": opGt
    of ">=": opGe
    of "==": opEq
    of "!=": opNe
    of "&": opBitAnd
    of "|": opBitOr
    of "^": opBitXor
    of "<<": opShl
    of ">>": opShr
    of ">>>": opUShr
    else:
      unsupported(left, "binary operator " & op)
      OpcodeId(0)
  let a = gen.compileExpr(left)
  let b = gen.compileExpr(right)
  let dst = gen.allocSlot()
  gen.emit(core, int32(dst), int32(a), int32(b))
  gen.freeSlot(b)
  gen.freeSlot(a)
  dst

proc compileUnary(gen: VancodeCodeGen, op: string, operand: Node): int =
  var handled = false
  extendableCase "vancodeUnaryGuard":
    case true
    of false: discard
    else: discard
  if handled:
    return result
  if op == "~":
    let a = gen.compileExpr(operand)
    let dst = gen.allocSlot()
    gen.emit(opBitNot, int32(dst), int32(a), -1)
    gen.freeSlot(a)
    return dst
  unsupported(operand, "unary operator " & op)
  -1

proc keyNameOf(node: Node): string =
  case node.kind
  of nkIdent: node.ident
  of nkString: node.stringVal
  of nkInt: $node.intVal
  else: ""

proc resolveQualifiedVar(gen: VancodeCodeGen, node: Node): Sym =
  if gen.module == nil or node == nil or node.kind != nkDot or
      node.len < 2:
    return nil
  let alias = identOf(node[0])
  let member = keyNameOf(node[1])
  if alias.len == 0 or member.len == 0:
    return nil
  if alias in gen.module.modules:
    return selectVarSym(gen.module.modules[alias], member)
  nil

proc resolveQualifiedProc(gen: VancodeCodeGen, node: Node, argc: int): Sym =
  if gen.module == nil or node == nil or node.kind != nkDot or
      node.len < 2:
    return nil
  let alias = identOf(node[0])
  let member = keyNameOf(node[1])
  if alias.len == 0 or member.len == 0:
    return nil
  if alias in gen.module.modules:
    return selectProcSym(gen.module.modules[alias], member, argc)
  nil

proc emitHostProcCall(gen: VancodeCodeGen, procSym: Sym, node: Node,
    argc: int): int =
  let argBase = if argc > 0: gen.allocBlock(argc) else: gen.allocSlot()
  for i in 0 ..< argc:
    let argSlot = gen.compileExpr(node[i + 1])
    gen.emit(opMove, int32(argBase + i), int32(argSlot), -1)
    gen.freeSlot(argSlot)
  let callee = gen.allocSlot()
  let idx = gen.addConstant(ConstDesc(kind: ckBits,
    bits: bitsOf(int32Value(procSym.hostId))))
  gen.emit(opLoadConst, int32(callee), -1, -1, int64(idx))
  result = gen.allocSlot()
  gen.emit(opCallHost, int32(result), int32(callee), int32(argBase),
    int64(argc))
  if argc > 0:
    gen.freeBlock(argBase, argc)
  else:
    gen.freeSlot(argBase)
  gen.freeSlot(callee)

proc compileCallExpr(gen: VancodeCodeGen, node: Node): int =
  if node.len < 1:
    unsupported(node, "call")
  var handled = false
  extendableCase "vancodeCallGuard":
    case true
    of false: discard
    else: discard
  if handled:
    return result
  let argc = node.len - 1
  let calleeName = identOf(node[0])
  if gen.module != nil:
    var procSym: Sym = nil
    if calleeName.len > 0:
      procSym = selectProcSym(gen.module, calleeName, argc)
    elif node[0].kind == nkDot:
      procSym = resolveQualifiedProc(gen, node[0], argc)
    if procSym != nil and procSym.hostId >= 0:
      return gen.emitHostProcCall(procSym, node, argc)
    when not vancodeDynamic:
      if procSym == nil and calleeName.len > 0 and
          calleeName notin gen.env and calleeName notin gen.capturedNames and
          selectVarSym(gen.module, calleeName) == nil:
        raise newException(ValueError, "undeclared callable: " & calleeName)
  let callee = gen.compileExpr(node[0])
  let argBase = if argc > 0: gen.allocBlock(argc) else: callee
  for i in 0 ..< argc:
    let argSlot = gen.compileExpr(node[i + 1])
    gen.emit(opMove, int32(argBase + i), int32(argSlot), -1)
    gen.freeSlot(argSlot)
  result = gen.allocSlot()
  gen.emit(opCall, int32(result), int32(callee), int32(argBase), int64(argc))
  if argc > 0:
    gen.freeBlock(argBase, argc)
  gen.freeSlot(callee)

proc compileLogical(gen: VancodeCodeGen, left: Node, right: Node, isAnd: bool): int =
  let a = gen.compileExpr(left)
  result = gen.allocSlot()
  gen.emit(opMove, int32(result), int32(a), -1)
  let patch = if isAnd:
    gen.emit(opJumpIfFalse, -1, int32(a), -1, -1)
  else:
    gen.emit(opJumpIfTrue, -1, int32(a), -1, -1)
  let b = gen.compileExpr(right)
  gen.emit(opMove, int32(result), int32(b), -1)
  gen.freeSlot(b)
  gen.freeSlot(a)
  gen.patchJump(patch, gen.instrs.len)

proc compileExpr(gen: VancodeCodeGen, node: Node): int =
  var handled = false
  extendableCase "vancodeExprGuard":
    case true
    of false: discard
    else: discard
  if handled:
    return result
  case node.kind
  of nkEmpty:
    result = gen.allocSlot()
    gen.emit(opLoadEmpty, int32(result), -1, -1)
  of nkNil:
    result = gen.allocSlot()
    gen.emitLoadConst(result, nullValue())
  of nkBool:
    result = gen.allocSlot()
    gen.emitLoadConst(result, boolValue(node.boolVal))
  of nkInt:
    result = gen.allocSlot()
    if node.intVal >= int64(low(int32)) and node.intVal <= int64(high(int32)):
      gen.emit(opLoadInt32, int32(result), -1, -1, node.intVal)
    else:
      gen.emitLoadConst(result, doubleValue(float64(node.intVal)))
  of nkFloat:
    result = gen.allocSlot()
    gen.emitLoadConst(result, doubleValue(node.floatVal))
  of nkString:
    result = gen.allocSlot()
    gen.emitLoadStringConst(result, node.stringVal)
  of nkIdent:
    result = gen.allocSlot()
    if node.ident in gen.capturedNames:
      gen.emit(opLoadCapture, int32(result), int32(gen.envSlot), -1, 0,
        gen.internName(node.ident))
    elif node.ident in gen.env:
      gen.emit(opMove, int32(result), int32(gen.env[node.ident]), -1)
    else:
      when not vancodeDynamic:
        if gen.module != nil and selectVarSym(gen.module, node.ident) == nil:
          raise newException(ValueError, "undeclared identifier: " &
            node.ident)
      gen.emitLoadNamed(node.ident, result)
  of nkPrefix:
    if node.len < 2 or node[0].kind != nkIdent:
      unsupported(node, "prefix")
    result = gen.compileUnary(node[0].ident, node[1])
  of nkPostfix:
    if node.len < 2 or node[0].kind != nkIdent:
      unsupported(node, "postfix")
    var handled = false
    extendableCase "vancodePostfixGuard":
      case true
      of false: discard
      else: discard
    if not handled:
      unsupported(node, "postfix operator " & node[0].ident)
  of nkDynOp:
    when not vancodeDynamic:
      unsupported(node,
        "dynamic operator (enable features.vancode.dynamic)")
    if node.len < 2 or node[0].kind != nkIdent:
      unsupported(node, "dynamic operator")
    let op = node[0].ident
    if node.len == 2:
      result = gen.compileUnary(op, node[1])
    elif node.len == 3:
      result = if op in ["&&", "and"]:
        gen.compileLogical(node[1], node[2], true)
      elif op in ["||", "or"]:
        gen.compileLogical(node[1], node[2], false)
      else:
        gen.compileBinary(op, node[1], node[2])
    else:
      unsupported(node, "dynamic operator arity")
  of nkInfix:
    if node.len < 3 or node[0].kind != nkIdent:
      unsupported(node, "infix")
    if node[0].ident == "=":
      result = gen.compileAssignment(node[1], node[2])
    elif node[0].ident in ["&&", "and"]:
      result = gen.compileLogical(node[1], node[2], true)
    elif node[0].ident in ["||", "or"]:
      result = gen.compileLogical(node[1], node[2], false)
    else:
      result = gen.compileBinary(node[0].ident, node[1], node[2])
  of nkAssign:
    if node.len < 2:
      unsupported(node, "assign")
    result = gen.compileAssignment(node[0], node[1])
  of nkCall:
    result = gen.compileCallExpr(node)
  of nkDot:
    if node.len < 2:
      unsupported(node, "dot")
    let qualified = resolveQualifiedVar(gen, node)
    if qualified != nil:
      result = gen.allocSlot()
      gen.emitLoadSym(qualified, result)
      return
    let base = gen.compileExpr(node[0])
    result = gen.allocSlot()
    let keyName = keyNameOf(node[1])
    if keyName == "length":
      gen.emit(opGetLength, int32(result), int32(base), -1)
    else:
      let key = gen.internName(keyName)
      gen.emit(opGetProperty, int32(result), int32(base), -1, 0, key)
    gen.freeSlot(base)
  of nkBracket:
    if node.len < 2:
      unsupported(node, "bracket")
    let base = gen.compileExpr(node[0])
    let index = gen.compileExpr(node[1])
    result = gen.allocSlot()
    gen.emit(opGetIndex, int32(result), int32(base), int32(index))
    gen.freeSlot(index)
    gen.freeSlot(base)
  of nkArray:
    let count = node.len
    let base = if count > 0: gen.allocBlock(count) else: 0
    for i in 0 ..< count:
      let elem = gen.compileExpr(node[i])
      gen.emit(opMove, int32(base + i), int32(elem), -1)
      gen.freeSlot(elem)
    result = gen.allocSlot()
    gen.emit(opNewArray, int32(result), int32(base), -1, int64(count))
    if count > 0:
      gen.freeBlock(base, count)
  of nkObjectStorage:
    result = gen.allocSlot()
    gen.emit(opNewObject, int32(result), -1, -1)
    for child in node.children:
      if child.kind != nkColon or child.len < 2:
        unsupported(child, "object literal entry")
      let valueSlot = gen.compileExpr(child[1])
      let key = gen.internName(keyNameOf(child[0]))
      gen.emit(opSetProperty, int32(valueSlot), int32(result), -1, 0, key)
      gen.freeSlot(valueSlot)
  of nkTuple:
    if node.len == 0:
      result = gen.allocSlot()
      gen.emit(opLoadEmpty, int32(result), -1, -1)
    else:
      result = -1
      for child in node.children:
        if result >= 0:
          gen.freeSlot(result)
        result = gen.compileExpr(child)
  of nkIf:
    if node.len < 2:
      unsupported(node, "if expression")
    result = gen.allocSlot()
    let cond = gen.compileExpr(node[0])
    let falsePatch = gen.emit(opJumpIfFalse, -1, int32(cond), -1, -1)
    gen.freeSlot(cond)
    gen.exprTargets.add(result)
    # Bare expression branches must land in the result slot (the
    # compileStmt else-arm frees expr slots without storing);
    # block branches already store via compileStmtList targets.
    if isExprStatement(node[1]):
      let slot = gen.compileExpr(node[1])
      if slot != result:
        gen.emit(opMove, int32(result), int32(slot), -1)
        gen.freeSlot(slot)
    else:
      gen.compileStmt(node[1], false)
    discard gen.exprTargets.pop()
    let endPatch = gen.emit(opJump, -1, -1, -1, -1)
    gen.patchJump(falsePatch, gen.instrs.len)
    if node.len > 2:
      gen.exprTargets.add(result)
      if isExprStatement(node[2]):
        let slot = gen.compileExpr(node[2])
        if slot != result:
          gen.emit(opMove, int32(result), int32(slot), -1)
          gen.freeSlot(slot)
      else:
        gen.compileStmt(node[2], false)
      discard gen.exprTargets.pop()
    gen.patchJump(endPatch, gen.instrs.len)
  of nkProc, nkCoroutine:
    result = gen.emitNewFunction(node)
  of nkAwait:
    unsupported(node, "await (no language guard lowered it)")
  else:
    unsupported(node, "expression")

proc allocLocal(gen: VancodeCodeGen, name: string): int =
  if name in gen.env:
    return gen.env[name]
  result = gen.nextSlot
  inc gen.nextSlot
  if gen.nextSlot > gen.maxSlot:
    gen.maxSlot = gen.nextSlot
  gen.env[name] = result

proc allocPermanentTemp(gen: VancodeCodeGen): int =
  result = gen.nextSlot
  inc gen.nextSlot
  if gen.nextSlot > gen.maxSlot:
    gen.maxSlot = gen.nextSlot

proc compileTry(gen: VancodeCodeGen, node: Node) =
  if node.len < 1:
    unsupported(node, "try")
  let tryBody = node[0]
  let param = if node.len > 1: node[1] else: nil
  let catchBody = if node.len > 2 and node[2].kind != nkEmpty: node[2] else: nil
  let finBody = if node.len > 3 and node[3].kind != nkEmpty: node[3] else: nil
  let hasCatch = catchBody != nil
  let hasFinally = finBody != nil
  if not hasCatch and not hasFinally:
    unsupported(node, "try without catch/finally")
  var catchSlot: int32 = -1
  if hasCatch and param != nil and param.kind == nkIdent:
    catchSlot = int32(gen.allocLocal(param.ident))
  if hasFinally and not hasCatch:
    let saveSlot = gen.allocPermanentTemp()
    let pushPc = gen.emit(opPushHandler, -1, int32(saveSlot), -1, -1)
    gen.compileStmt(tryBody, false)
    gen.emit(opPopHandler, -1, -1, -1)
    gen.compileStmt(finBody, false)
    let endJump = gen.emit(opJump, -1, -1, -1, -1)
    gen.patchJump(pushPc, gen.instrs.len)
    gen.compileStmt(finBody, false)
    gen.emit(opThrow, -1, int32(saveSlot), -1)
    gen.patchJump(endJump, gen.instrs.len)
  elif hasFinally and hasCatch:
    let saveSlot = gen.allocPermanentTemp()
    let push1 = gen.emit(opPushHandler, -1, catchSlot, -1, -1)
    gen.compileStmt(tryBody, false)
    gen.emit(opPopHandler, -1, -1, -1)
    let j1 = gen.emit(opJump, -1, -1, -1, -1)
    gen.patchJump(push1, gen.instrs.len)
    let push2 = gen.emit(opPushHandler, -1, int32(saveSlot), -1, -1)
    gen.compileStmt(catchBody, false)
    gen.emit(opPopHandler, -1, -1, -1)
    let j2 = gen.emit(opJump, -1, -1, -1, -1)
    gen.patchJump(push2, gen.instrs.len)
    gen.compileStmt(finBody, false)
    gen.emit(opThrow, -1, int32(saveSlot), -1)
    let finPc = gen.instrs.len
    gen.patchJump(j1, finPc)
    gen.patchJump(j2, finPc)
    gen.compileStmt(finBody, false)
  else:
    let pushPc = gen.emit(opPushHandler, -1, catchSlot, -1, -1)
    gen.compileStmt(tryBody, false)
    gen.emit(opPopHandler, -1, -1, -1)
    let endJump = gen.emit(opJump, -1, -1, -1, -1)
    gen.patchJump(pushPc, gen.instrs.len)
    gen.compileStmt(catchBody, false)
    gen.patchJump(endJump, gen.instrs.len)

proc compileWhile(gen: VancodeCodeGen, node: Node) =
  if node.len < 2:
    unsupported(node, "while")
  let startPc = gen.instrs.len
  gen.emit(opLoopHint, -1, -1, -1, 1)
  let cond = gen.compileExpr(node[0])
  let exitPatch = gen.emit(opJumpIfFalse, -1, int32(cond), -1, -1)
  gen.freeSlot(cond)
  gen.loops.add(LoopFrame(continuePc: startPc, breaks: @[]))
  gen.compileStmt(node[1], false)
  let breaks = gen.loops.pop().breaks
  gen.emit(opJump, -1, -1, -1, int64(startPc))
  let exitPc = gen.instrs.len
  gen.patchJump(exitPatch, exitPc)
  for pc in breaks:
    gen.patchJump(pc, exitPc)

proc isExprStatement(node: Node): bool =
  node.kind in {nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString, nkIdent,
    nkVarTy, nkPrefix, nkPostfix, nkInfix, nkDot, nkBracket, nkIndex,
    nkCall, nkIf, nkAssign, nkDynOp, nkPatOp, nkTuple, nkArray,
    nkObjectStorage, nkAwait}

proc compileStmtList(gen: VancodeCodeGen, stmts: seq[Node], scriptLevel: bool = false) =
  for stmt in stmts:
    if stmt.kind in {nkProc, nkCoroutine}:
      gen.compileProcDecl(stmt, scriptLevel)
  for stmt in stmts:
    if stmt.kind in {nkProc, nkCoroutine}:
      continue
    if isExprStatement(stmt):
      let slot = gen.compileExpr(stmt)
      let target = gen.targetSlot()
      if slot != target:
        gen.emit(opMove, int32(target), int32(slot), -1)
        gen.freeSlot(slot)
    else:
      gen.compileStmt(stmt, scriptLevel)

proc compileStmt(gen: VancodeCodeGen, node: Node, scriptLevel: bool = false) =
  var handled = false
  extendableCase "vancodeStmtGuard":
    case true
    of false: discard
    else: discard
  if handled:
    return
  case node.kind
  of nkEmpty:
    discard
  of nkBlock:
    # Block scope: `let`/`const` names declared inside do not leak
    # into the enclosing env (they would shadow same-named outer
    # globals/locals for later reads). `var` names persist (hoisted).
    let savedEnv = gen.env
    gen.compileStmtList(node.children, false)
    var drop: seq[string] = @[]
    for name in gen.env.keys:
      if name notin savedEnv and name notin gen.varNames:
        drop.add(name)
    for name in drop:
      gen.env.del(name)
  of nkVar, nkLet, nkConst:
    if node.len < 1:
      unsupported(node, "declaration")
    let inner = node[0]
    if inner.kind == nkBlock:
      for child in inner.children:
        if child.kind == nkIdentDefs:
          gen.compileIdentDefs(child, scriptLevel, node.kind == nkVar)
        else:
          gen.compileStmt(child, scriptLevel)
    elif inner.kind == nkIdentDefs:
      gen.compileIdentDefs(inner, scriptLevel, node.kind == nkVar)
    else:
      unsupported(node, "declaration shape")
  of nkIdentDefs:
    gen.compileIdentDefs(node, scriptLevel)
  of nkProc, nkCoroutine:
    gen.compileProcDecl(node, scriptLevel)
  of nkAwait:
    # Bare await statement outside a statement list: evaluate for
    # the suspension, discard the resumed value.
    let slot = gen.compileExpr(node)
    gen.freeSlot(slot)
  of nkReturn:
    var slot = -1
    if node.len > 0 and node[0].kind != nkEmpty:
      slot = gen.compileExpr(node[0])
      gen.emit(opReturn, -1, int32(slot), -1)
      gen.freeSlot(slot)
    else:
      gen.emit(opLoadEmpty, int32(gen.resultSlot), -1, -1)
      gen.emit(opReturn, -1, int32(gen.resultSlot), -1)
  of nkDiscard:
    if node.len > 0:
      let slot = gen.compileExpr(node[0])
      gen.freeSlot(slot)
  of nkWhile:
    gen.compileWhile(node)
  of nkBreak:
    if gen.loops.len == 0:
      unsupported(node, "break outside loop")
    let pc = gen.emit(opJump, -1, -1, -1, -1)
    gen.loops[^1].breaks.add(pc)
  of nkContinue:
    if gen.loops.len == 0:
      unsupported(node, "continue outside loop")
    gen.emit(opJump, -1, -1, -1, int64(gen.loops[^1].continuePc))
  of nkThrow:
    if node.len < 1:
      unsupported(node, "throw")
    let slot = gen.compileExpr(node[0])
    gen.emit(opThrow, -1, int32(slot), -1)
    gen.freeSlot(slot)
  of nkTry:
    gen.compileTry(node)
  of nkTryEnd:
    gen.emit(opPopHandler, -1, -1, -1)
  of nkImport, nkInclude:
    if gen.module == nil or gen.script == nil or
        gen.script.importResolver == nil or not scriptLevel:
      unsupported(node, "import")
    let path = if node.len > 0 and node[0].kind == nkString:
      node[0].stringVal else: ""
    var alias = ""
    if node.kind == nkImport and node.len > 1 and node[1].kind == nkIdent:
      alias = node[1].ident
    let imported = gen.script.importResolver(gen.script, gen.module, path,
      alias, node.kind == nkInclude)
    if imported != nil:
      discard gen.module.load(imported, true, alias)
  of nkIf:
    let slot = gen.compileExpr(node)
    gen.freeSlot(slot)
  else:
    if isExprStatement(node):
      let slot = gen.compileExpr(node)
      gen.freeSlot(slot)
    else:
      unsupported(node, "statement")

proc collectTopNames(program: Ast): seq[string] =
  result = @[]
  for stmt in program.nodes:
    if stmt.kind in {nkVar, nkLet, nkConst} and stmt.len > 0 and
        stmt[0].kind == nkBlock:
      for child in stmt[0].children:
        if child.kind == nkIdentDefs and child.len > 0:
          let name = identOf(child[0])
          if name.len > 0:
            addName(result, name)
    elif stmt.kind == nkIdentDefs and stmt.len > 0:
      let name = identOf(stmt[0])
      if name.len > 0:
        addName(result, name)
    elif stmt.kind in {nkProc, nkCoroutine}:
      let name = procNameOf(stmt)
      if name.len > 0:
        addName(result, name)

proc scriptCapturesOf(program: Ast, topNames: seq[string]): seq[string] =
  result = @[]
  let nestedRefs = nestedFreeRefs(program.nodes, @[])
  for name in declaredInScope(program.nodes):
    if name in nestedRefs and name notin topNames:
      addName(result, name)

proc compileVancodeScript*(ctx: CompilerContext, program: Ast): CompiledModule =
  let topNames = collectTopNames(program)
  let scriptCaptures = scriptCapturesOf(program, topNames)
  let gen = newVancodeCodeGen(ctx, @[], scriptCaptures)
  if gen.envSlot >= 0:
    gen.emit(opNewEnvScope, int32(gen.envSlot), -1, -1)
  gen.compileStmtList(program.nodes, true)
  gen.emit(opReturn, -1, int32(gen.resultSlot), -1)
  let topId = gen.finishCompiler(0)
  ctx.module.topId = topId
  ctx.module.topFrameSize = gen.maxSlot
  ctx.module.globalCount = ctx.globalCount
  ctx.module

proc compileModuleProgram*(script: Script, module: Module,
    program: Ast): tuple[topId: uint32, frameSize: int] =
  ## Compile one module's top-level program using module-local symbols and
  ## globals. Function ids and keys remain script-wide in `script.ctx`.
  if script == nil or module == nil or script.ctx == nil:
    raise newException(ValueError, "vancode codegen: missing script/module")
  let topNames = collectTopNames(program)
  let scriptCaptures = scriptCapturesOf(program, topNames)
  let gen = newVancodeCodeGen(script.ctx, @[], scriptCaptures, module,
    script)
  if gen.envSlot >= 0:
    gen.emit(opNewEnvScope, int32(gen.envSlot), -1, -1)
  gen.compileStmtList(program.nodes, true)
  gen.emit(opReturn, -1, int32(gen.resultSlot), -1)
  let topId = gen.finishCompiler(0)
  result = (topId, gen.maxSlot)

proc compileVancodeScript*(program: Ast): CompiledModule =
  compileVancodeScript(newCompilerContext(), program)
