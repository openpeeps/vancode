## Host-side symbols, modules, and script definitions for vancode/vancode
## frontends. This module uses Nim managed types and is compiled into the host
## process, not into the --mm:none backend library.

import std/[math, tables, options, strutils, os, json, macros]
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
    ## relaxed to dynamic/gradual `any` semantics. Typed mode is the
    ## default (flag absent): the frontend checks declared types at
    ## compile time. Hosts pick a mode per build in their own
    ## `.nims`/nimble (`--define:features.vancode.dynamic`).
  vancodeCaseSensitive* = defined(features.vancode.caseSensitive)
    ## When defined, symbol names keep their spelling. Otherwise
    ## names canonicalize Nim-style (`lowerName`: first letter kept,
    ## the rest lowered), so `myVar` and `myVAR` are one symbol.
  vancodeStrict* = not vancodeDynamic
    ## Alias used as the `when` gate for static checks: in dynamic
    ## builds every check folds away at compile time.

proc lowerName*(s: string): string {.inline.} =
  ## Canonical first-letter-case symbol form (Nim-like languages).
  if s.len > 1: s[0] & s[1..^1].toLowerAscii() else: s

when vancodeCaseSensitive:
  template normName*(s: string): string = s
else:
  template normName*(s: string): string = lowerName(s)

var globalTypeOrdinal* {.global.}: int = 0
  ## Per-declaration counter backing `Sym.stamp`. Exposed so frontends
  ## that build type symbols outside the constructors below can stamp
  ## them the same way.

var globalObjectOrdinal* {.global.}: int = 0
  ## Object-type id allocator. 0 is reserved for the builtin `object`
  ## top type; declared objects get fresh nonzero ids.

type
  Stamp* = object
    ## Where a symbol was declared. Two symbols are the same
    ## *declared* symbol when their stamps match, which keeps a type
    ## named `Veg` in one file from being satisfied by a different
    ## `Veg` declared elsewhere.
    path*: string
      ## the declaring file/module, empty for generated (builtin) symbols
    ordinal*: uint32
      ## the declaration's index (0 = unstamped)

proc sameStamp*(a, b: Stamp): bool =
  ## Whether two declaration sites are the same. Two unstamped
  ## symbols count as equal (degrades to name-based behaviour for
  ## symbols a frontend built without stamping).
  if a.ordinal == 0 and b.ordinal == 0:
    return true
  a.ordinal == b.ordinal and a.path == b.path

proc nextStampOrdinal(): uint32 =
  inc globalTypeOrdinal
  uint32(globalTypeOrdinal)

