# Host-side symbols, modules, and script definitions for vancode/vancode
# frontends. This module uses Nim managed types and is compiled into the host
# process, not into the --mm:none backend library.

import std/[math, tables, options, strutils, os]
import pkg/voodoo/extensibles
import ../abi/value
import ../abi/instr
import ../ffi/client
import ./ast
import ./compiler
import ./resolver
import ./policy

const
  vancodeDynamic* = defined(features.vancode.dynamic)
    ## Compile-time mode switch. When defined, frontend type checking is
    ## relaxed to dynamic/gradual `any` semantics. Typed mode is the default.

type
  SymKind* = enum
    skVar = "var"
    skConst = "const"
    skLet = "let"
    skType = "type"
    skProc = "fn"
    skIterator = "iterator"
    skCoroutine = "coroutine"
    skGenericParam = "generic param"
    skChoice = "(...)"

  TypeKind* {.extensible.} = enum
    ttyVoid = "void"
    ttyAny = "any"
    ttyBool = "bool"
    ttyInt = "int"
    ttyFloat = "float"
    ttyString = "string"
    ttyPointer = "pointer"
    ttyProc = "proc"
    ttyJson = "json"
    ttyArray = "array"
    ttyNil = "nil"
    ttyObject = "object"
    ttyClass = "class"
    ttyInterface = "interface"
    ttyCoroutine = "coroutine"
    ttyAlias = "alias"
    ttyCustom = "custom"

  TempParamDef* = object
    pName*: string
    pKind*: TypeKind
    pKindIdent*: string
    isMut*: bool
    isOpt*: bool
    val*: Value
    hasVal*: bool

  HostProcImpl* = proc (rt: pointer, args: ptr UncheckedArray[Value],
    argc: int32, outValue: ptr Value): cint {.closure.}

  StackView* = ptr UncheckedArray[Value]
    ## Friendly foreign-proc argument view (legacy shape).

  ForeignProc* = proc (args: StackView, argc: int): Value {.closure.}
    ## Friendly foreign proc shape: plain args + result value, no
    ## runtime/out-value plumbing. See the `addProc` overload below.

  ProcParam* = object
    name*: string
    ty*: Sym
    isMut*: bool
    isOpt*: bool
    hasDefault*: bool
    defaultVal*: Value

  Sym* = ref SymObj
  Module* = ref ModuleObj
  Script* = ref ScriptObj

  ImportedTypes* = object
    alias*: string
    path*: string
    types*: Table[string, Sym]

  SymObj* = object
    kind*: SymKind
    name*: string
    owner*: Module
    src*: string
    exported*: bool
    varTy*: Sym
    varSlot*: int32
    varMutable*: bool
    varConstValue*: Value
    varHasConstValue*: bool
    tyKind*: TypeKind
    arrayElemTy*: Sym
    params*: seq[ProcParam]
    returnTy*: Sym
    procId*: uint32
    hostId*: int32
    choices*: seq[Sym]

  ModuleObj* = object
    syms*: Table[string, Sym]
    variables*: Table[string, Sym]
    functions*: Table[string, Sym]
    typeDefs*: Table[string, Sym]
    exportVariables*: Table[string, Sym]
    exportFunctions*: Table[string, Sym]
    exportTypeDefs*: Table[string, Sym]
    importedTypes*: seq[ImportedTypes]
    id*: uint32
    name*: string
    src*: Option[string]
    modules*: Table[string, Module]
    globalNames*: Table[string, int32]
    globalCount*: int32
    registered*: bool
    compiling*: bool
    compiled*: bool
    compiledUnit*: CompiledModuleUnit
    initId*: uint32
    initFrameSize*: int

  Scope* = Module

  HostProcDef* = object
    moduleId*: uint32
    name*: string
    paramCount*: int
    impl*: HostProcImpl

  HostVarInit* = object
    moduleId*: uint32
    slot*: int32
    value*: ConstDesc

  ScriptObj* = object
    ctx*: CompilerContext
    modules*: Table[string, Module]
    moduleList*: seq[Module]
    nextModuleId*: uint32
    hostProcs*: seq[HostProcDef]
    hostVars*: seq[HostVarInit]
    resolver*: FileResolver
    policy*: CompilationPolicy
    parserCallback*: proc (program: var Ast, path: string,
      resolver: FileResolver)
    importResolver*: proc (script: Script, importer: Module, path: string,
      alias: string, isInclude: bool): Module
    stdlibs*: Table[string, proc (script: Script,
      systemModule: Module): Module]
    stdlibLoader*: proc (name: string): proc (script: Script,
      systemModule: Module): Module
    pkgResolver*: Option[proc (pkgImport: string): Option[string]]
    compiled*: CompiledScript
    hasCompiled*: bool
    entryModule*: Module
    initOrder*: seq[Module]
    friendlyGroups*: Table[string, seq[FriendlyOverload]]
      ## Friendly foreign-proc overload groups by `name/argc`; the
      ## first registration installs a kind-dispatching trampoline.

  FriendlyOverload* = object
    ## One friendly foreign-proc candidate in an overload group.
    kinds*: seq[TypeKind]
    impl*: ForeignProc

