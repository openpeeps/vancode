## Generic AST lowering for the vancode runtime.
##
## `VanCodeCodeGen` walks the extensible vancode AST and emits vancode
## `Instr` programs into `CodeBlock`s, with the slot allocator, constant
## pool, closure capture analysis, and control-flow lowering shared by
## every language frontend. Language-specific lowering plugs in at
## compile time through Voodoo guard anchors (`vancodeExprGuard`,
## `vancodeStmtGuard`, `vancodeCallGuard`, `vancodeBinaryGuard`,
## `vancodeUnaryGuard`); frontends register branches with
## `extendCaseStmt` and inject helper procs with
## `extendModule "vancode/codegen.nim"`, exactly like old VanCode wires
## inject into the stack/register backends. When no branch is
## registered for a guard, the generic lowering below applies.
##
## Static typing (typed builds only): `compileExpr` leaves the
## expression's static type in `gen.exprType` (nil = unknown/`any`).
## Guard branches that lower an expression should set `gen.exprType`
## to the result type when they know it; otherwise strict-mode
## checks downstream see the last child type compiled. Dynamic
## builds (`features.vancode.dynamic`) skip all checks.

import std/[options, strutils, tables]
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
    continues: seq[int]
      ## `opJump` pcs emitted for `continue` (imm patched at loop end;
      ## needed by inverted loops whose bottom-test pc is only known
      ## after the body is compiled).

  VanCodeCodeGen* = ref object
    ## Per-function code generator state: slot allocator, constant pool,
    ## local environment (slots + static types), capture analysis, and
    ## control-flow patch lists. Fields are module-private; language
    ## guards injected into this module may read/write them.
    ctx: CompilerContext # shared compiler context (keys, code ids)
    module: Module # owning module, nil for the bare frontend
    script: Script # owning script, nil for the bare frontend
    instrs: seq[Instr] # instructions emitted for this function
    locs: seq[uint64] # per-instruction packed (ln, col), parallel to instrs
    curLoc: uint64 # packed location of the node currently compiling
    consts: seq[ConstDesc] # constant pool for this function
    env: Table[string, int]
      ## local name (canonical `envKey` form) -> frame slot
    envTypes: Table[string, Sym] # local name -> declared/inferred static type (strict mode)
    envSet: Table[string, bool] # local name -> assigned at least once (strict read checks)
    envMutable: Table[string, bool] # local name -> reassignable (`var` vs `let`/`const`)
    envConst: Table[string, bool] # local name -> declared `const` (frontends may enforce)
    exprType: Sym # static type of the most recently compiled expression
      ## (nil = unknown). Guard branches must set this when they
      ## lower an expression with a known type; otherwise strict
      ## checks downstream see the last child type / `any`.
    returnTy: Sym # declared return type of the enclosing proc (nil = unchecked)
    selfName: string # enclosing proc's own name (self tail-call lowering); empty for top-level code and coroutines
    selfStartPc: int # jump target for self tail-calls (prologue start, so capture stores re-run)
    paramCount: int
    tryDepth: int # >0 inside try/catch/finally bodies (tail-calls disabled)
    fallbackAny: Sym
    nextSlot: int # next never-allocated frame slot
    maxSlot: int # high-water frame size
    freeSlots: seq[int] # reusable temp slots
    resultSlot: int # implicit-result slot (statement/expression target)
    capturedNames: seq[string] # names arriving via the capture environment
    envSlot: int # slot holding the capture env object (-1 = none)
    loops: seq[LoopFrame] # break/continue patch stack
    exprTargets: seq[int] # if-expression result slots being filled
    varNames: seq[string]
      ## Names declared with `var` in this function scope: JS `var`
      ## hoists past blocks, so block-scope env restore keeps them.

proc unsupported(node: Node, what: string) =
  raise newException(ValueError, "vancode codegen: unsupported " & what &
    " (node kind " & $node.kind & ")")

proc allocSlot(gen: VanCodeCodeGen): int =
  if gen.freeSlots.len > 0:
    result = gen.freeSlots.pop()
  else:
    result = gen.nextSlot
    inc gen.nextSlot
  if result + 1 > gen.maxSlot:
    gen.maxSlot = result + 1

proc allocBlock(gen: VanCodeCodeGen, n: int): int =
  result = gen.nextSlot
  gen.nextSlot += n
  if gen.nextSlot > gen.maxSlot:
    gen.maxSlot = gen.nextSlot

proc freeSlot(gen: VanCodeCodeGen, slot: int) =
  if slot >= 0:
    gen.freeSlots.add(slot)

proc freeBlock(gen: VanCodeCodeGen, base: int, n: int) =
  for i in 0 ..< n:
    gen.freeSlots.add(base + i)

proc packLoc(ln, col: int): uint64 {.inline.} =
  ## Pack a source position for the per-instruction loc table
  ## (mirrored by the backend/error-report consumers).
  (uint64(uint32(ln)) shl 32) or uint64(uint32(col))

proc emit(gen: VanCodeCodeGen, op: OpcodeId, dst: int32, a: int32, b: int32,
    imm: int64 = 0, key: KeyId = KeyId(0),
    flags: uint32 = 0): int {.discardable.} =
  result = gen.instrs.len
  gen.instrs.add(Instr(op: op, dst: dst, a: a, b: b, imm: imm, key: key,
    site: int32(result), flags: flags))
  gen.locs.add(gen.curLoc)

proc patchJump(gen: VanCodeCodeGen, pc: int, target: int) =
  gen.instrs[pc].imm = int64(target)

proc addConstant(gen: VanCodeCodeGen, desc: ConstDesc): int =
  result = gen.consts.len
  gen.consts.add(desc)

proc internName(gen: VanCodeCodeGen, name: string): KeyId =
  internKey(gen.ctx, name)

proc globalSlotFor(gen: VanCodeCodeGen, name: string): int =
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

proc envKey(name: string): string {.inline.} =
  ## Canonical local-environment key (case rules come from symbols).
  normName(name)

proc newVanCodeCodeGen(ctx: CompilerContext, params: seq[string] = @[],
    capturedNames: seq[string] = @[], module: Module = nil,
    script: Script = nil, paramTypes: seq[Sym] = @[]): VanCodeCodeGen =
  result = VanCodeCodeGen(ctx: ctx, module: module, script: script,
    instrs: @[], consts: @[], env: initTable[string, int](),
    envTypes: initTable[string, Sym](), envSet: initTable[string, bool](),
    envMutable: initTable[string, bool](), envConst: initTable[string, bool](),
    nextSlot: 0, maxSlot: 0, freeSlots: @[], resultSlot: -1,
    capturedNames: capturedNames, envSlot: -1,
    loops: @[], exprTargets: @[], varNames: @[])
  result.paramCount = params.len
  for i, name in params:
    let key = envKey(name)
    result.env[key] = i
    result.envSet[key] = true
    result.envMutable[key] = true
    if i < paramTypes.len and paramTypes[i] != nil:
      result.envTypes[key] = paramTypes[i]
  result.nextSlot = params.len
  result.maxSlot = params.len
  result.resultSlot = result.allocSlot()
  if capturedNames.len > 0:
    result.envSlot = result.allocSlot()

proc finishCompiler(gen: VanCodeCodeGen, paramCount: int,
    isAsync: bool = false, name: string = ""): uint32 =
  let id = allocateCodeId(gen.ctx)
  let moduleId = if gen.module != nil: gen.module.id else: 0'u32
  let fn = CompiledFunction(
    id: id,
    moduleId: moduleId,
    paramCount: paramCount,
    frameSize: gen.maxSlot,
    instrs: gen.instrs,
    locs: gen.locs,
    sourcePath: gen.ctx.sourcePath,
    constants: gen.consts,
    isAsync: isAsync,
    name: name)
  addFunction(gen.ctx, fn)
  result = id

proc targetSlot(gen: VanCodeCodeGen): int =
  if gen.exprTargets.len > 0: gen.exprTargets[^1] else: gen.resultSlot

proc compileExpr(gen: VanCodeCodeGen, node: Node): int
proc preRegisterProc(gen: VanCodeCodeGen, node: Node, scriptLevel: bool)
proc isExprStatement(node: Node): bool
proc compileStmt(gen: VanCodeCodeGen, node: Node, scriptLevel: bool = false)
proc compileStmtList(gen: VanCodeCodeGen, stmts: seq[Node], scriptLevel: bool = false)
proc keyNameOf(node: Node): string
proc resolveQualifiedVar(gen: VanCodeCodeGen, node: Node): Sym
proc resolveQualifiedProcSym(gen: VanCodeCodeGen, node: Node): Sym
proc emitLoadConst(gen: VanCodeCodeGen, dst: int, v: Value)
proc emitLoadStringConst(gen: VanCodeCodeGen, dst: int, s: string)
proc compileBinaryInto(gen: VanCodeCodeGen, op: string, left: Node,
  right: Node, dst: int32): int
proc compileBinary(gen: VanCodeCodeGen, op: string, left: Node,
  right: Node): int
proc binaryParts(node: Node): tuple[ok: bool, op: string, left: Node,
  right: Node]

# Frontend injection points (Voodoo): language modules register
# declarations at "VanCodeCodeGenForwardDecl" and helper procs/consts
# through `extendModule "vancode/codegen.nim"`, expanded here so the
# generic lowering below can call them and guards can intercept
# language-specific shapes.
injectCodeAt("VanCodeCodeGenForwardDecl")
injectExtendedModule()

proc emitLoadConst(gen: VanCodeCodeGen, dst: int, v: Value) =
  let idx = gen.addConstant(ConstDesc(kind: ckBits, bits: bitsOf(v)))
  gen.emit(opLoadConst, int32(dst), -1, -1, int64(idx))

proc emitLoadStringConst(gen: VanCodeCodeGen, dst: int, s: string) =
  let idx = gen.addConstant(ConstDesc(kind: ckString, str: s))
  gen.emit(opLoadConst, int32(dst), -1, -1, int64(idx))

proc compileAccessorSide(gen: VanCodeCodeGen, node: Node): int =
  ## Slot for a getter/setter expression, or an undefined slot when
  ## the side is absent (empty node). The caller owns the slot.
  if node == nil or node.kind == nkEmpty:
    result = gen.allocSlot()
    gen.emitLoadConst(result, undefinedValue())
  else:
    result = gen.compileExpr(node)

proc emitDefineAccessor(gen: VanCodeCodeGen, objSlot: int, key: KeyId,
    keySlot: int, getSlot: int, setSlot: int) =
  ## Emit `opDefineAccessor` on `objSlot`: baked `key` when
  ## `keySlot < 0`, else the computed key value sits in `keySlot`.
  if keySlot >= 0:
    gen.emit(opDefineAccessor, int32(setSlot), int32(objSlot),
      int32(getSlot), int64(keySlot))
  else:
    gen.emit(opDefineAccessor, int32(setSlot), int32(objSlot),
      int32(getSlot), 0, key, instrFlagHasKey)

# --- Static typing helpers (strict mode; see symbols.vancodeStrict) ---
# Everything here is nil-safe and permissive in dynamic builds: failed
# resolution degrades to `any`, and every raise sits behind
# `when vancodeStrict`, so dynamic frontends (Carne) pay nothing and
# see no behavior change. Bare-frontend compiles (module == nil) are
# likewise permissive: checks need a module symbol table.