type
  SymKind* = enum
    ## Declaration kind of a `Sym`.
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
    ## Declarative parameter description for `addProc` (built by
    ## `paramDef`/`p`): name + declared type kind + optional default.
    pName*: string
      ## Parameter name.
    pKind*: TypeKind
      ## Declared parameter type kind.
    pKindIdent*: string
      ## Raw type identifier spelling when the frontend has one (diagnostics).
    isMut*: bool
      ## Mutable (`var`) parameter.
    isOpt*: bool
      ## Optional parameter (may be omitted by callers).
    val*: Value
      ## Default value (when `hasVal`).
    hasVal*: bool
      ## Whether a default value was supplied.

  HostProcImpl* = proc (rt: pointer, args: ptr UncheckedArray[Value],
      argc: int32, outValue: ptr Value): cint {.closure.}
    ## Raw host-proc entry: returns nonzero on success with `*outValue`
    ## written (see the `VANCODE_HOST_*` codes in the C header).

  StackView* = ptr UncheckedArray[Value]
    ## Friendly foreign-proc argument view (legacy shape).

  ForeignProc* = proc (rt: Runtime, args: StackView, argc: int): Value {.closure.}
    ## Friendly foreign proc shape: runtime handle + plain args +
    ## result value, no out-value plumbing. See the `addProc`
    ## overload below.

  ProcParam* = object
    ## One resolved parameter of a proc/coroutine symbol.
    name*: string
      ## Parameter name.
    ty*: Sym
      ## Declared parameter type (resolved type symbol).
    isMut*: bool
      ## Mutable (`var`) parameter.
    isOpt*: bool
      ## Optional parameter (callers may omit it).
    hasDefault*: bool
      ## Whether `defaultVal` carries a declared default.
    defaultVal*: Value
      ## Declared default value for host procs.

  Sym* = ref SymObj
    ## A declared symbol (variable, type, proc, generic param, or an
    ## overload choice). See `SymObj`.
  Module* = ref ModuleObj
    ## A module scope: symbol tables plus global-slot allocation. See
    ## `ModuleObj`.
  Script* = ref ScriptObj
    ## The whole compilation: module graph, host registrations, and
    ## resolver/policy configuration. See `ScriptObj`.

  ImportedTypes* = object
    ## One import's exported type symbols, kept as a separate layer so
    ## same-named types from different modules stay distinguishable
    ## (local declarations always win over imported layers).
    alias*: string
      ## `import "x" as alias` binding (canonical form), empty if none.
    path*: string
      ## Imported module's source path (diagnostics, layer identity).
    types*: Table[string, Sym]
      ## Exported types keyed by canonical name.

  ObjectField* = object
    ## One declared field of an object type (`ttyObject`).
    id*: int
      ## field index in declaration order
    name*: string
      ## declared spelling
    ty*: Sym
      ## the field's type
    implVal*: Sym
      ## optional default-value symbol a frontend may attach (nil)

  SymObj* = object
    ## The single symbol record for every declaration kind. Fields are
    ## grouped by role: identity (`kind`/`name`/`owner`/`stamp`),
    ## variables (`var*`), types (`tyKind` + kind-specific payloads),
    ## and callables (`params`/`returnTy`/`procId`/`hostId`).
    kind*: SymKind
      ## Declaration kind.
    name*: string
      ## Declared spelling.
    owner*: Module
      ## Owning module (nil for unregistered/builtin-free symbols).
    src*: string
      ## Source path the frontend recorded (diagnostics).
    exported*: bool
      ## Whether other modules may import this symbol.
    stamp*: Stamp
      ## declaration site (types; see `Stamp`)
    varTy*: Sym
      ## Declared/inferred variable type (variables).
    varSlot*: int32
      ## Module-global slot (variables and module procs; -1 = none).
    varMutable*: bool
      ## Whether assignment is allowed (`var` vs `let`/`const`).
    varSet*: bool
      ## a variable that has been assigned at least once (strict
      ## mode rejects reads of never-set declared variables)
    varConstValue*: Value
      ## Compile-time-known value for host variables (when present).
    varHasConstValue*: bool
      ## Whether `varConstValue` is valid.
    tyKind*: TypeKind
      ## Type kind (type symbols).
    isMutable*: bool
      ## primitive type mutability marker (legacy parity)
    arrayElemTy*: Sym
      ## Element type (`ttyArray`); the generic parameter on bases.
    arrayMutable*: bool
      ## Whether array elements may be reassigned (`ttyArray`).
    objectId*: int32
      ## declared-object identity (0 = builtin `object` top type)
    objectFields*: OrderedTable[string, ObjectField]
      ## declared fields keyed by canonical (`normName`) field name
    aliasTy*: Sym
      ## `ttyAlias` target type
    pointerTarget*: Sym
      ## `ttyPointer` pointee type (type info only)
    jsonTy*: JsonNodeKind
      ## `ttyJson` value kind
    coroResultTy*: Sym
      ## `ttyCoroutine` resume() result type
    coroYieldTy*: Sym
      ## `ttyCoroutine` yield type
    constraint*: Sym
      ## `skGenericParam` constraint type
    genericParams*: Option[seq[Sym]]
      ## some if this type symbol is generic
    genericBase*: Option[Sym]
      ## base generic type, for instantiations
    genericInstArgs*: Option[seq[Sym]]
      ## type arguments, for instantiations
    genericInstCache*: Table[string, Sym]
      ## instantiation cache keyed by argument identity string
    params*: seq[ProcParam]
      ## Parameters (procs/coroutines).
    returnTy*: Sym
      ## Declared return type (procs/coroutines).
    procId*: uint32
      ## Compiled code id (script procs; 0 = not yet compiled).
    hostId*: int32
      ## Host-proc registry index (host procs; -1 = none).
    choices*: seq[Sym]
      ## Overload candidates (`skChoice`).

  ModuleObj* = object
    ## A module (global) scope. Tables are keyed by canonical
    ## (`normName`) names; exports mirror the same tables filtered to
    ## exported symbols.
    syms*: Table[string, Sym]
      ## Every symbol by canonical name (fast path for lookups).
    variables*: Table[string, Sym]
      ## Variables/constants declared here or merged in.
    functions*: Table[string, Sym]
      ## Procs/iterators/coroutines (overloads as `skChoice`).
    typeDefs*: Table[string, Sym]
      ## Types declared in this scope.
    exportVariables*: Table[string, Sym]
      ## Exported variables.
    exportFunctions*: Table[string, Sym]
      ## Exported callables.
    exportTypeDefs*: Table[string, Sym]
      ## Exported types.
    importedTypes*: seq[ImportedTypes]
      ## Imported type layers, in import order (local wins on lookup).
    id*: uint32
      ## Script-wide module id (0 until registered).
    name*: string
      ## Module name.
    src*: Option[string]
      ## Source path, when the module comes from a file.
    modules*: Table[string, Module]
      ## Imported modules by path key and alias.
    globalNames*: Table[string, int32]
      ## Global slot allocation by canonical name.
    globalCount*: int32
      ## Global slots allocated so far.
    registered*: bool
      ## Whether `registerModule` has assigned an id.
    compiling*: bool
      ## Reentrancy/cycle guard while compiling this module.
    compiled*: bool
      ## Whether the module has been compiled successfully.
    compiledUnit*: CompiledModuleUnit
      ## Cached load descriptor after compilation.
    initId*: uint32
      ## Code id of the module init function.
    initFrameSize*: int
      ## Frame size of the init function.

  Scope* = Module
    ## Alias: in the new frontend the module object is the (only)
    ## scope; hosts written against the legacy `Scope` shape keep working.

  HostProcDef* = object
    ## One registered host proc (its index is the `hostId` callers use).
    moduleId*: uint32
      ## Owning module id.
    name*: string
      ## Declared proc name.
    paramCount*: int
      ## Declared arity.
    impl*: HostProcImpl
      ## Raw entry point.

  HostVarInit* = object
    ## One host variable initializer to apply when the script loads.
    moduleId*: uint32
      ## Owning module id.
    slot*: int32
      ## Global slot receiving the value.
    value*: ConstDesc
      ## Initial value payload.

  ScriptObj* = object
    ## Whole-script compilation state: the compiler context, module
    ## graph, host registrations, and the frontend hooks (parser,
    ## import resolution, stdlib/package loaders) a host may replace.
    ctx*: CompilerContext
      ## Shared compiler context (key table, code ids, accumulators).
    modules*: Table[string, Module]
      ## Registered modules by normalized path/name key.
    moduleList*: seq[Module]
      ## Modules in registration order.
    nextModuleId*: uint32
      ## Next module id to allocate.
    hostProcs*: seq[HostProcDef]
      ## Host proc registry (index = `hostId`).
    hostVars*: seq[HostVarInit]
      ## Host variable initializers queued for load time.
    resolver*: FileResolver
      ## File/import resolver state.
    policy*: CompilationPolicy
      ## Compilation policy restrictions for this script.
    parserCallback*: proc (program: var Ast, path: string,
        resolver: FileResolver)
      ## Host parser hook: fill `program` from `path` (imports/includes).
    importResolver*: proc (script: Script, importer: Module, path: string,
        alias: string, isInclude: bool): Module
      ## Host import hook (defaults to `defaultImportResolver`).
    stdlibs*: Table[string, proc (script: Script,
        systemModule: Module): Module]
      ## Registered `std/<name>` module factories.
    stdlibLoader*: proc (name: string): proc (script: Script,
        systemModule: Module): Module
      ## Lazy stdlib factory provider consulted on a `std/` miss.
    pkgResolver*: Option[proc (pkgImport: string): Option[string]]
      ## Optional `pkg/...` import path resolver.
    compiled*: CompiledScript
      ## Last assembled script (valid when `hasCompiled`).
    hasCompiled*: bool
      ## Whether `compiled` holds a completed compilation.
    entryModule*: Module
      ## Entry module of the last compilation.
    initOrder*: seq[Module]
      ## Modules in dependency (init) order.
    friendlyGroups*: Table[string, seq[FriendlyOverload]]
      ## Friendly foreign-proc overload groups by `name/argc`; the
      ## first registration installs a kind-dispatching trampoline.

  FriendlyOverload* = object
    ## One friendly foreign-proc candidate in an overload group.
    kinds*: seq[TypeKind]
      ## Declared parameter kinds (runtime dispatch scoring).
    impl*: ForeignProc
      ## The host implementation.
    hostImpl*: HostProcImpl
      ## the shared dispatching trampoline (set on the first entry;
      ## later candidates register with it so every overload symbol
      ## carries a valid host id)

