# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Shared code-generator state/types for both backends: the
## `CodeGen` base type (extended by `StackCodeGen` /
## `RegisterCodeGen` in the backend modules; the register
## temp-allocator state lives on the subtype), flow-block and
## context types, and stdlib-loader types. Backend modules
## (`stack/codegen.nim`, `register/codegen.nim`) import and
## re-export this module; emission stays per-backend.

import std/[options, tables, strutils, sequtils, hashes, json, os, macros]
import pkg/voodoo/extensibles
import ./[ast, chunk, sym, resolver, policy, manager, errors, value]

macro codegen*(theProc: untyped): untyped =
  # Wrap ``theProc``'s body in a call to ``genGuard``.
  theProc.params.insert(1,
    newIdentDefs(ident"gen", ident"CodeGen"))
  if theProc[6].kind != nnkEmpty:
    theProc[6] = newCall("genGuard", theProc[6])
  result = theProc

type
  ContextAllocator* {.acyclic.} = ref object
    # A context allocator. shared between codegen instances
    occupied*: seq[Context]
      # a list of occupied contexts. this is used to allocate and free contexts.

  FlowBlockKind* = enum
    # the kind of flow block. this is used to determine how
    # breaks and continues should work in the current block
    fbLoopOuter  # outer loop flow block, used by ``break``
    fbLoopIter   # iteration loop flow block, used by ``continue``

  FlowBlock* {.acyclic.} = ref object
    # a flow block. this is used to handle control flow for
    # loops and other flow control structures. it keeps track of any breaks
    kind*: FlowBlockKind
      # the kind of flow block
    breaks*: seq[int]
      # a list of the positions of any breaks in this flow block
    bottomScope*: int
      # the index of the scope at which this flow block was created
    context*: Context
      # the context of the flow block. this is used to determine if a break or

  GenKind* = enum
    # the kind of code generator. this is used to
    # determine how certain nodes are
    gkToplevel
    gkProc
    gkBlockProc
    gkIterator
    gkCoroutine
    gkHtmlNest

  CodeGenCache* = object
    ## A cache for code generation. This is used to store
    ## the ASTs of included files, so that they don't need
    ## to be re-parsed every time they're included
    cachedAst*: Table[string, Ast]

  ParserCallback* = proc(astProgram: var Ast, path: string, resolver: FileResolver)
    ## Used to parse custom nodes during code generation.

  ExprKind* = enum
    ## Ownership of `CodeGen.exprReg` after a `genExpr` call.
    erkNone   ## void/no value (exprReg invalid)
    erkLocal  ## a local var slot: read-only reference, never freed
    erkTemp   ## allocator temp: caller frees after consuming

  CodeGen* {.acyclic.} = ref object of RootObj
    ## a code generator for a module or proc.
    includeBasePath*: Option[string]
      ## the base path for including partials
    script*: Script
      # the script all procs go into
    module*: Module
      ## the global scope for this code generator. this is where all
      ## global variables and procs are declared
    chunk*: Chunk
      # the chunk of code we're generating into. this is used to
      # emit bytecode instructions
    scopes*: seq[Scope]
      # a stack of scopes. this is used to handle variable declarations and lookups
    flowBlocks*: seq[FlowBlock]
      # a stack of flow blocks. this is used to handle control
      # flow for loops and other flow control structures
    ctxAllocator*: ContextAllocator
    context*: Context
      # the codegen's scope context. this is used to achieve \
      # scope hygiene with iterators
    case kind*: GenKind          # what this generator generates
    of gkToplevel, gkHtmlNest: discard
    of gkProc, gkBlockProc:
      procReturnTy*: Sym         # the proc's return type
    of gkIterator:
      iter*: Sym                 # the symbol representing the iterator
      iterForBody*: Node         # the for loop's body
      iterForVar*: Node          # the for loop variable's name
      iterForCtx*: Context       # the for loop's context
    of gkCoroutine:
      coroReturnTy*: Sym         # the coroutine's return type
      coroYieldTy*: Sym          # the coroutine's yield type
    resolver*: FileResolver
      ## the file resolver used for resolving imports and includes. This is shared
      ## between codegen instances to maintain a consistent cache of resolved files.
    manager*: ModuleManager
      ## shared module manager (hash-keyed LRU + flysystem). Replaces Packager.
    parserCallback*: ParserCallback
      ## a callback used to parse custom nodes
    stdlibs*: StandardLibrary
    stdlibLoader*: StdlibLoader
      ## optional lazy stdlib provider, consulted when `import "std/<name>"`
      ## is not found in `stdlibs`. Lets hosts (e.g. dfkup) load stdlib
      ## modules on demand (dynamic libraries). Return nil when the stdlib
      ## cannot be provided; genImport then reports ErrImportError as before.
    triggerFromPath*: Option[string]
    allowExprResult*: bool
      # Whether to allow expressions to produce a value in
      # statement position. This is used for the REPL or embedding codegen in other tools
    counter*: uint16
      # a counter used for generating unique labels and symbols. this is used to
      # avoid name collisions when generating code for things like loops and if statements
    policy*: CompilationPolicy
      ## Compilation policy controlling which features are allowed
    when defined(features.vancode.gradualTypes):
      strictTypes*: bool = true
      ## Gradual typing switch (mixed builds only). When false, the
      ## type checker degrades: unknown names resolve to `any` and
      ## type mismatches coerce instead of raising. Typed-only builds
      ## (flag absent) always check.
      caseSensitive*: bool = false
      ## Case-sensitive symbol names (mixed builds only). JS-like
      ## frontends set this so `maxValue` survives validation with
      ## its spelling (otherwise names mangle to first-letter case
      ## and the emitted code breaks). Typed-only builds keep today's
      ## case-insensitive behavior.
    fwdDecl*: seq[Node]
    # instantiationCache: Table[Hash, Sym]
    # --- register backend state (this fork only) ---
    regUsed*: seq[bool]
      ## Frame-slot occupancy for the temp allocator: slot indexes
      ## >= regBase are temps; locals always sit below regBase.
    regLocalsHigh*: int
      ## Highest local slot count ever declared in this proc (temps start
      ## at max(varCount, regLocalsHigh) so a live temp never collides
      ## with a local declared later in an outer scope).
    exprReg*: int = -1
      ## Register holding the most recent expression result
      ## (`erkLocal` = a var slot, read by reference; `erkTemp` = an
      ## allocator-owned temp the caller must free after consuming).
    exprKind*: ExprKind = erkNone
    stmtResultReg*: int = -1
      ## REPL completion register: last expression-statement result at
      ## toplevel (feeds `opcRHalt`); temps held here are never freed.
    pendingArgs*: seq[int]
      ## Argument registers handed to `callProc` by its caller, with
      ## ownership flags in `pendingArgTemps` (parallel seq).
    pendingArgTemps*: seq[bool]

  ModuleLibrary* = proc(script: Script, systemModule: Module): Module {.closure.}
    # a procedure where we can add FFI procs and types to a module.
    # Closure-capable so hosts can return stateful lazy factories
    # (e.g. dynamic-library loaders); plain non-capturing procs still fit.
   
  StandardLibrary* = TableRef[string, ModuleLibrary]
    # a table of standard library modules

  StdlibLoader* = proc(name: string): ModuleLibrary {.closure.}
    # optional lazy stdlib provider consulted on `std/` import miss.
    # Return nil when the stdlib cannot be provided.