proc anyType(gen: VanCodeCodeGen): Sym =
  if gen.fallbackAny != nil:
    return gen.fallbackAny
  if gen.module != nil:
    let s = gen.module.sym("any")
    if s != nil:
      gen.fallbackAny = s
      return s
  result = genType(ttyAny, "any", true)
  gen.fallbackAny = result

proc typeSym(gen: VanCodeCodeGen, kind: TypeKind): Sym =
  ## Canonical builtin type symbol for `kind` in this module.
  if gen.module != nil:
    let s = gen.module.sym($kind)
    if s != nil:
      return s
  genType(kind, $kind, true)

proc orAny(gen: VanCodeCodeGen, ty: Sym): Sym =
  if ty == nil: gen.anyType() else: ty

proc moduleByAlias(gen: VanCodeCodeGen, alias: string): Module =
  if gen.module == nil or alias.len == 0:
    return nil
  if alias in gen.module.modules:
    return gen.module.modules[alias]
  let key = normName(alias)
  if key in gen.module.modules:
    return gen.module.modules[key]
  nil

proc resolveAnnotation(gen: VanCodeCodeGen,
    node: Node): tuple[ty: Sym, resolved: bool] =
  ## AST type expression -> type symbol. `(nil, true)` means "no
  ## annotation"; `(nil, false)` means present but unknown.
  if node == nil or node.kind == nkEmpty:
    return (nil, true)
  case node.kind
  of nkIdent:
    let name = identOf(node)
    if name.len == 0:
      return (nil, false)
    if gen.module != nil:
      let s = gen.module.sym(name)
      if s != nil and s.kind in {skType, skGenericParam}:
        # Ambiguity: a name provided by several imported type layers
        # (and not declared locally) must not silently resolve to
        # whichever layer merged first.
        if s.owner == nil or s.owner != gen.module:
          # Count distinct declaring syms, not layers: the same
          # underlying module (e.g. `system`) can be merged under
          # several layer paths and is still one provider.
          var providerSyms: seq[Sym] = @[]
          var providers: seq[string] = @[]
          for layer in gen.module.importedTypes:
            let cand = layer.types.getOrDefault(normName(name))
            if cand != nil and cand notin providerSyms:
              providerSyms.add(cand)
              providers.add(layer.path)
          if providers.len > 1:
            raise newException(ValueError, "ambiguous type '" & name &
              "': more than one imported file declares it (" &
              providers.join(", ") & ")")
        return (s, true)
    (nil, false)
  of nkBracket:
    if node.len < 1:
      return (nil, false)
    let (base, ok) = gen.resolveAnnotation(node[0])
    if not ok or base == nil:
      return (nil, false)
    var args: seq[Sym] = @[]
    for i in 1 ..< node.len:
      let (a, ok2) = gen.resolveAnnotation(node[i])
      if not ok2 or a == nil:
        return (nil, false)
      args.add(a)
    (instantiateType(base, args), true)
  of nkDot:
    if node.len < 2:
      return (nil, false)
    let m = gen.moduleByAlias(identOf(node[0]))
    if m == nil:
      return (nil, false)
    let s = m.sym(keyNameOf(node[1]))
    if s != nil and s.kind in {skType, skGenericParam}:
      return (s, true)
    (nil, false)
  else:
    (nil, false)

proc checkAnnotation(gen: VanCodeCodeGen, node: Node, resolved: bool) =
  when vancodeStrict:
    if gen.module != nil and node != nil and node.kind != nkEmpty and
        not resolved:
      let what = identOf(node)
      raise newException(ValueError, "undeclared type: " &
        (if what.len > 0: what else: $node.kind))
  else:
    discard resolved

proc typeMismatchError(want, got: Sym, what: string = ""): void =
  var msg = "type mismatch: got <" & $got & ">, but expected <" & $want & ">"
  if what.len > 0:
    msg.add(" (" & what & ")")
  raise newException(ValueError, msg)

proc checkAssignable(gen: VanCodeCodeGen, want, got: Sym,
    what: string = "") =
  when vancodeStrict:
    if gen.module != nil and not isAssignableTo(want, got):
      typeMismatchError(want, got, what)
  else:
    discard what

proc checkBoolType(gen: VanCodeCodeGen, ty: Sym, what: string) =
  when vancodeStrict:
    if gen.module != nil and ty != nil:
      let k = typeKindOf(ty)
      if k notin {ttyBool, ttyAny}:
        typeMismatchError(gen.typeSym(ttyBool), ty, what)
  else:
    discard what

proc joinTypes(gen: VanCodeCodeGen, a, b: Sym): Sym =
  ## Least upper bound for if-branches; `any` when irreconcilable.
  if a == nil:
    return b
  if b == nil:
    return a
  if isAssignableTo(a, b) and isAssignableTo(b, a):
    return a
  let ka = typeKindOf(a)
  let kb = typeKindOf(b)
  if ka == ttyAny:
    return b
  if kb == ttyAny:
    return a
  if ka in {ttyInt, ttyFloat} and kb in {ttyInt, ttyFloat}:
    return gen.typeSym(ttyFloat)
  if ka in {ttyVoid, ttyNil}:
    return b
  if kb in {ttyVoid, ttyNil}:
    return a
  gen.anyType()

proc fieldTypeOf(gen: VanCodeCodeGen, baseTy: Sym, field: string):
    tuple[ty: Sym, found: bool, declared: bool] =
  ## Declared-object field lookup. `declared` means the base has a
  ## concrete known shape (strict mode errors on missing fields);
  ## `any`/top-object bases stay permissive.
  let t = unwrapAlias(baseTy)
  if t == nil or typeKindOf(t) == ttyAny:
    return (nil, false, false)
  if t.kind == skType and t.tyKind == ttyObject:
    if t.objectId == 0:
      return (nil, false, false)
    let f = t.objectFields.getOrDefault(normName(field))
    if f.ty != nil:
      return (f.ty, true, true)
    return (nil, false, true)
  (nil, false, true)

proc checkField(gen: VanCodeCodeGen, baseTy: Sym, field: string,
    context: string = ""): Sym =
  ## Strict field check; returns the field type (nil = `any`).
  let (ty, found, declared) = gen.fieldTypeOf(baseTy, field)
  when vancodeStrict:
    if gen.module != nil and declared and not found:
      var msg = "type mismatch: '" & field & "' is not a valid field"
      if context.len > 0:
        msg.add(" (" & context & ")")
      raise newException(ValueError, msg)
  else:
    discard context
  ty

type
  ProcSig = object
    paramNames: seq[string]
    paramTys: seq[Sym]
    paramOpts: seq[bool]
    retTy: Sym

proc resolveProcSig(gen: VanCodeCodeGen, node: Node): ProcSig =
  ## Declared signature of an `nkProc`/`nkCoroutine` node: param
  ## types (default `any`) and return type from the formal-params
  ## slot (children are `returnTy, paramDefs...`; each param def is
  ## `nkIdentDefs(name, type, default?)`).
  result.retTy = gen.anyType()
  if node == nil or node.len < 3:
    return
  let formal = node[2]
  if formal == nil or formal.len == 0:
    return
  let (rt, okR) = gen.resolveAnnotation(formal[0])
  gen.checkAnnotation(formal[0], okR)
  if rt != nil:
    result.retTy = rt
  for i in 1 ..< formal.len:
    let defs = formal[i]
    if defs == nil or defs.len == 0:
      continue
    let pname = identOf(defs[0])
    if pname.len == 0:
      continue
    var tyNode: Node = nil
    var hasDefault = false
    if defs.len > 1:
      tyNode = defs[1]
    if defs.len > 2 and defs[^1].kind != nkEmpty:
      hasDefault = true
    let (pty, ok) = gen.resolveAnnotation(tyNode)
    gen.checkAnnotation(tyNode, ok)
    result.paramNames.add(pname)
    result.paramTys.add(if pty == nil: gen.anyType() else: pty)
    result.paramOpts.add(hasDefault)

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

proc identDefsParts(node: Node): tuple[count: int, tyNode: Node,
    initNode: Node] =
  ## Split `nkIdentDefs(names..., type, init?)`. The init slot may
  ## be an `nkEmpty` placeholder or absent entirely (2-child parser
  ## shapes); the type slot likewise (`nkEmpty` = unannotated).
  result.count = 0
  if node == nil or node.len == 0:
    return
  if node.len >= 3:
    if node[^1].kind != nkEmpty:
      result.initNode = node[^1]
      if node[^2].kind != nkEmpty:
        result.tyNode = node[^2]
    elif node[^2].kind != nkEmpty:
      result.tyNode = node[^2]
    result.count = node.len - 2
  elif node.len == 2:
    if node[^1].kind != nkEmpty:
      result.tyNode = node[^1]
    result.count = 1
  else:
    result.count = 1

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

proc classGeneratedNames(n: Node): seq[string] =
  ## Proc names a class declaration's lowering declares in the
  ## enclosing scope (ctor, `__new` maker, member procs and their
  ## dispatch wrappers), derived from the declaration position.
  ## Capture/scope analysis must treat these as declared names:
  ## generated procs reference each other (and the class binding)
  ## across nested-proc boundaries invisible to a plain AST walk.
  result = @[]
  if n.len < 4:
    return
  let baseP = "__cls" & $n[2].intVal & "_" & $n[3].intVal
  addName(result, baseP & "_ctor")
  addName(result, baseP & "_new")
  for i in 4 ..< n.len:
    let m = n[i]
    # Private members carry a `priv_` name prefix in the wires
    # lowering (else `#x` and `x` collide); mirror it here (flag
    # position differs by kind, as in the lowering).
    let isPriv = if m.kind == nkClassMethod: m.len > 4 and m[4].boolVal
      elif m.kind == nkClassAccessor: m.len > 2 and m[2].boolVal
      else: false
    let mn = if m.kind in {nkClassMethod, nkClassAccessor}:
      (if m[0].kind == nkBracket: "computed" & $i
       else: (if isPriv: "priv_" else: "") & m[0].ident)
    else: ""
    case m.kind
    of nkClassMethod:
      let pfx = baseP & (if m[1].boolVal: "_s_" else: "_m_") & mn
      addName(result, pfx)
      addName(result, pfx & "_w")
    of nkClassAccessor:
      let pfx = baseP & (if m[1].boolVal: "_s" else: "_m") &
        (if m[3].boolVal: "g" else: "set") & "_" & mn
      addName(result, pfx)
      addName(result, pfx & "_w")
    else: discard