const
  tyPrimitives* = {ttyVoid, ttyAny, ttyBool, ttyInt, ttyFloat, ttyString}
    ## Primitive type kinds every `int`/`string`/… shares globally.
  skVars* = {skVar, skLet, skConst}
    ## Variable-like symbol kinds.
  skCallable* = {skProc, skIterator, skCoroutine}
    ## Callable symbol kinds.
  skDecl* = {skType} + skCallable + skVars
    ## All declaration kinds.

## Create a bare symbol of `kind` with `name` (hostId/varSlot unset).
proc newSym*(kind: SymKind, name: string): Sym =
  Sym(kind: kind, name: name, hostId: -1, varSlot: -1)

proc modulePath(module: Module): string =
  if module == nil:
    return ""
  if module.src.isSome and module.src.get().len > 0:
    module.src.get()
  else:
    module.name

proc genType*(kind: TypeKind, name: string, exported: bool = true,
    genericParams: Option[seq[Sym]] = none(seq[Sym])): Sym =
  ## Generate a new (builtin-style) type symbol from a string name.
  ## Stamps the symbol with a fresh ordinal; the path stays empty
  ## (generated), so identity for class-like kinds also needs the
  ## constructors below (`newObjectType` etc.) for module scoping.
  result = newSym(skType, name)
  result.tyKind = kind
  result.exported = exported
  result.genericParams = genericParams
  result.stamp = Stamp(path: "", ordinal: nextStampOrdinal())
  if kind == ttyObject:
    result.objectId = 0 # builtin `object` top type
  if kind in tyPrimitives:
    result.isMutable = true

proc newGenericParam*(name: string, constraint: Sym = nil): Sym =
  ## A generic type parameter (`T`), optionally constrained.
  result = newSym(skGenericParam, name)
  result.constraint = constraint
  result.stamp = Stamp(path: "", ordinal: nextStampOrdinal())

## Create an unregistered module named `name` from optional source `src`.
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

## Create an empty script: fresh compiler context, resolver, and default policy.
proc newScript*(): Script =
  result = Script(
    ctx: newCompilerContext(),
    nextModuleId: 0,
    resolver: initResolver(),
    policy: CompilationPolicy())

## Record (or replace, by path) one import layer of exported types on `scope`.
proc addImportedTypes*(scope: Scope, alias, path: string,
    types: Table[string, Sym]) =
  for i, layer in scope.importedTypes:
    if layer.path == path:
      scope.importedTypes[i] = ImportedTypes(alias: normName(alias),
        path: path, types: types)
      return
  scope.importedTypes.add(ImportedTypes(alias: normName(alias),
    path: path, types: types))

## Import layers that export a type named `id` (canonical-name matching).
proc importedTypesCandidates*(scope: Module, id: string): seq[ImportedTypes] =
  let key = normName(id)
  for layer in scope.importedTypes:
    if key in layer.types:
      result.add(layer)

## The type named `id` exported under import alias `alias`, or nil.
proc importedTypeByAlias*(scope: Module, alias, id: string): Sym =
  let key = normName(id)
  for layer in scope.importedTypes:
    if layer.alias == normName(alias) and key in layer.types:
      return layer.types[key]

## True when an import layer exists for `alias`.
proc importAlias*(scope: Module, alias: string): bool =
  for layer in scope.importedTypes:
    if layer.alias == normName(alias):
      return true

## All import aliases registered on `scope`, in layer order.
proc importAliases*(scope: Module): seq[string] =
  for layer in scope.importedTypes:
    if layer.alias.len > 0:
      result.add(layer.alias)

## The `system` module imported by `scope`, if any.
proc systemModule*(scope: Module): Module =
  for key, m in scope.modules:
    if m.name == "system":
      return m
    if key.endsWith("system.timl"):
      return m
    if m.src.isSome and m.src.get().extractFilename == "system.timl":
      return m