# ---------------------------------------------------------------------------
# Shared helpers (identical in both backends).

var globalTypeCounter* {.global.}: int = 0

var codegenCache* = CodeGenCache()

var vanCodeStmtNodeKinds*: seq[NodeKind] = @[nkFor, nkWhile, nkIf, nkBlock]

var classInterfaceMembers* = initTable[string, OrderedTable[string, Sym]]()

var awaitCounter = 0

proc registerMember*(typeName, fieldName: string, fieldSym: Sym) =
  if not classInterfaceMembers.hasKey(typeName):
    classInterfaceMembers[typeName] = initOrderedTable[string, Sym]()
  classInterfaceMembers[typeName][fieldName] = fieldSym

proc hasMember*(typeName, fieldName: string): bool =
  classInterfaceMembers.hasKey(typeName) and classInterfaceMembers[typeName].hasKey(fieldName)

proc getMember*(typeName, fieldName: string): Sym =
  if hasMember(typeName, fieldName):
    result = classInterfaceMembers[typeName][fieldName]

proc count*(gen: CodeGen): uint =
  ## Get the current value of the codegen's counter, and increment it.
  result = gen.counter
  inc(gen.counter)

proc error*(node: Node, msg: string) =
  ## Raise a compile error on the given node.
  raise (ref CodeGenError)(
          # file: node.file,
          ln: node.ln,
          col: node.col,
          msg: ErrorFmt % ["", $node.ln, $node.col, msg]
        )