proc walkDeclared(n: Node, acc: var seq[string]) =
  case n.kind
  of nkProc, nkCoroutine:
    let name = procNameOf(n)
    if name.len > 0:
      addName(acc, name)
  of nkClassDef:
    # Class declarations bind their name (and the lowering's
    # generated member procs) in the enclosing scope; capture
    # analysis must see them as declared here or nested member
    # procs cannot capture them. Anonymous classes bind the
    # lowering's gensym name derived from the declaration position.
    if n.len > 0 and n[0].kind == nkIdent:
      addName(acc, n[0].ident)
    elif n.len > 3:
      addName(acc, "__clsAnon" & $n[2].intVal & "_" & $n[3].intVal)
    for gn in classGeneratedNames(n):
      addName(acc, gn)
  of nkIdentDefs:
    let parts = identDefsParts(n)
    for i in 0 ..< parts.count:
      let name = identOf(n[i])
      if name.len > 0:
        addName(acc, name)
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
    let initNode = identDefsParts(n).initNode
    if initNode != nil:
      walkFree(initNode, bound, acc)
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
    # The proc's own name is deliberately NOT bound here: references
    # to it inside the body (self-recursion as a value, e.g. passing
    # `next` onward) must surface as free references so enclosing
    # capture analysis stores the function value into the capture
    # env like any sibling reference. Binding it hid the reference
    # and left the env slot empty.
    let freeInner = referencedFree(procBodyOf(n), inner)
    for name in freeInner:
      addName(acc, name)
  of nkClassDef:
    # Member bodies (and generated procs: __new maker, wrappers,
    # invisible to this static walk) reference the class binding
    # and each other's proc names from the enclosing scope: count
    # them as referenced so enclosing capture analysis stores them
    # in the env object, then descend into members for their other
    # free references.
    if n.len > 0 and n[0].kind == nkIdent:
      addName(acc, n[0].ident)
    elif n.len > 3:
      addName(acc, "__clsAnon" & $n[2].intVal & "_" & $n[3].intVal)
    for gn in classGeneratedNames(n):
      addName(acc, gn)
    for i in 4 ..< n.len:
      walkNestedFree(n[i], bound, acc)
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
    let initNode = identDefsParts(n).initNode
    if initNode != nil:
      walkNestedFree(initNode, bound, acc)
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

proc compileFunctionCode(gen: VanCodeCodeGen, node: Node): uint32 =
  # nkProc(name, generic=empty, formal, body)
  let sig = gen.resolveProcSig(node)
  let params = sig.paramNames
  let body = procBodyOf(node)
  let bodyNodes = bodyNodesOf(body)
  let declaredInner = declaredInScope(bodyNodes)
  var boundInner = initTable[string, bool]()
  for p in params:
    boundInner[p] = true
  for d in declaredInner:
    boundInner[d] = true
  # The proc's own name stays unbound so self-references become
  # captures below (the enclosing scope pre-registers the name's
  # slot, see preRegisterProc). At module level the capture gate
  # fails and the name resolves through the module symbol instead.
  let freeInner = referencedFree(body, boundInner)
  var capturesCreation: seq[string] = @[]
  for name in freeInner:
    if envKey(name) in gen.env or name in gen.capturedNames:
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
  let cc = newVanCodeCodeGen(gen.ctx, params, calleeCaptured, gen.module,
    gen.script, sig.paramTys)
  cc.returnTy = sig.retTy
  if node.kind == nkProc:
    # Self tail-calls (`return f(args)` in f's own body) lower to
    # arg moves + jump to the prologue start in compileStmt's
    # nkReturn arm; coroutines keep ordinary calls (yield/resume
    # state makes frame reuse unsound).
    cc.selfName = procNameOf(node)
    cc.selfStartPc = cc.instrs.len
  if cc.envSlot >= 0:
    cc.emit(opNewEnvScope, int32(cc.envSlot), -1, -1)
    for name in params:
      if name in calleeCaptured:
        cc.emit(opStoreCapture, int32(cc.env[envKey(name)]),
          int32(cc.envSlot), -1, 0, cc.internName(name))
  if body.kind == nkBlock:
    cc.compileStmtList(body.children, false)
  else:
    cc.compileStmt(body, false)
  cc.emit(opLoadEmpty, int32(cc.resultSlot), -1, -1)
  cc.emit(opReturn, -1, int32(cc.resultSlot), -1)
  result = cc.finishCompiler(params.len, node.kind == nkCoroutine,
    procNameOf(node))

proc emitNewFunction(gen: VanCodeCodeGen, node: Node,
    fnIdOut: ptr uint32 = nil): int =
  let fnId = gen.compileFunctionCode(node)
  if fnIdOut != nil:
    fnIdOut[] = fnId
  result = gen.allocSlot()
  let envArg = if gen.envSlot >= 0: int32(gen.envSlot) else: -1'i32
  gen.emit(opNewFunction, int32(result), envArg, -1, int64(fnId))

proc declareVar(gen: VanCodeCodeGen, name: string, init: Node,
    scriptLevel: bool, exported: bool = false, tyNode: Node = nil,
    declKind: SymKind = skVar) =
  let (annTy, annOk) = gen.resolveAnnotation(tyNode)
  gen.checkAnnotation(tyNode, annOk)
  let key = envKey(name)
  if scriptLevel:
    let gkey = gen.internName(name)
    var slot: int
    var sym: Sym = nil
    var created = false
    if gen.module != nil:
      slot = int(moduleGlobalSlot(gen.module, name))
      sym = gen.module.sym(name)
      if sym == nil or sym.kind notin skVars:
        sym = newSym(declKind, name)
        sym.owner = gen.module
        sym.exported = exported
        sym.varSlot = int32(slot)
        sym.varMutable = declKind == skVar
        sym.varTy = annTy
        created = true
        discard gen.module.addVariable(sym, name)
    else:
      slot = gen.globalSlotFor(name)
    var valueSlot: int
    var initTy: Sym = nil
    if init != nil:
      valueSlot = gen.compileExpr(init)
      initTy = gen.exprType
    else:
      valueSlot = gen.allocSlot()
      gen.emit(opLoadEmpty, int32(valueSlot), -1, -1)
    gen.checkAssignable(annTy, initTy, "variable " & name)
    if sym != nil:
      if created and annTy == nil:
        sym.varTy = initTy
      elif sym.varTy == nil:
        sym.varTy = if annTy != nil: annTy else: initTy
      if init != nil:
        sym.varSet = true
    gen.emit(opStoreGlobal, int32(valueSlot), int32(slot), -1, 0, gkey)
    gen.freeSlot(valueSlot)
    # A script-level declaration shadows any block-local of the same
    # name from here on (ident reads check `env` before globals).
    if key in gen.env:
      gen.env.del(key)
      gen.envTypes.del(key)
      gen.envSet.del(key)
      gen.envMutable.del(key)
      gen.envConst.del(key)
  elif name in gen.capturedNames:
    var valueSlot: int
    var initTy: Sym = nil
    if init != nil:
      valueSlot = gen.compileExpr(init)
      initTy = gen.exprType
    else:
      valueSlot = gen.allocSlot()
      gen.emit(opLoadEmpty, int32(valueSlot), -1, -1)
    gen.checkAssignable(annTy, initTy, "variable " & name)
    gen.emit(opStoreCapture, int32(valueSlot), int32(gen.envSlot), -1, 0,
      gen.internName(name))
    gen.freeSlot(valueSlot)
  else:
    var slot: int
    if key in gen.env:
      slot = gen.env[key]
    else:
      slot = gen.nextSlot
      inc gen.nextSlot
      if gen.nextSlot > gen.maxSlot:
        gen.maxSlot = gen.nextSlot
      gen.env[key] = slot
    var initTy: Sym = nil
    if init != nil:
      let bp = binaryParts(init)
      if bp.ok:
        discard gen.compileBinaryInto(bp.op, bp.left, bp.right, int32(slot))
        initTy = gen.exprType
      else:
        let valueSlot = gen.compileExpr(init)
        initTy = gen.exprType
        gen.emit(opMove, int32(slot), int32(valueSlot), -1)
        gen.freeSlot(valueSlot)
    else:
      gen.emit(opLoadEmpty, int32(slot), -1, -1)
    gen.checkAssignable(annTy, initTy, "variable " & name)
    gen.envTypes[key] = if annTy != nil: annTy else: initTy
    gen.envSet[key] = init != nil
    gen.envMutable[key] = declKind == skVar
    gen.envConst[key] = declKind == skConst

proc compileIdentDefs(gen: VanCodeCodeGen, node: Node, scriptLevel: bool,
    isVar = false, declKind: SymKind = skVar) =
  if node.len < 2:
    unsupported(node, "identdefs")
  let parts = identDefsParts(node)
  let initNode = parts.initNode
  let tyNode = parts.tyNode
  for i in 0 ..< parts.count:
    let name = identOf(node[i])
    if name.len == 0:
      unsupported(node, "identdefs name")
    if isVar and envKey(name) notin gen.varNames:
      gen.varNames.add(envKey(name))
    gen.declareVar(name, initNode, scriptLevel, exportedIdent(node[i]),
      tyNode, declKind)

proc compileProcDecl(gen: VanCodeCodeGen, node: Node, scriptLevel: bool) =
  let name = procNameOf(node)
  if scriptLevel and gen.module != nil:
    let key = gen.internName(name)
    var sym: Sym = nil
    block findAdoptable:
      # Adopt the pre-registered sym for THIS overload: an
      # unadopted (procId == 0) candidate whose signature matches
      # this declaration. Overloads carry distinct global slots
      # (see preRegisterProc), so identity is by signature, not
      # by name slot.
      let existing = gen.module.sym(name)
      var cands: seq[Sym] = @[]
      if existing != nil:
        if existing.kind == skChoice:
          cands = existing.choices
        else:
          cands = @[existing]
      if cands.len > 0:
        let sig = gen.resolveProcSig(node)
        for cand in cands:
          if cand.kind notin {skProc, skCoroutine} or cand.procId != 0:
            continue
          if cand.params.len != sig.paramTys.len:
            continue
          var matches = sameType(cand.returnTy, sig.retTy)
          if matches:
            for i in 0 ..< sig.paramTys.len:
              if not sameType(cand.params[i].ty, sig.paramTys[i]):
                matches = false
                break
          if matches:
            sym = cand
            break
    if sym != nil:
      sym.exported = node.len > 0 and exportedIdent(node[0])
    else:
      sym = newSym(if node.kind == nkCoroutine: skCoroutine
        else: skProc, name)
      sym.owner = gen.module
      sym.exported = node.len > 0 and exportedIdent(node[0])
      if gen.module.sym(name) == nil:
        sym.varSlot = moduleGlobalSlot(gen.module, name)
      else:
        sym.varSlot = gen.module.globalCount
        inc gen.module.globalCount
      let sig = gen.resolveProcSig(node)
      for i, pname in sig.paramNames:
        sym.params.add(ProcParam(name: pname, ty: sig.paramTys[i],
          isMut: true, isOpt: sig.paramOpts[i],
          hasDefault: sig.paramOpts[i]))
      sym.returnTy = sig.retTy
      discard gen.module.addCallable(sym, name)
    let slot = int(sym.varSlot)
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
    let pkey = envKey(name)
    if pkey in gen.env:
      slot = gen.env[pkey]
    else:
      slot = gen.nextSlot
      inc gen.nextSlot
      if gen.nextSlot > gen.maxSlot:
        gen.maxSlot = gen.nextSlot
      gen.env[pkey] = slot
    gen.envTypes[pkey] = gen.typeSym(ttyProc)
    gen.envSet[pkey] = true
    gen.envMutable[pkey] = true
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
  if s.kind in {skProc, skCoroutine} and s.varSlot >= 0:
    return s
  if s.kind == skChoice:
    for ch in s.choices:
      if ch.kind in skVars or (ch.kind in {skProc, skCoroutine} and ch.varSlot >= 0):
        return ch
  nil

proc procCandidate(module: Module, name: string): Sym =
  ## The callable symbol (or overload choice) registered under
  ## `name` in `module`, without arity/type filtering.
  if module == nil:
    return nil
  let s = module.sym(name)
  if s == nil:
    return nil
  if s.kind in skCallable or s.kind == skChoice:
    return s
  nil