## Register a variable symbol under `name` (default: its own name); returns false when the name is taken. Exported symbols also land in `exportVariables`.
proc addVariable*(scope: Scope, sym: Sym, name: string = "",
    fromOtherModule: bool = false): bool {.discardable.} =
  let key = normName(if name.len > 0: name else: sym.name)
  if key in scope.variables:
    return false
  scope.variables[key] = sym
  scope.syms[key] = sym
  if not fromOtherModule and sym.exported:
    scope.exportVariables[key] = sym
  true

## Register a callable; same-name callables merge into an `skChoice` overload set. Returns false only for exact duplicates.
proc addCallable*(scope: Scope, sym: Sym, name: string = "",
    fromOtherModule: bool = false): bool {.discardable.} =
  let key = normName(if name.len > 0: name else: sym.name)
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

## Register a type symbol under `name`; returns false when the name is taken.
proc addType*(scope: Scope, sym: Sym, name: string = "",
    fromOtherModule: bool = false): bool {.discardable.} =
  let key = normName(if name.len > 0: name else: sym.name)
  if key in scope.typeDefs:
    return false
  scope.typeDefs[key] = sym
  scope.syms[key] = sym
  if not fromOtherModule and sym.exported:
    scope.exportTypeDefs[key] = sym
  true

## Dispatch registration by symbol kind (`addVariable`/`addCallable`/`addType`/generic-param handling).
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
    let key = normName(if name.len > 0: name else: sym.name)
    if key notin scope.variables:
      scope.variables[key] = sym
      scope.syms[key] = sym
      true
    else:
      false
  else:
    false

## Look up any symbol by canonical name in `module` (nil when absent).
proc sym*(module: Module, name: string): Sym =
  if module == nil:
    return nil
  module.syms.getOrDefault(normName(name), nil)

## Merge `other`'s exports into `module` (types via an import layer, variables/callables by registration); returns false on nil inputs.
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
  module.modules[normName(key)] = other
  if alias.len > 0:
    module.modules[alias] = other
    module.modules[normName(alias)] = other
  true

## Merge `other` into `module` once (deduped by source path), honoring `fromOtherModule` export filtering.
## Transitive: modules `other` itself imported are merged too, so
## names brought into `other`'s scope stay visible to the importer
## (single-namespace hosts rely on this). Dedup by source path in
## `module.modules` terminates import cycles.
proc load*(module: Module, other: Module,
    fromOtherModule: bool = false, alias: string = ""): bool {.discardable.} =
  if module == nil or other == nil:
    return false
  let otherPath = if other.src.isSome: other.src.get() else: other.name
  if otherPath in module.modules:
    return false
  result = module.mergeModule(other, fromOtherModule, alias, otherPath)
  if result:
    var transit: seq[Module] = @[]
    for m in other.modules.values:
      if m != nil and m != module and m != other:
        transit.add(m)
    for m in transit:
      discard module.load(m, true)

## Merge `other` into `module` under `alias` (or its name), always keeping exports visible.
proc importModule*(module: Module, other: Module,
    alias: string = ""): bool {.discardable.} =
  if module == nil or other == nil:
    return false
  let key = if alias.len > 0: alias else: other.name
  module.mergeModule(other, false, alias, key)

proc initSystemTypes*(module: Module) =
  ## Register the builtin type universe on `module` (the `system`
  ## module in a script): primitives, the `object` top type, and
  ## the generic `array[T]` / `coroutine[T]` shapes. Idempotent.
  if module == nil:
    return
  var anySym: Sym = nil
  for kind in [ttyVoid, ttyBool, ttyInt, ttyFloat, ttyString, ttyNil,
      ttyAny, ttyJson, ttyObject, ttyPointer, ttyProc]:
    let name = $kind
    if module.sym(name) == nil:
      let s = genType(kind, name, true)
      s.owner = module
      discard module.addType(s, name)
      if kind == ttyAny:
        anySym = s
  if anySym == nil:
    anySym = module.sym("any")
  if anySym == nil:
    anySym = genType(ttyAny, "any", true)
    anySym.owner = module
    discard module.addType(anySym, "any")
  # `stmt` is the legacy alias name for `any`.
  if module.sym("stmt") == nil:
    let stmt = genType(ttyAlias, "stmt", true)
    stmt.owner = module
    stmt.aliasTy = anySym
    discard module.addType(stmt, "stmt")
  if module.sym("array") == nil:
    let t = newGenericParam("T", anySym)
    let s = genType(ttyArray, "array", true, some(@[t]))
    s.owner = module
    s.arrayElemTy = t
    s.arrayMutable = true
    discard module.addType(s, "array")
  if module.sym("coroutine") == nil:
    let t = newGenericParam("T", anySym)
    let s = genType(ttyCoroutine, "coroutine", true, some(@[t]))
    s.owner = module
    s.coroResultTy = t
    s.coroYieldTy = anySym
    discard module.addType(s, "coroutine")

proc nextObjectId(): int32 =
  inc globalObjectOrdinal
  int32(globalObjectOrdinal)

## Declare a nominal object type with ordered fields on `module` (fresh stamp + object id; same-named types elsewhere never match).
proc newObjectType*(module: Module, name: string,
    fields: seq[tuple[name: string, ty: Sym]] = @[],
    exported: bool = true): Sym {.discardable.} =
  ## Declare a structured object type on `module` with fresh identity:
  ## two `newObjectType` calls never produce compatible types, even
  ## with the same name/shape in different modules (stamp + object id).
  result = genType(ttyObject, name, exported)
  result.owner = module
  result.objectId = nextObjectId()
  result.stamp = Stamp(path: modulePath(module),
    ordinal: nextStampOrdinal())
  result.objectFields = initOrderedTable[string, ObjectField]()
  for i, f in fields:
    result.objectFields[normName(f.name)] = ObjectField(
      id: i, name: f.name, ty: f.ty)
  if module != nil:
    discard module.addType(result, name)