template checkTypes*(gen: CodeGen): bool =
  ## Gradual-typing gate: true when static type errors must raise.
  ## In mixed builds (`-d:features.vancode.gradualTypes`) this reads the
  ## per-generator `strictTypes` switch; in typed-only builds the
  ## field doesn't exist and this folds to constant `true`, so
  ## other languages pay nothing for the untyped path.
  when defined(features.vancode.gradualTypes):
    gen.strictTypes
  else:
    true

template normName*(gen: CodeGen, s: string): string =
  ## Canonical symbol-name form: tim-like languages are case-insensitive
  ## (first letter kept, rest lowered); case-sensitive frontends (JS)
  ## keep the spelling. Folds to today's expression in typed-only builds.
  when defined(features.vancode.gradualTypes):
    if gen.caseSensitive: s
    else: lowerName(s)
  else:
    lowerName(s)

template normLower*(gen: CodeGen, s: string): string =
  ## Fully-lowered variant of `normName` (for forward-declaration keys).
  when defined(features.vancode.gradualTypes):
    if gen.caseSensitive: s
    else: s.toLowerAscii()
  else:
    s.toLowerAscii()

template sensitive*(gen: CodeGen): bool =
  ## True when symbol names keep their spelling (case-sensitive
  ## frontend). Folds to constant `false` in typed-only builds.
  when defined(features.vancode.gradualTypes):
    gen.caseSensitive
  else:
    false

when not defined(wasm):
  import std/terminal

proc warn*(node: Node, msg: string) =
  # Output a warning message on the given node.
  when not defined(wasm):
    stdout.styledWriteLine(fgYellow, styleBright, "Warning ",
        resetStyle, fgDefault, ErrorFmt % ["", $node.ln, $node.col, msg])
  else:
    discard

proc allocCtx*(allocator: ContextAllocator): Context =
  ## Allocate a new context
  while result in allocator.occupied:
    result = Context(result.int + 1)
  allocator.occupied.add(result)

proc freeCtx*(allocator: ContextAllocator, ctx: Context) =
  ## Free a context
  let index = allocator.occupied.find(ctx)
  assert index != -1, "freeCtx called on a context more than one time"
  allocator.occupied.del(index)

template genGuard*(body) =
  # Wraps ``body`` in a "guard" used for code generation. The guard sets the
  # line* information in the target chunk. This is a helper used by {.codegen.}.
  when declared(node):
    let
      oldFile = gen.chunk.file
      oldLn = gen.chunk.ln
      oldCol = gen.chunk.col
    # gen.chunk.file = node.file
    gen.chunk.ln = node.ln
    gen.chunk.col = node.col
  body
  when declared(node):
    gen.chunk.file = oldFile
    gen.chunk.ln = oldLn
    gen.chunk.col = oldCol

proc varCount*(scope: Scope): int =
  # Count the number of variables in a scope.
  len(scope.variables)

proc currentScope*(gen: CodeGen): Scope =
  # Returns the current scope.
  result = gen.scopes[^1]

proc pushScope*(gen: CodeGen) =
  # Push a new scope.
  gen.scopes.add(Scope(context: gen.context))

proc scope*(gen: CodeGen, index: int): Scope =
  ## Gets the local scope at level ``index``.
  ## This treats -1 as the global scope.
  result =
    if index == -1: gen.module # returns the global scope
    else: gen.scopes[index] # returns the local scope at index

proc addSym*(gen: CodeGen, sym: Sym,
        lookupName: Node = nil, scopeOffset = 0) =
  ## Add a symbol to a scope. If ``name.len != 0``, ``$name`` is used as the
  ## symbol's lookup name instead of ``$sym.name``.
  let name: Node =
    if lookupName != nil: lookupName
    else: sym.name
  if gen.scopes.len > 0:
    # local sym
    if not gen.scope(gen.scopes.high - scopeOffset).add(sym, name):
      name.error(ErrLocalRedeclaration % [$name])
  else:
    # global sym
    if not gen.module.add(sym, name):
      name.error(ErrGlobalRedeclaration % [$name])