const
  tyPrimitives* = {ttyVoid, ttyAny, ttyBool, ttyInt, ttyFloat, ttyString}
  skVars* = {skVar, skLet, skConst}
  skCallable* = {skProc, skIterator, skCoroutine}
  skDecl* = {skType} + skCallable + skVars

proc newSym*(kind: SymKind, name: string): Sym =
  Sym(kind: kind, name: name, hostId: -1, varSlot: -1)

proc genType*(kind: TypeKind, name: string, exported: bool = true): Sym =
  result = newSym(skType, name)
  result.tyKind = kind
  result.exported = exported

proc newModule*(name: string, src: Option[string] = none(string),
    id: uint32 = 0): Module =
  result = Module(
    id: id,
    name: name,
    src: src,
    globalCount: 0,
    registered: false,
    initId: 0,
    initFrameSize: 0)

proc newScript*(): Script =
  result = Script(
    ctx: newCompilerContext(),
    nextModuleId: 0,
    resolver: initResolver(),
    policy: CompilationPolicy())

proc addImportedTypes*(scope: Scope, alias, path: string,
    types: Table[string, Sym]) =
  for i, layer in scope.importedTypes:
    if layer.path == path:
      scope.importedTypes[i] = ImportedTypes(alias: alias, path: path,
        types: types)
      return
  scope.importedTypes.add(ImportedTypes(alias: alias, path: path,
    types: types))

proc importedTypesCandidates*(scope: Module, id: string): seq[ImportedTypes] =
  for layer in scope.importedTypes:
    if id in layer.types:
      result.add(layer)

proc importedTypeByAlias*(scope: Module, alias, id: string): Sym =
  for layer in scope.importedTypes:
    if layer.alias == alias and id in layer.types:
      return layer.types[id]

proc importAlias*(scope: Module, alias: string): bool =
  for layer in scope.importedTypes:
    if layer.alias == alias:
      return true

proc importAliases*(scope: Module): seq[string] =
  for layer in scope.importedTypes:
    if layer.alias.len > 0:
      result.add(layer.alias)

proc systemModule*(scope: Module): Module =
  for key, m in scope.modules:
    if m.name == "system":
      return m
    if key.endsWith("system.timl"):
      return m
    if m.src.isSome and m.src.get().extractFilename == "system.timl":
      return m

proc addVariable*(scope: Scope, sym: Sym, name: string = "",
    fromOtherModule: bool = false): bool {.discardable.} =
  let key = if name.len > 0: name else: sym.name
  if key in scope.variables:
    return false
  scope.variables[key] = sym
  scope.syms[key] = sym
  if not fromOtherModule and sym.exported:
    scope.exportVariables[key] = sym
  true