proc newAliasType*(module: Module, name: string, target: Sym,
    exported: bool = true): Sym {.discardable.} =
  ## Declare a type alias (`aliasTy` unwraps for compatibility).
  result = genType(ttyAlias, name, exported)
  result.owner = module
  result.aliasTy = target
  result.stamp = Stamp(path: modulePath(module),
    ordinal: nextStampOrdinal())
  if module != nil:
    discard module.addType(result, name)

proc newPointerType*(module: Module, name: string, target: Sym,
    exported: bool = true): Sym {.discardable.} =
  ## Declare a pointer type over `target` (type info only).
  result = genType(ttyPointer, name, exported)
  result.owner = module
  result.pointerTarget = target
  result.stamp = Stamp(path: modulePath(module),
    ordinal: nextStampOrdinal())
  if module != nil:
    discard module.addType(result, name)

proc genPtr*(module: Module, name: string, target: Sym): Sym {.discardable.} =
  ## Legacy-shaped alias for `newPointerType`.
  newPointerType(module, name, target, true)

proc instKey(args: seq[Sym]): string =
  for a in args:
    result.add($cast[uint](cast[pointer](a)))
    result.add(",")

## Monomorphize generic `base` with `args`, cached on the base (same base+args return the identical symbol); non-generic bases return themselves.
proc instantiateType*(base: Sym, args: seq[Sym]): Sym {.discardable.}

proc substituteType(ty: Sym, subst: Table[string, Sym]): Sym =
  if ty == nil:
    return nil
  if ty.kind == skGenericParam:
    return subst.getOrDefault(normName(ty.name), ty)
  if ty.kind == skType and ty.genericBase.isSome:
    var args: seq[Sym] = @[]
    for a in ty.genericInstArgs.get:
      args.add(substituteType(a, subst))
    return instantiateType(ty.genericBase.get, args)
  if ty.kind == skType and ty.genericParams.isSome and
      ty.genericParams.get.len > 0 and subst.len > 0:
    var args: seq[Sym] = @[]
    for p in ty.genericParams.get:
      args.add(subst.getOrDefault(normName(p.name), p))
    return instantiateType(ty, args)
  ty

proc instantiateType*(base: Sym, args: seq[Sym]): Sym {.discardable.} =
  ## Monomorphize generic type `base` with `args` (cached on the
  ## base: the same base+args always return the identical symbol).
  ## Non-generic bases return themselves.
  if base == nil or base.genericParams.isNone or
      base.genericParams.get.len == 0:
    return base
  let key = instKey(args)
  if base.genericInstCache.hasKey(key):
    return base.genericInstCache[key]
  var subst = initTable[string, Sym]()
  for i, p in base.genericParams.get:
    if i < args.len:
      subst[normName(p.name)] = args[i]
  result = newSym(skType, base.name)
  result.tyKind = base.tyKind
  result.exported = base.exported
  result.owner = base.owner
  result.stamp = base.stamp
  result.objectId = base.objectId
  result.isMutable = base.isMutable
  result.arrayMutable = base.arrayMutable
  result.genericParams = base.genericParams
  result.genericBase = some(base)
  result.genericInstArgs = some(args)
  result.arrayElemTy = substituteType(base.arrayElemTy, subst)
  result.aliasTy = substituteType(base.aliasTy, subst)
  result.pointerTarget = substituteType(base.pointerTarget, subst)
  result.coroResultTy = substituteType(base.coroResultTy, subst)
  result.coroYieldTy = substituteType(base.coroYieldTy, subst)
  result.jsonTy = base.jsonTy
  if base.objectFields.len > 0:
    result.objectFields = initOrderedTable[string, ObjectField]()
    for k, f in base.objectFields:
      result.objectFields[k] = ObjectField(id: f.id, name: f.name,
        ty: substituteType(f.ty, subst), implVal: f.implVal)
  if base.params.len > 0:
    for p in base.params:
      result.params.add(ProcParam(name: p.name,
        ty: substituteType(p.ty, subst), isMut: p.isMut,
        isOpt: p.isOpt, hasDefault: p.hasDefault,
        defaultVal: p.defaultVal))
  result.returnTy = substituteType(base.returnTy, subst)
  base.genericInstCache[key] = result

proc `$`*(sym: Sym): string =
  ## Display name for diagnostics: variables show their declared
  ## type when known, types show their name.
  if sym == nil:
    return "?"
  if sym.kind in skVars and sym.varTy != nil:
    return $sym.varTy
  if sym.kind == skGenericParam and sym.constraint != nil:
    return sym.name & ": " & $(sym.constraint)
  sym.name

proc unwrapType*(ty: Sym): Sym =
  ## Unwrap a variable/let/const symbol to its declared type.
  if ty == nil:
    return nil
  if ty.kind in skVars:
    return ty.varTy
  ty

proc unwrapAlias*(ty: Sym): Sym =
  ## Unwrap variables and alias chains to the underlying type.
  result = unwrapType(ty)
  while result != nil and result.kind == skType and
      result.tyKind == ttyAlias and result.aliasTy != nil:
    result = unwrapType(result.aliasTy)

proc typeKindOf*(ty: Sym): TypeKind =
  ## Nil-safe `TypeKind` of a type-ish symbol (`ttyAny` if unknown).
  let t = unwrapAlias(ty)
  if t == nil:
    return ttyAny
  if t.kind == skType:
    return t.tyKind
  if t.kind == skProc:
    return ttyProc
  ttyAny