proc newProc*(script: Script, name, impl: Node,
        params: seq[ProcParam], returnTy: Sym,
        kind: ProcKind, exported = false,
        genKind: GenKind = gkToplevel,
        caseSensitive = false): (Sym, Proc) =
  ## Creates a procedure for the given script. Returns its symbol and Proc
  ## object. This does not add the procedure to the script!
  ## `caseSensitive` keeps the declared spelling (JS-like frontends);
  ## otherwise names mangle to first-letter case as before.
  var
    exported = exported
    identName: Node
  if name.kind == nkIdent:
    # when name is nkIdent we create a named proc
    identName = name
  elif name.kind == nkEmpty:
    # when name is nkEmpty we create an anonymous proc
    identName = ast.newNode(nkIdent)
    identName.ident = "anonymous:" & $script.procs.len
  else:
    # when name is a postfix node, we create a named proc
    # and mark it as exported if the marker is `*` (other markers,
    # e.g. `generator` from JS-like frontends, only wrap the name)
    exported = name.kind == nkPostfix and name[0].kind == nkIdent and name[0].ident == "*"
    assert name.kind == nkPostfix, "Invalid postfix node for function identifier"
    identName = name[1] # returns the function ident name

  if identName.ident.len > 0 and not caseSensitive:
    identName.ident = lowerName(identName.ident)
  
  if genKind != gkToplevel and exported:
    # if the proc is not a top-level proc, it cannot be exported
    identName.error(ErrExportOnlyTopLevel)
  let
    id = script.procs.len.uint16
    hasReturnType =
      if returnTy.kind == skType:
        returnTy.tyKind != ttyVoid
      else:
        returnTy.kind == skGenericParam
    theProc =
      Proc(
        name: identName.ident, kind: kind,
        paramCount: params.len,
        hasResult: hasReturnType,
        jitReturnBool: returnTy.kind == skType and returnTy.tyKind == ttyBool,
        jitReturnFloat: returnTy.kind == skType and returnTy.tyKind == ttyFloat,
        jitReturnString: returnTy.kind == skType and returnTy.tyKind == ttyString,
        jitReturnRef: returnTy.kind == skType and returnTy.tyKind notin
          {ttyVoid, ttyBool, ttyString, ttyInt, ttyFloat}
      )
    sym = newSym(skProc, identName, impl)
  # Assign the final procId here (callers repeat the same value when they
  # append): the JIT param-kind table registered below keys on it, so it
  # must be set before registration, not after.
  theProc.procId = id.int
  var paramKinds = newSeq[int32](params.len)
  for i, p in params:
    paramKinds[i] =
      if p.ty != nil and p.ty.kind == skType:
        case p.ty.tyKind
        of ttyInt: tyInt.int32
        of ttyBool: tyBool.int32
        of ttyFloat: tyFloat.int32
        else: tyAny.int32
      else:
        tyAny.int32
  setProcParamKinds(theProc, paramKinds)
  sym.procId = id
  sym.src = some(script.mainChunk.file)
  sym.procParams = params
  sym.procReturnTy = returnTy
  sym.procExport = exported
  result = (sym, theProc)

const currentContext = Context(high(uint16))

proc pushFlowBlock*(gen: CodeGen, kind: FlowBlockKind,
                   context = currentContext) =
  # Push a new flow block. This creates a new scope for the flow block.
  let fblock = FlowBlock(kind: kind, bottomScope: gen.scopes.len)
  if context == currentContext:
    fblock.context = gen.context
  else:
    fblock.context = context
  gen.flowBlocks.add(fblock)
  gen.pushScope()

proc findFlowBlock*(gen: CodeGen, kinds: set[FlowBlockKind]): FlowBlock =
  # Find the topmost flow block, with the given kind, and defined in the same
  # context as ``gen``'s current context.
  # Returns ``nil`` if a matching flow block can't be found.
  for i in countdown(gen.flowBlocks.len - 1, 0):
    let fblock = gen.flowBlocks[i]
    if fblock.context == gen.context and fblock.kind in kinds:
      return fblock