proc pickOverload(cand: Sym, argTys: seq[Sym],
    argc: int): tuple[sym: Sym, ambiguous: bool] =
  ## Resolve an overload candidate. Strict mode scores by static
  ## argument types (exact > widening > `any`); dynamic mode keeps
  ## the legacy arity-only behavior (exact arity, else first
  ## candidate as fallback).
  if cand == nil:
    return (nil, false)
  when vancodeStrict:
    if cand.kind == skChoice:
      var best: Sym = nil
      var bestScore = -1
      var tied = false
      for ch in cand.choices:
        if ch.kind notin skCallable:
          continue
        let sc = overloadScore(ch, argTys)
        if sc > bestScore:
          best = ch
          bestScore = sc
          tied = false
        elif sc == bestScore and sc >= 0:
          tied = true
      if bestScore < 0:
        return (nil, false)
      return (best, tied)
    if overloadScore(cand, argTys) >= 0:
      return (cand, false)
    (nil, false)
  else:
    discard argTys
    if cand.kind == skChoice:
      var fallback: Sym = nil
      for ch in cand.choices:
        if ch.kind in skCallable:
          if fallback == nil:
            fallback = ch
          if ch.params.len == argc:
            return (ch, false)
      return (fallback, false)
    if cand.params.len >= argc:
      return (cand, false)
    (nil, false)

proc emitLoadSym(gen: VanCodeCodeGen, sym: Sym, dest: int) =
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

proc emitStoreSym(gen: VanCodeCodeGen, sym: Sym, valueSlot: int) =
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

proc emitLoadNamed(gen: VanCodeCodeGen, name: string, dest: int) =
  let sym = selectVarSym(gen.module, name)
  if sym != nil:
    gen.emitLoadSym(sym, dest)
    return
  let slot = gen.globalSlotFor(name)
  gen.emit(opLoadGlobal, int32(dest), int32(slot), -1, 0,
    gen.internName(name))

proc emitStoreNamed(gen: VanCodeCodeGen, name: string, valueSlot: int) =
  let sym = selectVarSym(gen.module, name)
  if sym != nil:
    gen.emitStoreSym(sym, valueSlot)
    return
  let slot = gen.globalSlotFor(name)
  gen.emit(opStoreGlobal, int32(valueSlot), int32(slot), -1, 0,
    gen.internName(name))

proc checkVarAssignable(gen: VanCodeCodeGen, sym: Sym, valueTy: Sym,
    name: string) =
  when vancodeStrict:
    if gen.module != nil and sym != nil and sym.kind in skVars:
      if not sym.varMutable:
        raise newException(ValueError,
          "immutable variable '" & name & "' cannot be reassigned")
      gen.checkAssignable(sym.varTy, valueTy, "variable " & name)
  else:
    discard sym
    discard valueTy
    discard name

proc compileAssignment(gen: VanCodeCodeGen, target: Node, valueNode: Node): int =
  let valueSlot = gen.compileExpr(valueNode)
  let valueTy = gen.exprType
  gen.exprType = valueTy
  let targetName = identOf(target)
  if targetName.len > 0:
    if targetName in gen.capturedNames:
      gen.emit(opStoreCapture, int32(valueSlot), int32(gen.envSlot), -1, 0,
        gen.internName(targetName))
    elif envKey(targetName) in gen.env:
      let key = envKey(targetName)
      when vancodeStrict:
        if gen.module != nil and key in gen.envMutable and
            not gen.envMutable[key]:
          raise newException(ValueError,
            "immutable variable '" & targetName & "' cannot be reassigned")
        gen.checkAssignable(gen.envTypes.getOrDefault(key), valueTy,
          "variable " & targetName)
      gen.emit(opMove, int32(gen.env[key]), int32(valueSlot), -1)
      gen.envSet[key] = true
    else:
      var sym: Sym = nil
      when vancodeStrict:
        if gen.module != nil:
          sym = selectVarSym(gen.module, targetName)
          if sym == nil:
            raise newException(ValueError, "undeclared identifier: " &
              targetName)
      gen.checkVarAssignable(sym, valueTy, targetName)
      if sym != nil and sym.kind in skVars:
        sym.varSet = true
      gen.emitStoreNamed(targetName, valueSlot)
    return valueSlot
  if target.kind == nkDot and target.len == 2:
    let qualified = resolveQualifiedVar(gen, target)
    if qualified != nil:
      gen.checkVarAssignable(qualified, valueTy, keyNameOf(target[1]))
      if qualified.kind in skVars:
        qualified.varSet = true
      gen.emitStoreSym(qualified, valueSlot)
      gen.exprType = valueTy
      return valueSlot
    let base = gen.compileExpr(target[0])
    let baseTy = gen.exprType
    let fieldName = keyNameOf(target[1])
    let fieldTy = gen.checkField(baseTy, fieldName, "assignment")
    gen.checkAssignable(fieldTy, valueTy, "field " & fieldName)
    let key = gen.internName(target[1].ident)
    gen.emit(opSetProperty, int32(valueSlot), int32(base), -1, 0, key)
    gen.freeSlot(base)
    gen.exprType = valueTy
    return valueSlot
  if target.kind == nkBracket and target.len == 2:
    let base = gen.compileExpr(target[0])
    let baseTy = gen.exprType
    let index = gen.compileExpr(target[1])
    let indexTy = gen.exprType
    when vancodeStrict:
      if gen.module != nil and indexTy != nil and
          typeKindOf(indexTy) notin {ttyInt, ttyAny}:
        typeMismatchError(gen.typeSym(ttyInt), indexTy, "index")
    let elemTy = arrayElemOf(baseTy)
    gen.checkAssignable(elemTy, valueTy, "array element")
    gen.emit(opSetIndex, int32(valueSlot), int32(base), int32(index))
    gen.freeSlot(index)
    gen.freeSlot(base)
    gen.exprType = valueTy
    return valueSlot
  unsupported(target, "assignment target")

proc assignParts(node: Node): tuple[ok: bool, target: Node, value: Node] =
  ## Decomposition of an assignment node (`nkAssign` or infix `=`).
  if node != nil and node.kind == nkAssign and node.len >= 2:
    return (true, node[0], node[1])
  if node != nil and node.kind == nkInfix and node.len >= 3 and
      node[0].kind == nkIdent and node[0].ident == "=":
    return (true, node[1], node[2])
  (false, nil, nil)

proc tryCompileAssignBinaryStmt(gen: VanCodeCodeGen, target: Node,
    valueNode: Node): bool =
  ## Statement-position `local = <pure binary>`: emit the binary op
  ## directly into the local's env slot, skipping the temp and the
  ## trailing move. Returns false when the shape does not apply (the
  ## caller falls back to expression compilation).
  let targetName = identOf(target)
  if targetName.len == 0 or targetName in gen.capturedNames:
    return false
  let key = envKey(targetName)
  if key notin gen.env:
    return false
  if key in gen.envConst and gen.envConst[key]:
    # Const target: frontends intercept assignments to it in the
    # expression path (their semantics throw); never store directly.
    return false
  let bp = binaryParts(valueNode)
  if not bp.ok:
    return false
  when vancodeStrict:
    if gen.module != nil and key in gen.envMutable and
        not gen.envMutable[key]:
      raise newException(ValueError,
        "immutable variable '" & targetName & "' cannot be reassigned")
  discard gen.compileBinaryInto(bp.op, bp.left, bp.right, int32(gen.env[key]))
  when vancodeStrict:
    if gen.module != nil:
      gen.checkAssignable(gen.envTypes.getOrDefault(key), gen.exprType,
        "variable " & targetName)
  gen.envSet[key] = true
  true

proc binaryResultType(gen: VanCodeCodeGen, op: string,
    aTy, bTy: Sym): Sym =
  ## Result type of a binary operation (strict checks inline).
  let ka = typeKindOf(aTy)
  let kb = typeKindOf(bTy)
  let aAny = aTy == nil or ka == ttyAny
  let bAny = bTy == nil or kb == ttyAny
  template checkNum(ty: Sym, k: TypeKind, anySide: bool) =
    when vancodeStrict:
      if gen.module != nil and not anySide and
          k notin {ttyInt, ttyFloat}:
        typeMismatchError(gen.typeSym(ttyFloat), ty,
          "operand of '" & op & "'")
  template checkInt(ty: Sym, k: TypeKind, anySide: bool) =
    when vancodeStrict:
      if gen.module != nil and not anySide and k != ttyInt:
        typeMismatchError(gen.typeSym(ttyInt), ty,
          "operand of '" & op & "'")
  case op
  of "<", "<=", ">", ">=":
    when vancodeStrict:
      if gen.module != nil:
        let okPair = (aAny or ka in {ttyInt, ttyFloat, ttyString}) and
          (bAny or kb in {ttyInt, ttyFloat, ttyString}) and
          not (ka == ttyString xor kb == ttyString)
        if not okPair:
          let bad = if not aAny and ka notin {ttyInt, ttyFloat, ttyString}:
            aTy else: bTy
          typeMismatchError(gen.typeSym(ttyFloat), bad,
            "operand of '" & op & "'")
    gen.typeSym(ttyBool)
  of "==", "!=":
    gen.typeSym(ttyBool)
  of "+", "-", "*", "/", "%":
    checkNum(aTy, ka, aAny)
    checkNum(bTy, kb, bAny)
    if ka == ttyFloat or kb == ttyFloat:
      gen.typeSym(ttyFloat)
    elif ka == ttyInt and kb == ttyInt:
      gen.typeSym(ttyInt)
    else:
      gen.anyType()
  of "&":
    if ka == ttyString or kb == ttyString:
      when vancodeStrict:
        if gen.module != nil:
          if not aAny and ka != ttyString:
            typeMismatchError(gen.typeSym(ttyString), aTy, "operand of '&'")
          if not bAny and kb != ttyString:
            typeMismatchError(gen.typeSym(ttyString), bTy, "operand of '&'")
      gen.typeSym(ttyString)
    elif ka == ttyInt and kb == ttyInt:
      gen.typeSym(ttyInt)
    elif aAny or bAny:
      gen.anyType()
    else:
      checkInt(aTy, ka, aAny)
      checkInt(bTy, kb, bAny)
      gen.anyType()
  of "|", "^", "<<", ">>", ">>>":
    checkInt(aTy, ka, aAny)
    checkInt(bTy, kb, bAny)
    gen.typeSym(ttyInt)
  else:
    gen.anyType()

proc coreBinaryOp(op: string): tuple[opcode: OpcodeId, ok: bool] =
  ## Core opcode for a binary operator string, if one exists.
  case op
  of "+": (opAddNumber, true)
  of "-": (opSubNumber, true)
  of "*": (opMulNumber, true)
  of "/": (opDivNumber, true)
  of "%": (opModNumber, true)
  of "<": (opLt, true)
  of "<=": (opLe, true)
  of ">": (opGt, true)
  of ">=": (opGe, true)
  of "==": (opEq, true)
  of "!=": (opNe, true)
  of "&": (opBitAnd, true)
  of "|": (opBitOr, true)
  of "^": (opBitXor, true)
  of "<<": (opShl, true)
  of ">>": (opShr, true)
  of ">>>": (opUShr, true)
  else: (OpcodeId(0), false)