proc addCallable*(scope: Scope, sym: Sym, name: string = "",
    fromOtherModule: bool = false): bool {.discardable.} =
  let key = if name.len > 0: name else: sym.name
  if sym.kind == skChoice:
    for ch in sym.choices:
      discard scope.addCallable(ch, key, fromOtherModule)
    return true
  if key notin scope.functions:
    scope.functions[key] = sym
    scope.syms[key] = sym
    if not fromOtherModule and sym.exported:
      scope.exportFunctions[key] = sym
    return true
  var choice = scope.functions[key]
  if choice.kind != skChoice:
    choice = newSym(skChoice, choice.name)
    choice.choices.add(scope.functions[key])
    scope.functions[key] = choice
    scope.syms[key] = choice
    if not fromOtherModule and scope.exportFunctions.hasKey(key):
      scope.exportFunctions[key] = choice
  for existing in choice.choices:
    if existing == sym:
      return true
  choice.choices.add(sym)
  if not fromOtherModule and sym.exported:
    if key notin scope.exportFunctions:
      scope.exportFunctions[key] = sym
    else:
      let ex = scope.exportFunctions[key]
      if ex.kind == skChoice:
        if sym notin ex.choices:
          ex.choices.add(sym)
      elif ex != sym:
        let exportedChoice = newSym(skChoice, key)
        exportedChoice.choices.add(ex)
        exportedChoice.choices.add(sym)
        scope.exportFunctions[key] = exportedChoice
  true

proc addType*(scope: Scope, sym: Sym, name: string = "",
    fromOtherModule: bool = false): bool {.discardable.} =
  let key = if name.len > 0: name else: sym.name
  if key in scope.typeDefs:
    return false
  scope.typeDefs[key] = sym
  scope.syms[key] = sym
  if not fromOtherModule and sym.exported:
    scope.exportTypeDefs[key] = sym
  true

proc add*(scope: Scope, sym: Sym, name: string = "",
    fromOtherModule: bool = false): bool {.discardable.} =
  case sym.kind
  of skVars:
    scope.addVariable(sym, name, fromOtherModule)
  of skCallable:
    scope.addCallable(sym, name, fromOtherModule)
  of skType:
    scope.addType(sym, name, fromOtherModule)
  of skGenericParam:
    let key = if name.len > 0: name else: sym.name
    if key notin scope.variables:
      scope.variables[key] = sym
      scope.syms[key] = sym
      true
    else:
      false
  else:
    false

proc sym*(module: Module, name: string): Sym =
  if module == nil:
    return nil
  module.syms.getOrDefault(name, nil)

proc mergeModule*(module: Module, other: Module, fromOtherModule: bool,
    alias, key: string): bool =
  if module == nil or other == nil:
    return false
  for k, sy in other.exportTypeDefs:
    if k notin module.syms:
      module.syms[k] = sy
  module.addImportedTypes(alias, key, other.exportTypeDefs)
  for k, sy in other.exportVariables:
    discard module.addVariable(sy, k, fromOtherModule)
  for k, sy in other.exportFunctions:
    discard module.addCallable(sy, k, fromOtherModule)
  module.modules[key] = other
  if alias.len > 0:
    module.modules[alias] = other
  true

proc load*(module: Module, other: Module,
    fromOtherModule: bool = false, alias: string = ""): bool {.discardable.} =
  if module == nil or other == nil:
    return false
  let otherPath = if other.src.isSome: other.src.get() else: other.name
  if otherPath in module.modules:
    return false
  module.mergeModule(other, fromOtherModule, alias, otherPath)

proc importModule*(module: Module, other: Module,
    alias: string = ""): bool {.discardable.} =
  if module == nil or other == nil:
    return false
  let key = if alias.len > 0: alias else: other.name
  module.mergeModule(other, false, alias, key)

proc initSystemTypes*(module: Module) =
  for kind in [ttyVoid, ttyBool, ttyInt, ttyFloat, ttyString, ttyNil,
      ttyAny, ttyJson, ttyObject, ttyPointer, ttyProc, ttyArray,
      ttyCoroutine]:
    let name = $kind
    if module.sym(name) == nil:
      let s = genType(kind, name, true)
      s.owner = module
      discard module.addType(s, name)

proc moduleGlobalSlot*(module: Module, name: string): int32 =
  ## Allocate or return a module-local global slot for `name`.
  if module == nil:
    return -1
  if name in module.globalNames:
    return module.globalNames[name]
  result = module.globalCount
  module.globalCount = int32(int(module.globalCount) + 1)
  module.globalNames[name] = result

proc globalSlotOf*(module: Module, name: string): int32 =
  ## Return an already-declared module-local global slot, or -1.
  if module == nil or name notin module.globalNames:
    return -1
  module.globalNames[name]