template sameScope*(): untyped =
  (gen.scopes[i].context == gen.context or gen.scopes[i].context == gen.iterForCtx)

proc hasOwnType*(gen: CodeGen, id: string): bool =
  ## Whether ``id`` names a type declared in this module or an enclosing local
  ## scope, as opposed to one that only an import can supply.
  if gen.scopes.len > 0:
    for i in countdown(gen.scopes.high, 0):
      if sameScope() and id in gen.scopes[i].typeDefs:
        return true
  id in gen.module.typeDefs

proc typeLookup*(gen: CodeGen, id: string): Sym =
  # Look up the symbol with the given `name`.
  #
  # Order matters: innermost scope, then this module's own declarations, then
  # import layers. A file that declares `Veg` must get its own `Veg` even when
  # it also imports a module with a `Veg`, which the old flat table could not
  # guarantee since whichever module loaded first claimed the name.
  if gen.scopes.len > 0:
    for i in countdown(gen.scopes.high, 0):
      if sameScope() and id in gen.scopes[i].typeDefs:
        return gen.scopes[i].typeDefs[id]

  # this module's own declarations win over anything imported
  if id in gen.module.typeDefs:
    return gen.module.typeDefs[id]

  # then imports, in import order
  for layer in gen.module.importedTypes:
    if id in layer.types:
      return layer.types[id]

proc unwrapBaseIdent*(n: Node): Node =
  # Extract left-most identifier from nested bracket/dot expressions
  var cur = n
  while cur != nil:
    case cur.kind
    of nkIdent:
      return cur
    of nkBracket, nkDot:
      if cur.len == 0: return nil
      cur = cur[0]
    else:
      return nil

proc lookupQualifiedType*(gen: CodeGen, symName: Node): Sym =
  # Resolve `alias.Type`, where `alias` came from `import "x" as alias`.
  #
  # This is the escape hatch for a name that genuinely exists in two imported
  # files: without it, two same-named types from two imports make the bare name
  # permanently ambiguous with no way to say which one is meant.
  if symName.kind != nkDot: return nil
  if symName.len < 2: return nil
  let (aliasNode, nameNode) = (symName[0], symName[1])
  if aliasNode.kind != nkIdent or nameNode.kind != nkIdent: return nil
  if not gen.module.importAlias(gen.normName(aliasNode.ident)): return nil
  gen.module.importedTypeByAlias(gen.normName(aliasNode.ident),
                                 gen.normName(nameNode.ident))

proc lookupAliasModule*(gen: CodeGen, aliasNode: Node): Module =
  ## The imported module bound to `import "x" as alias`, or nil.
  ## A real variable with the same name shadows the alias, so callers
  ## must check `varLookup` first and only use this when no value
  ## binding exists.
  if aliasNode == nil or aliasNode.kind != nkIdent: return nil
  let alias = gen.normName(aliasNode.ident)
  if not gen.module.importAlias(alias): return nil
  var path = ""
  for layer in gen.module.importedTypes:
    if layer.alias == alias:
      path = layer.path
      break
  if path.len == 0: return nil
  if path in gen.module.modules:
    return gen.module.modules[path]
  nil

proc lookupAliasProc*(gen: CodeGen, aliasNode, procNameNode: Node): Sym =
  ## A proc exported by the module bound to `alias`, or nil.
  ## Handles overload choices: returns the skChoice aggregating them,
  ## so callers resolve via `findOverload` as usual.
  if procNameNode == nil or procNameNode.kind != nkIdent: return nil
  let imporMod = gen.lookupAliasModule(aliasNode)
  if imporMod == nil: return nil
  let pname = gen.normName(procNameNode.ident)
  if pname in imporMod.functions:
    return imporMod.functions[pname]
  if pname in imporMod.exportFunctions:
    return imporMod.exportFunctions[pname]
  # Tables are keyed by canonical ident, but be lenient: linear scan
  # covers any frontend that stored the raw spelling.
  for k, v in imporMod.functions:
    if gen.normName(k) == pname: return v
  for k, v in imporMod.exportFunctions:
    if gen.normName(k) == pname: return v
  nil