proc containsAssign(node: Node): bool =
  ## True when the subtree contains an assignment expression. Used to
  ## shield a direct env-slot operand from nested assignment during
  ## right-operand evaluation (calls cannot write caller frame slots;
  ## captures live in the env object, so only assignments can).
  if node == nil:
    return false
  if node.kind == nkAssign:
    return true
  if node.kind == nkInfix and node.len >= 1 and node[0].kind == nkIdent and
      node[0].ident == "=":
    return true
  if node.kind in {nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString, nkRegex,
      nkIdent, nkVarTy, nkDocComment}:
    return false # leaf kinds carry no `children` field
  for child in node.children:
    if containsAssign(child):
      return true
  false

proc compileOperand(gen: VanCodeCodeGen, node: Node):
    tuple[slot: int, owned: bool] =
  ## Compile a binary operand. Local env leaves read slot-direct
  ## (`owned = false`: the caller must not `freeSlot` the result);
  ## everything else goes through `compileExpr` (owned temp).
  if node.kind == nkIdent:
    let nameKey = envKey(node.ident)
    if node.ident notin gen.capturedNames and nameKey in gen.env:
      when vancodeStrict:
        if gen.module != nil and nameKey in gen.envSet and
            not gen.envSet[nameKey]:
          raise newException(ValueError, "variable '" & node.ident &
            "' is used before being assigned")
      gen.exprType = gen.envTypes.getOrDefault(nameKey)
      return (gen.env[nameKey], false)
  result = (gen.compileExpr(node), true)

proc staticNumericTy(gen: VanCodeCodeGen, node: Node): bool =
  ## True when `node` is statically numeric: an int/float literal, or a
  ## local whose declared/inferred env type is int or float. Dynamic
  ## (`any`) operands never qualify, which keeps fused/immediate
  ## emission out of dynamic frontends.
  if node.kind in {nkInt, nkFloat}:
    return true
  if node.kind == nkIdent:
    let key = envKey(node.ident)
    if node.ident in gen.capturedNames or key notin gen.env:
      return false
    return typeKindOf(gen.envTypes.getOrDefault(key)) in {ttyInt, ttyFloat}
  false

proc literalFloat(node: Node): float64 {.inline.} =
  if node.kind == nkInt: float64(node.intVal) else: node.floatVal

proc compileBinaryCore(gen: VanCodeCodeGen, op: string, left: Node,
    right: Node, dst: int32) =
  ## Emit a core binary op with `dst` as the destination slot, with
  ## slot-direct leaf operands. No guard evaluation (see
  ## `compileBinaryInto` for the guarded form).
  let (core, ok) = coreBinaryOp(op)
  if not ok:
    unsupported(left, "binary operator " & op)
  # Immediate form: statically numeric left operand and a literal
  # right operand fold the load into the arithmetic op (Phase 3).
  # The interpreter arm mirrors op*Number exactly, including the
  # extension dispatch for runtime non-numbers.
  if right.kind in {nkInt, nkFloat} and gen.staticNumericTy(left):
    let immOp = case op
      of "+": opAddNumberImm
      of "-": opSubNumberImm
      of "*": opMulNumberImm
      of "/": opDivNumberImm
      of "%": opModNumberImm
      else: OpcodeId(0)
    if immOp != OpcodeId(0):
      let (a, aOwned) = gen.compileOperand(left)
      let aTy = gen.exprType
      let litTy = gen.typeSym(if right.kind == nkInt: ttyInt else: ttyFloat)
      gen.exprType = gen.binaryResultType(op, aTy, litTy)
      gen.emit(immOp, dst, int32(a), -1,
        int64(cast[uint64](literalFloat(right))))
      if aOwned:
        gen.freeSlot(a)
      return
  var (a, aOwned) = gen.compileOperand(left)
  let aTy = gen.exprType
  if not aOwned and containsAssign(right):
    # Shield the direct operand: a nested assignment in `right` would
    # otherwise change the env slot before the op reads it.
    let shield = gen.allocSlot()
    gen.emit(opMove, int32(shield), int32(a), -1)
    a = shield
    aOwned = true
  let (b, bOwned) = gen.compileOperand(right)
  let bTy = gen.exprType
  gen.exprType = gen.binaryResultType(op, aTy, bTy)
  gen.emit(core, dst, int32(a), int32(b))
  if bOwned:
    gen.freeSlot(b)
  if aOwned:
    gen.freeSlot(a)

proc compileBinaryInto(gen: VanCodeCodeGen, op: string, left: Node,
    right: Node, dst: int32): int =
  ## Dst-directed binary emission into `dst` (callers discard the
  ## result). Typed builds write `dst` directly with the core path.
  ## Dynamic builds route through `compileBinary` instead: a frontend
  ## binary guard (JS) owns operand semantics there, and bypassing it
  ## would change meaning; the guard's temp is moved into `dst`,
  ## matching the pre-Phase-2 cost for guarded frontends.
  when vancodeDynamic:
    let s = gen.compileBinary(op, left, right)
    if s != int(dst):
      gen.emit(opMove, dst, int32(s), -1)
      gen.freeSlot(s)
  else:
    gen.compileBinaryCore(op, left, right, dst)
  int(dst)

proc binaryParts(node: Node): tuple[ok: bool, op: string, left: Node,
    right: Node] =
  ## Decomposition of a binary infix/dynop node with a core operator.
  if node != nil and node.kind in {nkInfix, nkDynOp} and node.len >= 3 and
      node[0].kind == nkIdent:
    let (_, ok) = coreBinaryOp(node[0].ident)
    if ok:
      return (true, node[0].ident, node[1], node[2])
  (false, "", nil, nil)

proc compileBinary(gen: VanCodeCodeGen, op: string, left: Node, right: Node): int =
  var handled = false
  extendableCase "vancodeBinaryGuard":
    case true
    of false: discard
    else: discard
  if handled:
    return result
  result = gen.allocSlot()
  gen.compileBinaryCore(op, left, right, int32(result))

proc compileUnary(gen: VanCodeCodeGen, op: string, operand: Node): int =
  var handled = false
  extendableCase "vancodeUnaryGuard":
    case true
    of false: discard
    else: discard
  if handled:
    return result
  if op == "~":
    let a = gen.compileExpr(operand)
    let aTy = gen.exprType
    when vancodeStrict:
      if gen.module != nil and aTy != nil and
          typeKindOf(aTy) notin {ttyInt, ttyAny}:
        typeMismatchError(gen.typeSym(ttyInt), aTy, "operand of '~'")
    gen.exprType = gen.typeSym(ttyInt)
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

proc resolveQualifiedVar(gen: VanCodeCodeGen, node: Node): Sym =
  if gen.module == nil or node == nil or node.kind != nkDot or
      node.len < 2:
    return nil
  let alias = identOf(node[0])
  let member = keyNameOf(node[1])
  if alias.len == 0 or member.len == 0:
    return nil
  let owner = gen.moduleByAlias(alias)
  if owner != nil:
    return selectVarSym(owner, member)
  nil

proc resolveQualifiedProcSym(gen: VanCodeCodeGen, node: Node): Sym =
  ## Overload candidate for a qualified call `alias.member(...)`.
  if gen.module == nil or node == nil or node.kind != nkDot or
      node.len < 2:
    return nil
  let m = gen.moduleByAlias(identOf(node[0]))
  if m == nil:
    return nil
  let member = keyNameOf(node[1])
  if member.len == 0:
    return nil
  procCandidate(m, member)

proc compileArgList(gen: VanCodeCodeGen, node: Node,
    argc: int): tuple[base: int, tys: seq[Sym]] =
  ## Compile call arguments into a contiguous block, collecting
  ## their static types for overload resolution.
  let argBase = if argc > 0: gen.allocBlock(argc) else: gen.allocSlot()
  var tys: seq[Sym] = @[]
  for i in 0 ..< argc:
    let argSlot = gen.compileExpr(node[i + 1])
    tys.add(gen.exprType)
    gen.emit(opMove, int32(argBase + i), int32(argSlot), -1)
    gen.freeSlot(argSlot)
  (argBase, tys)

proc emitHostCallArgs(gen: VanCodeCodeGen, procSym: Sym, argc: int,
    argBase: int): int =
  let callee = gen.allocSlot()
  let idx = gen.addConstant(ConstDesc(kind: ckBits,
    bits: bitsOf(int32Value(procSym.hostId))))
  gen.emit(opLoadConst, int32(callee), -1, -1, int64(idx))
  result = gen.allocSlot()
  gen.emit(opCallHost, int32(result), int32(callee), int32(argBase),
    int64(argc))
  gen.freeSlot(callee)

proc argTypeList(gen: VanCodeCodeGen, tys: seq[Sym]): string =
  var parts: seq[string] = @[]
  for t in tys:
    parts.add(if t == nil: "any" else: $t)
  parts.join(", ")

proc compileCallExpr(gen: VanCodeCodeGen, node: Node): int =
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
  var cand: Sym = nil
  if gen.module != nil:
    if calleeName.len > 0:
      cand = procCandidate(gen.module, calleeName)
    elif node[0].kind == nkDot:
      cand = gen.resolveQualifiedProcSym(node[0])
  if cand != nil:
    # Named/qualified callee with a known candidate: resolve the
    # overload from the arguments' static types first (loading the
    # callee name is pure, so argument evaluation order is safe).
    let (argBase, argTys) = gen.compileArgList(node, argc)
    let (best, ambiguous) = pickOverload(cand, argTys, argc)
    when vancodeStrict:
      if gen.module != nil and best == nil:
        let disp = if calleeName.len > 0: calleeName
          else: keyNameOf(node[0][1])
        raise newException(ValueError, "type mismatch: no overload of '" &
          disp & "' accepts (" & gen.argTypeList(argTys) & ")")
      if gen.module != nil and ambiguous:
        raise newException(ValueError,
          "type mismatch: ambiguous call to '" & calleeName & "'")
    if best != nil:
      if best.hostId >= 0:
        result = gen.emitHostCallArgs(best, argc, argBase)
      else:
        let callee = gen.allocSlot()
        gen.emitLoadSym(best, callee)
        result = gen.allocSlot()
        gen.emit(opCall, int32(result), int32(callee), int32(argBase),
          int64(argc))
        gen.freeSlot(callee)
      if argc > 0:
        gen.freeBlock(argBase, argc)
      else:
        gen.freeSlot(argBase)
      gen.exprType = gen.orAny(best.returnTy)
      return result
    # Dynamic fallback: generic indirect call over the
    # already-compiled arguments.
    let callee = gen.compileExpr(node[0])
    result = gen.allocSlot()
    gen.emit(opCall, int32(result), int32(callee), int32(argBase),
      int64(argc))
    if argc > 0:
      gen.freeBlock(argBase, argc)
    else:
      gen.freeSlot(argBase)
    gen.freeSlot(callee)
    gen.exprType = gen.anyType()
    return result
  when not vancodeDynamic:
    if gen.module != nil and calleeName.len > 0 and
        envKey(calleeName) notin gen.env and
        calleeName notin gen.capturedNames and
        selectVarSym(gen.module, calleeName) == nil:
      raise newException(ValueError, "undeclared callable: " & calleeName)
  let callee = gen.compileExpr(node[0])
  let (argBase, _) = gen.compileArgList(node, argc)
  result = gen.allocSlot()
  gen.emit(opCall, int32(result), int32(callee), int32(argBase), int64(argc))
  if argc > 0:
    gen.freeBlock(argBase, argc)
  else:
    gen.freeSlot(argBase)
  gen.freeSlot(callee)
  gen.exprType = gen.anyType()