proc registerModule*(script: Script, module: Module): uint32 =
  if script == nil or module == nil:
    return 0
  if module.registered:
    return module.id
  module.id = script.nextModuleId
  script.nextModuleId = uint32(int(script.nextModuleId) + 1)
  module.registered = true
  script.moduleList.add(module)
  let key = if module.src.isSome and module.src.get().len > 0:
    normalizedPath(module.src.get())
  else:
    module.name
  script.modules[key] = module
  result = module.id

proc resolveTypeSym(module: Module, kind: TypeKind,
    explicit: Sym = nil): Sym =
  if explicit != nil:
    return explicit
  result = module.sym($kind)
  if result != nil:
    return
  result = genType(kind, $kind, true)
  result.owner = module
  discard module.addType(result, $kind)

proc paramDef*(name: string, kind: TypeKind, val: Value = emptyValue(),
    sym: Sym = nil, mut: bool = false, isOpt: bool = false,
    kindStr: string = ""): TempParamDef =
  discard sym
  result = TempParamDef(
    pName: name,
    pKind: kind,
    pKindIdent: kindStr,
    isMut: mut,
    isOpt: isOpt or not isEmpty(val),
    val: val,
    hasVal: not isEmpty(val))

proc p*(name: string, kind: TypeKind, val: Value = emptyValue(),
    sym: Sym = nil, mut: bool = false, isOpt: bool = false,
    kindStr: string = ""): TempParamDef =
  paramDef(name, kind, val, sym, mut, isOpt, kindStr)

proc addProc*(script: Script, module: Module, name: string,
    params: seq[TempParamDef] = @[], returnTy: TypeKind,
    impl: HostProcImpl = nil, exportSym: bool = true,
    returnTySym: Sym = nil): Sym {.discardable.} =
  discard registerModule(script, module)
  var procParams: seq[ProcParam] = @[]
  for raw in params:
    let ty = resolveTypeSym(module, raw.pKind)
    procParams.add(ProcParam(
      name: raw.pName,
      ty: ty,
      isMut: raw.isMut,
      isOpt: raw.isOpt or raw.hasVal,
      hasDefault: raw.hasVal,
      defaultVal: raw.val))
  let ret = resolveTypeSym(module, returnTy, returnTySym)
  result = newSym(skProc, name)
  result.owner = module
  result.exported = exportSym
  result.params = procParams
  result.returnTy = ret
  if impl != nil:
    result.hostId = int32(script.hostProcs.len)
    script.hostProcs.add(HostProcDef(
      moduleId: module.id,
      name: name,
      paramCount: procParams.len,
      impl: impl))
  discard module.addCallable(result, name)

proc runtimeKindOf(v: Value): TypeKind =
  ## Declared param kind a runtime value best matches.
  if isBool(v):
    ttyBool
  elif isInt32(v):
    ttyInt
  elif isDouble(v):
    ttyFloat
  elif isCell(v) and kindOfCell(v) == cellString:
    ttyString
  else:
    ttyAny

proc overloadScore(want: TypeKind, v: Value): int =
  ## Overload candidate score for one argument. Interpreter
  ## arithmetic produces doubles even for integral results (the
  ## int32 fast path is a JIT tier), so an integral double in
  ## int32 range prefers an int candidate over a float one.
  let got = runtimeKindOf(v)
  if want == ttyAny:
    return 1
  if want == got:
    if got == ttyFloat:
      let d = asDouble(v)
      if d == trunc(d) and d >= -2147483648.0 and d <= 2147483647.0:
        return 1
    return 2
  if want == ttyFloat and got == ttyInt:
    return 1
  if want == ttyInt and got == ttyFloat:
    let d = asDouble(v)
    if d == trunc(d) and d >= -2147483648.0 and d <= 2147483647.0:
      return 2
  0