## True when `ty` unwraps (variables/aliases) to the `any` type.
proc isAnyType*(ty: Sym): bool =
  typeKindOf(ty) == ttyAny

proc arrayElemOf*(ty: Sym): Sym =
  ## Element type of an array (base or instantiation), else nil.
  let t = unwrapAlias(ty)
  if t == nil or t.kind != skType or t.tyKind != ttyArray:
    return nil
  if t.arrayElemTy != nil:
    return t.arrayElemTy
  if t.genericInstArgs.isSome and t.genericInstArgs.get.len > 0:
    return t.genericInstArgs.get[0]
  nil

proc sameType*(a, b: Sym): bool =
  ## Whether `a` and `b` are the same type (exact compatibility;
  ## numeric widening lives in `isAssignableTo`). `any` matches
  ## everything; primitives are global; declared objects match by
  ## identity (`objectId`, 0 = the `object` top type); other
  ## declared kinds match by declaration stamp; generic params
  ## compare through their constraints.
  if a == nil or b == nil:
    return false
  var a = unwrapType(a)
  var b = unwrapType(b)
  if a == nil or b == nil:
    return false
  if a.kind == skGenericParam:
    if a.constraint == nil:
      return true
    a = unwrapType(a.constraint)
  if b.kind == skGenericParam:
    if b.constraint == nil:
      return true
    b = unwrapType(b.constraint)
  if a == nil or b == nil:
    return false
  if a.kind == skType and a.tyKind == ttyAny:
    return true
  if b.kind == skType and b.tyKind == ttyAny:
    return true
  # Generic instantiations compare base + arguments.
  let aInst = a.kind == skType and a.genericBase.isSome
  let bInst = b.kind == skType and b.genericBase.isSome
  if aInst or bInst:
    let aBase = if aInst: a.genericBase.get else: a
    let bBase = if bInst: b.genericBase.get else: b
    if not sameType(aBase, bBase):
      return false
    if aInst and bInst:
      let aArgs = a.genericInstArgs.get
      let bArgs = b.genericInstArgs.get
      if aArgs.len != bArgs.len:
        return false
      for i in 0 ..< aArgs.len:
        if not sameType(aArgs[i], bArgs[i]):
          return false
    return true
  if a.kind == skType and b.kind == skType:
    if a.tyKind != b.tyKind:
      return false
    case a.tyKind
    of ttyArray:
      let ae = arrayElemOf(a)
      let be = arrayElemOf(b)
      if ae != nil and be != nil:
        return sameType(ae, be)
      return true
    of ttyObject:
      if a.objectId == 0 or b.objectId == 0:
        return true
      return a.objectId == b.objectId
    of ttyAlias, ttyCustom:
      return a == b
    of ttyVoid..ttyString:
      return true
    else:
      if a == b:
        return true
      if a.stamp.ordinal == 0 or b.stamp.ordinal == 0:
        return false
      return sameStamp(a.stamp, b.stamp)
  if (a.kind == skProc and b.kind == skType and b.tyKind == ttyProc) or
      (b.kind == skProc and a.kind == skType and a.tyKind == ttyProc):
    return true
  a.kind == b.kind and a == b

proc isAssignableTo*(want, got: Sym): bool =
  ## Whether a `got` value may be stored/passed where `want` is
  ## expected: `sameType`, alias unwrapping both sides, and the one
  ## implicit widening, int -> float. Unknown (nil) types are
  ## permissive so partial frontends degrade gradually.
  if want == nil or got == nil:
    return true
  let w = unwrapAlias(want)
  let g = unwrapAlias(got)
  if w == nil or g == nil:
    return true
  if w.kind == skGenericParam:
    return w.constraint == nil or isAssignableTo(w.constraint, g)
  if g.kind == skGenericParam:
    return g.constraint == nil or isAssignableTo(w, g.constraint)
  if typeKindOf(w) == ttyAny or typeKindOf(g) == ttyAny:
    return true
  if typeKindOf(w) == ttyFloat and typeKindOf(g) == ttyInt:
    return true
  sameType(w, g)

proc sameParams*(sym: Sym, args: seq[Sym]): bool =
  ## Whether `sym` can be called with argument types `args`
  ## (optionals may be omitted; defaults are a call-site concern).
  if sym == nil or sym.kind notin skCallable:
    return false
  if args.len > sym.params.len:
    return false
  for i in 0 ..< sym.params.len:
    if i < args.len:
      if not isAssignableTo(sym.params[i].ty, args[i]):
        return false
    elif not sym.params[i].isOpt:
      return false
  true

proc overloadScore*(sym: Sym, args: seq[Sym]): int =
  ## Overload candidate score for typed resolution: -1 = reject,
  ## otherwise exact matches (2) beat widenings/`any` (1); omitted
  ## optionals score 0. Higher wins; ties are ambiguous.
  if sym == nil or sym.kind notin skCallable:
    return -1
  if args.len > sym.params.len:
    return -1
  result = 0
  for i in 0 ..< sym.params.len:
    if i >= args.len:
      if not sym.params[i].isOpt:
        return -1
      continue
    let want = sym.params[i].ty
    let got = args[i]
    if not isAssignableTo(want, got):
      return -1
    if sameType(want, got) and typeKindOf(want) == typeKindOf(got):
      result += 2
    else:
      result += 1

proc moduleGlobalSlot*(module: Module, name: string): int32 =
  ## Allocate or return a module-local global slot for `name`.
  if module == nil:
    return -1
  let key = normName(name)
  if key in module.globalNames:
    return module.globalNames[key]
  result = module.globalCount
  module.globalCount = int32(int(module.globalCount) + 1)
  module.globalNames[key] = result