proc compileLogical(gen: VanCodeCodeGen, left: Node, right: Node, isAnd: bool): int =
  let a = gen.compileExpr(left)
  let aTy = gen.exprType
  gen.checkBoolType(aTy, "operand of '" & (if isAnd: "and" else: "or") & "'")
  result = gen.allocSlot()
  gen.emit(opMove, int32(result), int32(a), -1)
  let patch = if isAnd:
    gen.emit(opJumpIfFalse, -1, int32(a), -1, -1)
  else:
    gen.emit(opJumpIfTrue, -1, int32(a), -1, -1)
  let b = gen.compileExpr(right)
  let bTy = gen.exprType
  gen.checkBoolType(bTy, "operand of '" & (if isAnd: "and" else: "or") & "'")
  gen.exprType = if typeKindOf(aTy) == ttyBool and
      typeKindOf(bTy) == ttyBool:
    gen.typeSym(ttyBool)
  else:
    gen.joinTypes(aTy, bTy)
  gen.emit(opMove, int32(result), int32(b), -1)
  gen.freeSlot(b)
  gen.freeSlot(a)
  gen.patchJump(patch, gen.instrs.len)

proc compileExpr(gen: VanCodeCodeGen, node: Node): int =
  if node.ln > 0:
    gen.curLoc = packLoc(node.ln, node.col)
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
    gen.exprType = gen.typeSym(ttyVoid)
  of nkNil:
    result = gen.allocSlot()
    gen.emitLoadConst(result, nullValue())
    gen.exprType = gen.typeSym(ttyNil)
  of nkBool:
    result = gen.allocSlot()
    gen.emitLoadConst(result, boolValue(node.boolVal))
    gen.exprType = gen.typeSym(ttyBool)
  of nkInt:
    result = gen.allocSlot()
    if node.intVal >= int64(low(int32)) and node.intVal <= int64(high(int32)):
      gen.emit(opLoadInt32, int32(result), -1, -1, node.intVal)
    else:
      gen.emitLoadConst(result, doubleValue(float64(node.intVal)))
    gen.exprType = gen.typeSym(ttyInt)
  of nkFloat:
    result = gen.allocSlot()
    gen.emitLoadConst(result, doubleValue(node.floatVal))
    gen.exprType = gen.typeSym(ttyFloat)
  of nkString:
    result = gen.allocSlot()
    gen.emitLoadStringConst(result, node.stringVal)
    gen.exprType = gen.typeSym(ttyString)
  of nkIdent:
    result = gen.allocSlot()
    let nameKey = envKey(node.ident)
    if node.ident in gen.capturedNames:
      gen.emit(opLoadCapture, int32(result), int32(gen.envSlot), -1, 0,
        gen.internName(node.ident))
      gen.exprType = gen.anyType()
    elif nameKey in gen.env:
      when vancodeStrict:
        if gen.module != nil and nameKey in gen.envSet and
            not gen.envSet[nameKey]:
          raise newException(ValueError, "variable '" & node.ident &
            "' is used before being assigned")
      gen.emit(opMove, int32(result), int32(gen.env[nameKey]), -1)
      gen.exprType = gen.envTypes.getOrDefault(nameKey)
    else:
      var sym: Sym = nil
      when not vancodeDynamic:
        if gen.module != nil:
          sym = selectVarSym(gen.module, node.ident)
          if sym == nil:
            raise newException(ValueError, "undeclared identifier: " &
              node.ident)
      if sym == nil and gen.module != nil:
        sym = gen.module.sym(node.ident)
      when vancodeStrict:
        if gen.module != nil and sym != nil and sym.kind in skVars and
            not sym.varSet and sym.varTy != nil and
            sym.owner == gen.module:
          raise newException(ValueError, "variable '" & node.ident &
            "' is used before being assigned")
      gen.emitLoadNamed(node.ident, result)
      if sym != nil and sym.kind in skVars:
        gen.exprType = sym.varTy
      elif sym != nil and sym.kind in {skProc, skCoroutine}:
        gen.exprType = sym
      else:
        gen.exprType = gen.anyType()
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
    gen.exprType = gen.anyType()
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
    gen.exprType = gen.anyType()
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
      gen.exprType = if qualified.kind in skVars: qualified.varTy
        else: gen.anyType()
      return
    let base = gen.compileExpr(node[0])
    let baseTy = gen.exprType
    result = gen.allocSlot()
    let keyName = keyNameOf(node[1])
    if keyName == "length":
      gen.emit(opGetLength, int32(result), int32(base), -1)
      gen.exprType = gen.typeSym(ttyInt)
    else:
      let fieldTy = gen.checkField(baseTy, keyName, "field access")
      gen.exprType = gen.orAny(fieldTy)
      let key = gen.internName(keyName)
      gen.emit(opGetProperty, int32(result), int32(base), -1, 0, key)
    gen.freeSlot(base)
  of nkBracket:
    if node.len < 2:
      unsupported(node, "bracket")
    let base = gen.compileExpr(node[0])
    let baseTy = gen.exprType
    let index = gen.compileExpr(node[1])
    let indexTy = gen.exprType
    when vancodeStrict:
      if gen.module != nil and indexTy != nil and
          typeKindOf(indexTy) notin {ttyInt, ttyAny}:
        typeMismatchError(gen.typeSym(ttyInt), indexTy, "index")
    result = gen.allocSlot()
    gen.emit(opGetIndex, int32(result), int32(base), int32(index))
    gen.freeSlot(index)
    gen.freeSlot(base)
    if typeKindOf(baseTy) == ttyString:
      gen.exprType = gen.typeSym(ttyString)
    else:
      gen.exprType = gen.orAny(arrayElemOf(baseTy))
  of nkArray:
    let count = node.len
    let base = if count > 0: gen.allocBlock(count) else: 0
    var elemTy: Sym = nil
    for i in 0 ..< count:
      let elem = gen.compileExpr(node[i])
      let t = gen.exprType
      if t != nil:
        if elemTy == nil:
          elemTy = t
        else:
          when vancodeStrict:
            if gen.module != nil and not isAssignableTo(elemTy, t) and
                not isAssignableTo(t, elemTy):
              typeMismatchError(elemTy, t, "array element")
          elemTy = gen.joinTypes(elemTy, t)
      gen.emit(opMove, int32(base + i), int32(elem), -1)
      gen.freeSlot(elem)
    result = gen.allocSlot()
    gen.emit(opNewArray, int32(result), int32(base), -1, int64(count))
    if count > 0:
      gen.freeBlock(base, count)
    let arrBase = gen.typeSym(ttyArray)
    if arrBase != nil and arrBase.genericParams.isSome and
        arrBase.genericParams.get.len > 0:
      gen.exprType = instantiateType(arrBase, @[gen.orAny(elemTy)])
    elif arrBase != nil:
      gen.exprType = arrBase
    else:
      gen.exprType = gen.anyType()
  of nkObjectStorage:
    result = gen.allocSlot()
    gen.emit(opNewObject, int32(result), -1, -1)
    for child in node.children:
      if child.kind == nkObjAccessor and child.len >= 3:
        var key = KeyId(0)
        var keySlot = -1
        if child[0].kind == nkBracket and child[0].len >= 1:
          keySlot = gen.compileExpr(child[0][0])
        else:
          key = gen.internName(keyNameOf(child[0]))
        let getSlot = gen.compileAccessorSide(child[1])
        let setSlot = gen.compileAccessorSide(child[2])
        gen.emitDefineAccessor(result, key, keySlot, getSlot, setSlot)
        gen.freeSlot(setSlot)
        gen.freeSlot(getSlot)
        if keySlot >= 0:
          gen.freeSlot(keySlot)
      elif child.kind == nkColon and child.len >= 2:
        let valueSlot = gen.compileExpr(child[1])
        let key = gen.internName(keyNameOf(child[0]))
        gen.emit(opSetProperty, int32(valueSlot), int32(result), -1, 0, key)
        gen.freeSlot(valueSlot)
      else:
        unsupported(child, "object literal entry")
    gen.exprType = gen.typeSym(ttyObject)
  of nkObjDefineAccessor:
    if node.len < 4:
      unsupported(node, "define accessor")
    let objSlot = gen.compileExpr(node[0])
    let keySlot = gen.compileExpr(node[1])
    let getSlot = gen.compileAccessorSide(node[2])
    let setSlot = gen.compileAccessorSide(node[3])
    gen.emitDefineAccessor(objSlot, KeyId(0), keySlot, getSlot, setSlot)
    gen.freeSlot(setSlot)
    gen.freeSlot(getSlot)
    gen.freeSlot(keySlot)
    result = objSlot
    gen.exprType = gen.typeSym(ttyObject)
  of nkTuple:
    if node.len == 0:
      result = gen.allocSlot()
      gen.emit(opLoadEmpty, int32(result), -1, -1)
      gen.exprType = gen.typeSym(ttyVoid)
    else:
      result = -1
      gen.exprType = nil
      for child in node.children:
        if result >= 0:
          gen.freeSlot(result)
        result = gen.compileExpr(child)
  of nkIf:
    if node.len < 2:
      unsupported(node, "if expression")
    result = gen.allocSlot()
    let cond = gen.compileExpr(node[0])
    gen.checkBoolType(gen.exprType, "if condition")
    let falsePatch = gen.emit(opJumpIfFalse, -1, int32(cond), -1, -1)
    gen.freeSlot(cond)
    gen.exprTargets.add(result)
    # Bare expression branches must land in the result slot (the
    # compileStmt else-arm frees expr slots without storing);
    # block branches already store via compileStmtList targets.
    var thenTy: Sym = nil
    if isExprStatement(node[1]):
      let slot = gen.compileExpr(node[1])
      thenTy = gen.exprType
      if slot != result:
        gen.emit(opMove, int32(result), int32(slot), -1)
        gen.freeSlot(slot)
    else:
      gen.compileStmt(node[1], false)
    discard gen.exprTargets.pop()
    let endPatch = gen.emit(opJump, -1, -1, -1, -1)
    gen.patchJump(falsePatch, gen.instrs.len)
    var elseTy: Sym = nil
    if node.len > 2:
      gen.exprTargets.add(result)
      if isExprStatement(node[2]):
        let slot = gen.compileExpr(node[2])
        elseTy = gen.exprType
        if slot != result:
          gen.emit(opMove, int32(result), int32(slot), -1)
          gen.freeSlot(slot)
      else:
        gen.compileStmt(node[2], false)
      discard gen.exprTargets.pop()
    else:
      elseTy = gen.typeSym(ttyVoid)
    gen.patchJump(endPatch, gen.instrs.len)
    when vancodeStrict:
      if gen.module != nil and thenTy != nil and elseTy != nil:
        let ka = typeKindOf(thenTy)
        let kb = typeKindOf(elseTy)
        let joined = gen.joinTypes(thenTy, elseTy)
        if joined == gen.anyType() and ka != ttyAny and kb != ttyAny and
            ka notin {ttyVoid, ttyNil} and kb notin {ttyVoid, ttyNil} and
            not (ka in {ttyInt, ttyFloat} and kb in {ttyInt, ttyFloat}) and
            not isAssignableTo(thenTy, elseTy) and
            not isAssignableTo(elseTy, thenTy):
          typeMismatchError(thenTy, elseTy, "if branches")
    gen.exprType = gen.joinTypes(thenTy, elseTy)
  of nkProc, nkCoroutine:
    result = gen.emitNewFunction(node)
    gen.exprType = gen.typeSym(ttyProc)
  of nkAwait:
    unsupported(node, "await (no language guard lowered it)")
  else:
    unsupported(node, "expression")