proc addProc*(script: Script, module: Module, name: string,
    params: seq[TempParamDef] = @[], returnTy: TypeKind,
    impl: ForeignProc, exportSym: bool = true): Sym {.discardable.} =
  ## Friendly overload: register a legacy-shaped foreign proc
  ## (`proc (args: StackView, argc: int): Value`). Same-name
  ## overloads (the legacy `echo(int)`/`echo(float)` pattern) are
  ## grouped by name+arity behind one dispatching trampoline that
  ## picks the candidate whose declared param kinds match the
  ## runtime argument kinds (the frontend resolver selects by
  ## arity only). A CatchableError from the chosen impl becomes a
  ## catchable script throw carrying the message string.
  if impl == nil:
    let noImpl: HostProcImpl = nil
    return addProc(script, module, name, params, returnTy, noImpl, exportSym)
  var kinds: seq[TypeKind] = @[]
  for p in params:
    kinds.add(p.pKind)
  let groupKey = name & "/" & $params.len
  if script.friendlyGroups.hasKey(groupKey):
    script.friendlyGroups[groupKey].add(
      FriendlyOverload(kinds: kinds, impl: impl))
    let noImpl: HostProcImpl = nil
    return addProc(script, module, name, params, returnTy, noImpl, exportSym)
  script.friendlyGroups[groupKey] = @[FriendlyOverload(kinds: kinds, impl: impl)]
  let scr = script
  let key = groupKey
  let trampoline: HostProcImpl =
    proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
      discard rtPtr
      let group = scr.friendlyGroups[key]
      var best = -1
      var bestScore = -1
      for gi in 0 ..< group.len:
        var score = 0
        for pi in 0 ..< min(group[gi].kinds.len, int(argc)):
          score += overloadScore(group[gi].kinds[pi], args[pi])
        if score > bestScore:
          bestScore = score
          best = gi
      if best < 0:
        outValue[] = emptyValue()
        return 0
      try:
        outValue[] = group[best].impl(cast[StackView](args), int(argc))
        1
      except CatchableError as e:
        # Convert to a catchable script throw carrying the message
        # (legacy foreign-proc semantics): script try handlers see
        # the string; uncaught, `interpret` re-raises it. Defects
        # are not caught here and propagate as-is.
        outValue[] = hostStringValue(cast[Runtime](rtPtr), e.msg)
        hostCallThrow
  addProc(script, module, name, params, returnTy, trampoline, exportSym)

proc declareGlobal*(script: Script, module: Module, name: string,
    ty: TypeKind = ttyAny, varKind: SymKind = skVar,
    exportSym: bool = false): Sym {.discardable.} =
  ## Declare a module-local global whose initial value is supplied by the
  ## host at runtime. Unlike `addVar`, this adds no host-var initializer.
  discard registerModule(script, module)
  let existing = module.sym(name)
  if existing != nil and existing.kind in skVars:
    return existing
  let slot = moduleGlobalSlot(module, name)
  result = newSym(varKind, name)
  result.owner = module
  result.exported = exportSym
  result.varTy = resolveTypeSym(module, ty)
  result.varSlot = slot
  result.varMutable = varKind == skVar
  discard module.addVariable(result, name)

proc addVar*(script: Script, module: Module, name: string,
    ty: TypeKind, val: ConstDesc, varKind: SymKind = skConst,
    exportSym: bool = true): Sym {.discardable.} =
  discard registerModule(script, module)
  let slot = moduleGlobalSlot(module, name)
  result = newSym(varKind, name)
  result.owner = module
  result.exported = exportSym
  result.varTy = resolveTypeSym(module, ty)
  result.varSlot = slot
  result.varMutable = varKind == skVar
  if val.kind == ckBits:
    result.varConstValue = fromBits(val.bits)
    result.varHasConstValue = true
  discard module.addVariable(result, name)
  script.hostVars.add(HostVarInit(
    moduleId: module.id,
    slot: slot,
    value: val))

proc addVar*(script: Script, module: Module, name: string,
    ty: TypeKind, val: Value, varKind: SymKind = skConst,
    exportSym: bool = true): Sym {.discardable.} =
  script.addVar(module, name, ty,
    ConstDesc(kind: ckBits, bits: bitsOf(val)), varKind, exportSym)

proc getModuleName*(module: Module): string =
  ## Convert a module name/path into a valid identifier-like export name.
  if module == nil or module.name.len == 0:
    return ""
  let base = module.name.splitFile().name
  var i = 0
  while i < base.len:
    let ch = base[i]
    if ch in {'a'..'z', 'A'..'Z', '0'..'9'}:
      result.add(ch)
      inc i
    elif ch in {'-', '_'}:
      if i + 1 < base.len and base[i + 1] in {'a'..'z', 'A'..'Z'}:
        result.add(base[i + 1].toUpperAscii())
      inc i
      if i < base.len and base[i] in {'-', '_'}:
        inc i
    else:
      inc i
  if result.len > 0:
    result[0] = result[0].toUpperAscii()