proc lookupAliasVar*(gen: CodeGen, aliasNode, varNameNode: Node): Sym =
  ## A variable exported by the aliased module, or nil.
  if varNameNode == nil or varNameNode.kind != nkIdent: return nil
  let imporMod = gen.lookupAliasModule(aliasNode)
  if imporMod == nil: return nil
  let vname = gen.normName(varNameNode.ident)
  if vname in imporMod.variables:
    return imporMod.variables[vname]
  if vname in imporMod.exportVariables:
    return imporMod.exportVariables[vname]
  for k, v in imporMod.variables:
    if gen.normName(k) == vname: return v
  for k, v in imporMod.exportVariables:
    if gen.normName(k) == vname: return v
  nil

proc getDefaultSym*(gen: CodeGen, kind: NodeKind): Sym =
  ## Returns the default type for the given node kind.
  case kind
  of nkBool:   result = gen.module.sym"bool"
  of nkInt:    result = gen.module.sym"int"
  of nkFloat:  result = gen.module.sym"float"
  of nkString: result = gen.module.sym"string"
  of nkRegex:  result = gen.module.sym"string"
  of nkArray:  result = gen.module.sym"array"
  of nkNil:    result = gen.module.sym"nil"
  of nkObjectStorage: result = gen.module.sym"object"
  else: discard

proc findOverload*(sym: Sym, args: seq[Sym],
          errorNode: Node = nil, quiet = false): Sym {.codegen.} =
  ## Finds the correct overload for ``sym``, given the parameter types.
  case sym.kind:
  of skProc:
    # if we don't have multiple choices, we just
    # check if the param lists are compatible
    result =
      # todo
      # if sym.procType == ProcType.procTypeMacro:
      #   if sym.sameParams(args[0..^2]): sym
      #   else: nil
      # else:
      if sym.sameParams(args): sym
      else: nil
  of skIterator:
    # same as above, but for iterators
    result =
      if sym.sameParams(args): sym
      else: nil
  of skChoice:
    # otherwise, we find a matching overload by iterating through the list of
    # choices. this isn't the most efficient solution and can be optimized to use
    # a table for O(1) lookups, but time will tell if that's necessary.
    for choice in sym.choices:
      case choice.kind:
      of skProc:
        if choice.procType == ProcType.procTypeMacro:
          if choice.kind in skCallable and choice.sameParams(args[0..^2]):
            result = choice
            break
        else:
          if choice.kind in skCallable and choice.sameParams(args):
            result = choice
            break
      of skIterator:
        if choice.kind in skCallable and choice.sameParams(args):
          result = choice
          break
      else: discard
  else: discard

  # if we failed to find an appropriate overload,
  # we give a nice error message to the user
  if (errorNode != nil and result == nil) and quiet == false:
    if not gen.checkTypes:
      # gradual mode: no overload matched; fall back to the declared
      # proc (or first callable choice) best-effort instead of raising.
      case sym.kind
      of skProc, skIterator: result = sym
      of skChoice:
        for choice in sym.choices:
          if choice.kind in skCallable:
            result = choice
            break
      else: discard
  if (errorNode != nil and result == nil) and quiet == false:
    # <T, U, ...>
    var paramList = args.mapIt($it).join(", ")
    # possible overloads
    var overloadList: string
    let overloads =
      if sym.kind == skChoice: sym.choices
      else: @[sym]
    for overload in overloads:
      if overload.kind in skCallable:
        overloadList.add("\n  " & $overload)
    # the error
    errorNode.error(ErrTypeMismatchChoice % [paramList, overloadList])

proc awaitIdent*(name: Node): Node =
  ## A fresh lookup node for a generated `await` temporary.
  newIdent(name.ident)

proc genParam*(name: Node, ty: Sym, sym: Sym = nil, isMut, isOpt = false): ProcParam =
  (name, ty, sym, isMut, isOpt)

proc namedArgName*(arg: Node): string =
  ## Name of an `nkColon` named argument (`name=value`), else "".
  if arg.kind == nkColon and arg.len >= 2 and arg[0].kind == nkIdent:
    return arg[0].ident

proc paramNameList*(sym: Sym): seq[string] =
  ## Ordered parameter names of a callable symbol.
  if sym.kind == skProc:
    for p in sym.procParams:
      if p.name.kind == nkIdent:
        result.add(p.name.ident)
      elif p.name.kind == nkPostfix and p.name.len > 1 and p.name[1].kind == nkIdent:
        result.add(p.name[1].ident)
  elif sym.kind == skIterator:
    for p in sym.iterParams:
      if p.name.kind == nkIdent:
        result.add(p.name.ident)
      elif p.name.kind == nkPostfix and p.name.len > 1 and p.name[1].kind == nkIdent:
        result.add(p.name[1].ident)