proc allocLocal(gen: VanCodeCodeGen, name: string): int =
  let key = envKey(name)
  if key in gen.env:
    return gen.env[key]
  result = gen.nextSlot
  inc gen.nextSlot
  if gen.nextSlot > gen.maxSlot:
    gen.maxSlot = gen.nextSlot
  gen.env[key] = result
  if key notin gen.envTypes:
    gen.envTypes[key] = gen.anyType()
  gen.envSet[key] = true
  gen.envMutable[key] = true

proc allocPermanentTemp(gen: VanCodeCodeGen): int =
  result = gen.nextSlot
  inc gen.nextSlot
  if gen.nextSlot > gen.maxSlot:
    gen.maxSlot = gen.nextSlot

proc compileTry(gen: VanCodeCodeGen, node: Node) =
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
  inc gen.tryDepth
  var catchSlot: int32 = -1
  if hasCatch and param != nil and param.kind == nkIdent:
    catchSlot = int32(gen.allocLocal(param.ident))
  if hasFinally and not hasCatch:
    let saveSlot = gen.allocPermanentTemp()
    # Finally handlers encode in the catch-slot sign bit (masked back
    # at push): generator return completion skips catches but must
    # enter finally blocks.
    let pushPc = gen.emit(opPushHandler, -1,
      cast[int32](uint32(saveSlot) or 0x8000_0000'u32), -1, -1)
    gen.compileStmt(tryBody, false)
    gen.emit(opPopHandler, -1, -1, -1)
    gen.compileStmt(finBody, false)
    let endJump = gen.emit(opJump, -1, -1, -1, -1)
    gen.patchJump(pushPc, gen.instrs.len)
    gen.compileStmt(finBody, false)
    gen.emit(opThrow, -1, int32(saveSlot), -1)
    gen.patchJump(endJump, gen.instrs.len)
  elif hasFinally and hasCatch:
    # One outer sign-bit finally handler guards both bodies:
    # a generator return completion in the try body skips the
    # catch handler but must still enter the finally (previously
    # the finally handler was only pushed around the catch body,
    # so return completions through try/catch/finally skipped
    # the finally block entirely).
    let saveSlot = gen.allocPermanentTemp()
    let pushF = gen.emit(opPushHandler, -1,
      cast[int32](uint32(saveSlot) or 0x8000_0000'u32), -1, -1)
    let push1 = gen.emit(opPushHandler, -1, catchSlot, -1, -1)
    gen.compileStmt(tryBody, false)
    gen.emit(opPopHandler, -1, -1, -1)
    gen.emit(opPopHandler, -1, -1, -1)
    let j1 = gen.emit(opJump, -1, -1, -1, -1)
    gen.patchJump(push1, gen.instrs.len)
    gen.compileStmt(catchBody, false)
    gen.emit(opPopHandler, -1, -1, -1)
    let j2 = gen.emit(opJump, -1, -1, -1, -1)
    gen.patchJump(pushF, gen.instrs.len)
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
  dec gen.tryDepth

proc checkLeafAssigned(gen: VanCodeCodeGen, node: Node) =
  ## Strict-mode read check for a direct env-leaf operand (mirrors the
  ## nkIdent arm of `compileExpr`).
  when vancodeStrict:
    let key = envKey(node.ident)
    if gen.module != nil and key in gen.envSet and not gen.envSet[key]:
      raise newException(ValueError, "variable '" & node.ident &
        "' is used before being assigned")

proc tryEmitFusedWhileCond(gen: VanCodeCodeGen, cond: Node,
    dstTarget: int32): int =
  ## Emit a fused compare-and-branch for a while condition of the form
  ## `local <rel> (local | literal)`. Statically numeric operands take
  ## the plain fused form. In dynamic builds, relational conditions
  ## (`<`, `<=`, `>`, `>=`) with any-typed leaf operands take the
  ## `instrFlagDynFallback` form (scratch slots allocated here;
  ## Eq/Ne stay static-only because dynamic frontends disagree on
  ## `==` semantics: core strict vs JS loose). Returns the fused
  ## instruction's pc, or -1 when the shape does not apply (nothing
  ## emitted). `dstTarget` is the pc the fused jump targets when the
  ## relation holds (-1 when the caller patches it afterwards).
  let bp = binaryParts(cond)
  if not bp.ok:
    return -1
  let (immOp, slotOp) = case bp.op
    of "<": (opJumpIfLtImm, opJumpIfLt)
    of "<=": (opJumpIfLeImm, opJumpIfLe)
    of ">": (opJumpIfGtImm, opJumpIfGt)
    of ">=": (opJumpIfGeImm, opJumpIfGe)
    of "==": (opJumpIfEqImm, opJumpIfEq)
    of "!=": (opJumpIfNeImm, opJumpIfNe)
    else: (OpcodeId(0), OpcodeId(0))
  if immOp == OpcodeId(0):
    return -1
  if bp.left.kind != nkIdent or bp.left.ident in gen.capturedNames:
    return -1
  let lKey = envKey(bp.left.ident)
  if lKey notin gen.env:
    return -1
  let leftStatic = gen.staticNumericTy(bp.left)
  var dynFallback = false
  when vancodeDynamic:
    if not leftStatic and bp.op in ["<", "<=", ">", ">="]:
      dynFallback = true
  if not leftStatic and not dynFallback:
    return -1
  if bp.right.kind in {nkInt, nkFloat}:
    gen.checkLeafAssigned(bp.left)
    gen.exprType = gen.typeSym(ttyBool)
    if dynFallback:
      let sRes = gen.allocPermanentTemp()
      let sBound = gen.allocPermanentTemp()
      return gen.emit(immOp, dstTarget, int32(gen.env[lKey]), int32(sRes),
        int64(cast[uint64](literalFloat(bp.right))), KeyId(uint32(sBound)),
        instrFlagDynFallback)
    return gen.emit(immOp, dstTarget, int32(gen.env[lKey]), -1,
      int64(cast[uint64](literalFloat(bp.right))))
  if bp.right.kind == nkIdent and bp.right.ident notin gen.capturedNames:
    let rKey = envKey(bp.right.ident)
    if rKey notin gen.env:
      return -1
    let rightStatic = gen.staticNumericTy(bp.right)
    if not rightStatic and not dynFallback:
      return -1
    gen.checkLeafAssigned(bp.left)
    gen.checkLeafAssigned(bp.right)
    gen.exprType = gen.typeSym(ttyBool)
    if dynFallback and not rightStatic:
      let sRes = gen.allocPermanentTemp()
      return gen.emit(slotOp, dstTarget, int32(gen.env[lKey]),
        int32(gen.env[rKey]), int64(sRes), KeyId(0), instrFlagDynFallback)
    return gen.emit(slotOp, dstTarget, int32(gen.env[lKey]),
      int32(gen.env[rKey]), 0)
  -1

proc collectVarNames(n: Node, into: var seq[string]) =
  ## Collect `var` declarator names under `n` (not crossing
  ## proc/class boundaries) for loop-header hoisting prescans.
  if n == nil:
    return
  case n.kind
  of nkProc, nkCoroutine, nkClassDef, nkClassMethod,
      nkClassAccessor, nkClassStaticBlock:
    return
  of nkVar:
    if n.len > 0 and n[0].kind == nkBlock:
      for c in n[0]:
        if c.kind == nkIdentDefs and c.len > 0:
          let nm = identOf(c[0])
          if nm.len > 0 and nm notin into:
            into.add(nm)
    elif n.len > 0 and n[0].kind == nkIdentDefs and n[0].len > 0:
      let nm = identOf(n[0][0])
      if nm.len > 0 and nm notin into:
        into.add(nm)
    return
  else:
    try:
      for c in n:
        collectVarNames(c, into)
    except Defect:
      discard

proc prescanLoopVars(gen: VanCodeCodeGen, body: Node) =
  ## Hoist `var` names declared in a loop body before compiling
  ## the loop condition: JS var scope is the enclosing function,
  ## so `while (x != 1) { var x = 1; }` must read the body's `x`
  ## slot (undefined initially) in the condition. Without this
  ## the condition reads an unrelated undeclared slot forever.
  var names: seq[string] = @[]
  collectVarNames(body, names)
  for nm in names:
    let key = envKey(nm)
    if key notin gen.env and key notin gen.varNames:
      gen.varNames.add(key)
      # Initialize to undefined (JS hoisting semantics; also marks
      # the slot assigned for the strict frontend's checks).
      gen.declareVar(nm, ast.newEmpty(), false)

proc compileWhile(gen: VanCodeCodeGen, node: Node) =
  if node.len < 2:
    unsupported(node, "while")
  gen.prescanLoopVars(node[1])
  # Inverted form for fused-shape conditions (pure leaf/literal
  # compares, safe to emit twice):
  #   guard:  fused -> bodyStart     (relation holds)
  #           opJump -> exit         (fallthrough)
  #   bodyStart: LoopHint; body...
  #   bottom: fused -> bodyStart     (relation holds)
  #   exit:
  # Per iteration this drops the backedge opJump versus the classic
  # fused form (hint, fused -> body, body, jump -> hint). The hint
  # sits at body start, which is also the loop-header block start, so
  # OSR stub keying on the hint pc is unchanged. Zero-trip loops
  # charge 0 (tier-timing shift, accepted). `continue` targets the
  # bottom test. Non-pure conditions keep the classic form below:
  # re-emitting an effectful condition at the bottom would evaluate
  # it twice per iteration.
  let fusedPc = gen.tryEmitFusedWhileCond(node[0], -1)
  if fusedPc >= 0:
    let exitPatch = gen.emit(opJump, -1, -1, -1, -1)
    let bodyStartPc = gen.instrs.len
    gen.instrs[fusedPc].dst = int32(bodyStartPc)
    gen.emit(opLoopHint, -1, -1, -1, 1)
    gen.loops.add(LoopFrame(continuePc: -1, breaks: @[], continues: @[]))
    gen.compileStmt(node[1], false)
    let frame = gen.loops.pop()
    let bottomPc = gen.instrs.len
    let bottomFusedPc = gen.tryEmitFusedWhileCond(node[0],
      int32(bodyStartPc))
    if bottomFusedPc < 0:
      unsupported(node[0], "while condition (inverted re-emission)")
    let exitPc = gen.instrs.len
    gen.patchJump(exitPatch, exitPc)
    for pc in frame.breaks:
      gen.patchJump(pc, exitPc)
    for pc in frame.continues:
      gen.patchJump(pc, bottomPc)
    return
  let startPc = gen.instrs.len
  gen.emit(opLoopHint, -1, -1, -1, 1)
  let cond = gen.compileExpr(node[0])
  gen.checkBoolType(gen.exprType, "while condition")
  let exitPatch = gen.emit(opJumpIfFalse, -1, int32(cond), -1, -1)
  gen.freeSlot(cond)
  gen.loops.add(LoopFrame(continuePc: startPc, breaks: @[], continues: @[]))
  gen.compileStmt(node[1], false)
  let frame = gen.loops.pop()
  gen.emit(opJump, -1, -1, -1, int64(startPc))
  let exitPc = gen.instrs.len
  gen.patchJump(exitPatch, exitPc)
  for pc in frame.breaks:
    gen.patchJump(pc, exitPc)
  for pc in frame.continues:
    gen.patchJump(pc, startPc)

proc isExprStatement(node: Node): bool =
  node.kind in {nkEmpty, nkNil, nkBool, nkInt, nkFloat, nkString, nkIdent,
    nkVarTy, nkPrefix, nkPostfix, nkInfix, nkDot, nkBracket, nkIndex,
    nkCall, nkIf, nkAssign, nkDynOp, nkPatOp, nkTuple, nkArray,
    nkObjectStorage, nkObjDefineAccessor, nkAwait}

proc preRegisterVar(gen: VanCodeCodeGen, node: Node, declKind: SymKind) =
  ## Forward-reference pass for top-level variables (module mode
  ## only): register each declared name's module sym (kind, owner,
  ## global slot, mutability, exported) before any proc body
  ## compiles, so bodies can read/write module globals declared
  ## anywhere at top level in strict mode. `declareVar` adopts the
  ## registration and fills in the type (annotation or initializer)
  ## when the declaration itself compiles.
  if gen.module == nil or node.len < 2:
    return
  let parts = identDefsParts(node)
  for i in 0 ..< parts.count:
    let name = identOf(node[i])
    if name.len == 0:
      continue
    if gen.module.sym(name) != nil:
      continue
    let slot = int(moduleGlobalSlot(gen.module, name))
    let sym = newSym(declKind, name)
    sym.owner = gen.module
    sym.exported = exportedIdent(node[i])
    sym.varSlot = int32(slot)
    sym.varMutable = declKind == skVar
    discard gen.module.addVariable(sym, name)

proc preRegisterProc(gen: VanCodeCodeGen, node: Node,
    scriptLevel: bool) =
  ## Forward-reference pass: register every proc's name/signature
  ## (module symbol or local env slot) before any body compiles, so
  ## mutual recursion and calls to later-declared procs resolve in
  ## strict mode. `compileProcDecl` adopts these registrations.
  let name = procNameOf(node)
  if name.len == 0:
    return
  if scriptLevel and gen.module != nil:
    # Each overload gets its own global slot: same-name script procs
    # must not share a slot (bodies would clobber each other and
    # every call would run the last-compiled body, whatever
    # pickOverload selected). The first overload takes the named
    # slot; later ones take fresh slots from the same counter.
    var slot: int32
    if gen.module.sym(name) == nil:
      slot = moduleGlobalSlot(gen.module, name)
    else:
      slot = gen.module.globalCount
      inc gen.module.globalCount
    let sym = newSym(if node.kind == nkCoroutine: skCoroutine
      else: skProc, name)
    sym.owner = gen.module
    sym.exported = node.len > 0 and exportedIdent(node[0])
    sym.varSlot = slot
    let sig = gen.resolveProcSig(node)
    for i, pname in sig.paramNames:
      sym.params.add(ProcParam(name: pname, ty: sig.paramTys[i],
        isMut: true, isOpt: sig.paramOpts[i],
        hasDefault: sig.paramOpts[i]))
    sym.returnTy = sig.retTy
    discard gen.module.addCallable(sym, name)
  elif not scriptLevel:
    let key = envKey(name)
    if key in gen.env:
      return
    let slot = gen.nextSlot
    inc gen.nextSlot
    if gen.nextSlot > gen.maxSlot:
      gen.maxSlot = gen.nextSlot
    gen.env[key] = slot
    gen.envTypes[key] = gen.typeSym(ttyProc)
    gen.envSet[key] = true
    gen.envMutable[key] = true

proc compileStmtList(gen: VanCodeCodeGen, stmts: seq[Node], scriptLevel: bool = false) =
  # Imports first: proc bodies compile in the next pass, and they must
  # already see the imported modules' symbols (a fn near the top of a
  # file calling an imported helper is the common shape). Import
  # statements only register/merge symbols at compile time; module
  # init execution order is the loader's initOrder, not source order
  # interleaved with declarations, so hoisting them is safe.
  for stmt in stmts:
    if stmt.kind in {nkImport, nkInclude, nkTypeDef}:
      gen.compileStmt(stmt, scriptLevel)
  if scriptLevel and gen.module != nil:
    # Top-level variables next, for the same reason procs are
    # pre-registered below: bodies compile before the statements
    # that declare module globals, and strict-mode identifier
    # resolution needs those syms to already exist.
    for stmt in stmts:
      if stmt.kind in {nkVar, nkLet, nkConst}:
        let declKind = if stmt.kind == nkVar: skVar
          elif stmt.kind == nkLet: skLet else: skConst
        if stmt.len > 0 and stmt[0].kind == nkBlock:
          for child in stmt[0].children:
            if child.kind == nkIdentDefs:
              gen.preRegisterVar(child, declKind)
        elif stmt.len > 0 and stmt[0].kind == nkIdentDefs:
          gen.preRegisterVar(stmt[0], declKind)
      elif stmt.kind == nkIdentDefs:
        gen.preRegisterVar(stmt, skVar)
  for stmt in stmts:
    if stmt.kind in {nkProc, nkCoroutine}:
      gen.preRegisterProc(stmt, scriptLevel)
  for stmt in stmts:
    if stmt.kind in {nkProc, nkCoroutine}:
      gen.compileProcDecl(stmt, scriptLevel)
  for stmt in stmts:
    if stmt.kind in {nkProc, nkCoroutine, nkImport, nkInclude, nkTypeDef}:
      continue
    if isExprStatement(stmt):
      let slot = gen.compileExpr(stmt)
      let target = gen.targetSlot()
      if slot != target:
        gen.emit(opMove, int32(target), int32(slot), -1)
        gen.freeSlot(slot)
    else:
      gen.compileStmt(stmt, scriptLevel)

proc tryCompileSelfTailCall(gen: VanCodeCodeGen, node: Node): bool =
  ## Lower `return <self>(args)` to argument moves + a jump to the
  ## prologue start, keeping self tail-recursion in constant stack
  ## in every tier. Only for direct self-calls with matching arity,
  ## outside try bodies (finally must run first), and when the name
  ## still resolves to the enclosing proc (not shadowed by a
  ## param/local/capture/module variable).
  if gen.selfName.len == 0 or gen.tryDepth > 0:
    return false
  if node.len < 1 or node[0].kind != nkCall:
    return false
  let call = node[0]
  if call.len < 1:
    return false
  let calleeName = identOf(call[0])
  if calleeName.len == 0 or calleeName != gen.selfName:
    return false
  if call.len - 1 != gen.paramCount:
    return false
  if envKey(calleeName) in gen.env:
    return false
  if calleeName in gen.capturedNames:
    return false
  if gen.module != nil:
    let vs = selectVarSym(gen.module, calleeName)
    if vs != nil and vs.kind in skVars:
      return false
  let argc = gen.paramCount
  let argBase = if argc > 0: gen.allocBlock(argc) else: -1
  for i in 0 ..< argc:
    let slot = gen.compileExpr(call[i + 1])
    gen.emit(opMove, int32(argBase + i), int32(slot), -1)
    gen.freeSlot(slot)
  for i in 0 ..< argc:
    gen.emit(opMove, int32(i), int32(argBase + i), -1)
  gen.emit(opJump, -1, -1, -1, int64(gen.selfStartPc))
  true

proc compileStmt(gen: VanCodeCodeGen, node: Node, scriptLevel: bool = false) =
  if node.ln > 0:
    gen.curLoc = packLoc(node.ln, node.col)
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
      gen.envTypes.del(name)
      gen.envSet.del(name)
      gen.envMutable.del(name)
      gen.envConst.del(name)
  of nkVar, nkLet, nkConst:
    if node.len < 1:
      unsupported(node, "declaration")
    let inner = node[0]
    let declKind = if node.kind == nkVar: skVar
      elif node.kind == nkLet: skLet else: skConst
    if inner.kind == nkBlock:
      for child in inner.children:
        if child.kind == nkIdentDefs:
          gen.compileIdentDefs(child, scriptLevel, node.kind == nkVar,
            declKind)
        else:
          gen.compileStmt(child, scriptLevel)
    elif inner.kind == nkIdentDefs:
      gen.compileIdentDefs(inner, scriptLevel, node.kind == nkVar, declKind)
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
    var tailDone = false
    when not vancodeDynamic:
      # Typed builds only: dynamic frontends (JS) keep ordinary
      # calls — frame reuse would break `arguments` aliasing and
      # similar surface semantics they own.
      if node.len > 0 and node[0].kind != nkEmpty:
        tailDone = gen.tryCompileSelfTailCall(node)
    if tailDone:
      discard
    elif node.len > 0 and node[0].kind != nkEmpty:
      slot = gen.compileExpr(node[0])
      gen.checkAssignable(gen.returnTy, gen.exprType, "return value")
      gen.emit(opReturn, -1, int32(slot), -1)
      gen.freeSlot(slot)
    else:
      when vancodeStrict:
        if gen.module != nil and gen.returnTy != nil and
            typeKindOf(gen.returnTy) notin {ttyVoid, ttyAny, ttyNil}:
          typeMismatchError(gen.returnTy, gen.typeSym(ttyVoid),
            "return value")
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
    let pc = gen.emit(opJump, -1, -1, -1, -1)
    gen.loops[^1].continues.add(pc)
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
    let ap = assignParts(node)
    if ap.ok and gen.tryCompileAssignBinaryStmt(ap.target, ap.value):
      discard
    elif isExprStatement(node):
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
    elif stmt.kind == nkClassDef and stmt.len > 0:
      if stmt[0].kind == nkIdent:
        addName(result, stmt[0].ident)
      for gn in classGeneratedNames(stmt):
        addName(result, gn)

proc scriptCapturesOf(program: Ast, topNames: seq[string]): seq[string] =
  result = @[]
  let nestedRefs = nestedFreeRefs(program.nodes, @[])
  for name in declaredInScope(program.nodes):
    if name in nestedRefs and name notin topNames:
      addName(result, name)

## Compile a whole program (module-less bare frontend) into `ctx`'s
## module accumulator, returning the `CompiledModule`.
proc compileVanCodeScript*(ctx: CompilerContext, program: Ast): CompiledModule =
  ctx.sourcePath = program.sourcePath
  let topNames = collectTopNames(program)
  let scriptCaptures = scriptCapturesOf(program, topNames)
  let gen = newVanCodeCodeGen(ctx, @[], scriptCaptures)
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
  script.ctx.sourcePath = program.sourcePath
  let topNames = collectTopNames(program)
  let scriptCaptures = scriptCapturesOf(program, topNames)
  let gen = newVanCodeCodeGen(script.ctx, @[], scriptCaptures, module,
    script)
  if gen.envSlot >= 0:
    gen.emit(opNewEnvScope, int32(gen.envSlot), -1, -1)
  gen.compileStmtList(program.nodes, true)
  gen.emit(opReturn, -1, int32(gen.resultSlot), -1)
  let topId = gen.finishCompiler(0)
  result = (topId, gen.maxSlot)

## Compile a whole program with a fresh compiler context (bare frontend).
proc compileVanCodeScript*(program: Ast): CompiledModule =
  compileVanCodeScript(newCompilerContext(), program)