proc globalSlotOf*(module: Module, name: string): int32 =
  ## Return an already-declared module-local global slot, or -1.
  let key = normName(name)
  if module == nil or key notin module.globalNames:
    return -1
  module.globalNames[key]

## Assign `module` its script id on first registration and index it by normalized source key; returns the id.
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

## Build a declarative parameter definition for `addProc` from name + type kind (+ optional default value).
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

## Short alias for `paramDef`.
proc p*(name: string, kind: TypeKind, val: Value = emptyValue(),
    sym: Sym = nil, mut: bool = false, isOpt: bool = false,
    kindStr: string = ""): TempParamDef =
  paramDef(name, kind, val, sym, mut, isOpt, kindStr)

## Register a host proc with the raw `HostProcImpl` entry point (typed params/return recorded for overload resolution).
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
  elif isCell(v) and kindOfCell(v) == cellArray:
    ttyArray
  elif isCell(v) and kindOfCell(v) == cellObject:
    ttyObject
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

proc foreignKindName*(v: Value): string =
  ## JS-style kind name for binding/type-mismatch messages.
  if isEmpty(v) or isUndefined(v):
    "undefined"
  elif isNull(v):
    "null"
  elif isBool(v):
    "boolean"
  elif isInt32(v) or isDouble(v):
    "number"
  elif isCell(v) and kindOfCell(v) == cellString:
    "string"
  elif isCell(v) and kindOfCell(v) == cellArray:
    "array"
  elif isCell(v) and kindOfCell(v) == cellObject:
    "object"
  elif isCell(v) and kindOfCell(v) == cellFunction:
    "function"
  else:
    "value"

proc addProc*(script: Script, module: Module, name: string,
    params: seq[TempParamDef] = @[], returnTy: TypeKind,
    impl: ForeignProc, exportSym: bool = true): Sym {.discardable.} =
  ## Friendly overload: register a foreign proc
  ## (`proc (rt: Runtime, args: StackView, argc: int): Value`).
  ## Same-name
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
  let groupKey = normName(name) & "/" & $params.len
  if script.friendlyGroups.hasKey(groupKey):
    script.friendlyGroups[groupKey].add(
      FriendlyOverload(kinds: kinds, impl: impl))
    let tramp = script.friendlyGroups[groupKey][0].hostImpl
    if tramp != nil:
      return addProc(script, module, name, params, returnTy, tramp, exportSym)
    let noImpl: HostProcImpl = nil
    return addProc(script, module, name, params, returnTy, noImpl, exportSym)
  script.friendlyGroups[groupKey] = @[FriendlyOverload(kinds: kinds, impl: impl)]
  let scr = script
  let key = groupKey
  let trampoline: HostProcImpl =
    proc (rtPtr: pointer, args: ptr UncheckedArray[Value],
        argc: int32, outValue: ptr Value): cint {.closure.} =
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
        outValue[] = group[best].impl(cast[Runtime](rtPtr),
          cast[StackView](args), int(argc))
        1
      except CatchableError as e:
        # Convert to a catchable script throw carrying the message
        # (legacy foreign-proc semantics): script try handlers see
        # the string; uncaught, `interpret` re-raises it. Defects
        # are not caught here and propagate as-is.
        outValue[] = hostStringValue(cast[Runtime](rtPtr), e.msg)
        hostCallThrow
  script.friendlyGroups[groupKey][0].hostImpl = trampoline
  addProc(script, module, name, params, returnTy, trampoline, exportSym)