proc matchNamedOverload*(sym: Sym, posCount: int, names: seq[string],
                          errorNode: Node = nil): Sym =
  ## Resolve the overload whose parameters cover all `names` and fit
  ## `posCount` positionals. Reports unknown names; returns nil when
  ## nothing matches.
  var cands: seq[Sym]
  if sym.kind in {skProc, skIterator}:
    cands = @[sym]
  elif sym.kind == skChoice:
    cands = sym.choices
  else:
    return nil
  # Single candidate: unknown names are reported precisely.
  if cands.len == 1 and cands[0].kind in {skProc, skIterator}:
    let pn = paramNameList(cands[0])
    for n in names:
      var found = false
      for p in pn:
        if p == n or lowerName(p) == lowerName(n):
          found = true
          break
      if not found:
        if errorNode != nil:
          errorNode.error("unknown parameter: " & n)
        return nil
  for c in cands:
    if c.kind notin {skProc, skIterator}:
      continue
    let pn = paramNameList(c)
    if posCount > pn.len:
      continue
    var ok = true
    for n in names:
      var found = false
      for p in pn:
        if p == n or lowerName(p) == lowerName(n):
          found = true
          break
      if not found:
        ok = false
        break
    if ok:
      return c
  return nil

proc defaultArgNode*(target: Sym, paramName: string): Node =
  ## Default value node for `paramName` from the proc's declaration, or nil.
  let impl = target.impl
  if impl == nil or impl.len < 3:
    return nil
  let fp = impl[2]
  if fp.kind != nkFormalParams:
    return nil
  for defs in fp[1..^1]:
    if defs.len < 3:
      continue
    for i in 0 .. defs.len - 3:
      var n = defs[i]
      if n.kind == nkPostfix and n.len > 1:
        n = n[1]
      if n.kind == nkIdent and
         (n.ident == paramName or lowerName(n.ident) == lowerName(paramName)):
        let d = defs[^1]
        if d.kind != nkEmpty:
          return d
        return nil
  return nil

macro astSupportForwardDecl*(program: Ast): bool =
  ## Compile-time check if the AST type supports forward declarations.
  ## Needed because `Ast` is extensible via `extendObject` and `forwardDecl`
  ## may or may not be present depending on which parser extensions are loaded.
  ##
  ## Usage:
  ##   when astSupportForwardDecl(program):
  ##     gen.fwdDecl = program.forwardDecl
  when compiles(Ast().forwardDecl):
    result = newLit(true)
  else:
    result = newLit(false)

proc hashIdentity*(id: string): Hash {.inline.} =
  let id = id[0] & id[1..^1].toLowerAscii
  hashIgnoreStyle(id, 1, id.high)

proc addIterator*(script: Script, module: Module, name: string) =
  ## Add a foreign iterator into the specified module.
  discard # todo
  ## Add a foreign iterator into the specified module.
  discard # todo


proc initCodeGenBase*(gen: CodeGen, ctxAllocator: ContextAllocator,
    manager: ModuleManager) =
  ## Shared half of the backend `initCodeGen` procs (context
  ## allocator + resolver wiring), replicating the original
  ## bodies exactly — including the nil-only allocator branch:
  ## a passed-in allocator leaves ctxAllocator/context at their
  ## defaults, as before.
  if ctxAllocator == nil:
    gen.ctxAllocator = ContextAllocator()
    gen.context = gen.ctxAllocator.allocCtx()
  gen.resolver = initResolver()
  if manager != nil:
    gen.resolver = manager.resolver

proc varLookup*(gen: CodeGen, id: string): Sym =
  # Look up the symbol with the given `name`.
  if gen.scopes.len > 0:
    for i in countdown(gen.scopes.high, 0):
      if sameScope() and id in gen.scopes[i].variables:
        return gen.scopes[i].variables[id]

  # try to find a global symbol if no local symbol was found
  if result == nil and id in gen.module.variables:
    return gen.module.variables[id]