macro bindFn*(script, module, nameLit: untyped; fn: untyped): untyped =
  ## Bind a Nim proc literal to `module` on `script` as a
  ## script-callable host function, inferring param/return kinds
  ## from the Nim signature. Supported types: `string`, `int`,
  ## `int64`, `float64`, `bool`, and raw `Value` params; no result
  ## type (or `void`) maps to a void return. The generated foreign
  ## proc enforces exact arity and strict argument kinds (mismatches
  ## raise `CatchableError`, which the friendly trampoline converts
  ## to a catchable script throw) and converts the result (`string`
  ## results are built with the runtime, scalars via `initValue`).
  ## Same-name bindings group as overloads (see the `addProc`
  ## friendly overload), dispatching by runtime argument kinds.
  ## Default parameter values are not supported yet.
  if nameLit.kind != nnkStrLit:
    error("bindFn expects a string literal name", nameLit)
  let fname = nameLit.strVal
  if fn.kind != nnkLambda:
    error("bindFn expects a proc literal", fn)
  var formal: NimNode = nil
  for child in fn:
    if child.kind == nnkFormalParams:
      formal = child
      break
  if formal == nil:
    error("bindFn: could not read proc signature", fn)

  # Create the wrapper proc first so its (gensym'd) parameter idents
  # can be reused in the manually built body below.
  var fp = quote do:
    proc (rt: Runtime, args: StackView, argc: int): Value {.closure.} =
      discard
  var fpFormal: NimNode = nil
  for child in fp:
    if child.kind == nnkFormalParams:
      fpFormal = child
      break
  let rtIdent = fpFormal[1][0]
  let argsIdent = fpFormal[2][0]
  let argcIdent = fpFormal[3][0]

  proc amp(a, b: NimNode): NimNode =
    nnkInfix.newTree(newIdentNode("&"), a, b)

  proc argsAt(i: int): NimNode =
    newTree(nnkBracketExpr, argsIdent, newLit(i))

  proc raiseBind(msg: NimNode): NimNode =
    newTree(nnkRaiseStmt,
      newCall("newException", newIdentNode("CatchableError"), msg))

  proc ifNot(cond, stmt: NimNode): NimNode =
    nnkIfStmt.newTree(nnkElifBranch.newTree(
      nnkPrefix.newTree(newIdentNode("not"), cond), newStmtList(stmt)))

  proc kindOfType(n: NimNode): tuple[tty: string, want: string] =
    if n.kind == nnkEmpty:
      return ("ttyVoid", "")
    if n.kind != nnkIdent:
      error("bindFn: unsupported type expression (plain type names only)", n)
    case n.strVal
    of "string": ("ttyString", "string")
    of "int", "int64": ("ttyInt", "integer")
    of "float64", "float": ("ttyFloat", "number")
    of "bool": ("ttyBool", "boolean")
    of "Value": ("ttyAny", "")
    else: error("bindFn: unsupported type " & n.strVal, n)

  let retType = formal[0]
  let retInfo = kindOfType(retType)
  let arity = formal.len - 1
  let body = newStmtList()

  # Exact-arity check (wrapper-identical message shape).
  let arityMsg = amp(
    newStrLitNode(fname & ": expected " & $arity & " argument(s), got "),
    nnkPrefix.newTree(newIdentNode("$"), argcIdent))
  body.add(ifNot(
    nnkInfix.newTree(newIdentNode("=="), argcIdent, newLit(arity)),
    raiseBind(arityMsg)))

  var defs = newNimNode(nnkBracket)
  var callArgs: seq[NimNode] = @[]
  for i in 1 ..< formal.len:
    let defsNode = formal[i]
    if defsNode.kind != nnkIdentDefs or defsNode.len < 3 or
        defsNode.len > 3 or defsNode[0].kind != nnkIdent:
      error("bindFn: parameters must be single named params", defsNode)
    if defsNode[2].kind != nnkEmpty:
      error("bindFn: default parameter values are not supported yet",
        defsNode)
    let pname = defsNode[0].strVal
    if pname in ["rt", "args", "argc", "f", "res"] or
        pname.startsWith("chk"):
      error("bindFn: reserved parameter name " & pname, defsNode)
    let typeNode = defsNode[1]
    let info = kindOfType(typeNode)
    defs.add(newCall("paramDef", newStrLitNode(pname),
      newIdentNode(info.tty)))
    let pIdent = newIdentNode(pname)
    let argExpr = argsAt(i - 1)
    proc mismatch(want: string): NimNode =
      let msg = amp(amp(
        newStrLitNode(fname & ": type mismatch parameter: `" & pname &
          "`. Got `"),
        newCall("foreignKindName", argsAt(i - 1))),
        newStrLitNode("`, expected `" & want & "`"))
      raiseBind(msg)
    case info.tty
    of "ttyString":
      let cond = nnkInfix.newTree(newIdentNode("and"),
        newCall("isCell", argExpr),
        nnkInfix.newTree(newIdentNode("=="),
          newCall("kindOfCell", argsAt(i - 1)),
          newIdentNode("cellString")))
      body.add(ifNot(cond, mismatch(info.want)))
      body.add(newLetStmt(pIdent, newCall("stringVal", argsAt(i - 1))))
    of "ttyInt", "ttyFloat", "ttyBool":
      let chkIdent = newIdentNode("chk" & $(i - 1))
      let (helper, field) = case info.tty
        of "ttyInt": ("tryIntVal", "i")
        of "ttyFloat": ("tryFloatVal", "f")
        else: ("tryBoolVal", "b")
      body.add(newLetStmt(chkIdent, newCall(helper, argsAt(i - 1))))
      body.add(ifNot(nnkDotExpr.newTree(chkIdent, newIdentNode("ok")),
        mismatch(info.want)))
      var valueExpr = nnkDotExpr.newTree(chkIdent, newIdentNode(field))
      if typeNode.kind == nnkIdent and typeNode.strVal == "int":
        valueExpr = newCall("int", valueExpr)
      body.add(newLetStmt(pIdent, valueExpr))
    else: # ttyAny: raw Value passthrough
      body.add(newLetStmt(pIdent, argsAt(i - 1)))
    callArgs.add(newIdentNode(pname))

  let fIdent = genSym(nskLet, "f")
  let callExpr = newCall(fIdent, callArgs)
  case retInfo.tty
  of "ttyVoid":
    body.add(callExpr)
    body.add(newCall("emptyValue"))
  of "ttyString":
    body.add(newLetStmt(newIdentNode("res"), callExpr))
    body.add(newCall("hostStringValue", rtIdent,
      newIdentNode("res")))
  of "ttyInt", "ttyFloat", "ttyBool":
    body.add(newLetStmt(newIdentNode("res"), callExpr))
    body.add(newCall("initValue", newIdentNode("res")))
  else: # ttyAny
    body.add(newLetStmt(newIdentNode("res"), callExpr))
    body.add(newIdentNode("res"))

  fp[^1] = body

  result = newStmtList()
  result.add(newLetStmt(fIdent, fn))
  let defsSeq = nnkPrefix.newTree(newIdentNode("@"), defs)
  result.add(newCall("addProc", script, module, newStrLitNode(fname),
    defsSeq, newIdentNode(retInfo.tty), fp))

## Declare a module global whose value the host supplies at runtime (no load-time initializer is queued).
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
  result.varSet = true # host supplies the value before module init runs
  discard module.addVariable(result, name)

## Register a host variable with a `ConstDesc` initial value (applied before module init); `varKind` defaults to immutable `skConst`.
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
  result.varSet = true # host initializer is applied before module init
  if val.kind == ckBits:
    result.varConstValue = fromBits(val.bits)
    result.varHasConstValue = true
  discard module.addVariable(result, name)
  script.hostVars.add(HostVarInit(
    moduleId: module.id,
    slot: slot,
    value: val))

## Register a host variable with a primitive `Value` initial value (see the `ConstDesc` overload).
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
