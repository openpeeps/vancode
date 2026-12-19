# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) iLiquid, 2019-2020
#     https://github.com/liquidev/
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Bytecode code generator for VanCode. Takes an AST produced by the parser and
## emits bytecode for the VM. Supports global and local variables, procedures
## (with parameters, return types, and exports), iterators, generic instantiation
## with type inference, object/array constructors, infix and prefix operators
## (built-in and proc-call fallback), control flow (for/while/if/block) with
## break/continue flow blocks, overload resolution, module imports, field access
## (get/set), compilation policy enforcement, and a standard library hook system.
## The codegen is modular and extensible via parser callbacks and the `codegen`
## macro for injecting line-information guards.

import std/[macros, options, os, hashes,
            sequtils, strutils, tables, json]

import ../[ast, chunk, errors, sym, value, resolver, policy, manager]
import pkg/voodoo/extensibles

var globalTypeCounter* {.global.}: int = 0

type
  ContextAllocator {.acyclic.} = ref object
    # A context allocator. shared between codegen instances
    occupied: seq[Context]
      # a list of occupied contexts. this is used to allocate and free contexts.

  FlowBlockKind = enum
    # the kind of flow block. this is used to determine how
    # breaks and continues should work in the current block
    fbLoopOuter  # outer loop flow block, used by ``break``
    fbLoopIter   # iteration loop flow block, used by ``continue``

  FlowBlock {.acyclic.} = ref object
    # a flow block. this is used to handle control flow for
    # loops and other flow control structures. it keeps track of any breaks
    kind: FlowBlockKind
      # the kind of flow block
    breaks: seq[int]
      # a list of the positions of any breaks in this flow block
    bottomScope: int
      # the index of the scope at which this flow block was created
    context: Context
      # the context of the flow block. this is used to determine if a break or

  GenKind = enum
    # the kind of code generator. this is used to
    # determine how certain nodes are
    gkToplevel
    gkProc
    gkBlockProc
    gkIterator
    gkCoroutine
    gkHtmlNest

  ExprKind = enum
    ## Ownership of `CodeGen.exprReg` after a `genExpr` call.
    erkNone   ## void/no value (exprReg invalid)
    erkLocal  ## a local var slot: read-only reference, never freed
    erkTemp   ## allocator temp: caller frees after consuming

  CodeGenCache* = object
    ## A cache for code generation. This is used to store
    ## the ASTs of included files, so that they don't need
    ## to be re-parsed every time they're included
    cachedAst*: Table[string, Ast]

  ParserCallback* = proc(astProgram: var Ast, path: string, resolver: FileResolver)
    ## Used to parse custom nodes during code generation.

  CodeGen* {.acyclic.} = ref object
    ## a code generator for a module or proc.
    includeBasePath: Option[string]
      ## the base path for including partials
    script: Script
      # the script all procs go into
    module*: Module
      ## the global scope for this code generator. this is where all
      ## global variables and procs are declared
    chunk: Chunk
      # the chunk of code we're generating into. this is used to
      # emit bytecode instructions
    scopes: seq[Scope]
      # a stack of scopes. this is used to handle variable declarations and lookups
    flowBlocks: seq[FlowBlock]
      # a stack of flow blocks. this is used to handle control
      # flow for loops and other flow control structures
    ctxAllocator: ContextAllocator
    context: Context
      # the codegen's scope context. this is used to achieve \
      # scope hygiene with iterators
    case kind: GenKind          # what this generator generates
    of gkToplevel, gkHtmlNest: discard
    of gkProc, gkBlockProc:
      procReturnTy: Sym         # the proc's return type
    of gkIterator:
      iter: Sym                 # the symbol representing the iterator
      iterForBody: Node         # the for loop's body
      iterForVar: Node          # the for loop variable's name
      iterForCtx: Context       # the for loop's context
    of gkCoroutine:
      coroReturnTy: Sym         # the coroutine's return type
      coroYieldTy: Sym          # the coroutine's yield type
    resolver*: FileResolver
      ## the file resolver used for resolving imports and includes. This is shared
      ## between codegen instances to maintain a consistent cache of resolved files.
    manager*: ModuleManager
      ## shared module manager (hash-keyed LRU + flysystem). Replaces Packager.
    parserCallback*: ParserCallback
      ## a callback used to parse custom nodes
    stdlibs: StandardLibrary
    stdlibLoader*: StdlibLoader
      ## optional lazy stdlib provider, consulted when `import "std/<name>"`
      ## is not found in `stdlibs`. Lets hosts (e.g. dfkup) load stdlib
      ## modules on demand (dynamic libraries). Return nil when the stdlib
      ## cannot be provided; genImport then reports ErrImportError as before.
    triggerFromPath: Option[string]
    allowExprResult*: bool
      # Whether to allow expressions to produce a value in
      # statement position. This is used for the REPL or embedding codegen in other tools
    counter: uint16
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
    fwdDecl: seq[Node]
    # instantiationCache: Table[Hash, Sym]
    # --- register backend state (this fork only) ---
    regUsed: seq[bool]
      ## Frame-slot occupancy for the temp allocator: slot indexes
      ## >= regBase are temps; locals always sit below regBase.
    regLocalsHigh: int
      ## Highest local slot count ever declared in this proc (temps start
      ## at max(varCount, regLocalsHigh) so a live temp never collides
      ## with a local declared later in an outer scope).
    exprReg: int = -1
      ## Register holding the most recent expression result
      ## (`erkLocal` = a var slot, read by reference; `erkTemp` = an
      ## allocator-owned temp the caller must free after consuming).
    exprKind: ExprKind = erkNone
    stmtResultReg: int = -1
      ## REPL completion register: last expression-statement result at
      ## toplevel (feeds `opcRHalt`); temps held here are never freed.
    pendingArgs: seq[int]
      ## Argument registers handed to `callProc` by its caller, with
      ## ownership flags in `pendingArgTemps` (parallel seq).
    pendingArgTemps: seq[bool]

  ModuleLibrary* = proc(script: Script, systemModule: Module): Module {.closure.}
    # a procedure where we can add FFI procs and types to a module.
    # Closure-capable so hosts can return stateful lazy factories
    # (e.g. dynamic-library loaders); plain non-capturing procs still fit.
   
  StandardLibrary* = TableRef[string, ModuleLibrary]
    # a table of standard library modules

  StdlibLoader* = proc(name: string): ModuleLibrary {.closure.}
    # optional lazy stdlib provider consulted on `std/` import miss.
    # Return nil when the stdlib cannot be provided.

var codegenCache* = CodeGenCache()
var vanCodeStmtNodeKinds*: seq[NodeKind] = @[nkFor, nkWhile, nkIf, nkBlock]

var classInterfaceMembers* = initTable[string, OrderedTable[string, Sym]]()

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
proc warn(node: Node, msg: string) =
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

proc initCodeGen*(script: Script, module: Module, chunk: Chunk,
        kind = gkToplevel, ctxAllocator: ContextAllocator = nil,
        manager: ModuleManager = nil,
        parserCallback: ParserCallback = nil,
        policy: CompilationPolicy = CompilationPolicy()): CodeGen =
  result = CodeGen(
    script: script,
    module: module,
    chunk: chunk,
    kind: kind,
    manager: manager,
    parserCallback: parserCallback,
    policy: policy,
  )
  # `strictTypes` defaults to true at the field level; callers wanting
  # untyped mode assign it post-construction (see `withStrictTypes`).
  if ctxAllocator == nil:
    result.ctxAllocator = ContextAllocator()
    result.context = result.ctxAllocator.allocCtx()
  result.resolver = initResolver()
  if manager != nil:
    result.resolver = manager.resolver

when defined(features.vancode.gradualTypes):
  proc withStrictTypes*(gen: CodeGen, v: bool): CodeGen {.discardable, inline.} =
    ## Chainable opt-out for untyped languages:
    ## `initCodeGen(...).withStrictTypes(false)`.
    gen.strictTypes = v
    gen

  proc withCaseSensitive*(gen: CodeGen, v: bool = true): CodeGen {.discardable, inline.} =
    ## Chainable opt-in for case-sensitive frontends (JS-like):
    ## `initCodeGen(...).withCaseSensitive()`.
    gen.caseSensitive = v
    gen

proc clone(gen: CodeGen, kind: GenKind): CodeGen =
  # Clone a code generator, using a different kind for the new one.
  result = CodeGen(
    script: gen.script, module: gen.module, chunk: gen.chunk,
    scopes: gen.scopes, flowBlocks: gen.flowBlocks,
    ctxAllocator: gen.ctxAllocator, context: gen.context,
    includeBasePath: gen.includeBasePath,
    resolver: gen.resolver, manager: gen.manager,
    parserCallback: gen.parserCallback, stdlibs: gen.stdlibs,
    policy: gen.policy, counter: gen.counter,
    triggerFromPath: gen.triggerFromPath,
    allowExprResult: gen.allowExprResult,
    # Register allocator state travels with the clone: iterator bodies
    # are inlined into the same chunk/frame (shared `scopes` above), so
    # temp occupancy must stay consistent across the clone boundary.
    regUsed: gen.regUsed, regLocalsHigh: gen.regLocalsHigh,
    exprReg: gen.exprReg, exprKind: gen.exprKind,
    stmtResultReg: gen.stmtResultReg,
    kind: kind)
  when defined(features.vancode.gradualTypes):
    result.strictTypes = gen.strictTypes
    result.caseSensitive = gen.caseSensitive

template genGuard(body) =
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

macro codegen(theProc: untyped): untyped =
  # Wrap ``theProc``'s body in a call to ``genGuard``.
  theProc.params.insert(1,
    newIdentDefs(ident"gen", ident"CodeGen"))
  if theProc[6].kind != nnkEmpty:
    theProc[6] = newCall("genGuard", theProc[6])
  result = theProc

#
# forward declarations
#
proc declareVar*(gen: CodeGen, name: Node, kind: SymKind,
              ty: Sym, isMagic = false, varExport = false): Sym {.discardable.}
proc varLookup(gen: CodeGen, id: string): Sym
proc pushDefault(gen: CodeGen, ty: Sym)
proc popVar(gen: CodeGen, name: Node)
proc lookup(gen: CodeGen, symName: Node, quiet = false): Sym
proc genScript*(program: Ast, includePath: Option[string], emitHalt: static bool = true) {.codegen.}
proc genExpr*(node: Node, varUnwrap = true): Sym {.codegen.}
proc genDynSetField(fieldName: string, value: Node): Sym {.codegen.}
proc genDynOp*(node: Node): Sym {.codegen.}
proc genPatOp*(node: Node): Sym {.codegen.}
proc genBlock*(node: Node, isStmt: bool): Sym {.codegen.}
proc genStmt*(node: Node) {.codegen.}
proc genAwait*(node: Node): Sym {.codegen.}
proc genThen*(node: Node): Sym {.codegen.}
proc genProc*(node: Node, isInstantiation = false): Sym {.codegen.}
proc genIterator*(node: Node, isInstantiation = false): Sym {.codegen.}
proc genObject*(node: Node, isInstantiation = false): Sym {.codegen.}
proc genObjectStorage*(node: Node, isInstantiation = false): Sym {.codegen.}
proc genArray*(node: Node, isInstantiation = false): Sym {.codegen.}
proc genTuple*(node: Node): Sym {.codegen.}
proc genGetField*(node: Node): Sym {.codegen.}
proc genTypeDef*(node: Node): Sym {.codegen.}
proc genFor*(node: Node) {.codegen.}
proc procCall*(node: Node, procSym: Sym): Sym {.codegen.}

injectCodeAt("CodeGenForwardDecl")

let callBuiltinEcho = ast.newCall(ast.newIdent"echo")
  # some cached nodes for codegen optimizations

proc varCount(scope: Scope): int =
  # Count the number of variables in a scope.
  len(scope.variables)

proc varCount(gen: CodeGen, bottom = 0): int =
  # Count the number of variables in all of the codegen's scopes.
  for scope in gen.scopes[bottom..^1]:
    result += scope.varCount

proc currentScope(gen: CodeGen): Scope =
  # Returns the current scope.
  result = gen.scopes[^1]

proc pushScope(gen: CodeGen) =
  # Push a new scope.
  gen.scopes.add(Scope(context: gen.context))

proc popScope(gen: CodeGen) =
  # Pop the top scope, discarding its variables. Register backend: no
  # instructions (locals are frame slots; forgetting the names is enough.
  # Temp occupancy is untouched: a block-value result temp allocated
  # inside the scope may still be live in the caller).
  discard gen.scopes.pop()

# --- register allocation -------------------------------------------------
# Convention: after every genExpr, the result lives in `gen.exprReg` with
# ownership `gen.exprKind`. Temps come from a free-slot allocator over
# frame slots >= regBase(gen); `freeTemp` releases a slot for reuse.
# Callers that hold an expr across a nested genExpr must save
# (exprReg, exprKind) into locals first.

proc regBase(gen: CodeGen): int =
  ## First temp slot: above every local declared so far in this proc.
  max(gen.varCount(), gen.regLocalsHigh)

proc allocTemp(gen: CodeGen): int =
  ## Allocate one temp register (lowest free slot at or above regBase).
  let baseR = gen.regBase()
  result = baseR
  while result < gen.regUsed.len and gen.regUsed[result]:
    inc(result)
  if result >= gen.regUsed.len:
    gen.regUsed.setLen(result + 1)
  gen.regUsed[result] = true

proc allocBlock(gen: CodeGen, n: int): int =
  ## Allocate `n` consecutive temp registers (call args, constructors).
  if n <= 0:
    result = gen.regBase()
    return
  let baseR = gen.regBase()
  var i = baseR
  while true:
    var run = 0
    while run < n and (i + run >= gen.regUsed.len or
                       not gen.regUsed[i + run]):
      inc(run)
    if run >= n: break
    i += run + 1
  result = i
  if i + n > gen.regUsed.len:
    gen.regUsed.setLen(i + n)
  for j in i..<i + n:
    gen.regUsed[j] = true

proc allocBlockTop(gen: CodeGen, n: int): int =
  ## Allocate `n` consecutive registers ABOVE every live slot
  ## (call/resume argument blocks). Unlike `allocBlock`, this
  ## never reuses a hole below a live temp: the callee frame
  ## window starts at the arg block and extends upward by the
  ## callee's frame size (unknown at this call site), so any
  ## live caller temp in that span would be overwritten.
  if n <= 0:
    result = gen.regBase()
    return
  var highest = gen.regBase() - 1
  for i in countdown(gen.regUsed.len - 1, gen.regBase()):
    if gen.regUsed[i]:
      highest = i
      break
  result = highest + 1
  if result + n > gen.regUsed.len:
    gen.regUsed.setLen(result + n)
  for j in result ..< result + n:
    gen.regUsed[j] = true

proc freeTemp(gen: CodeGen, r: int) =
  ## Release a temp register for reuse (locals are never freed).
  if r >= 0 and r < gen.regUsed.len and r >= gen.regBase():
    gen.regUsed[r] = false

proc setExpr(gen: CodeGen, reg: int, kind: ExprKind) =
  gen.exprReg = reg
  gen.exprKind = kind

proc clearExpr(gen: CodeGen) =
  gen.exprReg = -1
  gen.exprKind = erkNone

proc discardExpr(gen: CodeGen) =
  ## Drop the current expression result without emitting anything
  ## (the stack backend's `opcDiscard 1`): free its temp if owned.
  if gen.exprKind == erkTemp:
    gen.freeTemp(gen.exprReg)
  gen.clearExpr()

proc emitMove(gen: CodeGen, dstIn, srcIn: int) =
  ## Emit `dst := src` unless both are the same register. A negative
  ## source (valueless expression) emits nothing, mirroring the stack
  ## backend leaving the destination slot untouched on its garbage paths.
  let
    dst = max(dstIn, 0)
    src = srcIn
  if src >= 0 and dst != src:
    gen.chunk.emit(opcRMove)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(src.uint16)

proc moveExprTo(gen: CodeGen, dst: int) =
  ## Move the current expression result into `dst`, then release the
  ## source temp (unless the result already is `dst`).
  if gen.exprKind != erkNone and gen.exprReg >= 0:
    let src = gen.exprReg
    let wasTemp = gen.exprKind == erkTemp
    gen.emitMove(dst, src)
    if wasTemp and src != dst:
      gen.freeTemp(src)
  gen.clearExpr()

proc takeExpr(gen: CodeGen): tuple[reg: int, kind: ExprKind] =
  ## Save-and-clear the current expression result (operand capture).
  result = (gen.exprReg, gen.exprKind)
  gen.clearExpr()

proc freeTaken(gen: CodeGen, t: tuple[reg: int, kind: ExprKind]) =
  ## Release a captured operand temp (no-op for locals/none).
  if t.kind == erkTemp:
    gen.freeTemp(t.reg)

proc emitBinOp(gen: CodeGen, opc: Opcode,
               a, b: tuple[reg: int, kind: ExprKind]) =
  ## Emit `dst := a op b` (three-address). Dst reuses `a` when `a` is an
  ## owned temp; fluently frees operand temps and leaves the result as
  ## the current expression (owned temp).
  let dst = if a.kind == erkTemp: a.reg else: gen.allocTemp()
  gen.chunk.emit(opc)
  gen.chunk.emit(dst.uint16)
  gen.chunk.emit(a.reg.uint16)
  gen.chunk.emit(b.reg.uint16)
  if b.kind == erkTemp:
    gen.freeTemp(b.reg)
  gen.setExpr(dst, erkTemp)

proc emitUnaryOp(gen: CodeGen, opc: Opcode,
                 a: tuple[reg: int, kind: ExprKind]) =
  ## Emit `dst := op a`; dst reuses `a` when owned, else a fresh temp.
  let dst = if a.kind == erkTemp: a.reg else: gen.allocTemp()
  gen.chunk.emit(opc)
  gen.chunk.emit(dst.uint16)
  gen.chunk.emit(a.reg.uint16)
  gen.setExpr(dst, erkTemp)

proc emitJumpIf(gen: CodeGen, opc: Opcode, reg: int): int =
  ## Emit a conditional jump on register `reg`; returns the hole to patch
  ## with `patchHole` (same u16 distance algebra as the stack backend).
  gen.chunk.emit(opc)
  gen.chunk.emit(reg.uint16)
  result = gen.chunk.emitHole(2)

proc symHasResult*(ret: Sym): bool =
  ## Whether a proc with return type `ret` produces a value (mirrors
  ## `newProc`'s hasResult rule and the VM's `p.hasResult` gate).
  ret != nil and
    ((ret.kind == skType and ret.tyKind != ttyVoid) or
     ret.kind == skGenericParam)

proc genDefaultInto(gen: CodeGen, p: ProcParam, dst: int) =
  ## Generate one omitted-argument default into register `dst` (shared by
  ## direct and indirect call paths; the stack backend's default push).
  if p.implSym != nil and p.implSym.impl != nil:
    discard gen.genExpr(p.implSym.impl)
  else:
    # A `val`-carrying default whose type has no literal node form
    # (json, arrays) leaves implSym nil. pushDefault emits a typed
    # zero for those, which is right; the one case it cannot express
    # is a json default, where a null is the honest neutral.
    let ty = unwrapType(p.ty)
    if ty != nil and ty.kind == skType and ty.tyKind == ttyJson:
      let d = gen.allocTemp()
      gen.chunk.emit(opcRLoadJNil)
      gen.chunk.emit(d.uint16)
      gen.chunk.emit(uint16(tyJsonStorage))
      gen.setExpr(d, erkTemp)
    else:
      gen.pushDefault(ty)                 # fallback by type
  gen.moveExprTo(dst)

proc scope(gen: CodeGen, index: int): Scope =
  ## Gets the local scope at level ``index``.
  ## This treats -1 as the global scope.
  result =
    if index == -1: gen.module # returns the global scope
    else: gen.scopes[index] # returns the local scope at index

proc addSym(gen: CodeGen, sym: Sym,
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

proc pushFlowBlock(gen: CodeGen, kind: FlowBlockKind,
                   context = currentContext) =
  # Push a new flow block. This creates a new scope for the flow block.
  let fblock = FlowBlock(kind: kind, bottomScope: gen.scopes.len)
  if context == currentContext:
    fblock.context = gen.context
  else:
    fblock.context = context
  gen.flowBlocks.add(fblock)
  gen.pushScope()

proc breakFlowBlock(gen: CodeGen, fblock: FlowBlock) =
  # Break a code block: generate a jump past the block. Register backend:
  # no discard needed (locals are frame slots, temps belong to the
  # allocator and statement-level temps are already released).
  gen.chunk.emit(opcRJump)
  fblock.breaks.add(gen.chunk.emitHole(2))

proc popFlowBlock(gen: CodeGen) =
  ## Pop the topmost flow block, popping its scope and filling in any breaks.
  gen.popScope()
  for brk in gen.flowBlocks[^1].breaks:
    gen.chunk.patchHole(brk)
  discard gen.flowBlocks.pop()

proc findFlowBlock(gen: CodeGen, kinds: set[FlowBlockKind]): FlowBlock =
  # Find the topmost flow block, with the given kind, and defined in the same
  # context as ``gen``'s current context.
  # Returns ``nil`` if a matching flow block can't be found.
  for i in countdown(gen.flowBlocks.len - 1, 0):
    let fblock = gen.flowBlocks[i]
    if fblock.context == gen.context and fblock.kind in kinds:
      return fblock

proc declareVar*(gen: CodeGen, name: Node, kind: SymKind, ty: Sym,
                isMagic = false, varExport = false): Sym {.discardable.} =
  ## Declare a new variable with the given ``name``, of the given ``kind``, with
  ## the given type ``ty``.
  ## If ``isMagic == true``, this will disable some error checks related to
  ## magic variables (eg. shadowing ``result``).

  # check if the variable's name is not ``result`` when in a non-void proc
  if not isMagic and gen.kind == gkProc and gen.procReturnTy.tyKind != ttyVoid:
    if name.ident == "result": name.error(ErrShadowResult)

  # create the symbol for the variable
  assert kind in skVars, "Got " & $(kind) & " expected " & $(skVars)
  if not gen.sensitive:
    name.ident = lowerName(name.ident)
  if not gen.checkTypes and kind == skVar:
    # gradual mode: JS `var` hoisting merges redeclarations
    # (`n = 1; …; var n;`) instead of raising. An `any` binding
    # upgrades to a concrete redeclared type for precision.
    let existing = gen.varLookup(name.ident)
    if existing != nil and existing.kind == skVar:
      if existing.varTy != nil and existing.varTy.kind == skType and
         existing.varTy.tyKind == ttyAny and ty != nil and
         ty.kind == skType and ty.tyKind != ttyAny:
        existing.varTy = ty
      return existing
  result = newSym(kind, name)
  result.varTy = ty
  # result.varSet = false
  result.varLocal =
    if gen.scopes.len > 0:
      result.varStackPos = gen.varCount;
      true
    else: false
  if not result.varLocal:
    result.varExport = varExport
  gen.addSym(result) # add the symbol to the current scope
  if result.varLocal:
    # Register backend: temps must start above every local ever declared
    # in this proc, even ones in scopes popped before the temp is used.
    gen.regLocalsHigh = max(gen.regLocalsHigh, result.varStackPos + 1)

proc instantiate(gen: CodeGen, sym: Sym, args: seq[Sym],
                 errorNode: Node): Sym =
  ## Instantiate a generic symbol using the given ``params``.
  assert sym.genericParams.isSome, "symbol must be generic"

  # we need to handle some special cases when dealing with generic generic
  # arguments, more on that below
  let hasGenericGenericArgs = args.anyIt(it.isGeneric)

  # if an instantiation has already been made, return it
  if not hasGenericGenericArgs and args in sym.genericInstCache:
    result = sym.genericInstCache[args]
  # otherwise, we need to create the instantiation from scratch
  else:
    # we need to create a temporary scope for the
    # resulting instantiation and the generic arguments
    gen.pushScope()
    # and of course, in that scope, we add those generic arguments
    if args.len != sym.genericParams.get.len:
      errorNode.error(ErrGenericArgLenMismatch %
                      [$args.len, $sym.genericParams.get.len])
    for i, param in sym.genericParams.get:
      gen.addSym(args[i], lookupName = param.name)

    case sym.kind
    of skType:
      # instantiations are only special for object types,
      # if we don't have any generic generic args
      if not hasGenericGenericArgs and sym.tyKind == ttyObject:
        # result = gen.genObject(sym.impl, isInstantiation = true)
        result = gen.genObjectStorage(sym.impl, isInstantiation = true)
      # anything else creates a copy that makes a given
      # type distinct for the given generic arguments
      else:
        result = sym.clone()
        result.genericInstCache.clear()
    of skProc:
      result = gen.genProc(sym.impl, isInstantiation = true)
    of skIterator:
      result = gen.genIterator(sym.impl, isInstantiation = true)
    else:
      errorNode.error(ErrNotGeneric % $errorNode)
    # after we're done, we can remove the instantiation scope
    gen.popScope()
  result.genericInstArgs = some(args)
  result.genericBase = some(sym)
  # Array instantiations must also populate `arrayTy`: indexed access
  # (`genArrayAccess`), `sameType` and `$` read the field, not the
  # generic args. Only literals (`genArray`) and proc params
  # (`collectParams`) set it today, so every other `array[T]`
  # (var/let/return/nested positions) crashes on first indexed read
  # with `arrayTy == nil`.
  if result.kind == skType and result.tyKind == ttyArray and args.len == 1:
    result.arrayTy = args[0]

proc inferGenericArgs(gen: CodeGen, sym: Sym,
                      argTypes: seq[Sym], callNode: Node): seq[Option[Sym]] =
  ## Use a simple recursive algorithm to infer the generic arguments for an
  ## expression. ``sym`` is the generic symbol, and ``argTypes`` are the types
  ## of arguments in a procedure or iterator call. The resulting sequence are
  ## the inferred generic argument types. If a type could not be inferred,
  ## it will be ``None``.
  assert sym.isGeneric, "symbol must be generic for type inference"

  proc walkType(types: var Table[Sym, Sym], procTy, callTy: Sym) =
    # this procedure walks through the given type and
    # fills in the ``types`` table with the appropriate types.

    # generic parameters are our main point of interest:
    # we take the call type and bind it to the type in the proc signature.
    # if the type is already bound, we compare the two and see if there's a type
    # mismatch.
    if procTy.kind == skGenericParam:
      if procTy notin types:
        types[procTy] = callTy
      else:
        let existing = types[procTy]
        let existingIsAny = existing.kind == skType and existing.tyKind == ttyAny
        let callTyIsAny = callTy.kind == skType and callTy.tyKind == ttyAny
        if existingIsAny and not callTyIsAny:
          types[procTy] = callTy
        elif gen.checkTypes and not existingIsAny and not callTyIsAny and existing != callTy:
          callNode.error(ErrTypeMismatch % [$callTy, $existing])

    # as for generic types: we take all their arguments and recursively walk
    # through them. we know that ``callTy`` is compatible with this, because
    # overload resolution is done before generic param inference.
    elif procTy.genericInstArgs.isSome():
      for i, procArg in procTy.genericInstArgs.get():
        if callTy.genericInstArgs.isSome():
          let callArg = callTy.genericInstArgs.get()[i]
          walkType(types, procArg, callArg)

    # we don't care about any other types, as they're not related to generic
    # types inference.

  # to infer the generic parameters, we're going to call walkType with the
  # 'root' type pairs. those are the types in the proc's signature and the types
  # passed in through ``argTypes``.
  var types: Table[Sym, Sym]
  for i, procParam in sym.params:
    let
      procTy = procParam.ty
      callTy = argTypes[i]
    walkType(types, procTy, callTy)

  # after we walk the types, we'll collect them into our resulting seq.
  for genericParam in sym.genericParams.get():
    result.add(if genericParam in types: some(types[genericParam])
               else: Sym.none)

template sameScope(): untyped =
  (gen.scopes[i].context == gen.context or gen.scopes[i].context == gen.iterForCtx)

proc varLookup(gen: CodeGen, id: string): Sym =
  # Look up the symbol with the given `name`.
  if gen.scopes.len > 0:
    for i in countdown(gen.scopes.high, 0):
      if sameScope() and id in gen.scopes[i].variables:
        return gen.scopes[i].variables[id]

  # try to find a global symbol if no local symbol was found
  if result == nil and id in gen.module.variables:
    return gen.module.variables[id]

proc funcLookup(gen: CodeGen, id: string): Sym =
  # Look up the symbol with the given `name`.
  if gen.scopes.len > 0:
    for i in countdown(gen.scopes.high, 0):
      if sameScope() and id in gen.scopes[i].functions:
        return gen.scopes[i].functions[id]

  # try to find a global symbol if no local symbol was found
  if result == nil and id in gen.module.functions:
    return gen.module.functions[id]

when defined(features.vancode.gradualTypes):
  proc lookupValueFirst*(gen: CodeGen, name: Node): Sym =
    ## Gradual-mode value-position lookup: a param/var/proc binding
    ## shadows a same-named type (JS has no types, so d3's `object`
    ## param must beat the builtin `object` type). Returns nil when no
    ## value binding exists; callers fall back to the type-first result.
    if name == nil or name.kind != nkIdent: return nil
    let id = gen.normName(name.ident)
    result = gen.varLookup(id)
    if result == nil:
      result = gen.funcLookup(id)

proc hasOwnType(gen: CodeGen, id: string): bool =
  ## Whether ``id`` names a type declared in this module or an enclosing local
  ## scope, as opposed to one that only an import can supply.
  if gen.scopes.len > 0:
    for i in countdown(gen.scopes.high, 0):
      if sameScope() and id in gen.scopes[i].typeDefs:
        return true
  id in gen.module.typeDefs

proc typeLookup(gen: CodeGen, id: string): Sym =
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

proc unwrapBaseIdent(n: Node): Node =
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

proc lookup(gen: CodeGen, symName: Node, quiet = false): Sym =
  # Look up the symbol with the given ``name``. If ``quiet`` is true,
  # an error will not be raised on undefined reference
  var name: Node
  case symName.kind
  of nkIdent:
    name = symName     # regular ident
  of nkCall:
    name = symName[0]  # function call
  of nkDot:
    # `alias.Type` names a type from an aliased import, which the bare-name
    # path below cannot reach.
    let qualified = gen.lookupQualifiedType(symName)
    if qualified != nil:
      return qualified
    name = unwrapBaseIdent(symName)
  of nkVarTy:
    name = symName.varType
  of nkIndex:
    if symName[0].kind == nkIndex:
      # Left-nested application `f[a][b]`: resolve the inner first, then
      # apply the outer args when the result is still generic. No
      # frontend produces this shape today (nesting associates right),
      # so this is a backstop for hand-built ASTs, not a tested path.
      let inner = gen.lookup(symName[0], quiet)
      if inner == nil or not inner.isGeneric:
        return inner
      var genericParams: seq[Sym]
      for param in symName[1..^1]:
        genericParams.add(gen.lookup(param))
      return gen.instantiate(inner, genericParams, errorNode = symName)
    name = symName[0]  # generic instantiation
  of nkBracket:
    name = unwrapBaseIdent(symName)
  else: discard
  
  if name == nil or name.kind != nkIdent:
    # invalid symbol name
    symName.error(ErrInvalidSymName % symName.render)

  let id = gen.normName(name.ident)

  # A bare name that only the imports could satisfy, and where two imports
  # disagree about it, is an error rather than a coin flip. This is caught
  # before `typeLookup` so the local-declaration path stays unaffected: a file
  # that declares `Veg` itself still resolves to its own `Veg` even when the
  # name is also visible from an import.
  if not gen.hasOwnType(id):
    let candidates = gen.module.importedTypesCandidates(id)
    # Distinct symbols only: the same module reached through two layers is not
    # ambiguous.
    var distinctSyms: seq[Sym]
    for layer in candidates:
      let sym = layer.types[id]
      if sym notin distinctSyms:
        distinctSyms.add(sym)
    if distinctSyms.len > 1:
      # dedup by hand: the same module can be reachable through more than one
      # layer, and listing a file twice reads like two separate declarations.
      var seenPaths: seq[string]
      for layer in candidates:
        if layer.path notin seenPaths:
          seenPaths.add(layer.path)
      name.error(ErrAmbiguousType % [id, seenPaths.join(", ")])

  # try find the symbol in the types table
  result = gen.typeLookup(id)
  
  # try find the symbol in the variables table
  if result == nil: result = gen.varLookup(id)

  # try find the symbol in the functions table
  if result == nil:
    result = gen.funcLookup(id)

  if result == nil:
    if not quiet:
      when not defined(features.vancode.strictUndeclared):
        if not gen.checkTypes:
          # gradual mode: unknown names degrade to `any` so untyped
          # languages can reference values the checker cannot see.
          # JS-like frontends opt out with
          # `-d:features.vancode.strictUndeclared` (undeclared reads
          # and calls throw instead, like a ReferenceError).
          let anySym = gen.module.sym"any"
          if anySym != nil:
            return anySym
      name.error(ErrUndefinedReference % $name)
      return

  if symName.kind == nkIndex:
    if result.isGeneric:
      var genericParams: seq[Sym]
      if symName.kind == nkIndex:
        for param in symName[1..^1]:
          genericParams.add(gen.lookup(param))
      result = gen.instantiate(result, genericParams, errorNode = name)
    else:
      name.error(ErrNotGeneric % name.render)

proc popVar(gen: CodeGen, name: Node) =
  # Store the current expression result into the variable ``name`` and
  # release it (the register backend's pop-to-variable).
  let id = gen.normName(name.ident)
  let sym: Sym = gen.varLookup(id)
  assert sym != nil

  if sym.varLocal:
    gen.emitMove(sym.varStackPos, gen.exprReg)
  elif gen.exprKind != erkNone and gen.exprReg >= 0:
    # if it's a global, always use storeG
    gen.chunk.emit(opcRStoreG)
    gen.chunk.emit(gen.exprReg.uint16)
    gen.chunk.emit(gen.chunk.getString(id))
  if gen.exprKind == erkTemp:
    gen.freeTemp(gen.exprReg)
  gen.clearExpr()
  # mark the variable as set
  sym.varSet = true

proc pushVar(gen: CodeGen, sym: Sym) =
  ## Load the variable represented by ``sym`` as the current expression
  ## result. Locals are referenced by slot (no copy); globals and proc
  ## values load into a fresh temp.
  case sym.kind
  of skVars:
    if sym.varLocal:
      gen.setExpr(sym.varStackPos, erkLocal)
    else:
      let dst = gen.allocTemp()
      gen.chunk.emit(opcRLoadG)
      gen.chunk.emit(dst.uint16)
      gen.chunk.emit(gen.chunk.getString(sym.name.ident))
      gen.setExpr(dst, erkTemp)
  of skProc:
    let dst = gen.allocTemp()
    gen.chunk.emit(opcRLoadProc)
    gen.chunk.emit(dst.uint16)
    # Imported procs live in another script: use the defining file,
    # not the current chunk's, or CallI resolves the procId in the
    # wrong script. Locals fall back to the current file.
    if sym.src.isSome():
      gen.chunk.emit(gen.chunk.getString(sym.src.get()))
    else:
      gen.chunk.emit(gen.chunk.getString(gen.chunk.file))
    gen.chunk.emit(sym.procId.uint16)
    gen.setExpr(dst, erkTemp)
  else:
    gen.clearExpr()

proc pushDefault(gen: CodeGen, ty: Sym) =
  ## Load the default value for the type ``ty`` into a fresh temp.
  assert ty.kind == skType, "Only types have default values"
  let dst = gen.allocTemp()
  case ty.tyKind
  of ttyBool:
    gen.chunk.emit(opcRLoadFalse)
    gen.chunk.emit(dst.uint16)
  of ttyInt:
    gen.chunk.emit(opcRLoadI)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(0'i64)
  of ttyFloat:
    gen.chunk.emit(opcRLoadF)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(0'f64)
  of ttyString:
    gen.chunk.emit(opcRLoadS)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(gen.chunk.getString(""))
  of ttyObject:
    gen.chunk.emit(opcRLoadNil)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(uint16(tyFirstObject + ty.objectId))
  of ttyClass, ttyInterface:
    gen.chunk.emit(opcRLoadNil)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(uint16(0))
  of ttyJson:
    gen.chunk.emit(opcRLoadJNil)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(uint16(tyJsonStorage))
  of ttyPointer:
    gen.chunk.emit(opcRLoadPointer)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(uint16(ttyPointer))
  of ttyAny:
    gen.chunk.emit(opcRLoadS)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(gen.chunk.getString(""))
  of ttyArray:
    gen.chunk.emit(opcRConstrArray)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(0'u16)  # first element register (unused: count 0)
    gen.chunk.emit(uint16(0))
  of ttyNil:
    gen.chunk.emit(opcRLoadS)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(gen.chunk.getString(""))
  else:
    gen.freeTemp(dst)
    gen.clearExpr()
    return  # unreachable
  gen.setExpr(dst, erkTemp)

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

proc pushConst*(node: Node): Sym {.codegen.} =
  ## Load a constant value into a fresh temp.
  case node.kind
  of nkBool:
    let dst = gen.allocTemp()
    gen.chunk.emit(if node.boolVal: opcRLoadTrue else: opcRLoadFalse)
    gen.chunk.emit(dst.uint16)
    gen.setExpr(dst, erkTemp)
    result = gen.module.sym"bool"
  of nkInt:
    let dst = gen.allocTemp()
    gen.chunk.emit(opcRLoadI)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(node.intVal)
    gen.setExpr(dst, erkTemp)
    result = gen.module.sym"int"
  of nkFloat:
    let dst = gen.allocTemp()
    gen.chunk.emit(opcRLoadF)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(node.floatVal)
    gen.setExpr(dst, erkTemp)
    result = gen.module.sym"float"
  of nkString:
    let dst = gen.allocTemp()
    gen.chunk.emit(opcRLoadS)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(gen.chunk.getString(node.stringVal))
    gen.setExpr(dst, erkTemp)
    result = gen.module.sym"string"
  of nkRegex:
    # regex - loaded as its source string; typed as string
    let dst = gen.allocTemp()
    gen.chunk.emit(opcRLoadS)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(gen.chunk.getString(node.regexVal))
    gen.setExpr(dst, erkTemp)
    result = gen.module.sym"string"
  of nkNil:
    let dst = gen.allocTemp()
    gen.chunk.emit(opcRLoadNil)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(uint16(0))
    gen.setExpr(dst, erkTemp)
    result = gen.module.sym"nil"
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

template withBlock*(node: Node, isStmt: bool = false, body: untyped) =
  gen.pushScope()
  for i, s in node:
    if isStmt:
      # if it's a statement block,
      # generate its children normally
      gen.genStmt(s)
    else:
      # otherwise, treat the last statement as
      # an expression (and the value of the block)
      if i < node.len - 1:
        gen.genStmt(s)
      else:
        result = gen.genExpr(s)
  body
  # pop the block's scope
  gen.popScope()

const splittableCallKinds = {nkPrefix, nkInfix, nkCall, nkDot, nkBracket, nkString, nkRegex, nkIdent, nkArray}
proc splitCall*(ast: Node): tuple[callee: Sym, args: seq[Node]] {.codegen.} =
  ## Splits any call node (prefix, infix, call, dot access, dot call) into a
  ## callee (the thing being called) and parameters. The callee is resolved to a
  ## symbol.
  var
    callee: Node
    args: seq[Node]

  if ast.kind notin splittableCallKinds:
    # the AST node must be one of the following kinds
    ast.error("Cannot split call for node kind: " & $ast.kind)

  case ast.kind
  of nkPrefix:
    callee = ast[0]
    args = @[ast[1]]
  of nkInfix:
    callee = ast[0]
    args = ast[1..2]
  of nkCall:
    if ast[0].kind == nkDot:
      let lhs = ast[0]
      callee = lhs[1]
      args = @[lhs[0]]
      args.add(ast[1..^1])
    else:
      callee = ast[0]
      args = ast[1..^1]
  of nkDot:
    let calleeLookup = gen.lookup(ast[0])
    assert calleeLookup.kind in skVars,
      "Expected a variable, got " & $calleeLookup.kind
    case calleeLookup.varTy.tyKind
      of ttyObject:
        if ast[1].kind == nkCall:
          return (calleeLookup.varTy, @[ast])
        else:
          callee = newIdent("items")
          args = @[ast]
      of ttyPointer:
        # echo "Pointer dot access not implemented yet"
        # return (calleeLookup.varTy, @[ast])
        discard
      of ttyJson:
        # if the callee is a json storage we'll emit an error
        # because json fields/items cannot be called using dot notation
        if ast[1].kind == nkCall:
          callee = ast[1]
          args = @[ast[0]]
          args.add(ast[1..^1])
        else:
          ast[1].error("Use bracket notation to access JSON fields or items")
      else:
        callee = ast[1]
        args.add(ast[0])
        args.add(ast[1][1..^1])
  of nkBracket:
    # this is an array access, so we return the array and the index
    # as the callee and the argument, respectively
    # assert ast[0].kind == nkIdent, "Expected an identifier for array access, got " & $ast[0].kind
    let calleeLookup = gen.lookup(ast[0])
    assert calleeLookup.kind in skVars, "Expected a variable, got " & $calleeLookup.kind
  
    if calleeLookup.varTy.tyKind in {ttyArray, ttyJson}:
      callee = newIdent("items") # the built-in items() iterator
      args = @[ast]
    else:
      callee = ast[0]
      args = @[ast[1]]  # the index is the only argument
  of nkString:
    callee = ast
  of nkRegex:
    callee = ast
  of nkIdent:
    callee = newIdent("items") # the built-in items() iterator
    args = @[ast]
  of nkArray:
    callee = newIdent("items")
    args = @[ast]
  else: discard

  assert callee != nil
  result = (gen.lookup(callee), args)

proc resolveGenerics*(gen: CodeGen, callable: var Sym,
                    callArgTypes: seq[Sym], errorNode: Node) =
  ## Helper used to resolve generic parameters via inference.
  if callable.isGeneric:
    let genericArgs =
      gen.inferGenericArgs(callable, callArgTypes, errorNode).mapIt do:
        if it.isSome(): it.get()
        else:
          errorNode.error(ErrCouldNotInferGeneric % errorNode.render)
          nil
    callable = gen.instantiate(callable, genericArgs, errorNode)

proc callProc*(procSym: Sym, argTypes: seq[Sym],
              errorNode: Node = nil): Sym {.codegen.} =
  ## Generate code that calls a procedure. `errorNode`
  ## is used for error reporting.
  # Register backend: callers hand over already-generated argument
  # registers via `pendingArgs`/`pendingArgTemps` (set immediately before
  # this call); they are packed into a consecutive block below. Every
  # early exit releases pending temps the stack backend would have left
  # on the operand stack.
  let callArgs = gen.pendingArgs
  let callTemps = gen.pendingArgTemps
  gen.pendingArgs = @[]
  gen.pendingArgTemps = @[]
  template freePending() =
    for i in 0..<callArgs.len:
      if i < callTemps.len and callTemps[i]:
        gen.freeTemp(callArgs[i])
  if procSym.kind == skCoroutine:
    # `async func` declares a coroutine, which is built by `createCoro` or
    # `dispatch` and advanced by `resume`/`await` -- there is no direct call.
    # Report the two forms that do work instead of a bare "not a function".
    freePending()
    gen.clearExpr()
    if not gen.checkTypes:
      return gen.module.sym"any"
    if errorNode != nil:
      errorNode.error(ErrCoroNeedsAwait % $procSym.name)
    return gen.module.sym"any"
  if procSym.kind in {skProc, skChoice}:
    # find the overload (quiet in gradual mode: total failure degrades
    # to `any` below instead of raising inside findOverload)
    var theProc = gen.findOverload(procSym, argTypes, errorNode, quiet = not gen.checkTypes)
    if theProc == nil or theProc.kind != skProc:
      if not gen.checkTypes:
        # gradual mode: unresolvable callee degrades to `any`
        # instead of raising (arguments already generated above).
        freePending()
        gen.clearExpr()
        return gen.module.sym"any"
      errorNode.error(ErrSymKindMismatch % [$skProc, $theProc.kind])

    # resolve generic params
    gen.resolveGenerics(theProc, argTypes, errorNode)

    # Array type inference: when `add` is called on an array with `any`
    # element type, fix the element type from the item argument
    if theProc.name.ident == "add" and argTypes.len >= 2:
      let arrTy = unwrapType(argTypes[0])
      if arrTy.tyKind == ttyArray:
        let itemTy = unwrapType(argTypes[1])
        if arrTy.arrayTy == nil or arrTy.arrayTy.tyKind == ttyAny:
          arrTy.arrayTy = itemTy
        elif errorNode != nil and gen.checkTypes and not arrTy.arrayTy.sameType(itemTy):
          errorNode.error(ErrTypeMismatch % [$itemTy, $arrTy.arrayTy])

    # Pack explicit arguments into a consecutive block sized for the
    # full parameter list (defaults fill the tail slots below).
    let params = theProc.procParams
    let totalArgs = max(callArgs.len, params.len)
    let argBase = gen.allocBlockTop(totalArgs)
    for i in 0..<callArgs.len:
      gen.emitMove(argBase + i, callArgs[i])
      if i < callTemps.len and callTemps[i]:
        gen.freeTemp(callArgs[i])

    # Fill omitted optional parameters with defaults
    if callArgs.len < params.len:
      for i in callArgs.len ..< params.len:
        let p = params[i]
        if not p.isOpt and gen.checkTypes:
          # gradual mode: JS allows omitted args (they arrive as
          # undefined); fall through to the default load below.
          errorNode.error("missing required argument: " & p.name.ident)
        gen.genDefaultInto(p, argBase + i)

    # call the proc
    # The chunk path has to come from the *resolved* overload, not from
    # `procSym`. `procSym` is the name-level symbol, which is an `skChoice`
    # aggregating every overload of that name and carries no `src` of its own.
    # A dfkup enum registers its own `echo`/`==`/`!=` in the module that
    # declares it, so an `echo` on an imported enum resolves to a proc living in
    # another script while the call is emitted from this one. Falling back to
    # the current chunk there made the VM look the procId up in the wrong
    # script, and every enum used across a file boundary died with an
    # IndexDefect.
    # Mirror `newProc`'s hasResult rule from the return type (the Sym may
    # name a proc owned by another script, so no local Proc lookup works).
    let hasResult = symHasResult(theProc.procReturnTy)
    let dst = gen.allocTemp()
    gen.chunk.emit(opcRCallD)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(argBase.uint16)
    gen.chunk.emit(totalArgs.uint8)
    var theSource: string
    if theProc.src.isSome(): theSource = theProc.src.get()
    elif procSym.src.isSome(): theSource = procSym.src.get()
    else: theSource = gen.chunk.file
    gen.chunk.emit(gen.chunk.getString(theSource))
    gen.chunk.emit(theProc.procId.uint16)
    for i in 0..<totalArgs:
      gen.freeTemp(argBase + i)
    if hasResult:
      gen.setExpr(dst, erkTemp)
    else:
      gen.freeTemp(dst)
      gen.clearExpr()

    # set the result type
    result = theProc.procReturnTy

  elif procSym.kind in skVars:
    if not gen.checkTypes:
      # gradual mode: call through a variable of unknown type (the
      # TODO above); arguments were already generated, so drop them
      # and degrade to `any`.
      freePending()
      gen.clearExpr()
      return gen.module.sym"any"
    discard # TODO: call through reference in variable
  # elif procSym.kind == skHtmlType:
  #   var theProc = gen.findOverload(procSym, argTypes, errorNode)
  #   gen.chunk.emit(opcCallD)
  #   gen.chunk.emit(theProc.procId)
  #   result = theProc.procReturnTy
  else:
    # anything that is not a proc cannot be called
    if errorNode != nil:
      if not gen.checkTypes:
        # gradual mode: calling a non-proc value degrades to `any`.
        freePending()
        gen.clearExpr()
        return gen.module.sym"any"
      errorNode.error(ErrNotAProc % $procSym.name)

proc prefix*(node: Node): Sym {.codegen.} =
  ## Generate instructions for a prefix operator.
  # TODO: see infix()
  if node[0].kind == nkIdent and node[0].ident == "typeof":
    # `typeof x` (JS fidelity): always a string. The operand is
    # evaluated for effects and dropped; undeclared operands degrade
    # honestly via the operand's own lookup (`any` in gradual mode).
    discard gen.genExpr(node[1])
    gen.discardExpr()
    return gen.module.sym"string"
  if node[0].kind == nkIdent and node[0].ident in ["yield", "yield*", "await"]:
    # `yield`/`await` (JS fidelity): the operand is evaluated for
    # effects and dropped; the static type is unknowable, so `any`.
    if node.len > 1:
      discard gen.genExpr(node[1])
      gen.discardExpr()
    return gen.module.sym"any"
  if node[0].kind == nkIdent and node[0].ident == "delete":
    # `delete x.y` (JS fidelity): always a boolean.
    discard gen.genExpr(node[1])
    gen.discardExpr()
    return gen.module.sym"bool"
  var noBuiltin = false # is no builtin operator available?
  var ty = gen.genExpr(node[1]) # generate the operand's code
  let operand = gen.takeExpr()

  # Gradual typing: an `any` operand borrows int for opcode selection
  # (best-effort); the result stays `any` (see below).
  var wasAny = false
  if not gen.checkTypes:
    if ty != nil and ty.kind == skType and ty.tyKind == ttyAny:
      wasAny = true
      ty = gen.module.sym"int"

  # number operators
  if ty in [gen.module.sym"int", gen.module.sym"float"]:
    let isFloat = ty == gen.module.sym"float"
    case node[0].ident
      of "+":
        gen.setExpr(operand.reg, operand.kind) # + is a noop
      of "-":
        gen.emitUnaryOp(if isFloat: opcRNegF else: opcRNegI, operand)
      else:
        noBuiltin = true # non-builtin operator
        gen.setExpr(operand.reg, operand.kind)
    if wasAny:
      return gen.module.sym"any"
    return ty

  # bool operators
  if ty == gen.module.sym"bool":
    case node[0].ident
      of "not": gen.emitUnaryOp(opcRInvB, operand)
      else:
        noBuiltin = true # non-builtin operator
        gen.setExpr(operand.reg, operand.kind)
    return ty
  else: noBuiltin = true

  if noBuiltin:
    # if no builtin operator is available, will try
    # to call a procedure for the operator
    gen.pendingArgs = @[operand.reg]
    gen.pendingArgTemps = @[operand.kind == erkTemp]
    if not gen.checkTypes:
      let procSym = gen.lookup(node[0], quiet = true)
      if procSym != nil:
        result = gen.callProc(procSym, argTypes = @[ty], node)
      else:
        gen.freeTaken(operand)
        gen.pendingArgs = @[]
        gen.pendingArgTemps = @[]
        result = gen.module.sym"any"
    else:
      let procSym = gen.lookup(node[0])
      result = gen.callProc(procSym, argTypes = @[ty], node)

proc infix*(node: Node): Sym {.codegen.} =
  ## Generate instructions for an infix operator.

  # TODO: split this behemoth into compiler magic procs that deal with this
  # instead of keeping all the built-in operators here

  if node[0].ident notin ["=", "or", "and"]:
    # primitive operators
    var noBuiltin: bool # is there no built-in operator available?
    var aTy = gen.genExpr(node[1]) # generate the left operand's code
    let aOp = gen.takeExpr()
    var bTy = gen.genExpr(node[2]) # generate the right operand's code
    let bOp = gen.takeExpr()
    case aTy.kind
    of skVars:
      aTy = aTy.varTy
    else: discard

    case bTy.kind
    of skVars:
      bTy = bTy.varTy
    else: discard

    # Gradual typing: with checks off, an `any` operand borrows the
    # other side's type for opcode selection (best-effort emission);
    # both-`any` falls back to the int family. The result stays `any`
    # (see below) so untyped values propagate instead of raising.
    # `checkTypes` folds to constant `true` in typed-only builds, so
    # this vanishes there. Note: `==` on Syms matches `any` against
    # anything, hence the explicit `tyKind` tests.
    var aWasAny = false
    var bWasAny = false
    if not gen.checkTypes:
      let intSym = gen.module.sym"int"
      if aTy != nil and aTy.kind == skType and aTy.tyKind == ttyAny:
        aWasAny = true
        aTy = if bTy != nil and bTy.kind == skType and bTy.tyKind != ttyAny: bTy else: intSym
      if bTy != nil and bTy.kind == skType and bTy.tyKind == ttyAny:
        bWasAny = true
        bTy = if not aWasAny and aTy != nil and aTy.kind == skType and aTy.tyKind != ttyAny: aTy else: intSym

    let numOp = [gen.module.sym"float", gen.module.sym"int"]
    if node[0].kind == nkIdent and node[0].ident == ",":
      # sequence expression `(A, B)`: the left side was evaluated for
      # effects above; drop its value unless it is statically `void`
      # (which pushes nothing). `any` always pushes a runtime value,
      # so it must discard: do NOT use `sameType` here (`any` matches
      # `void`, which leaked one slot per any-typed left side).
      # `aWasAny` covers the borrowed-type path above (the borrowed
      # type may be `void` when the right side is).
      var dropLeft = aWasAny
      if not dropLeft:
        if aTy == nil:
          dropLeft = true
        else:
          let u = unwrapType(aTy)
          dropLeft = u == nil or
            not (u.kind == skType and u.tyKind == ttyVoid)
      if dropLeft:
        gen.freeTaken(aOp)
      gen.setExpr(bOp.reg, bOp.kind)
      if bWasAny or bTy == nil:
        result = gen.module.sym"any"
      else:
        result = bTy
      return result
    var opKey = node[0].ident
    when defined(features.vancode.gradualTypes):
      if gen.sensitive:
        # JS-like frontends keep raw spellings (`^`, `**`, `&`, ...)
        # in the AST for faithful emission; validate them as their
        # int-family equivalents (their chunks are validation-only).
        case opKey
        of "**": opKey = "*"
        of "^", "&", "|", "<<", ">>", ">>>": opKey = "+"
        else: discard
    if (aTy in numOp and bTy in numOp):
      # number operators
      let areFloats =
        aTy == gen.module.sym"float" or bTy == gen.module.sym"float"
      case opKey
      # arithmetic
      of "+": gen.emitBinOp(if areFloats: opcRAddF else: opcRAddI, aOp, bOp)
      of "-": gen.emitBinOp(if areFloats: opcRSubF else: opcRSubI, aOp, bOp)
      of "*": gen.emitBinOp(if areFloats: opcRMultF else: opcRMultI, aOp, bOp)
      of "/": gen.emitBinOp(if areFloats: opcRDivF else: opcRDivI, aOp, bOp)
      of "%":
        # Int-only remainder. Float `%` keeps the legacy user-proc
        # fallback (noBuiltin) below; there is no float remainder opcode.
        if areFloats: noBuiltin = true
        else: gen.emitBinOp(opcRModI, aOp, bOp)
      # relational
      of "==": gen.emitBinOp(if areFloats: opcREqF else: opcREqI, aOp, bOp)
      of "!=":
        gen.emitBinOp(if areFloats: opcREqF else: opcREqI, aOp, bOp)
        gen.emitUnaryOp(opcRInvB, gen.takeExpr())
      of "<": gen.emitBinOp(if areFloats: opcRLessF else: opcRLessI, aOp, bOp)
      of "<=":
        gen.emitBinOp(if areFloats: opcRGreaterF else: opcRGreaterI, aOp, bOp)
        gen.emitUnaryOp(opcRInvB, gen.takeExpr())
      of ">": gen.emitBinOp(if areFloats: opcRGreaterF else: opcRGreaterI, aOp, bOp)
      of ">=":
        gen.emitBinOp(if areFloats: opcRLessF else: opcRLessI, aOp, bOp)
        gen.emitUnaryOp(opcRInvB, gen.takeExpr())
      else: noBuiltin = true # unknown operator
      result =
        case opKey
        # arithmetic operators return numbers.
        of "+", "-", "*", "/", "%":
          if areFloats: gen.module.sym"float"
          else: gen.module.sym"int"
        # relational operators return bools
        of "==", "!=", "<", "<=", ">", ">=":
          gen.module.sym"bool"
        else: nil # type mismatch; we don't care
    elif aTy == bTy and aTy == gen.module.sym"bool":
      # bool operators
      case node[0].ident
      # relational
      of "==": gen.emitBinOp(opcREqB, aOp, bOp)
      of "!=":
        gen.emitBinOp(opcREqB, aOp, bOp)
        gen.emitUnaryOp(opcRInvB, gen.takeExpr())
      else: noBuiltin = true
      # bool operators return bools (duh.)
      result = gen.module.sym"bool"
    elif aTy == bTy and aTy == gen.module.sym"string":
      # string operators
      case opKey
      of "&":
        when defined(features.vancode.gradualTypes):
          if gen.sensitive:
            # JS-like frontends: `&` is bitwise, not concat
            noBuiltin = true
          else:
            gen.emitBinOp(opcRConcatStr, aOp, bOp)
            result = gen.module.sym"string"
        else:
          gen.emitBinOp(opcRConcatStr, aOp, bOp)
          result = gen.module.sym"string"
      of "==":
        gen.emitBinOp(opcREqS, aOp, bOp)
        result = gen.module.sym"bool"
      of "!=":
        gen.emitBinOp(opcREqS, aOp, bOp)
        gen.emitUnaryOp(opcRInvB, gen.takeExpr())
        result = gen.module.sym"bool"
      else: noBuiltin = true
    else: noBuiltin = true # no optimized operators for given type
    if (aWasAny or bWasAny) and not noBuiltin:
      # an `any` operand was substituted above: keep the gradual
      # result instead of the placeholder family's type.
      result = gen.module.sym"any"
    if noBuiltin:
      gen.pendingArgs = @[aOp.reg, bOp.reg]
      gen.pendingArgTemps = @[aOp.kind == erkTemp, bOp.kind == erkTemp]
      if not gen.checkTypes:
        # gradual mode: prefer a user-defined operator, else degrade
        # to `any` instead of raising on the operator name.
        let procSym = gen.lookup(node[0], quiet = true)
        if procSym != nil:
          result = gen.callProc(procSym, argTypes = @[aTy, bTy], node)
        else:
          gen.freeTaken(aOp)
          gen.freeTaken(bOp)
          gen.pendingArgs = @[]
          gen.pendingArgTemps = @[]
          result = gen.module.sym"any"
      else:
        let procSym = gen.lookup(node[0])
        result = gen.callProc(procSym, argTypes = @[aTy, bTy], node)
  else:
    case node[0].ident
    # assignment is special
    of "=":
      if policyAny in gen.policy.disallow or policyAssignments in gen.policy.disallow:
        node.error(ErrPolicyViolation % "assignments are disabled")
      let
        receiver = node[1]
        value = node[2]
      case receiver.kind
      of nkIdent: # to a variable
        # Quiet probe: an unresolvable name yields nil here (the
        # strict-undeclared throw and the gradual degrade/declare live
        # below, so bare stores keep their sloppy-JS implicit declare
        # while reads and calls throw).
        var sym = gen.lookup(receiver, quiet = true)
        if sym == nil:
          if not gen.checkTypes:
            when defined(features.vancode.strictUndeclared):
              let anySym = gen.module.sym"any"
              if anySym != nil:
                sym = gen.declareVar(receiver, skVar, anySym)
              else:
                receiver.error(ErrUndefinedReference % $receiver)
            else:
              # gradual mode: degrade to `any` (the branch below
              # implicitly declares, like the old non-quiet probe).
              sym = gen.module.sym"any"
          else:
            receiver.error(ErrUndefinedReference % $receiver)
        when defined(features.vancode.gradualTypes):
          if not gen.checkTypes and sym != nil and sym.kind == skType and
             sym.tyKind != ttyAny:
            # gradual mode: assigning to a shadowed value targets the
            # value, not the type.
            let vSym = gen.lookupValueFirst(receiver)
            if vSym != nil: sym = vSym
        if not gen.checkTypes and sym != nil and sym.kind == skType and sym.tyKind == ttyAny:
          # gradual mode: assignment to an undeclared name implicitly
          # declares an `any` variable (JS-like leniency). Only the
          # degraded `any` type sym qualifies; real non-var symbols
          # keep today's behavior below.
          sym = gen.declareVar(receiver, skVar, sym)
        if not gen.checkTypes and sym != nil and sym.kind in {skProc, skChoice}:
          # gradual mode: reassignment of a proc binding (JS allows
          # rebinding function declarations); shadow with an `any` var.
          sym = gen.declareVar(receiver, skVar, gen.module.sym"any")
        # Detect x = x +/- 1 → incL/decL (local vars only). The fold
        # is int-only: `opcIncL`/`opcDecL` assume a tyInt local in
        # every backend (the interpreter reads `.intVal`), so it
        # must not fire for float-declared locals (gradual frontends
        # infer float locals and emit static infix for them) nor in
        # gradual mode, where a declared type is no runtime
        # guarantee. Strict typed code keeps the fold byte-for-byte.
        if sym.kind == skVar and sym.varLocal and value.kind == nkInfix and value[0].kind == nkIdent and
           sym.varTy != nil and sym.varTy.kind == skType and
           sym.varTy.tyKind == ttyInt and gen.checkTypes and
           value[0].ident in ["+", "-"]:
          let receiverName = if receiver.kind == nkIdent: receiver.ident else: ""
          let lhs = value[1]; let rhs = value[2]
          if (lhs.kind == nkIdent and lhs.ident == receiverName and
              rhs.kind == nkInt and rhs.intVal == 1) or
             (rhs.kind == nkIdent and rhs.ident == receiverName and
              lhs.kind == nkInt and lhs.intVal == 1):
            if value[0].ident == "+":
              gen.chunk.emit(opcRInc); gen.chunk.emit(sym.varStackPos.uint16)
            else:
              gen.chunk.emit(opcRDec); gen.chunk.emit(sym.varStackPos.uint16)
            gen.clearExpr()
            return gen.module.sym"void"
        let valTy = gen.genExpr(value)
        if not gen.checkTypes and sym.varTy != nil and
            sym.varTy.kind == skType and sym.varTy.tyKind == ttyObject:
          # Gradual shape decay: static field access (GetF/SetF) is
          # baked from this variable's object type, so assigning a
          # differently-shaped object (or a non-object) must stop
          # later reads/writes from using those ids. Append-only
          # mutation (expando adds, by-name stores, deletes) keeps
          # ids valid and does not decay. Same-shape literals
          # (same field names, ids, and types) keep the fast path.
          var rhsTy = valTy
          if rhsTy != nil and rhsTy.kind in skVars:
            rhsTy = rhsTy.varTy
          var sameShape = rhsTy != nil and rhsTy.kind == skType and
            rhsTy.tyKind == ttyObject and
            rhsTy.objectFields.len == sym.varTy.objectFields.len
          if sameShape:
            for fname, f in sym.varTy.objectFields:
              if not rhsTy.objectFields.hasKey(fname) or
                  rhsTy.objectFields[fname].id != f.id or
                  rhsTy.objectFields[fname].ty != f.ty:
                sameShape = false
                break
          if not sameShape:
            sym.varTy = gen.module.sym"any"
        if not gen.checkTypes or valTy == sym.varTy:
          if sym.kind == skVar or (not gen.checkTypes and sym.kind == skLet):
            # gradual mode additionally allows reassigning let-locals
            # and params (JS semantics); `const` still raises below.
            gen.popVar(receiver)
          else:
            receiver.error(ErrImmutableReassignment % $sym.name)
        else:
          node.error(ErrTypeMismatch % [$valTy.name, $sym.varTy.name])
      of nkDot: # to an object field
        if receiver[1].kind != nkIdent:
          # object fields are always identifiers (`render`, not `$`:
          # `$` only supports leaf nodes and would crash here).
          receiver[1].error(ErrInvalidField % receiver[1].render)
        let typeSym = gen.genExpr(receiver[0]) # generate the receiver's code
        let recvOp = gen.takeExpr()
        let fieldName = receiver[1].ident
        # Normalize the receiver to a type when possible; anything
        # else (e.g. assigning a property on a proc value, `fn.x = …`,
        # common in JS) has no `tyKind` to inspect.
        var recvTy = typeSym
        if recvTy != nil and recvTy.kind in skVars and recvTy.varTy != nil:
          recvTy = recvTy.varTy
        if recvTy == nil or recvTy.kind != skType:
          if not gen.checkTypes:
            # gradual mode: dynamic store with the flag (nil base
            # throws), legacy drop without it.
            gen.setExpr(recvOp.reg, recvOp.kind)
            result = gen.genDynSetField(fieldName, value)
          else:
            receiver.error(ErrTypeIsNotAnObject % $typeSym.name)
        elif recvTy.tyKind == ttyObject and fieldName in recvTy.objectFields:
          # assign the field if it's valid
          let field = recvTy.objectFields[fieldName]
          let valTy = gen.genExpr(value) # generate the value's code
          let valOp = gen.takeExpr()
          if gen.checkTypes and valTy != field.ty:
            node[2].error(ErrTypeMismatch % [$field.ty.name, $valTy.name])
          gen.chunk.emit(opcRSetF)
          gen.chunk.emit(recvOp.reg.uint16)
          gen.chunk.emit(valOp.reg.uint16)
          gen.chunk.emit(field.id.uint16)
          gen.freeTaken(recvOp)
          gen.freeTaken(valOp)
        else:
          # otherwise, try to find a matching setter (quiet probe: the
          # synthetic `f=` name is never user-written, so a miss must
          # yield nil even under `strictUndeclared`, not throw).
          var setter: Sym = nil
          try:
            setter = gen.lookup(newIdent(fieldName & '='), quiet = true)
          except CatchableError:
            discard
          if not gen.checkTypes and (setter == nil or
             (typeSym != nil and typeSym.kind == skType and typeSym.tyKind == ttyAny)):
            # gradual mode: unknown setter or `any` receiver (JS-style
            # expando/unknown field): dynamic store with the flag,
            # legacy drop without it.
            gen.setExpr(recvOp.reg, recvOp.kind)
            result = gen.genDynSetField(fieldName, value)
          else:
            if setter == nil:
              receiver.error(ErrNonExistentField % [fieldName, $typeSym])
            let valTy = gen.genExpr(value) # generate the value's code
            let valOp = gen.takeExpr()
            gen.pendingArgs = @[recvOp.reg, valOp.reg]
            gen.pendingArgTemps = @[recvOp.kind == erkTemp,
                                   valOp.kind == erkTemp]
            result = gen.callProc(setter, argTypes = @[typeSym, valTy],
                                  errorNode = node)
      of nkBracket: # to an array item: T[i] = v
        if receiver.len != 2:
          node.error(ErrInvalidAssignment % node.render)
        discard gen.genExpr(receiver[0])
        let recvOp = gen.takeExpr()
        var indexTy = gen.genExpr(receiver[1])
        let idxOp = gen.takeExpr()
        if indexTy.kind in skVars: indexTy = indexTy.varTy
        discard gen.genExpr(value)
        let valOp = gen.takeExpr()
        when defined(features.vancode.dynSetField):
          if not gen.checkTypes:
            # Carne-only dynamic store (grows arrays, adds object keys,
            # nil base throws, `length` truncates/extends); the stored
            # value is the assignment result, like JS.
            let dst = gen.allocTemp()
            gen.chunk.emit(opcRSetDyn)
            gen.chunk.emit(dst.uint16)
            gen.chunk.emit(recvOp.reg.uint16)
            gen.chunk.emit(idxOp.reg.uint16)
            gen.chunk.emit(valOp.reg.uint16)
            gen.freeTaken(recvOp)
            gen.freeTaken(idxOp)
            gen.freeTaken(valOp)
            gen.setExpr(dst, erkTemp)
            result = gen.module.sym"any"
          else:
            if indexTy != nil and indexTy.kind == skType and indexTy.tyKind != ttyInt:
              receiver[1].error(ErrTypeMismatch % [$indexTy.name, "int"])
            gen.chunk.emit(opcRSetI)
            gen.chunk.emit(recvOp.reg.uint16)
            gen.chunk.emit(idxOp.reg.uint16)
            gen.chunk.emit(valOp.reg.uint16)
            gen.freeTaken(recvOp)
            gen.freeTaken(idxOp)
            gen.freeTaken(valOp)
            result = gen.module.sym"void"
        else:
          if gen.checkTypes and indexTy != nil and indexTy.kind == skType and indexTy.tyKind != ttyInt:
            receiver[1].error(ErrTypeMismatch % [$indexTy.name, "int"])
          gen.chunk.emit(opcRSetI)
          gen.chunk.emit(recvOp.reg.uint16)
          gen.chunk.emit(idxOp.reg.uint16)
          gen.chunk.emit(valOp.reg.uint16)
          gen.freeTaken(recvOp)
          gen.freeTaken(idxOp)
          gen.freeTaken(valOp)
          result = gen.module.sym"void"
      of nkArray: # destructuring assignment: [a, b] = v
        # validated element-wise as `a = v[0]`, `b = v[1]`, ... by
        # recursing into this same `=` logic (single evaluation in
        # emitted JS is the frontend's job; here each element re-reads
        # `v`, which is validation-adequate).
        for idx, elem in receiver.children:
          if elem.kind != nkIdent:
            if gen.checkTypes:
              elem.error(ErrInvalidAssignment % elem.render)
            continue
          let itemNode = newTree(nkInfix, newIdent("="), elem,
            newTree(nkBracket, value, newIntLit(idx)))
          discard gen.infix(itemNode)
        result = gen.module.sym"void"
      of nkObjectStorage: # destructuring assignment: {a, b: c} = v
        # validated per-key as `local = v.key` by recursing into `=`
        # (same validation-only re-read caveat as nkArray above).
        for child in receiver.children:
          if child.kind != nkColon or child.len < 2 or child[1].kind != nkIdent:
            if gen.checkTypes:
              child.error(ErrInvalidAssignment % child.render)
            continue
          let accessNode =
            if child[0].kind == nkIdent:
              newTree(nkDot, value, child[0])
            elif child[0].kind == nkString:
              newTree(nkBracket, value, child[0])
            else: nil
          if accessNode == nil:
            if gen.checkTypes:
              child.error(ErrInvalidAssignment % child.render)
            continue
          let itemNode = newTree(nkInfix, newIdent("="), child[1], accessNode)
          discard gen.infix(itemNode)
        result = gen.module.sym"void"
      else: node.error(ErrInvalidAssignment % node.render)
      # assignment doesn't return anything (in most cases, setters can be
      # declared to return a value, albeit it's not that useful)
      if result == nil:
        result = gen.module.sym"void"
    # ``or`` and ``and`` are special, because they're short-circuiting.
    # that's why they need a little more special care.
    of "or": # ``or``
      let
        lhs = node[1]
        rhs = node[2]
      let aTy = gen.genExpr(lhs) # generate the left-hand side
      let aOp = gen.takeExpr()
      # Phi-join register: reuse the lhs temp when owned, else a fresh temp
      # the lhs value is copied into before the branch.
      let joinReg = if aOp.kind == erkTemp: aOp.reg else: gen.allocTemp()
      gen.emitMove(joinReg, aOp.reg)
      # if it's ``true``, jump over the rest of the expression
      let hole = gen.emitJumpIf(opcRJumpIfTrue, joinReg)
      # otherwise, evaluate the right-hand side into the join register
      let bTy = gen.genExpr(rhs) # generate the right-hand side
      gen.moveExprTo(joinReg)
      if gen.checkTypes and aTy.tyKind notin {ttyBool, ttyJson}: lhs.error(ErrTypeMismatch % [$aTy, "bool"])
      if gen.checkTypes and bTy.tyKind notin {ttyBool, ttyJson}: rhs.error(ErrTypeMismatch % [$bTy, "bool"])
      gen.chunk.patchHole(hole)
      gen.setExpr(joinReg, erkTemp)
      result = gen.module.sym"bool"
    of "and": # ``and``
      let
        lhs = node[1]
        rhs = node[2]
      let aTy = gen.genExpr(lhs) # generate the left-hand side
      let aOp = gen.takeExpr()
      let joinReg = if aOp.kind == erkTemp: aOp.reg else: gen.allocTemp()
      gen.emitMove(joinReg, aOp.reg)
      # if it's ``false``, jump over the rest of the expression
      let hole = gen.emitJumpIf(opcRJumpIfFalse, joinReg)
      # otherwise, evaluate the right-hand side into the join register
      let bTy = gen.genExpr(rhs) # generate the right-hand side
      gen.moveExprTo(joinReg)
      if gen.checkTypes and aTy.tyKind != ttyBool: lhs.error(ErrTypeMismatch % [$aTy, "bool"])
      if gen.checkTypes and bTy.tyKind != ttyBool: rhs.error(ErrTypeMismatch % [$bTy, "bool"])
      gen.chunk.patchHole(hole)
      gen.setExpr(joinReg, erkTemp)
      result = gen.module.sym"bool"
    of "&":
      # string concatenation
      let
        lhs = node[1]
        rhs = node[2]
      let aTy = gen.genExpr(lhs) # generate the left-hand side
      let aOp = gen.takeExpr()
      let bTy = gen.genExpr(rhs) # generate the right-hand side
      let bOp = gen.takeExpr()
      if gen.checkTypes and aTy.tyKind != ttyString:
        lhs.error(ErrTypeMismatch % [$aTy, "string"])
      if gen.checkTypes and bTy.tyKind != ttyString:
        rhs.error(ErrTypeMismatch % [$bTy, "string"])
      gen.emitBinOp(opcRConcatStr, aOp, bOp)
      result = gen.module.sym"string"
    else: discard

proc objConstr*(node: Node, ty: Sym, constructFromIdent = false): Sym {.codegen.} =
  ## Generate code for an object constructor
  result =
    if not constructFromIdent:
      gen.lookup(node[0])
    else:
      gen.lookup(node)

  if result.tyKind != ttyObject:
    if not gen.checkTypes:
      # gradual mode: constructing a non-object/unknown type degrades
      # to `any` (field iteration below requires a real object type).
      return gen.module.sym"any"
    node.error(ErrTypeIsNotAnObject % $result.name)

  var explicitFields: Table[string, Node]
  # Only parse explicit fields for call-style constructors: User(...)
  if not constructFromIdent and node.len > 1:
    for f in node[1..^1]:
      # Expected infix-like shape: [op, fieldIdent, valueExpr].
      # Check the kind first: `f.len`/`f[0]` on a leaf (e.g. a
      # positional arg like `object(row)`) would crash the compiler.
      if f.kind != nkColon or f.len < 2 or f[0].kind != nkIdent:
        if not gen.checkTypes:
          # gradual mode: positional/foreign call on an object type;
          # evaluate the arguments, drop them, degrade to `any`.
          for arg in node[1..^1]:
            if arg.kind == nkColon:
              if arg.len > 1:
                discard gen.genExpr(arg[1])
                gen.discardExpr()
            else:
              discard gen.genExpr(arg)
              gen.discardExpr()
          gen.clearExpr()
          return gen.module.sym"any"
        f.error("Invalid object constructor field: " & f.render)
      let fname = f[0].ident
      if gen.checkTypes and not result.objectFields.hasKey(fname):
        f[0].error(ErrNonExistentField % [fname, $result])
      explicitFields[fname] = f[1]

  # OrderedTable preserves declaration order, so this is deterministic.
  var
    emittedCount = 0
    keyIds: seq[uint16]
  let argBase = gen.allocBlock(result.objectFields.len)
  for k, field in result.objectFields:
    keyIds.add(gen.chunk.getString(k))
    if explicitFields.hasKey(k):
      let valTy = gen.genExpr(explicitFields[k])
      if gen.checkTypes and not unwrapType(valTy).sameType(field.ty):
        node.error(ErrTypeMismatch % [$unwrapType(valTy).name, $field.ty.name])
    elif field.implVal != nil:
      discard gen.genExpr(field.implVal.impl) # default expr from type definition
    else:
      gen.pushDefault(field.ty)               # default(T)
    gen.moveExprTo(argBase + emittedCount)
    inc(emittedCount)

  let dst = gen.allocTemp()
  gen.chunk.emit(opcRConstrObj)
  gen.chunk.emit(dst.uint16)
  gen.chunk.emit(argBase.uint16)
  gen.chunk.emit(uint16(emittedCount))
  for kid in keyIds:
    gen.chunk.emit(kid)
  for i in 0..<emittedCount:
    gen.freeTemp(argBase + i)
  gen.setExpr(dst, erkTemp)

proc makeCoroType(gen: CodeGen, resultTy: Sym): Sym =
  ## Create a Coroutine[T] type symbol from a result type.
  let base = gen.module.sym"coroutine"
  if base != nil and resultTy != nil:
    result = gen.instantiate(base, @[resultTy], nil)
    if result != nil and result.tyKind == ttyCoroutine:
      result.coroResultTy = resultTy
  if result == nil:
    result = newSym(skType, newIdent("Coroutine"))
    result.tyKind = ttyCoroutine
    result.coroResultTy = resultTy

var awaitCounter = 0

proc freshAwaitName(prefix: string): Node =
  ## A compiler-generated identifier for `await`'s internal temporaries.
  inc awaitCounter
  newIdent(prefix & "_" & $awaitCounter)

proc awaitIdent(name: Node): Node =
  ## A fresh lookup node for a generated `await` temporary.
  newIdent(name.ident)

proc genDispatch*(node: Node): Sym {.codegen.} =
  ## Codegen for the `dispatch` intrinsic.
  ##
  ## `dispatch(f, args...)` creates a coroutine from `f` and resumes it once,
  ## binding `args` to its parameters. It is `createCoro(f)` plus that first
  ## `resume`, collapsed into one call, and it evaluates to the coroutine so
  ## the caller can keep stepping it with `resume` and `status`.
  ##
  ## `await f(args...)` is the other half of the pair: it drives `f` all the
  ## way to completion and evaluates to its return value, so a caller that
  ## wants the result never needs `createCoro` at all.
  ##
  ##   let c = dispatch(counter, 10)
  ##   let v = resume(c)        # 11 — the 10 was bound by dispatch
  ##   let total = await sum(1, 2)
  ##
  ## Built as AST and run through the normal statement path rather than
  ## emitted by hand, so `createCoro` and `resume` keep going through the
  ## intrinsics that intercept them.
  if node.len < 2:
    node.error("dispatch requires a proc or coroutine argument")
  let targetSym = gen.lookup(node[1])
  if targetSym == nil or targetSym.kind notin {skProc, skCoroutine}:
    node[1].error("dispatch expects a proc or coroutine")

  let coroName = freshAwaitName("__dispatch_coro")
  let valName = freshAwaitName("__dispatch_val")

  # let __dispatch_coro = createCoro(f)
  var coroDefs = newNode(nkIdentDefs)
  coroDefs.add(newTree(nkAssign, coroName, newEmpty(),
    newCall(newIdent"createCoro", node[1])))
  gen.genStmt(newTree(nkLet, coroDefs))

  # let __dispatch_val = resume(__dispatch_coro, args...)
  let firstResume = newCall(newIdent"resume", awaitIdent(coroName))
  for arg in node[2..^1]:
    firstResume.add(arg)
  var valDefs = newNode(nkIdentDefs)
  valDefs.add(newTree(nkAssign, valName, newEmpty(), firstResume))
  gen.genStmt(newTree(nkLet, valDefs))

  # the expression evaluates to the coroutine, not the first yielded value
  let valSym = gen.lookup(awaitIdent(coroName))
  if valSym != nil:
    gen.pushVar(valSym)
    if valSym.varTy != nil: result = valSym.varTy
    else: result = gen.module.sym"any"
  else:
    gen.pushDefault(gen.module.sym"any")
    result = gen.module.sym"any"

proc genCreateCoro*(node: Node): Sym {.codegen.} =
  ## Codegen for the `createCoro` intrinsic.
  if node.len < 2:
    node.error("createCoro requires a proc or coroutine argument")
  let targetSym = gen.lookup(node[1])
  if targetSym.kind notin {skProc, skCoroutine}:
    node[1].error("createCoro expects a proc or coroutine")
  let procId =
    if targetSym.kind == skCoroutine: targetSym.coroId
    else: targetSym.procId
  let dst = gen.allocTemp()
  gen.chunk.emit(opcRCreateCoro)
  gen.chunk.emit(dst.uint16)
  gen.chunk.emit(procId)
  gen.setExpr(dst, erkTemp)
  let returnTy =
    if targetSym.kind == skCoroutine: targetSym.coroReturnTy
    else: targetSym.procReturnTy
  result = gen.makeCoroType(returnTy)

proc genCoroResume*(node: Node): Sym {.codegen.} =
  ## Codegen for the `resume` intrinsic.
  if node.len < 2:
    node.error("resume requires a coroutine expression")
  var argRegs: seq[int]
  var argTemps: seq[bool]
  for i in 2..<node.len:
    discard gen.genExpr(node[i])
    argRegs.add(gen.exprReg)
    argTemps.add(gen.exprKind == erkTemp)
    gen.clearExpr()
  let coroType = gen.genExpr(node[1])
  let coroOp = gen.takeExpr()
  let argBase = gen.allocBlockTop(argRegs.len)
  for i in 0..<argRegs.len:
    gen.emitMove(argBase + i, argRegs[i])
    if argTemps[i]:
      gen.freeTemp(argRegs[i])
  let dst = gen.allocTemp()
  gen.chunk.emit(opcRCoroResume)
  gen.chunk.emit(dst.uint16)
  gen.chunk.emit(coroOp.reg.uint16)
  gen.chunk.emit(argBase.uint16)
  gen.chunk.emit(argRegs.len.uint8)
  for i in 0..<argRegs.len:
    gen.freeTemp(argBase + i)
  gen.freeTaken(coroOp)
  gen.setExpr(dst, erkTemp)
  let t =
    if coroType.kind in skVars: coroType.varTy
    else: coroType
  if t.tyKind == ttyCoroutine and t.coroResultTy != nil:
    result = t.coroResultTy
  else:
    result = gen.module.sym"any"

proc call*(node: Node): Sym {.codegen.} =
  ## Generates code for an nkCall (proc call or object constructor).
  ## TODO: Indirect calls
  case node[0].kind
  of nkIdent:
    # the call is direct or from a variable
    let sym = gen.lookup(node[0])  # lookup the left-hand side
    # Coroutine intrinsics: intercept createCoro, dispatch and resume
    if sym.kind in {skProc, skCoroutine, skChoice}:
      let name = sym.name.ident.toLowerAscii
      if name == "createcoro":
        return gen.genCreateCoro(node)
      elif name == "dispatch":
        return gen.genDispatch(node)
      elif name == "resume":
        return gen.genCoroResume(node)
    case sym.kind
    of skType: # object construction
      if not gen.checkTypes and sym.tyKind == ttyAny:
        # gradual mode: calling an unknown/undeclared callee; evaluate
        # the arguments, drop them, and degrade to `any`.
        for arg in node[1..^1]:
          discard gen.genExpr(arg)
          gen.discardExpr()
        gen.clearExpr()
        return gen.module.sym"any"
      if sym.tyKind notin {ttyClass, ttyInterface, ttyObject}:
        # `lookup` prefers types over functions, so a call like
        # `pointer(x)` resolves to the builtin `pointer` type even when
        # a proc of that name exists (d3.js). A non-constructible type
        # can never be called, so fall back to a same-named callable.
        let fnSym = gen.funcLookup(gen.normName(node[0].ident))
        if fnSym != nil and fnSym.kind in {skProc, skChoice, skCoroutine}:
          return gen.procCall(node, fnSym)
        if not gen.checkTypes:
          # gradual mode: the named proc (if any) lives in an ancestor
          # scope the fresh proc generator cannot see; evaluate the
          # arguments, drop them, and degrade to `any`.
          for arg in node[1..^1]:
            discard gen.genExpr(arg)
            gen.discardExpr()
          gen.clearExpr()
          return gen.module.sym"any"
      elif sym.tyKind == ttyObject and not gen.checkTypes:
        # gradual mode: `lookup` prefers the builtin `object` type over
        # a same-named value (d3's `var object`, called as `object(row)`).
        # Prefer the value, like JS would.
        let vSym = gen.varLookup(gen.normName(node[0].ident))
        if vSym != nil:
          return gen.procCall(node, vSym)
        let fnSym = gen.funcLookup(gen.normName(node[0].ident))
        if fnSym != nil and fnSym.kind in {skProc, skChoice, skCoroutine}:
          return gen.procCall(node, fnSym)
      if sym.tyKind == ttyClass or sym.tyKind == ttyInterface:
        let dst = gen.allocTemp()
        gen.chunk.emit(opcRLoadNil)
        gen.chunk.emit(dst.uint16)
        gen.chunk.emit(uint16(0))
        gen.setExpr(dst, erkTemp)
        result = sym
      elif sym.tyKind == ttyObject:
        result = gen.objConstr(node, sym)
      else:
        node.error(ErrTypeIsNotAnObject % $sym.name)
    else: # procedure call
      # Indirect call through a variable holding a proc value
      # (`let f = greet; f("bob")`, `let f = o.greet; f("bob")`).
      # Direct calls use `opcCallD` with a procId; here the callee is
      # only known at runtime, so push it and use `opcCallI`.
      # Omitted optional params are filled with their defaults,
      # mirroring `callProc`, or `faker.password()` would underflow
      # the stack (CallI has no callee-side default handling).
      if sym.kind in skVars and sym.varTy != nil and
          sym.varTy.kind in {skProc, skChoice}:
        discard gen.genExpr(node[0])
        let calleeOp = gen.takeExpr()
        var argTypes: seq[Sym] = @[]
        var callRegs: seq[int]
        var callTemps: seq[bool]
        for arg in node[1..^1]:
          argTypes.add(gen.genExpr(arg))
          callRegs.add(gen.exprReg)
          callTemps.add(gen.exprKind == erkTemp)
          gen.clearExpr()
        var varTarget: Sym = nil
        if sym.varTy.kind == skProc:
          varTarget = sym.varTy
        else:
          varTarget = gen.findOverload(sym.varTy, argTypes, nil,
            quiet = true)
        var totalArgc = argTypes.len
        var targetParams: seq[ProcParam]
        if varTarget != nil and varTarget.kind == skProc:
          targetParams = varTarget.procParams
          totalArgc = max(totalArgc, targetParams.len)
        let argBase = gen.allocBlockTop(totalArgc)
        for i in 0..<callRegs.len:
          gen.emitMove(argBase + i, callRegs[i])
          if callTemps[i]:
            gen.freeTemp(callRegs[i])
        for i in callRegs.len ..< targetParams.len:
          let p = targetParams[i]
          if not p.isOpt and gen.checkTypes:
            node.error("missing required argument: " & p.name.ident)
          gen.genDefaultInto(p, argBase + i)
        let dst = gen.allocTemp()
        gen.chunk.emit(opcRCallI)
        gen.chunk.emit(dst.uint16)
        gen.chunk.emit(calleeOp.reg.uint16)
        gen.chunk.emit(argBase.uint16)
        gen.chunk.emit(totalArgc.uint8)
        for i in 0..<totalArgc:
          gen.freeTemp(argBase + i)
        gen.freeTaken(calleeOp)
        if varTarget != nil and varTarget.kind == skProc:
          if symHasResult(varTarget.procReturnTy):
            gen.setExpr(dst, erkTemp)
          else:
            gen.freeTemp(dst)
            gen.clearExpr()
          return varTarget.procReturnTy
        gen.setExpr(dst, erkTemp)
        return gen.module.sym"any"
      result = gen.procCall(node, sym)
  of nkDot:
    # the call is an indirect call or a method call
    let lhs = node[0]
    # Qualified `alias.proc(...)`: `import "x" as alias` binds the module
    # under a name. Unlike UFCS below, the receiver is a namespace, not
    # an argument — `faker.username(a)` is `username(a)` from that
    # module, not `username(faker, a)`. A real variable shadows the
    # alias, so `let faker = {...}` keeps object-method semantics.
    if lhs[0].kind == nkIdent and lhs[1].kind == nkIdent:
      let aliasName = gen.normName(lhs[0].ident)
      var shadowed = false
      try:
        shadowed = gen.varLookup(aliasName) != nil
      except CatchableError:
        discard
      if not shadowed and gen.module.importAlias(aliasName):
        let aliasProc = gen.lookupAliasProc(lhs[0], lhs[1])
        if aliasProc != nil and aliasProc.kind in {skProc, skChoice}:
          var argTypes: seq[Sym] = @[]
          var callRegs: seq[int]
          var callTemps: seq[bool]
          for arg in node[1..^1]:
            argTypes.add(gen.genExpr(arg))
            callRegs.add(gen.exprReg)
            callTemps.add(gen.exprKind == erkTemp)
            gen.clearExpr()
          gen.pendingArgs = callRegs
          gen.pendingArgTemps = callTemps
          return gen.callProc(aliasProc, argTypes, errorNode = node)
    # Object method `obj.fn(...)` where `fn` is a proc-valued field.
    # The receiver is already evaluated below; when its type carries a
    # proc-typed field with this name, call it directly (GetF + CallI)
    # instead of falling into UFCS, which would misbind to an unrelated
    # same-named global proc and crash overload resolution.
    if lhs[0].kind != nkIdent or lhs[1].kind == nkIdent:
      var recvTyProbe: Sym = nil
      try:
        if lhs[0].kind == nkIdent:
          let rSym = gen.lookup(lhs[0], quiet = true)
          if rSym != nil:
            recvTyProbe = if rSym.kind in skVars and rSym.varTy != nil:
              rSym.varTy else: rSym
      except CatchableError:
        discard
      if recvTyProbe != nil and recvTyProbe.kind == skType and
          recvTyProbe.tyKind == ttyObject and lhs[1].kind == nkIdent:
        let mRaw = lhs[1].ident
        let mProbe = gen.normName(mRaw)
        var fProbeFound = false
        var fProbe: ObjectField
        if recvTyProbe.objectFields.hasKey(mRaw):
          fProbe = recvTyProbe.objectFields[mRaw]
          fProbeFound = true
        elif recvTyProbe.objectFields.hasKey(mProbe):
          fProbe = recvTyProbe.objectFields[mProbe]
          fProbeFound = true
        else:
          for k, v in recvTyProbe.objectFields:
            if gen.normName(k) == mProbe:
              fProbe = v
              fProbeFound = true
              break
        if fProbeFound:
          if fProbe.ty != nil and fProbe.ty.kind in {skProc, skChoice}:
            discard gen.genExpr(lhs[0])
            let recvOp = gen.takeExpr()
            let calleeReg = gen.allocTemp()
            gen.chunk.emit(opcRGetF)
            gen.chunk.emit(calleeReg.uint16)
            gen.chunk.emit(recvOp.reg.uint16)
            gen.chunk.emit(fProbe.id.uint16)
            gen.freeTaken(recvOp)
            var argTypes: seq[Sym] = @[]
            var callRegs: seq[int]
            var callTemps: seq[bool]
            for arg in node[1..^1]:
              argTypes.add(gen.genExpr(arg))
              callRegs.add(gen.exprReg)
              callTemps.add(gen.exprKind == erkTemp)
              gen.clearExpr()
            var probeTarget: Sym = nil
            if fProbe.ty.kind == skProc:
              probeTarget = fProbe.ty
            else:
              probeTarget = gen.findOverload(fProbe.ty, argTypes, nil,
                quiet = true)
            var totalArgc = argTypes.len
            var targetParams: seq[ProcParam]
            if probeTarget != nil and probeTarget.kind == skProc:
              targetParams = probeTarget.procParams
              totalArgc = max(totalArgc, targetParams.len)
            let argBase = gen.allocBlockTop(totalArgc)
            for i in 0..<callRegs.len:
              gen.emitMove(argBase + i, callRegs[i])
              if callTemps[i]:
                gen.freeTemp(callRegs[i])
            for i in callRegs.len ..< targetParams.len:
              let p = targetParams[i]
              if not p.isOpt and gen.checkTypes:
                node.error("missing required argument: " & p.name.ident)
              gen.genDefaultInto(p, argBase + i)
            let dst = gen.allocTemp()
            gen.chunk.emit(opcRCallI)
            gen.chunk.emit(dst.uint16)
            gen.chunk.emit(calleeReg.uint16)
            gen.chunk.emit(argBase.uint16)
            gen.chunk.emit(totalArgc.uint8)
            for i in 0..<totalArgc:
              gen.freeTemp(argBase + i)
            gen.freeTemp(calleeReg)
            if probeTarget != nil and probeTarget.kind == skProc:
              if symHasResult(probeTarget.procReturnTy):
                gen.setExpr(dst, erkTemp)
              else:
                gen.freeTemp(dst)
                gen.clearExpr()
              return probeTarget.procReturnTy
            gen.setExpr(dst, erkTemp)
            return gen.module.sym"any"
    var callee: Sym = nil
    when not defined(features.vancode.disableUFCS):
      # UFCS: `a.b(...)` resolves `b` as a proc taking the receiver
      # first. JS has no UFCS, so JS-like frontends can disable this
      # with `-d:features.vancode.disableUFCS`; unknown methods then
      # take the generic dynamic path below instead of binding to an
      # unrelated same-named proc.
      try:
        callee = gen.lookup(lhs[1], quiet = true)
      except CatchableError:
        discard
    if callee == nil:
      if not gen.checkTypes:
        # gradual mode: indirect call on an unknown method (e.g. an
        # IIFE over untyped JS); evaluate everything, drop it all.
        discard gen.genExpr(lhs[0])
        gen.discardExpr()
        for arg in node[1..^1]:
          discard gen.genExpr(arg)
          gen.discardExpr()
        gen.clearExpr()
        return gen.module.sym"any"
      assert false, "indirect calls are not implemented yet: " & node.render
    else:
      var argTypes: seq[Sym] = @[]
      var callRegs: seq[int]
      var callTemps: seq[bool]
      argTypes.add(gen.genExpr(lhs[0]))
      callRegs.add(gen.exprReg)
      callTemps.add(gen.exprKind == erkTemp)
      gen.clearExpr()
      for arg in node[1..^1]:
        argTypes.add(gen.genExpr(arg))
        callRegs.add(gen.exprReg)
        callTemps.add(gen.exprKind == erkTemp)
        gen.clearExpr()
      gen.pendingArgs = callRegs
      gen.pendingArgTemps = callTemps
      result = gen.callProc(callee, argTypes, errorNode = node)
  else:
    # the call is an indirect call (e.g. an IIFE `(fn)(args)`)
    if node[0].kind == nkCall and node[0].len > 1 and
       node[0][0].kind == nkIdent and node[0][0].ident == "new" and
       node[0][1].kind in {nkIdent, nkDot}:
      # `new X(args)` marker from a JS-like frontend: validate the
      # construction as a direct call of X, preserving class
      # construction and honest errors for unknown callees.
      var inner = newCall(node[0][1])
      inner.ln = node.ln
      inner.col = node.col
      for a in node[1..^1]: inner.add(a)
      return gen.call(inner)
    if not gen.checkTypes:
      # gradual mode: evaluate callee and arguments, drop the values,
      # degrade to `any`. A proc literal produces no value at its
      # definition site (genProc emits into its own chunk), so only
      # non-proc callees leave a value to discard.
      discard gen.genExpr(node[0])
      if node[0].kind != nkProc:
        gen.discardExpr()
      for arg in node[1..^1]:
        discard gen.genExpr(arg)
        gen.discardExpr()
      gen.clearExpr()
      return gen.module.sym"any"
    assert false, "indirect calls are not implemented yet: " & node.render

proc genDynGetField(fieldName: string, recvTy: Sym, node: Node): Sym {.codegen.} =
  ## Gradual-mode unknown-field read. With
  ## `-d:features.vancode.dynGetField`, resolve the field by name at
  ## runtime through the `opcRGetDyn` opcode (the receiver is the current
  ## expression result; the key loads here). Misses and nil bases yield
  ## nil instead of reading a stale slot. Returns the `any` type
  ## either way. Without the flag, keep the legacy positional GetF 0.
  let recv = gen.takeExpr()
  let dst = if recv.kind == erkTemp: recv.reg else: gen.allocTemp()
  when defined(features.vancode.dynGetField):
    let keyReg = gen.allocTemp()
    gen.chunk.emit(opcRLoadS)
    gen.chunk.emit(keyReg.uint16)
    gen.chunk.emit(gen.chunk.getString(fieldName))
    gen.chunk.emit(opcRGetDyn)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(recv.reg.uint16)
    gen.chunk.emit(keyReg.uint16)
    gen.freeTemp(keyReg)
  else:
    gen.chunk.emit(opcRGetF)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(recv.reg.uint16)
    gen.chunk.emit(0'u16)
  gen.setExpr(dst, erkTemp)
  result = gen.module.sym"any"

proc genDynSetField(fieldName: string, value: Node): Sym {.codegen.} =
  ## Gradual-mode unknown-field store. With
  ## `-d:features.vancode.dynSetField`, resolve the field by name at
  ## runtime through the `opcRSetDyn` opcode (the receiver is the current
  ## expression result; the key loads here, then the value). The stored
  ## value is the assignment result (JS assignment completes with it);
  ## nil base throws. Without the flag, keep the legacy drop.
  let recv = gen.takeExpr()
  when defined(features.vancode.dynSetField):
    let keyReg = gen.allocTemp()
    gen.chunk.emit(opcRLoadS)
    gen.chunk.emit(keyReg.uint16)
    gen.chunk.emit(gen.chunk.getString(fieldName))
    discard gen.genExpr(value)
    let valOp = gen.takeExpr()
    let dst = gen.allocTemp()
    gen.chunk.emit(opcRSetDyn)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(recv.reg.uint16)
    gen.chunk.emit(keyReg.uint16)
    gen.chunk.emit(valOp.reg.uint16)
    gen.freeTemp(keyReg)
    gen.freeTaken(recv)
    gen.freeTaken(valOp)
    gen.setExpr(dst, erkTemp)
    return gen.module.sym"any"
  discard gen.genExpr(value)
  gen.discardExpr()
  gen.freeTaken(recv)
  gen.clearExpr()
  result = gen.module.sym"any"

proc genDynOp*(node: Node): Sym {.codegen.} =
  ## Dynamic operator node (`nkDynOp`): `[opIdent, operand...]`. With
  ## `-d:features.vancode.dynOps`, emit `opcDynOp` (operands evaluate
  ## left to right, exactly once) and return the operator's result
  ## type. Without the flag, fall back to a host call by the generic
  ## operator name (frontends may override via the
  ## "dynFallbackName" voodoo case); a missing host proc is a clear
  ## compile error rather than a silent stranded operand.
  let opName = if node.len > 0 and node[0].kind == nkIdent: node[0].ident else: ""
  let arity = node.len - 1
  var opId: DynOpId
  var hostName = ""
  var legacyName = ""
    ## Legacy JS-frontend spelling tried when no generic-named host
    ## proc is registered (flag-off compatibility shim; frontends
    ## override either name via the "dynFallbackName" hook below).
  var resultTy = "any"
  if arity == 2:
    case opName
    of "+": opId = dopAdd; hostName = "+"; legacyName = "jsAdd"
    of "-": opId = dopSub; hostName = "-"; legacyName = "jsSub"; resultTy = "float"
    of "*": opId = dopMul; hostName = "*"; legacyName = "jsMul"; resultTy = "float"
    of "/": opId = dopDiv; hostName = "/"; legacyName = "jsDiv"; resultTy = "float"
    of "%": opId = dopMod; hostName = "%"; legacyName = "jsMod"; resultTy = "float"
    of "**": opId = dopPow; hostName = "**"; resultTy = "float"
    of "==": opId = dopEq; hostName = "=="; legacyName = "jsEq"; resultTy = "bool"
    of "!=": opId = dopNe; hostName = "!="; legacyName = "jsNe"; resultTy = "bool"
    of "<": opId = dopLt; hostName = "<"; legacyName = "jsLt"; resultTy = "bool"
    of "<=": opId = dopLe; hostName = "<="; legacyName = "jsLe"; resultTy = "bool"
    of ">": opId = dopGt; hostName = ">"; legacyName = "jsGt"; resultTy = "bool"
    of ">=": opId = dopGe; hostName = ">="; legacyName = "jsGe"; resultTy = "bool"
    of "&": opId = dopBitAnd; hostName = "&"; legacyName = "jsBitAnd"; resultTy = "int"
    of "|": opId = dopBitOr; hostName = "|"; legacyName = "jsBitOr"; resultTy = "int"
    of "^": opId = dopBitXor; hostName = "^"; legacyName = "jsBitXor"; resultTy = "int"
    of "<<": opId = dopShl; hostName = "<<"; legacyName = "jsShl"; resultTy = "int"
    of ">>": opId = dopShr; hostName = ">>"; legacyName = "jsShr"; resultTy = "int"
    of ">>>": opId = dopUshr; hostName = ">>>"; legacyName = "jsUShr"; resultTy = "int"
    else:
      node.error("unknown dynamic operator '$1'" % opName)
  elif arity == 1:
    case opName
    of "-": opId = dopNeg; hostName = "neg"; legacyName = "jsNeg"; resultTy = "float"
    of "+": opId = dopPos; hostName = "pos"; legacyName = "jsPos"; resultTy = "float"
    of "!", "not": opId = dopNot; hostName = "not"; legacyName = "jsNot"; resultTy = "bool"
    of "~": opId = dopBitNot; hostName = "bitNot"; legacyName = "jsBitNot"; resultTy = "int"
    of "typeof": opId = dopTypeof; hostName = "typeof"; legacyName = "jsTypeof"; resultTy = "string"
    else:
      node.error("unknown dynamic unary operator '$1'" % opName)
  else:
    node.error("dynamic operator '$1' takes 1 or 2 operands" % opName)
  let preHookName = hostName
  extendableCase "dynFallbackName":
    case opName
    else: discard
  when defined(features.vancode.dynOps):
    var ops: seq[tuple[reg: int, kind: ExprKind]]
    for i in 1 ..< node.len:
      discard gen.genExpr(node[i])
      ops.add(gen.takeExpr())
    let
      aOp = ops[0]
      bReg = if ops.len > 1: ops[1].reg else: 0xFFFF
      dst = if aOp.kind == erkTemp: aOp.reg else: gen.allocTemp()
    gen.chunk.emit(opcRDynOp)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(aOp.reg.uint16)
    gen.chunk.emit(bReg.uint16)
    gen.chunk.emit(opId.uint8)
    if ops.len > 1:
      gen.freeTaken(ops[1])
    gen.setExpr(dst, erkTemp)
    return gen.module.sym(resultTy)
  # Fallback resolution order: frontend hook override, then the
  # legacy frontend spelling, then the generic name (syslib's own
  # typed overloads would otherwise shadow the dynamic impl).
  var procSym: Sym = nil
  var foundName = hostName
  if hostName != preHookName:
    procSym = gen.lookup(ast.newIdent(hostName), quiet = true)
  elif legacyName.len > 0:
    procSym = gen.lookup(ast.newIdent(legacyName), quiet = true)
    if procSym != nil: foundName = legacyName
  if procSym == nil:
    procSym = gen.lookup(ast.newIdent(hostName), quiet = true)
    foundName = hostName
  if procSym == nil:
    let msg = "dynamic operator '" & opName &
      "' needs -d:features.vancode.dynOps or a host proc named '" &
      hostName & "'"
    node.error(msg)
  var callN = ast.newTree(nkCall, ast.newIdent(foundName))
  callN.ln = node.ln
  callN.col = node.col
  for i in 1 ..< node.len:
    callN.add(node[i])
  result = gen.call(callN)

proc genPatOp*(node: Node): Sym {.codegen.} =
  ## Pattern shape operation node (`nkPatOp`): `[opIdent, operand...]`.
  ## With `-d:features.vancode.patOps`, emit `opcPatOp` (operands
  ## evaluate left to right, exactly once). Without the flag, fall
  ## back to the legacy host calls by name (`patRoot`, `arrSpread`,
  ## ...; `objSpread` packs its source the way `Object.assign` does);
  ## a missing host proc is a clear compile error.
  let opName = if node.len > 0 and node[0].kind == nkIdent: node[0].ident else: ""
  let arity = node.len - 1
  var opId: PatOpId
  var hostName = ""
  var legacyName = ""
  var resultTy = "any"
  var packSrc = false
  case opName
  of "patRoot":
    if arity != 1: node.error("patRoot takes 1 operand")
    opId = popRootObj; hostName = "patRoot"
  of "patRootArr":
    if arity != 1: node.error("patRootArr takes 1 operand")
    opId = popRootArr; hostName = "patRootArr"
  of "isArray":
    if arity != 1: node.error("isArray takes 1 operand")
    opId = popIsArray; hostName = "isArray"; legacyName = "jsIsArray"
    resultTy = "bool"
  of "arrSpread":
    if arity != 1: node.error("arrSpread takes 1 operand")
    opId = popArrSpread; hostName = "arrSpread"
  of "arrTail":
    if arity != 2: node.error("arrTail takes 2 operands")
    opId = popArrTail; hostName = "arrTail"
  of "objRest":
    if arity != 2: node.error("objRest takes 2 operands")
    opId = popObjRest; hostName = "objRest"
  of "objSpread":
    if arity != 2: node.error("objSpread takes 2 operands")
    opId = popObjSpread; hostName = "objAssign"; packSrc = true
  of "deleteProp":
    if arity != 2: node.error("deleteProp takes 2 operands")
    opId = popDeleteProp; hostName = "deleteProp"; resultTy = "bool"
  of "arrConcat":
    if arity != 2: node.error("arrConcat takes 2 operands")
    opId = popArrConcat; hostName = "arrConcat"
  else:
    node.error("unknown pattern operation '$1'" % opName)
  let preHookName = hostName
  extendableCase "patFallbackName":
    case opName
    else: discard
  when defined(features.vancode.patOps):
    var ops: seq[tuple[reg: int, kind: ExprKind]]
    for i in 1 ..< node.len:
      discard gen.genExpr(node[i])
      ops.add(gen.takeExpr())
    let
      aOp = ops[0]
      bReg = if ops.len > 1: ops[1].reg else: 0xFFFF
      dst = if aOp.kind == erkTemp: aOp.reg else: gen.allocTemp()
    gen.chunk.emit(opcRPatOp)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(aOp.reg.uint16)
    gen.chunk.emit(bReg.uint16)
    gen.chunk.emit(opId.uint8)
    if ops.len > 1:
      gen.freeTaken(ops[1])
    gen.setExpr(dst, erkTemp)
    return gen.module.sym(resultTy)
  # Resolution order as in genDynOp: hook, legacy, generic.
  var procSym: Sym = nil
  var foundName = hostName
  if hostName != preHookName:
    procSym = gen.lookup(ast.newIdent(hostName), quiet = true)
  elif legacyName.len > 0:
    procSym = gen.lookup(ast.newIdent(legacyName), quiet = true)
    if procSym != nil: foundName = legacyName
  if procSym == nil:
    procSym = gen.lookup(ast.newIdent(hostName), quiet = true)
    foundName = hostName
  if procSym == nil:
    let msg = "pattern operation '" & opName &
      "' needs -d:features.vancode.patOps or a host proc named '" &
      hostName & "'"
    node.error(msg)
  var callN = ast.newTree(nkCall, ast.newIdent(foundName))
  callN.ln = node.ln
  callN.col = node.col
  if packSrc:
    callN.add(node[1])
    let packed = ast.newTree(nkArray)
    packed.add(node[2])
    callN.add(packed)
  else:
    for i in 1 ..< node.len:
      callN.add(node[i])
  result = gen.call(callN)

proc genGetField*(node: Node): Sym {.codegen.} =
  extendableCase "codegenGetField":
    case node.kind
    else: discard

  # Qualified `alias.proc` / `alias.proc(...)`: `import "x" as alias`
  # binds the module under a name. A real variable shadows the alias,
  # so `let faker = {...}` keeps object semantics; otherwise the name
  # is a namespace, not a value, and must resolve before the receiver
  # is evaluated below (which would error as undeclared).
  if node[0].kind == nkIdent:
    let aliasProbe = gen.normName(node[0].ident)
    var shadowed = false
    try:
      shadowed = gen.varLookup(aliasProbe) != nil
    except CatchableError:
      discard
    if not shadowed:
      try:
        if gen.funcLookup(aliasProbe) != nil:
          shadowed = true
      except CatchableError:
        discard
    if not shadowed and gen.module.importAlias(aliasProbe):
      if node[1].kind == nkCall and node[1][0].kind == nkIdent:
        let aliasProc = gen.lookupAliasProc(node[0], node[1][0])
        if aliasProc != nil and aliasProc.kind in {skProc, skChoice}:
          var argTypes: seq[Sym] = @[]
          var callRegs: seq[int]
          var callTemps: seq[bool]
          for arg in node[1].children[1..^1]:
            argTypes.add(gen.genExpr(arg))
            callRegs.add(gen.exprReg)
            callTemps.add(gen.exprKind == erkTemp)
            gen.clearExpr()
          gen.pendingArgs = callRegs
          gen.pendingArgTemps = callTemps
          return gen.callProc(aliasProc, argTypes, node)
        let aliasVar = gen.lookupAliasVar(node[0], node[1][0])
        if aliasVar != nil:
          node[1].error(ErrNonExistentField % [
            node[1][0].ident, "alias " & node[0].ident])
      elif node[1].kind == nkIdent:
        let aliasProc = gen.lookupAliasProc(node[0], node[1])
        if aliasProc != nil and aliasProc.kind in {skProc, skChoice}:
          # Push the proc value with its defining script's path, not
          # the current chunk's: imported procs live in another script.
          var srcPath = gen.chunk.file
          var pid = -1
          if aliasProc.kind == skProc:
            if aliasProc.src.isSome(): srcPath = aliasProc.src.get()
            pid = aliasProc.procId.int
          elif aliasProc.choices.len > 0 and
              aliasProc.choices[0].kind == skProc:
            let c0 = aliasProc.choices[0]
            if c0.src.isSome(): srcPath = c0.src.get()
            pid = c0.procId.int
          if pid >= 0:
            let dst = gen.allocTemp()
            gen.chunk.emit(opcRLoadProc)
            gen.chunk.emit(dst.uint16)
            gen.chunk.emit(gen.chunk.getString(srcPath))
            gen.chunk.emit(pid.uint16)
            gen.setExpr(dst, erkTemp)
            return aliasProc
        let aliasVar = gen.lookupAliasVar(node[0], node[1])
        if aliasVar != nil:
          # Exported variable: load its value. Globals live under the
          # canonical name; locals cannot be exported, so LoadG suffices.
          let dst = gen.allocTemp()
          gen.chunk.emit(opcRLoadG)
          gen.chunk.emit(dst.uint16)
          gen.chunk.emit(gen.chunk.getString(gen.normName(node[1].ident)))
          gen.setExpr(dst, erkTemp)
          return aliasVar.varTy

  # Evaluate the receiver (can be an ident, bracket access, etc.)
  var recvSym = gen.genExpr(node[0], varUnwrap = false)
  let recvOp = gen.takeExpr()
  if recvSym == nil:
    node[0].error(ErrInvalidReceiver % $node[0])
  var valTy: Sym =
    if recvSym.kind in skVars: recvSym.varTy else: recvSym

  # Non-type receivers (e.g., proc value like `console` when defined as `function console(): object`)
  # have no tyKind field. Treat `a.b` / `a.b(x)` as UFCS `b(a, ...)` or fallback to generic field access for JS interop.
  if valTy.kind != skType:
    var
      calleeNode: Node
      argTypes: seq[Sym] = @[valTy]
      extraRegs: seq[int]
      extraTemps: seq[bool]
    case node[1].kind
    of nkIdent, nkIndex:
      calleeNode = node[1]
    of nkCall:
      calleeNode = node[1][0]
      for arg in node[1].children[1..^1]:
        argTypes.add(gen.genExpr(arg))
        extraRegs.add(gen.exprReg)
        extraTemps.add(gen.exprKind == erkTemp)
        gen.clearExpr()
    else:
      node[1].error(ErrInvalidField % $node[1])
    var fnSym: Sym = nil
    when not defined(features.vancode.disableUFCS):
      # UFCS: `a.b` / `a.b(x)` on a non-type receiver resolves `b` as a
      # proc taking the receiver first. Disabled for JS-like frontends.
      try:
        fnSym = gen.lookup(calleeNode, quiet = true)
      except CatchableError:
        fnSym = nil
    if fnSym == nil:
      # JS-global fallback: allow `console.log(x)` etc. without strict type.
      # Gradual field reads resolve by name when the flag is on.
      for i in 0..<extraRegs.len:
        if extraTemps[i]: gen.freeTemp(extraRegs[i])
      if node[1].kind == nkIdent and not gen.checkTypes:
        gen.setExpr(recvOp.reg, recvOp.kind)
        return gen.genDynGetField(node[1].ident, gen.module.sym"any", node)
      let dst = if recvOp.kind == erkTemp: recvOp.reg else: gen.allocTemp()
      gen.chunk.emit(opcRGetF)
      gen.chunk.emit(dst.uint16)
      gen.chunk.emit(recvOp.reg.uint16)
      gen.chunk.emit(0'u16)
      gen.setExpr(dst, erkTemp)
      return gen.module.sym"any"
    gen.pendingArgs = @[recvOp.reg] & extraRegs
    gen.pendingArgTemps = @[recvOp.kind == erkTemp] & extraTemps
    return gen.callProc(fnSym, argTypes, node)

  # Pointers: try UFCS first, fall back to FFI
  if valTy.tyKind == ttyPointer:
    if node[1].kind == nkCall:
      let calleeNode = node[1][0]
      var fnSym: Sym
      try:
        fnSym = gen.lookup(calleeNode)
      except:
        fnSym = nil
      if fnSym == nil or fnSym.kind != skProc:
        if policyAny in gen.policy.disallow or policyLoadDynlib in gen.policy.disallow:
          node.error(ErrPolicyViolation % "dynamic library loading is disabled")
        for arg in node[1].children[1..^1]:
          discard gen.genExpr(arg)
          gen.discardExpr()
        # Register backend: no FFIGetProc opcode (the stack path's opcode
        # has no decoder operands and desyncs its chunk; it never worked).
        # Evaluate for effects and yield a pointer-typed nil.
        gen.freeTaken(recvOp)
        let dst = gen.allocTemp()
        gen.chunk.emit(opcRLoadPointer)
        gen.chunk.emit(dst.uint16)
        gen.chunk.emit(uint16(ttyPointer))
        gen.setExpr(dst, erkTemp)
        return valTy
      # fnSym found as skProc — fall through to UFCS below
    # For nkIdent, also fall through to UFCS (treat as `ident(receiver)`)

  # JSON values use bracket notation: dot access is a compile error, so
  # it can never reach the UFCS fallback below and crash in `opcGetF`
  # (which only handles object storage). Method-style calls (`o.keys()`)
  # still go through UFCS.
  if valTy.tyKind == ttyJson and node[1].kind notin {nkBracket, nkCall}:
    if not gen.checkTypes:
      # Gradual mode: dynamic get instead of the guidance error.
      gen.setExpr(recvOp.reg, recvOp.kind)
      return gen.genDynGetField(node[1].ident, valTy, node)
    node[1].error("Use bracket notation to access JSON fields or items")

  if valTy.tyKind notin {ttyObject, ttyClass, ttyInterface}:
    # Only objects/classes/interfaces can be accessed with dot/bracket
    # For non object/json receiver: treat `a.b` as `b(a)` and `a.b(x)` as `b(a, x)`.
    # For JS interop (e.g., `var console: any`), allow unknown field as generic property.
    var
      calleeNode: Node
      argTypes: seq[Sym] = @[valTy]
      extraRegs: seq[int]
      extraTemps: seq[bool]

    case node[1].kind
    of nkIdent, nkIndex:
      calleeNode = node[1]
    of nkCall:
      calleeNode = node[1][0]
      for arg in node[1].children[1..^1]:
        argTypes.add(gen.genExpr(arg))
        extraRegs.add(gen.exprReg)
        extraTemps.add(gen.exprKind == erkTemp)
        gen.clearExpr()
    else:
      node[1].error(ErrInvalidField % $node[1])

    var fnSym: Sym = nil
    when not defined(features.vancode.disableUFCS):
      # UFCS: `a.b` / `a.b(x)` on a non-object receiver (e.g. `any`)
      # resolves `b` as a proc taking the receiver first. Disabled for
      # JS-like frontends; unknown fields then take the dynamic path.
      try:
        fnSym = gen.lookup(calleeNode, quiet = true)
      except CatchableError:
        discard
    if fnSym == nil:
      # A JSON receiver has no fields and no methods beyond the stdlib:
      # an unknown method is a compile error here, not a dynamic get
      # (GetF only handles object storage and would crash on the
      # JSON value at runtime).
      if valTy.tyKind == ttyJson and gen.checkTypes:
        let mName = if calleeNode.kind == nkIdent: calleeNode.ident
                    else: $node[1]
        node[1].error(ErrNonExistentField % [mName, "json"])
      # JS interop fallback: treat `console.log` where console is any as dynamic property.
      # Plain field reads resolve by name when the flag is on.
      for i in 0..<extraRegs.len:
        if extraTemps[i]: gen.freeTemp(extraRegs[i])
      if calleeNode.kind == nkIdent and not gen.checkTypes:
        gen.setExpr(recvOp.reg, recvOp.kind)
        return gen.genDynGetField(calleeNode.ident, valTy, node)
      let dst = if recvOp.kind == erkTemp: recvOp.reg else: gen.allocTemp()
      gen.chunk.emit(opcRGetF)
      gen.chunk.emit(dst.uint16)
      gen.chunk.emit(recvOp.reg.uint16)
      gen.chunk.emit(0'u16)
      gen.setExpr(dst, erkTemp)
      return gen.module.sym"any"
    gen.pendingArgs = @[recvOp.reg] & extraRegs
    gen.pendingArgTemps = @[recvOp.kind == erkTemp] & extraTemps
    return gen.callProc(fnSym, argTypes, node)

    # node[0].error(ErrTypeMismatch % [$valTy.name, "object|json"])

  # Method call on receiver: item.fn(...)
  if node[1].kind == nkCall:
    let callee = node[1][0]
    let mNameStrict = if callee.kind == nkIdent: callee.ident else: ""
    # Object method `obj.fn(...)` where `fn` is a proc-valued field.
    # The receiver is already on the stack (emitted at the top of this
    # proc). When its type carries a proc-typed field with this name,
    # call it directly (GetF + CallI) instead of UFCS, which would
    # misbind to an unrelated same-named global and crash overload
    # resolution. Checked before UFCS so `o.greet(x)` prefers the
    # field over a global `greet`.
    if valTy.kind == skType and valTy.tyKind == ttyObject and
        callee.kind == nkIdent:
      var mField: ObjectField
      var mFound = false
      if valTy.objectFields.hasKey(mNameStrict):
        mField = valTy.objectFields[mNameStrict]
        mFound = true
      else:
        let mNorm = gen.normName(mNameStrict)
        if valTy.objectFields.hasKey(mNorm):
          mField = valTy.objectFields[mNorm]
          mFound = true
        else:
          for k, v in valTy.objectFields:
            if gen.normName(k) == mNorm:
              mField = v
              mFound = true
              break
      if mFound and mField.ty != nil and
          mField.ty.kind in {skProc, skChoice}:
        let calleeReg = gen.allocTemp()
        gen.chunk.emit(opcRGetF)
        gen.chunk.emit(calleeReg.uint16)
        gen.chunk.emit(recvOp.reg.uint16)
        gen.chunk.emit(mField.id.uint16)
        gen.freeTaken(recvOp)
        var argTypes: seq[Sym] = @[]
        var callRegs: seq[int]
        var callTemps: seq[bool]
        for arg in node[1].children[1..^1]:
          argTypes.add(gen.genExpr(arg))
          callRegs.add(gen.exprReg)
          callTemps.add(gen.exprKind == erkTemp)
          gen.clearExpr()
        var mTarget: Sym = nil
        if mField.ty.kind == skProc:
          mTarget = mField.ty
        else:
          mTarget = gen.findOverload(mField.ty, argTypes, nil,
            quiet = true)
        var totalArgc = argTypes.len
        var targetParams: seq[ProcParam]
        if mTarget != nil and mTarget.kind == skProc:
          targetParams = mTarget.procParams
          totalArgc = max(totalArgc, targetParams.len)
        let argBase = gen.allocBlockTop(totalArgc)
        for i in 0..<callRegs.len:
          gen.emitMove(argBase + i, callRegs[i])
          if callTemps[i]:
            gen.freeTemp(callRegs[i])
        for i in callRegs.len ..< targetParams.len:
          let p = targetParams[i]
          if not p.isOpt and gen.checkTypes:
            node.error("missing required argument: " & p.name.ident)
          gen.genDefaultInto(p, argBase + i)
        let dst = gen.allocTemp()
        gen.chunk.emit(opcRCallI)
        gen.chunk.emit(dst.uint16)
        gen.chunk.emit(calleeReg.uint16)
        gen.chunk.emit(argBase.uint16)
        gen.chunk.emit(totalArgc.uint8)
        for i in 0..<totalArgc:
          gen.freeTemp(argBase + i)
        gen.freeTemp(calleeReg)
        if mTarget != nil and mTarget.kind == skProc:
          if symHasResult(mTarget.procReturnTy):
            gen.setExpr(dst, erkTemp)
          else:
            gen.freeTemp(dst)
            gen.clearExpr()
          return mTarget.procReturnTy
        gen.setExpr(dst, erkTemp)
        return gen.module.sym"any"
    if valTy.kind == skType and valTy.tyKind in {ttyClass, ttyInterface}:
      if hasMember(valTy.name.ident, mNameStrict):
        for arg in node[1].children[1..^1]:
          discard gen.genExpr(arg)
          gen.discardExpr()
        let dst = if recvOp.kind == erkTemp: recvOp.reg else: gen.allocTemp()
        gen.chunk.emit(opcRGetF)
        gen.chunk.emit(dst.uint16)
        gen.chunk.emit(recvOp.reg.uint16)
        gen.chunk.emit(0'u16)
        gen.setExpr(dst, erkTemp)
        let memberTy = getMember(valTy.name.ident, mNameStrict)
        if memberTy != nil and memberTy.kind == skType and memberTy.tyKind != ttyVoid:
          return memberTy
        else: return gen.module.sym"any"
      else:
        if not gen.checkTypes:
          # gradual mode: unknown method on class/interface degrades
          # to a dynamic get (receiver already evaluated).
          for arg in node[1].children[1..^1]:
            discard gen.genExpr(arg)
            gen.discardExpr()
          gen.setExpr(recvOp.reg, recvOp.kind)
          let dst = if recvOp.kind == erkTemp: recvOp.reg else: gen.allocTemp()
          gen.chunk.emit(opcRGetF)
          gen.chunk.emit(dst.uint16)
          gen.chunk.emit(recvOp.reg.uint16)
          gen.chunk.emit(0'u16)
          gen.setExpr(dst, erkTemp)
          return gen.module.sym"any"
        node[1].error(ErrNonExistentField % [mNameStrict, $valTy])
    var fnSym: Sym = nil
    when not defined(features.vancode.disableUFCS):
      # UFCS: `a.b(x)` resolves `b` as a proc taking the receiver first.
      # Disabled for JS-like frontends; unknown methods then take the
      # generic dynamic path below.
      try:
        fnSym = gen.lookup(callee, quiet = true)
      except CatchableError:
        discard
    if fnSym != nil:
      var argTypes: seq[Sym] = @[valTy]  # receiver first
      var callRegs: seq[int] = @[recvOp.reg]
      var callTemps: seq[bool] = @[recvOp.kind == erkTemp]
      for arg in node[1].children[1..^1]:
        argTypes.add(gen.genExpr(arg))
        callRegs.add(gen.exprReg)
        callTemps.add(gen.exprKind == erkTemp)
        gen.clearExpr()
      gen.pendingArgs = callRegs
      gen.pendingArgTemps = callTemps
      return gen.callProc(fnSym, argTypes, node)
    else:
      # JS interop fallback for any/object etc.
      for arg in node[1].children[1..^1]:
        discard gen.genExpr(arg)
        gen.discardExpr()
      let dst = if recvOp.kind == erkTemp: recvOp.reg else: gen.allocTemp()
      gen.chunk.emit(opcRGetF)
      gen.chunk.emit(dst.uint16)
      gen.chunk.emit(recvOp.reg.uint16)
      gen.chunk.emit(0'u16)
      gen.setExpr(dst, erkTemp)
      return gen.module.sym"any"

  if node[1].kind notin {nkIdent, nkBracket}:
    node[1].error(ErrInvalidField % $node[1])

  # Resolve field name
  var fieldName: string
  if node[1].kind == nkIdent:
    fieldName = node[1].ident
  elif node[1].kind == nkBracket and node[1][0].kind == nkIdent:
    fieldName = node[1][0].ident

  # Direct object field access. Gradual mode takes the same static
  # slot as strict mode: expando adds append (existing ids stay
  # valid), deletes nil in place, and stores by name land in the
  # same slot. The one layout hazard is reassignment to a
  # differently-shaped object, handled by decaying the variable's
  # type at assignment time (see the ident-assignment branch), so
  # reads here only ever see the shape the ids were baked from.
  # This mirrors the store side, which never had the bypass.
  if valTy.tyKind == ttyObject and valTy.objectFields.hasKey(fieldName):
    let field = valTy.objectFields[fieldName]
    result = field.ty
    let dst = if recvOp.kind == erkTemp: recvOp.reg else: gen.allocTemp()
    gen.chunk.emit(opcRGetF)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(recvOp.reg.uint16)
    gen.chunk.emit(field.id.uint16)
    gen.setExpr(dst, erkTemp)
  elif valTy.tyKind in {ttyClass, ttyInterface}:
    if hasMember(valTy.name.ident, fieldName):
      let memberTy = getMember(valTy.name.ident, fieldName)
      let dst = if recvOp.kind == erkTemp: recvOp.reg else: gen.allocTemp()
      gen.chunk.emit(opcRGetF)
      gen.chunk.emit(dst.uint16)
      gen.chunk.emit(recvOp.reg.uint16)
      gen.chunk.emit(0'u16)
      gen.setExpr(dst, erkTemp)
      if memberTy.kind == skType and memberTy.tyKind != ttyVoid:
        result = memberTy
      else: result = gen.module.sym"any"
    else:
      if not gen.checkTypes:
        # Gradual mode: unknown member degrades to a dynamic get.
        gen.setExpr(recvOp.reg, recvOp.kind)
        return gen.genDynGetField(fieldName, valTy, node)
      else:
        node[1].error(ErrNonExistentField % [fieldName, $valTy])
  else:
    var getter: Sym = nil
    when not defined(features.vancode.disableUFCS):
      # UFCS: a bare `a.b` resolves `b` as a proc taking the receiver
      # first (mirrors the method-call rule above). Disabled alongside
      # it for JS-like frontends; see `call` above.
      try:
        getter = gen.lookup(node[1], quiet = true)
      except CatchableError:
        discard
    if getter != nil:
      gen.pendingArgs = @[recvOp.reg]
      gen.pendingArgTemps = @[recvOp.kind == erkTemp]
      result = gen.callProc(getter, argTypes = @[valTy], errorNode = node)
    else:
      if not gen.checkTypes:
        # Gradual mode: unknown field degrades to a dynamic get.
        gen.setExpr(recvOp.reg, recvOp.kind)
        return gen.genDynGetField(fieldName, valTy, node)
      elif valTy.tyKind == ttyJson:
        node[1].error("Use bracket notation to access JSON fields or items")
      else:
        node[1].error(ErrNonExistentField % [fieldName, $valTy])

proc genArrayAccess*(node: Node): Sym {.codegen.} =
  # Handle array access using bracket notation.
  # also handles JSON object/array access using bracket notation.
  var valTy = gen.genExpr(node[0])
  let valOp = gen.takeExpr()
  var indexTy = gen.genExpr(node[1])
  let idxOp = gen.takeExpr()
  # unwrap value type if it's a variable
  if valTy.kind in skVars:  valTy = valTy.varTy

  # unwrap index type if it's a variable
  if indexTy.kind in skVars: indexTy = indexTy.varTy

  # Dynamic shapes go through the nil-safe `opcGetDyn` opcode instead
  # of the positional GetF / unchecked GetI (which miscompiled object
  # shapes with dynamic keys and crashed on strings/out-of-range).
  # Gradual mode always dispatches dynamically (unknown keys from
  # later stores, out-of-range reads yield nil); typed mode keeps its
  # static fast paths, except shapes that were corrupt or crashing
  # before (`any` receivers, strings, dynamic object keys), which
  # dispatch dynamically in both modes.
  if not gen.checkTypes or valTy.tyKind in {ttyAny, ttyString} or
      (valTy.tyKind == ttyObject and node[1].kind != nkString):
    let dst = if valOp.kind == erkTemp: valOp.reg else: gen.allocTemp()
    gen.chunk.emit(opcRGetDyn)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(valOp.reg.uint16)
    gen.chunk.emit(idxOp.reg.uint16)
    gen.freeTaken(idxOp)
    gen.setExpr(dst, erkTemp)
    return gen.module.sym"any"

  case valTy.tyKind
  of ttyJson:
    # generate the code for accessing a JSON array
    if gen.checkTypes and indexTy.tyKind notin {ttyInt, ttyString, ttyJson}:
      node[1].error(ErrTypeMismatch % [$indexTy.name, "int|string|json<int|string>"])
    let dst = if valOp.kind == erkTemp: valOp.reg else: gen.allocTemp()
    gen.chunk.emit(opcRGetJ)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(valOp.reg.uint16)
    gen.chunk.emit(idxOp.reg.uint16)
    gen.freeTaken(idxOp)
    gen.setExpr(dst, erkTemp)
    result = valTy
  of ttyObject:
    if gen.checkTypes and indexTy.tyKind != ttyString:
      node[1].error(ErrTypeMismatch % [$indexTy.name, "string"])
    # Allow bracket access for constant string keys
    if node[1].kind == nkString:
      let key = node[1].stringVal
      if valTy.objectFields.hasKey(key):
        let field = valTy.objectFields[key]
        let dst = if valOp.kind == erkTemp: valOp.reg else: gen.allocTemp()
        gen.chunk.emit(opcRGetF)
        gen.chunk.emit(dst.uint16)
        gen.chunk.emit(valOp.reg.uint16)
        gen.chunk.emit(field.id.uint16)
        gen.freeTaken(idxOp)
        gen.setExpr(dst, erkTemp)
        return field.ty
      elif not gen.checkTypes:
        # Gradual mode: unknown key degrades to a dynamic get.
        gen.freeTaken(idxOp)
        gen.setExpr(valOp.reg, valOp.kind)
        return gen.genDynGetField(key, valTy, node)
      else:
        node[1].error(ErrNonExistentField % [key, $valTy])
    # Non-string keys route through `opcRGetDyn` above; reaching here
    # would leave the evaluated operands unconsumed, so fail loudly.
    node[1].error(ErrTypeMismatch % [$indexTy.name, "string"])
  of ttyArray:
    if gen.checkTypes and indexTy.tyKind != ttyInt:
      node[1].error(ErrTypeMismatch % [$indexTy.name, "int"])
    let dst = if valOp.kind == erkTemp: valOp.reg else: gen.allocTemp()
    gen.chunk.emit(opcRGetI)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(valOp.reg.uint16)
    gen.chunk.emit(idxOp.reg.uint16)
    gen.freeTaken(idxOp)
    gen.setExpr(dst, erkTemp)
    if valTy.arrayTy == nil and not gen.checkTypes:
      # gradual mode: untyped array; dynamic get of `any`.
      return gen.module.sym"any"
    assert valTy.arrayTy != nil, "Array type must have an element type"
    return valTy.arrayTy
  else:
    let dst = if valOp.kind == erkTemp: valOp.reg else: gen.allocTemp()
    gen.chunk.emit(opcRGetI)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(valOp.reg.uint16)
    gen.chunk.emit(idxOp.reg.uint16)
    gen.freeTaken(idxOp)
    gen.setExpr(dst, erkTemp)
    result = valTy

proc genIf*(node: Node, isStmt: bool): Sym {.codegen.} =
  ## Generate code for an if expression/statement.
  if policyAny in gen.policy.disallow or policyConditionals in gen.policy.disallow:
    node.error(ErrPolicyViolation % "conditionals are disabled")

  # get some properties about the statement
  let
    hasElse = node.len mod 2 == 1
    branches =
      # separate the else branch from the rest of branches and conditions
      if hasElse: node[0..^2]
      else: node.children

  # then, we compile all the branches. Expression form joins every
  # branch result into one phi register (`joinReg`); statement form
  # needs no value at all.
  var jumpsToEnd: seq[int]
  let joinReg = if not isStmt: gen.allocTemp() else: -1
  for i in countup(0, branches.len - 1, 2):
    # first, we compile the condition and check its type
    let
      cond = branches[i]
      condTy = gen.genExpr(cond)
    let condOp = gen.takeExpr()
    if gen.checkTypes and condTy.tyKind notin {ttyBool, ttyJson}:
      cond.error(ErrTypeMismatch % [$condTy.name, "bool"])

    # if the condition is false, jump past the branch
    let afterBranch = gen.emitJumpIf(opcRJumpIfFalse, condOp.reg)
    gen.freeTaken(condOp)

    # otherwise, execute the body
    let
      branch = branches[i + 1]
      branchTy = gen.genBlock(branch, isStmt)
    if not isStmt:
      gen.moveExprTo(joinReg)

    # if the ``if`` is an expression, check its type
    if not isStmt:
      if result == nil: result = branchTy
      else:
        if gen.checkTypes and branchTy != result:
          branch.error(ErrTypeMismatch % [$branchTy.name, $result.name])

    # after the block is done, jump to the end of the whole statement
    gen.chunk.emit(opcRJump)
    jumpsToEnd.add(gen.chunk.emitHole(2))

    # we also need to fill in the previously created jump after the branch
    gen.chunk.patchHole(afterBranch)
    # after the branch, there's another branch or the end of the if statement

  # if we have an else branch, we need to compile it, too
  if hasElse:
    let
      elseBranch = node[^1]
      elseTy = gen.genBlock(elseBranch, isStmt)
    if not isStmt:
      gen.moveExprTo(joinReg)
    # check its type
    if not isStmt and gen.checkTypes and elseTy != result:
      elseBranch.error(ErrTypeMismatch % [$elseTy.name, $result.name])
  else:
    if not isStmt:
      # raise an error if the if statement is an expression and
      # the else branch is missing
      if not gen.checkTypes:
        # gradual mode: valueless if-expression degrades to `any`.
        result = gen.module.sym"any"
      else:
        node.error(ErrTypeMismatch % ["void", "expression"])

  # dummy byte target for forward jumps that skip past all code;
  # emit raw noop byte (emit(opcRNoop) silently drops it)
  gen.chunk.code.add(Opcode.opcRNoop.uint8)
  gen.chunk.addLineInfo(1)

  # finally, fill all the jump gaps
  for jmp in jumpsToEnd:
    # patch targeting the dummy noop byte (codeLen - 1), not past end
    gen.chunk.fillHole(jmp, uint16(gen.chunk.code.len - jmp))

  # if the 'if' is an expression, its value is the join register
  if isStmt:
    gen.clearExpr()
    result = gen.module.sym"void"
  else:
    gen.setExpr(joinReg, erkTemp)

proc genParam(name: Node, ty: Sym, sym: Sym = nil, isMut, isOpt = false): ProcParam =
  (name, ty, sym, isMut, isOpt)

proc collectParams*(formalParams: Node,
              genericParams: Option[seq[Sym]] = none(seq[Sym])): seq[ProcParam] {.codegen.} =
  # Helper used to collect parameters from an
  # `nkFormalParams` to a `seq[ProcParam]`
  if formalParams.len == 0: return
  for defs in formalParams[1..^1]:
    let
      rawTyNode = defs[^2]
      tyNode =
        if rawTyNode.kind == nkVarTy: rawTyNode.varType
        else: rawTyNode
      defaultNode = defs[^1]

    # Resolve declared parameter type (always from type position).
    var paramTy: Sym
    if tyNode.kind == nkEmpty:
      paramTy = gen.module.sym"stmt"
    elif tyNode.kind == nkIndex and tyNode[0].kind == nkIdent and tyNode[0].ident == "array":
      let
        baseArraySym = gen.lookup(tyNode[0])
        elemTy = gen.lookup(tyNode[1])
      paramTy = gen.instantiate(baseArraySym, @[elemTy], tyNode)
      paramTy.arrayTy = elemTy
    else:
      paramTy = gen.lookup(tyNode)

    # Optional lightweight type-check for literal defaults.
    if defaultNode.kind != nkEmpty:
      var defaultTy: Sym = nil
      case defaultNode.kind
      of nkBool, nkInt, nkFloat, nkString, nkRegex, nkNil, nkArray, nkObjectStorage:
        defaultTy = gen.getDefaultSym(defaultNode.kind)
      of nkIdent:
        let s = gen.lookup(defaultNode, quiet = true)
        if s != nil:
          defaultTy = unwrapType(s)
      else:
        discard

      if gen.checkTypes and defaultTy != nil and not unwrapType(defaultTy).sameType(unwrapType(paramTy)):
        defaultNode.error(ErrTypeMismatch % [$unwrapType(defaultTy).name, $unwrapType(paramTy).name])

    # Build ProcParam entries (one per declared name).
    for name in defs[0..^3]:
      if name.kind notin {nkIdent, nkPostfix}:
        # Destructuring patterns (`([a, b]) => …`, `{x}` params) have
        # no single name to declare. Gradual mode skips them (uses
        # degrade to `any`); strict mode rejects them cleanly instead
        # of crashing in declareVar below.
        if not gen.checkTypes:
          continue
        name.error(ErrInvalidSymName % name.render)
      var pname = name
      when defined(features.vancode.gradualTypes):
        if pname.kind == nkPostfix and pname.len > 1 and
           pname[0].kind == nkIdent and pname[0].ident == "..." and
           pname[1].kind == nkIdent:
          # rest param marker from a JS-like frontend: declare the
          # inner name (no other frontend produces this shape)
          pname = pname[1]
      var implSym: Sym = nil
      let isOptional = defaultNode.kind != nkEmpty
      if isOptional:
        let defName =
          if pname.kind == nkIdent: pname.ident
          else: "param"
        implSym = newSym(
          skConst,
          newIdent("__default_" & defName & "_" & $gen.count()),
          impl = defaultNode
        )
      result.add(
        genParam(
          pname,
          paramTy,
          implSym,
          isMut = rawTyNode.kind == nkVarTy,
          isOpt = isOptional
        )
      )

proc collectGenericParams*(genericParams: Node): Option[seq[Sym]] {.codegen.} =
  # Helper used to collect and declare
  # generic parameters from an nkGenericParams.
  if genericParams.kind == nkEmpty: return
  result = some[seq[Sym]](@[])
  for defs in genericParams:
    let constraint =
      if defs[^2].kind == nkEmpty:
        gen.module.sym"any"
      else:
        gen.lookup(defs[^2])
    for name in defs[0..^3]:
      let sym = newSym(skGenericParam, name, impl = name)
      sym.constraint = constraint
      gen.addSym(sym)
      result.get.add(sym)

proc genProc*(node: Node, isInstantiation = false): Sym {.codegen.} =
  # Process and compile a procedure.
  # push a new scope for generic parameters, if any
  if not isInstantiation and node[1].kind != nkEmpty:
    gen.pushScope()
  # get some basic metadata
  let
    name = node[0]
    formalParams = node[2]
    body = node[3]
    genericParams =
      if not isInstantiation:
        gen.collectGenericParams(node[1])
      else:
        seq[Sym].none
    params = gen.collectParams(formalParams, genericParams)
    returnTy = # empty return type == void
      if formalParams[0].kind != nkEmpty:
        gen.lookup(formalParams[0])
      else:
        gen.module.sym"void"

  # forward declaration: register symbol but don't compile body
  if body.kind == nkEmpty:
    var (sym, theProc) =
      newProc(gen.script, name, impl = node,
                params, returnTy, kind = pkNative,
                genKind = gen.kind, caseSensitive = gen.sensitive)
    sym.genericParams = genericParams
    gen.addSym(sym, scopeOffset = ord(sym.genericParams.isSome))
    theProc.procId = gen.script.procs.len
    gen.script.procs.add(theProc)
    if sym.procExport:
      gen.script.procsExport.add(theProc)
    if not isInstantiation and sym.isGeneric:
      gen.popScope()
    return sym

  # check for matching forward declaration
  let nameIdent =
    if name.kind == nkPostfix: name[1]
    else: name
  let fwdMatchIdx = block:
    var idx = -1
    let lookupName = gen.normLower(nameIdent.ident)
    for i, fwd in gen.fwdDecl:
      let fwdName =
        if fwd[0].kind == nkPostfix: fwd[0][1]
        else: fwd[0]
      if gen.normLower(fwdName.ident) == lookupName:
        idx = i
        break
    idx

  if fwdMatchIdx >= 0:
    # Sync: compile body into the existing forward declaration's proc
    # Use lowered name since newProc normalizes idents to lowercase
    # (or the raw spelling when case-sensitive)
    let fwdLookup = gen.normLower(nameIdent.ident)
    let fwdSym = gen.funcLookup(fwdLookup)
    if fwdSym == nil:
      node.error("forward declaration registered but symbol not found")
      return nil
    var
      chunk = newChunk(gen.chunk.file)
      procGen = initCodeGen(gen.script, gen.module, chunk, gkProc,
        ctxAllocator =
          if gen.kind == gkToplevel: nil
          else: gen.ctxAllocator
      )
    when defined(features.vancode.gradualTypes):
      procGen.strictTypes = gen.strictTypes
      procGen.caseSensitive = gen.caseSensitive
    let theProc = gen.script.procs[fwdSym.procId]
    theProc.chunk = chunk
    chunk.file = gen.chunk.file
    procGen.procReturnTy = returnTy

    procGen.pushScope()
    for (pname, ty, implSym, isMut, isOpt) in params:
      var varType =
        if isMut: skVar
        else: skLet
      let param = procGen.declareVar(pname, varType, ty)
      param.varSet = true
    when defined(features.vancode.gradualTypes):
      if procGen.sensitive:
        # JS-like frontends: every function has an `arguments`
        # binding (`any`, so `arguments.length` / `arguments[i]`
        # validate even in strict mode). An explicit user param
        # named `arguments` (legal JS shadowing) wins.
        let argsIdent = newIdent("arguments")
        if procGen.lookup(argsIdent, quiet = true) == nil:
          discard procGen.declareVar(argsIdent, skLet, procGen.module.sym"any")

    if returnTy.tyKind != ttyVoid:
      let res = newIdent("result")
      procGen.declareVar(res, skVar, returnTy, isMagic = true)
      procGen.pushDefault(returnTy)
      procGen.popVar(res)

    discard procGen.genBlock(body, isStmt = true)

    if returnTy.tyKind != ttyVoid:
      let resultSym = procGen.lookup(newIdent("result"))
      procGen.chunk.emit(opcRReturnVal)
      procGen.chunk.emit(resultSym.varStackPos.uint16)
    else:
      procGen.chunk.emit(opcRReturnVoid)
    procGen.popScope()

    if not isInstantiation and fwdSym.isGeneric:
      gen.popScope()
    return fwdSym

  # normal function declaration (no forward decl)
  var (sym, theProc) =
    newProc(gen.script, name, impl = node,
              params, returnTy, kind = pkNative,
              genKind = gen.kind, caseSensitive = gen.sensitive)
  sym.genericParams = genericParams
  gen.addSym(sym, scopeOffset = ord(sym.genericParams.isSome))

  if not sym.isGeneric or isInstantiation:
    var
      chunk = newChunk(gen.chunk.file)
      procGen = initCodeGen(gen.script, gen.module, chunk, gkProc,
        ctxAllocator =
          if gen.kind == gkToplevel: nil
          else: gen.ctxAllocator
      )
    when defined(features.vancode.gradualTypes):
      procGen.strictTypes = gen.strictTypes
      procGen.caseSensitive = gen.caseSensitive
    theProc.chunk = chunk
    chunk.file = gen.chunk.file
    procGen.procReturnTy = returnTy

    procGen.pushScope()
    for (pname, ty, implSym, isMut, isOpt) in params:
      var varType =
        if isMut: skVar
        else: skLet
      let param = procGen.declareVar(pname, varType, ty)
      param.varSet = true
    when defined(features.vancode.gradualTypes):
      if procGen.sensitive:
        # JS-like frontends: every function has an `arguments` binding
        let argsIdent = newIdent("arguments")
        if procGen.lookup(argsIdent, quiet = true) == nil:
          discard procGen.declareVar(argsIdent, skLet, procGen.module.sym"any")

    if returnTy.tyKind != ttyVoid:
      let res = newIdent("result")
      procGen.declareVar(res, skVar, returnTy, isMagic = true)
      procGen.pushDefault(returnTy)
      procGen.popVar(res)

    theProc.procId = gen.script.procs.len
    gen.script.procs.add(theProc)
    if sym.procExport:
      gen.script.procsExport.add(theProc)

    discard procGen.genBlock(body, isStmt = true)

    if returnTy.tyKind != ttyVoid:
      let resultSym = procGen.lookup(newIdent("result"))
      procGen.chunk.emit(opcRReturnVal)
      procGen.chunk.emit(resultSym.varStackPos.uint16)
    else:
      procGen.chunk.emit(opcRReturnVoid)
    procGen.popScope()
  else:
    theProc.procId = gen.script.procs.len
    gen.script.procs.add(theProc)

  if not isInstantiation and sym.isGeneric:
    gen.popScope()
  result = sym

proc genTypeDef*(node: Node): Sym {.codegen.} =
  # Generates code for a type definition
  for defNode in node:
    extendableCase "codeGenTypeDef":
      case defNode.kind
      of nkObject:
        discard gen.genObject(defNode)
      else: discard # todo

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

proc reorderNamedArgs*(node: Node, target: Sym, errorNode: Node = nil): seq[Node] =
  ## Reorder call arguments with `nkColon` named args into declaration
  ## order. `node` is the call node, `target` the resolved overload.
  ## Returns args complete up to the last provided slot (middle gaps are
  ## filled with their defaults; trailing defaults are left for callProc).
  let en = if errorNode != nil: errorNode else: node
  let pn = paramNameList(target)
  var slots = newSeq[Node](pn.len)
  var posIdx = 0
  if node.len > 1:
    for a in node[1..^1]:
      let nm = namedArgName(a)
      if nm.len > 0:
        var idx = -1
        for i, p in pn:
          if p == nm or lowerName(p) == lowerName(nm):
            idx = i
            break
        if idx < 0:
          en.error("unknown parameter: " & nm)
          return @[]
        if slots[idx] != nil:
          en.error("duplicate argument for parameter: " & nm)
          return @[]
        slots[idx] = a[1]
      else:
        while posIdx < slots.len and slots[posIdx] != nil:
          inc posIdx
        if posIdx >= slots.len:
          en.error("too many positional arguments")
          return @[]
        slots[posIdx] = a
        inc posIdx
  var last = -1
  for i in 0 ..< slots.len:
    if slots[i] != nil:
      last = i
  if last < 0:
    return @[]
  for i in 0 .. last:
    if slots[i] == nil:
      let d = defaultArgNode(target, pn[i])
      if d == nil:
        en.error("missing required argument: " & pn[i])
        return @[]
      slots[i] = d
  return slots[0..last]

# This injects the extended module, which contains built-in procedures and types
injectExtendedModule()

when not declared(procCallOverwrite):
  proc procCall*(node: Node, procSym: Sym): Sym {.codegen.} =
    ## Generate code for a procedure call
    var target = procSym
    var argNodes: seq[Node]
    if node.len > 1:
      var hasNamed = false
      var posCount = 0
      var names: seq[string]
      for a in node[1..^1]:
        let nm = namedArgName(a)
        if nm.len > 0:
          hasNamed = true
          names.add(nm)
        else:
          inc posCount
      if hasNamed:
        target = matchNamedOverload(procSym, posCount, names, node)
        if target == nil:
          node.error("no overload matches the given named arguments")
          return gen.module.sym"any"
        argNodes = reorderNamedArgs(node, target, node)
      else:
        for a in node[1..^1]:
          argNodes.add(a)
    var argTypes: seq[Sym]
    var callRegs: seq[int]
    var callTemps: seq[bool]
    for arg in argNodes:
      let argSym: Sym = gen.genExpr(arg)
      assert argSym != nil, "Expression must return a symbol"
      argTypes.add(argSym)
      callRegs.add(gen.exprReg)
      callTemps.add(gen.exprKind == erkTemp)
      gen.clearExpr()
    gen.pendingArgs = callRegs
    gen.pendingArgTemps = callTemps
    return gen.callProc(target, argTypes, errorNode = node)

proc genExpr*(node: Node, varUnwrap = true): Sym {.codegen.} =
  # Generates code for an expression.
  extendableCase "codeGenExpr":
    case node.kind
    of nkBool, nkInt, nkFloat, nkString, nkRegex, nkNil:  # constants
      result = gen.pushConst(node)
    of nkIdent:                     # variables
      var symNode = gen.lookup(node)
      when defined(features.vancode.gradualTypes):
        if not gen.checkTypes and symNode != nil and symNode.kind == skType and
           symNode.tyKind != ttyAny:
          # gradual mode: a value binding shadows a same-named type.
          let vSym = gen.lookupValueFirst(node)
          if vSym != nil: symNode = vSym
      if not gen.checkTypes and symNode != nil and symNode.kind == skType and symNode.tyKind != ttyObject:
        # gradual mode: a bare type name in value position (e.g. an
        # undeclared JS global shadowing a type name like `array`).
        # Object construction above stays; everything else degrades
        # to the `any` default (reading `.varTy` below would crash).
        gen.pushDefault(gen.module.sym"any")
        return gen.module.sym"any"
      if not gen.checkTypes and symNode != nil and symNode.kind == skType and symNode.tyKind == ttyAny:
        # gradual mode: reading an undeclared name yields the `any`
        # default value instead of falling through to the no-push
        # `else` in `pushVar` below (which would unbalance the stack).
        gen.pushDefault(symNode)
        return symNode
      case symNode.kind:
        of skType:
          case symNode.tyKind
            of ttyObject:
              # object construction from type identifier
              return gen.objConstr(node, symNode, constructFromIdent = true)
            else: discard
        else: discard
      # push the variable's value onto the stack
      gen.pushVar(symNode)
      if symNode.kind == skProc:
        return symNode
      return (
        if varUnwrap: symNode.varTy
        else: symNode
      )
    of nkAwait: result = gen.genAwait(node)
    of nkThen: result = gen.genThen(node)
    of nkPrefix:
      result = gen.prefix(node)
    of nkInfix:
      extendableCase "codegenInfixExpr":
        case node[0].ident:
        else:
          result = gen.infix(node)
    of nkDot:
      # handle field access using dot notation `$a.b`
      result = gen.genGetField(node)
    of nkBracket:
      # handle array access using square brackets `$a[0]`
      result = gen.genArrayAccess(node)
    of nkCall:                      # calls and object construction
      result = gen.call(node)
    of nkIf:                        # if expressions
      result = gen.genIf(node, isStmt = false)
    of nkArray:
      result = gen.genArray(node)        # array declaration
    of nkTuple:
      result = gen.genTuple(node)        # tuple/sequence expression
    of nkDynOp:
      result = gen.genDynOp(node)        # dynamic operator expression
    of nkPatOp:
      result = gen.genPatOp(node)        # pattern shape operation
    of nkObjectStorage:
      result = gen.genObjectStorage(node)
    of nkObject:
      result = gen.genObject(node)
      gen.clearExpr()
    of nkProc:
      result = gen.genProc(node)
      gen.clearExpr()
    of nkPostfix:
      # `x++` / `x--`: in-place inc/dec produces no value (like `=`),
      # so this returns `void` and works both as a statement and as
      # an assignment RHS (where the checker then applies).
      let op = if node.len == 2 and node[0].kind == nkIdent: node[0].ident else: ""
      if node.len == 2 and node[1].kind == nkIdent and op in ["++", "--"]:
        let sym = gen.lookup(node[1], quiet = true)
        if sym != nil and sym.kind == skVar and sym.varLocal:
          let vty = sym.varTy
          if vty != nil and vty.kind == skType and vty.tyKind == ttyInt:
            if op == "++":
              gen.chunk.emit(opcRInc)
              gen.chunk.emit(sym.varStackPos.uint16)
            else:
              gen.chunk.emit(opcRDec)
              gen.chunk.emit(sym.varStackPos.uint16)
            gen.clearExpr()
            return gen.module.sym"void"
      if not gen.checkTypes:
        # gradual mode: non-int or unknown operand; evaluate for
        # effects, drop the value, no result.
        discard gen.genExpr(node[1])
        gen.discardExpr()
        gen.clearExpr()
        return gen.module.sym"void"
      if node.len == 2 and node[1].kind == nkIdent:
        # strict: surface unknown names precisely before the void error.
        discard gen.lookup(node[1])
      debugEcho "Unsupported node kind in genExpr: " & $node.kind
      node.error(ErrValueIsVoid)
    else:
      # handle statement-like nodes used as lazy-injected macro bodies
      if node.kind in vanCodeStmtNodeKinds:
        # emit the statement into the current chunk (this will produce the
        # code the macro expects as the default 'body' param)
        discard gen.genBlock(node, isStmt = true)
        if gen.module.sym"stmt".isNil:
          return gen.module.sym"any"
        return gen.module.sym"stmt"

      debugEcho "Unsupported node kind in genExpr: " & $node.kind
      node.error(ErrValueIsVoid)

proc tryElideWhile*(node: Node): bool {.codegen.} =
  ## Tries to elide a simple monotonic while-loop into O(1) code.
  ## Supported patterns:
  ##   while i <  N: inc(i) / i = i + 1
  ##   while i <= N: inc(i) / i = i + 1
  ##   while i >  N: dec(i) / i = i - 1
  ##   while i >= N: dec(i) / i = i - 1
  ## Also allows extra trivially-dead local var/let/const declarations
  ## in the loop body (e.g. `var x = 0`), as long as they don't affect control flow.
  if node.len < 2: return false
  let
    cond = node[0]
    body = node[1]

  # Condition must be: <ident> <op> <int>
  if cond.kind != nkInfix or cond[0].kind != nkIdent: return false
  let op = cond[0].ident
  if op notin ["<", "<=", ">", ">="]: return false
  if cond[1].kind != nkIdent or cond[2].kind != nkInt: return false

  let loopVarNode = cond[1]
  let loopSym = gen.lookup(loopVarNode, quiet = true)
  if loopSym == nil or loopSym.kind != skVar: return false
  if unwrapType(loopSym.varTy).tyKind != ttyInt: return false

  proc isPureLiteralExpr(n: Node): bool =
    case n.kind
    of nkEmpty, nkBool, nkInt, nkFloat, nkString, nkRegex, nkNil:
      true
    else:
      false

  proc isTriviallyDeadDeclStmt(stmt: Node, loopVarName: string): bool =
    if stmt.kind notin {nkVar, nkLet, nkConst}: return false
    for identDefs in stmt:
      # each child of `identDefs` is an `nkAssign(ident, ty, val)` item,
      # mirroring the structure `genVar` iterates over (`node.children[0]`)
      for decl in identDefs:
        # prevent shadowing loop var inside body
        for name in decl[0..^3]:
          var n = name
          if n.kind == nkPostfix and n.len == 2:
            n = n[1]
          if n.kind == nkIdent and n.ident == loopVarName:
            return false

        let implNode = decl[^1]
        # only allow literal/no-op initializers
        if not isPureLiteralExpr(implNode):
          return false
    true

  proc stepOf(stmt: Node, loopVarName: string): int =
    ## returns +1, -1, or 0 (no supported step)
    # inc(i) / dec(i)
    if stmt.kind == nkCall and stmt.len == 2 and
       stmt[0].kind == nkIdent and stmt[1].kind == nkIdent and
       stmt[1].ident == loopVarName:
      case stmt[0].ident
      of "inc": return 1
      of "dec": return -1
      else: discard

    # i = i + 1 / i = i - 1
    if stmt.kind == nkInfix and stmt[0].kind == nkIdent and stmt[0].ident == "=" and
       stmt[1].kind == nkIdent and stmt[1].ident == loopVarName:
      let rhs = stmt[2]
      if rhs.kind == nkInfix and rhs[0].kind == nkIdent and
         rhs[1].kind == nkIdent and rhs[1].ident == loopVarName and
         rhs[2].kind == nkInt and rhs[2].intVal == 1:
        case rhs[0].ident
        of "+": return 1
        of "-": return -1
        else: discard

    0

  # Normalize body to statements
  var stmts: seq[Node]
  if body.kind == nkBlock:
    stmts = body.children
  else:
    stmts = @[body]

  # Find exactly one step statement; all others must be trivially dead.
  var
    step = 0
    stepCount = 0
  for s in stmts:
    let sstep = stepOf(s, loopVarNode.ident)
    if sstep != 0:
      inc(stepCount)
      if step == 0:
        step = sstep
      elif step != sstep:
        return false
    else:
      if not isTriviallyDeadDeclStmt(s, loopVarNode.ident):
        return false

  if stepCount != 1 or step == 0: return false

  # Ensure loop converges.
  if not ((step == 1 and op in ["<", "<="]) or (step == -1 and op in [">", ">="])):
    return false

  let bound = cond[2].intVal
  var finalVal = bound

  # Final value after loop exits.
  if step == 1 and op == "<=":
    if bound == high(typeof(bound)): return false
    finalVal = bound + 1
  elif step == -1 and op == ">=":
    if bound == low(typeof(bound)): return false
    finalVal = bound - 1

  # Emit:
  # if cond(loopVar, bound): loopVar = finalVal
  gen.pushVar(loopSym)
  let aOp = gen.takeExpr()
  let boundReg = gen.allocTemp()
  gen.chunk.emit(opcRLoadI)
  gen.chunk.emit(boundReg.uint16)
  gen.chunk.emit(bound)
  let boundOp = (reg: boundReg, kind: erkTemp)

  case op
  of "<":
    gen.emitBinOp(opcRLessI, aOp, boundOp)
  of "<=":
    gen.emitBinOp(opcRGreaterI, aOp, boundOp)
    gen.emitUnaryOp(opcRInvB, gen.takeExpr())
  of ">":
    gen.emitBinOp(opcRGreaterI, aOp, boundOp)
  of ">=":
    gen.emitBinOp(opcRLessI, aOp, boundOp)
    gen.emitUnaryOp(opcRInvB, gen.takeExpr())
  else:
    return false

  let condOp = gen.takeExpr()
  let skipAssign = gen.emitJumpIf(opcRJumpIfFalse, condOp.reg)
  gen.freeTaken(condOp)

  let finalReg = gen.allocTemp()
  gen.chunk.emit(opcRLoadI)
  gen.chunk.emit(finalReg.uint16)
  gen.chunk.emit(finalVal)
  gen.setExpr(finalReg, erkTemp)
  gen.popVar(loopVarNode)

  gen.chunk.emit(opcRJump)
  let done = gen.chunk.emitHole(2)

  gen.chunk.patchHole(skipAssign)
  gen.chunk.patchHole(done)

  result = true

proc genWhile*(node: Node) {.codegen.} =
  ## Generates code for a while loop.
  if policyAny in gen.policy.disallow or policyLoops in gen.policy.disallow:
    node.error(ErrPolicyViolation % "loops are disabled")
  
  # Fast-path - loop elision for simple monotonic loops
  if gen.tryElideWhile(node): return

  # we'll need some stuff before generating any code
  var
    isWhileTrue = false  # an optimization for while true loops
    afterLoop: int       # a hole pointer to the end of the loop
  let beforeLoop = gen.chunk.code.len

  # begin a new loop by pushing the outer flow control block
  gen.pushFlowBlock(fbLoopOuter)

  # literal bool conditions are optimized
  case node[0].kind
  of nkBool:
    if node[0].boolVal == true:
      # 'while true' is optimized: the condition is not evaluated at all, so
      # there's only one jump
      isWhileTrue = true
    else:
      # 'while false' is optimized out completely, because it's a no-op.
      # first we must pop the flow block, otherwise stuff would go haywire
      gen.popFlowBlock()
      return
  else: discard

  if not isWhileTrue:
    # if it's not a while true loop, execute the condition
    let condTy = gen.genExpr(node[0])
    let condOp = gen.takeExpr()
    if gen.checkTypes and condTy.tyKind != ttyBool:
      node[0].error(ErrTypeMismatch % [$condTy.name, "bool"])

    # if it's false, jump over the loop's body
    afterLoop = gen.emitJumpIf(opcRJumpIfFalse, condOp.reg)
    gen.freeTaken(condOp)

  # generate the body. we don't care about its type, because while loops are not
  # expressions. this also creates the `iteration` flow block used by
  # ``continue`` statements
  # XXX: creating a flow block here creates a scope without any unique
  # variables, then genBlock creates another scope. optimize this
  gen.pushFlowBlock(fbLoopIter)
  discard gen.genBlock(node[1], isStmt = true)
  gen.popFlowBlock()

  # after the body's done, jump back to reevaluate the condition
  gen.chunk.emit(opcRJumpBack)
  gen.chunk.emit(uint16(gen.chunk.code.len - beforeLoop - 1))
  if not isWhileTrue:
    # if it wasn't a while true, we need to fill in
    # the hole after the loop
    gen.chunk.patchHole(afterLoop)

  # finish the loop by popping its outer flow block.
  gen.popFlowBlock()

proc declarePatternNames(gen: CodeGen, pat: Node, anyTy: Sym) =
  ## Declare the idents bound by a destructuring pattern as `any`
  ## (gradual-mode loop variables and skipped declarations).
  case pat.kind
  of nkIdent:
    discard gen.declareVar(pat, skLet, anyTy)
  of nkArray:
    for e in pat.children:
      if e.kind == nkIdent:
        discard gen.declareVar(e, skLet, anyTy)
      elif e.kind == nkInfix and e.len >= 3 and e[1].kind == nkIdent:
        discard gen.declareVar(e[1], skLet, anyTy)
  of nkObjectStorage:
    for f in pat.children:
      if f.kind == nkColon and f.len >= 2 and f[1].kind == nkIdent:
        discard gen.declareVar(f[1], skLet, anyTy)
  else: discard

proc declareAnyLoopVar(gen: CodeGen, decl: Node, anyTy: Sym) =
  ## Declare for-loop variable(s) as `any` for gradual-mode loops.
  ## Handles bare idents, tuple brackets, decl wrappers
  ## (nkVar/nkLet/nkConst over nkIdentDefs), and leading
  ## destructuring-pattern decls (`for (const [k, v] of x)`)
  ## emitted by untyped frontends.
  case decl.kind
  of nkIdent:
    discard gen.declareVar(decl, skLet, anyTy)
  of nkBracket:
    for v in decl.children:
      if v.kind == nkIdent:
        discard gen.declareVar(v, skLet, anyTy)
  of nkVar, nkLet, nkConst, nkIdentDefs:
    var w = decl
    while w.kind in {nkVar, nkLet, nkConst, nkIdentDefs} and w.len > 0:
      if w.kind == nkIdentDefs:
        for child in w.children:
          if child.kind == nkIdentDefs and child.len >= 3 and
             child[0].kind in {nkArray, nkObjectStorage}:
            gen.declarePatternNames(child[0], anyTy)
      w = w[0]
    if w.kind == nkIdent:
      discard gen.declareVar(w, skLet, anyTy)
    elif w.kind == nkPostfix and w.len == 2 and w[1].kind == nkIdent:
      discard gen.declareVar(w[1], skLet, anyTy)
  else: discard

proc genFor*(node: Node) {.codegen.} =
  ## Generate code for a ``for`` loop.
  if policyAny in gen.policy.disallow or policyLoops in gen.policy.disallow:
    node.error(ErrPolicyViolation % "loops are disabled")

  if not gen.checkTypes and node.len == 4:
    # gradual mode: extended 4-child for (loopDecl, iterable, kind,
    # body) emitted by untyped frontends (e.g. lesscript for-of). The
    # iterator machinery below only understands 3-child iterator
    # calls, so validate the iterable and the body once with `any`
    # loop variable(s) instead.
    gen.pushScope()
    gen.pushFlowBlock(fbLoopOuter)
    gen.pushFlowBlock(fbLoopIter)
    let anySym = gen.module.sym"any"
    discard gen.genExpr(node[1])
    gen.discardExpr()
    gen.declareAnyLoopVar(node[0], anySym)
    discard gen.genBlock(node[3], isStmt = true)
    gen.popFlowBlock()
    gen.popFlowBlock()
    gen.popScope()
    return

  let
    loopVarName = node[0]
    (iterSym, iterParams) = gen.splitCall(node[1])
    body = node[2]

  # --- For-range inlining: for x in range(lo, hi) with known-constant bounds ---
  if loopVarName.kind == nkIdent and
     iterSym.name.ident == "range" and
     iterParams.len == 2 and
     iterParams[0].kind == nkInt and
     iterParams[1].kind == nkInt:
    let startVal = iterParams[0].intVal
    let endVal = iterParams[1].intVal
    let intTy = gen.module.sym("int")

    # scoped counter so multiple for-range loops don't clash
    gen.pushScope()
    let counterName = ast.newIdent("__counter")
    let counterSym = gen.declareVar(counterName, skVar, intTy)
    counterSym.varSet = true
    let startReg = gen.allocTemp()
    gen.chunk.emit(opcRLoadI)
    gen.chunk.emit(startReg.uint16)
    gen.chunk.emit(startVal)
    gen.setExpr(startReg, erkTemp)
    gen.popVar(counterName)

    gen.pushFlowBlock(fbLoopOuter)
    let beforeLoop = gen.chunk.code.len

    # condition: counter > endVal → jump to exit
    gen.pushVar(counterSym)
    let counterOp = gen.takeExpr()
    let boundReg = gen.allocTemp()
    gen.chunk.emit(opcRLoadI)
    gen.chunk.emit(boundReg.uint16)
    gen.chunk.emit(endVal)
    gen.emitBinOp(opcRGreaterI, counterOp, (reg: boundReg, kind: erkTemp))
    let condOp = gen.takeExpr()
    let afterLoop = gen.emitJumpIf(opcRJumpIfTrue, condOp.reg)
    gen.freeTaken(condOp)

    # iteration body: declare loop var $x in its own scope
    gen.pushFlowBlock(fbLoopIter)
    gen.pushScope()
    let loopVar = gen.declareVar(loopVarName, skLet, intTy)
    loopVar.varSet = true
    gen.pushVar(counterSym)
    gen.popVar(loopVarName)
    discard gen.genBlock(body, isStmt = true)
    gen.popScope()
    gen.popFlowBlock()

    # counter += 1
    gen.pushVar(counterSym)
    let counterOp2 = gen.takeExpr()
    let oneReg = gen.allocTemp()
    gen.chunk.emit(opcRLoadI)
    gen.chunk.emit(oneReg.uint16)
    gen.chunk.emit(1'i64)
    gen.emitBinOp(opcRAddI, counterOp2, (reg: oneReg, kind: erkTemp))
    gen.popVar(counterName)

    # jump back
    gen.chunk.emit(opcRJumpBack)
    gen.chunk.emit(uint16(gen.chunk.code.len - beforeLoop - 1))

    # patch exit hole
    gen.chunk.patchHole(afterLoop)

    gen.popFlowBlock()
    gen.popScope()
    return

  var isTuple = false
  var tupleVars: seq[Node]

  # detect tuple pattern in loop variable
  case loopVarName.kind
  of nkBracket:
    isTuple = true
    tupleVars = loopVarName.children
  else: discard

  # create a new code generator for the iterator with a separated context
  var iterGen = gen.clone(gkIterator)
  iterGen.iterForBody = body
  iterGen.iterForVar = loopVarName
  iterGen.iterForCtx = gen.context
  iterGen.context = gen.ctxAllocator.allocCtx()

  # generate the arguments passed to the iterator
  # the context is switched only *after* the loop's outer flow block is pushed,
  # so that the loop can be ``break`` properly
  iterGen.pushFlowBlock(fbLoopOuter)
  var argTypes: seq[Sym]
  var iterArgRegs: seq[int]
  var iterArgTemps: seq[bool]
  for arg in iterParams:
    argTypes.add(iterGen.genExpr(arg))
    iterArgRegs.add(iterGen.exprReg)
    iterArgTemps.add(iterGen.exprKind == erkTemp)
    iterGen.clearExpr()
  
  # resolve the iterator's overload
  var theIter = gen.findOverload(iterSym, argTypes, node[1], quiet = true)

  if theIter == nil or theIter.kind != skIterator:
    if not gen.checkTypes:
      # gradual mode: unknown iterator; validate the body once with
      # `any` loop variable(s). Evaluated arguments are discarded.
      for i in 0..<iterArgRegs.len:
        if iterArgTemps[i]:
          iterGen.freeTemp(iterArgRegs[i])
      gen.pushScope()
      gen.pushFlowBlock(fbLoopOuter)
      gen.pushFlowBlock(fbLoopIter)
      gen.declareAnyLoopVar(loopVarName, gen.module.sym"any")
      discard gen.genBlock(body, isStmt = true)
      gen.popFlowBlock()
      gen.popFlowBlock()
      gen.popScope()
      iterGen.popFlowBlock()
      gen.ctxAllocator.freeCtx(iterGen.context)
      return
    node[1].error(ErrSymKindMismatch % [$skIterator, $theIter.kind])
  gen.resolveGenerics(theIter, argTypes, node[1])

  # If the iterator's yield type is an "empty object", try to adopt the
  # element shape from the first argument when it's an array of objects.
  if theIter.iterYieldTy.tyKind == ttyObject and theIter.iterYieldTy.objectFields.len == 0:
    if argTypes.len > 0:
      var src = argTypes[0]
      if src.kind in skVars: src = src.varTy
      let srcTy = unwrapType(src)
      if srcTy.tyKind == ttyArray and srcTy.arrayTy != nil:
        let elem = unwrapType(srcTy.arrayTy)
        if elem.tyKind == ttyObject and elem.objectFields.len > 0:
          theIter.iterYieldTy = elem

  iterGen.iter = theIter

  # declare all the variables passed as the iterator's arguments, then
  # move the already-generated argument values into their slots (the
  # stack backend gets this for free from push order == varStackPos).
  for idx, (name, ty, implSym, isMut, isOpt) in theIter.iterParams:
    var varType = if isMut: skVar else: skLet
    var arg = iterGen.declareVar(name, varType, ty)
    arg.varSet = true
    if idx < iterArgRegs.len:
      iterGen.emitMove(arg.varStackPos, iterArgRegs[idx])
      if iterArgTemps[idx]:
        iterGen.freeTemp(iterArgRegs[idx])

  # iterate
  discard iterGen.genBlock(theIter.impl[3], isStmt = true)

  # clean up the argument scope and free the scope context
  iterGen.popFlowBlock()
  gen.regLocalsHigh = max(gen.regLocalsHigh, iterGen.regLocalsHigh)
  gen.ctxAllocator.freeCtx(iterGen.context)

proc genBreak*(node: Node) {.codegen.} =
  ## Generate code for a ``break`` statement.

  # break from the current loop's outer flow block
  let fblock = gen.findFlowBlock({fbLoopOuter})
  if fblock == nil:
    node.error(ErrOnlyUsableInABlock % "break")
  gen.breakFlowBlock(fblock)

proc genDiscard*(node: Node) {.codegen.} =
  if node.len > 0:
    let ty = gen.genExpr(node[0])
    if not gen.checkTypes and ty != nil and ty.kind == skType and ty.tyKind == ttyAny:
      discard # gradual mode: discarding/throwing an `any` is fine
              # (`sameType` matches `any` against `void` below, which
              # would wrongly reject it).
    elif ty.sameType(gen.module.sym"void"):
      node[0].error(ErrCannotDiscardVoid % node[0].render)
    gen.discardExpr()

proc genContinue*(node: Node) {.codegen.} =
  ## Generate code for a ``continue`` statement.

  # break from the current loop's iteration flow block
  let fblock = gen.findFlowBlock({fbLoopIter})
  if fblock == nil:
    node.error(ErrOnlyUsableInALoop % "continue")
  gen.breakFlowBlock(fblock)

proc genReturn*(node: Node) {.codegen.} =
  ## Generate code for a ``return`` statement.

  # return is only valid in procedures and coroutines, of course
  if gen.kind notin {gkProc, gkCoroutine}:
    node.error(ErrOnlyUsableInAProc % "return")

  let retTy =
    if gen.kind == gkCoroutine: gen.coroReturnTy
    else: gen.procReturnTy

  # for non-void returns where we don't have a
  # value specified, we return the magic 'result' variable
  # this is exactly why shadowing 'result' is prohibited
  if node[0].kind == nkEmpty:
    if retTy.tyKind != ttyVoid:
      let resultSym = gen.lookup(newIdent("result"))
      gen.setExpr(resultSym.varStackPos, erkLocal)
  # otherwise if we have a value, use that
  else:
    let valTy = gen.genExpr(node[0])
    if gen.checkTypes and not unwrapType(valTy).sameType(unwrapType(retTy)):
      node[0].error(ErrTypeMismatch % [$valTy.name, $retTy.name])

  # void and non-void returns use different opcodes, as in the stack backend
  if retTy.tyKind != ttyVoid:
    gen.chunk.emit(opcRReturnVal)
    gen.chunk.emit(max(gen.exprReg, 0).uint16)
  else:
    gen.chunk.emit(opcRReturnVoid)
  gen.clearExpr()

proc splitAwaitOperand(gen: CodeGen, operand: Node): tuple[coro: Node, args: seq[Node]] =
  ## Decide what an `await` operand means.
  ##
  ## `await coroValue` drives an existing coroutine. `await coroFunc(args)`
  ## calls the coroutine function to get a fresh coroutine and passes `args`
  ## to its first resume, matching the `createCoro(f)` / `resume(c, args)`
  ## pair. That second form is what makes `await chat(client, "hi")` read
  ## like its JS counterpart.
  if operand.kind == nkCall and operand.len >= 1 and
     operand[0].kind == nkIdent:
    let callee = gen.lookup(operand[0], quiet = true)
    if callee != nil and callee.kind == skCoroutine:
      # `await chat(a, b)` becomes `createCoro(chat)` plus arguments bound on
      # the first resume. createCoro takes the proc alone.
      result.coro = newCall(newIdent"createCoro", newIdent(operand[0].ident))
      for arg in operand[1..^1]:
        result.args.add(arg)
      return
  result.coro = operand

proc genAwait*(node: Node): Sym {.codegen.} =
  ## Generate code for an ``await`` expression.
  ##
  ## Drives the awaited coroutine to completion and evaluates to its return
  ## value. Inside a coroutine, every intermediate ``yield`` of the awaited
  ## coroutine is forwarded as a ``yield`` of the enclosing coroutine, which is
  ## what makes streamed values pass through. Equivalent source:
  ##
  ##     let c = <coro>
  ##     var v = resume(c)
  ##     while status(c) != "csCompleted":
  ##       yield v
  ##       v = resume(c)
  ##     v
  ##
  ## The loop is built as AST and run through the normal expression and
  ## statement paths rather than emitted by hand, so `resume` and `status`
  ## keep going through the compiler intrinsics that intercept them.
  let
    coroName = freshAwaitName("__await_coro")
    valName = freshAwaitName("__await_val")
  let operand = gen.splitAwaitOperand(node[0])

  # let c = <coro>
  let coroDefs = newNode(nkIdentDefs)
  coroDefs.add(newTree(nkAssign, coroName, newEmpty(), operand.coro))
  gen.genStmt(newTree(nkLet, coroDefs))

  # var v = resume(c, args...)  -- arguments bind on the first resume only
  let firstResume = newCall(newIdent"resume", awaitIdent(coroName))
  for arg in operand.args:
    firstResume.add(arg)
  let valBind = newNode(nkIdentDefs)
  valBind.add(newTree(nkAssign, valName, newEmpty(), firstResume))
  gen.genStmt(newTree(nkVar, valBind))

  # while status(c) != "csCompleted": ...
  let cond = newTree(nkInfix, newIdent"!=",
    newCall(newIdent"status", awaitIdent(coroName)),
    newStringLit("csCompleted"))

  let body = newNode(nkBlock)
  if gen.kind == gkCoroutine:
    # forward the awaited coroutine's yield to our own resumer
    body.add(newTree(nkYield, awaitIdent(valName)))
  else:
    # nothing to forward to outside a coroutine, so drop it
    body.add(newTree(nkDiscard, awaitIdent(valName)))
  body.add(newTree(nkInfix, newIdent"=", awaitIdent(valName),
    newCall(newIdent"resume", awaitIdent(coroName))))
  gen.genStmt(newTree(nkWhile, cond, body))

  # the awaited coroutine's return value is the value of the expression
  let valSym = gen.lookup(awaitIdent(valName))
  if valSym != nil: gen.pushVar(valSym)
  else: gen.pushDefault(gen.module.sym"any")
  if valSym != nil and valSym.varTy != nil: result = valSym.varTy
  else: result = gen.module.sym"any"

proc genThen*(node: Node): Sym {.codegen.} =
  ## Generate code for ``await coroExpr then proc(args)``.
  ##
  ## A sequential continuation: awaits `node[0]`, then calls `node[1]` (a
  ## direct call to a named proc) with the awaited result substituted for its
  ## first argument. The value of the expression is the continuation's
  ## return value.
  let awaited = node[0]
  var call = newNode(nkCall)
  for child in node[1]:
    call.add(child)
  if call.len > 1:
    # replace the awaited expression the parser left in argument position
    call[1] = awaited
  else:
    call.add(awaited)
  result = gen.genExpr(call)

proc genYield*(node: Node) {.codegen.} =
  ## Generate code for a ``yield`` statement.

  # Inside a coroutine: emit opcRCoroYield (runtime suspend/resume)
  if gen.kind == gkCoroutine:
    discard gen.genExpr(node[0])
    gen.chunk.emit(opcRCoroYield)
    gen.chunk.emit(max(gen.exprReg, 0).uint16)
    gen.clearExpr()
    return

  # yield can only be used inside of an iterator,
  # but never in a for loop's body. using yield in a for loop's
  # body would trigger an infinite recursion, so we prevent that
  if gen.kind != gkIterator or gen.context == gen.iterForCtx:
    node.error(ErrOnlyUsableInAnIterator % "yield")

  # generate the iterator value
  let valTy = gen.genExpr(node[0])
  if gen.checkTypes and not valTy.sameType(gen.iter.iterYieldTy):
    node[0].error(ErrTypeMismatch % [$valTy.name, $gen.iter.iterYieldTy.name])

  # switch context to the for loop
  let myCtx = gen.context
  gen.context = gen.iterForCtx

  # create a new iter flow block with the for loop variable
  gen.pushFlowBlock(fbLoopIter)

  # declare the for loop's variable
  var loopVar: Sym
  var loopVarKey: Sym
  if gen.iterForVar.kind == nkIdent:
    loopVar = gen.declareVar(gen.iterForVar, skLet, gen.iter.iterYieldTy)
  else:
    loopVar = gen.declareVar(gen.iterForVar[0], skLet, gen.iter.iterYieldTy)
    loopVarKey = gen.declareVar(gen.iterForVar[1], skLet, gen.module.sym"string")
  loopVar.varSet = true
  if gen.iterForVar.kind == nkIdent:
    gen.popVar(gen.iterForVar)
  
  # run the for loop's body
  discard gen.genBlock(gen.iterForBody, isStmt = true)

  # go back to the iterator's context
  gen.popFlowBlock()
  gen.context = myCtx

proc genTuple*(node: Node): Sym {.codegen.} =
  ## Generate code for a tuple/sequence expression: flat children
  ## evaluate left to right, exactly once. Every non-last child that
  ## pushes a value is discarded (`void` pushes nothing, `any` always
  ## pushes — the same rule as the `,` branch, never `sameType`
  ## against `void`). Children may be plain expressions (positional)
  ## or `nkColon` pairs (named slots, opt-in for other frontends: the
  ## key is metadata and never evaluates, the value side does).
  ## Yields the last child (or its value side). Heterogeneous by
  ## design, so no element-type checking here (unlike `genArray`).
  if node.children.len == 0:
    return gen.module.sym"void"
  for i in 0 ..< node.children.len - 1:
    let c = node.children[i]
    let vty =
      if c.kind == nkColon:
        if c.len < 2:
          c.error("tuple slot needs `k: v`")
          gen.module.sym"void"
        else:
          gen.genExpr(c[1])
      else:
        gen.genExpr(c)
    if vty == nil:
      gen.discardExpr()
    else:
      let u = unwrapType(vty)
      if u == nil or
          not (u.kind == skType and u.tyKind == ttyVoid):
        gen.discardExpr()
  let last = node.children[^1]
  if last.kind == nkColon:
    if last.len < 2:
      last.error("tuple slot needs `k: v`")
      return gen.module.sym"void"
    result = gen.genExpr(last[1])
  else:
    result = gen.genExpr(last)

proc genArray*(node: Node, isInstantiation = false): Sym {.codegen.} =
  ## Generate code for an array literal, instantiating array[T] for the element type.
  ## The first element evaluates exactly once: its value moves into the
  ## element block for construction (re-evaluating it for inference would
  ## run side effects twice).
  let argBase = gen.allocBlock(node.children.len)
  let elemTy =
    if node.children.len > 0:
      let ty = gen.genExpr(node[0])
      gen.moveExprTo(argBase)
      ty
    else:
      gen.module.sym"any"

  # Instantiate array[T] with the element type
  let arrayTypeSym = gen.typeLookup("array")
  let instArrayType = gen.instantiate(arrayTypeSym, @[elemTy], node)

  # Store all items and check their type
  let firstItemTy = unwrapType(elemTy)
  if node.children.len > 0:
    instArrayType.arrayItems.add(elemTy)
  for i in 1 ..< node.children.len:
    let n = node.children[i]
    let itemTy = gen.genExpr(n)
    let itemTyUnwrap = unwrapType(itemTy)
    if gen.checkTypes and not itemTyUnwrap.sameType(firstItemTy):
      # checking if the other type is the same as the first element's type
      n.error(ErrTypeMismatch % [$itemTyUnwrap.name, $firstItemTy.name])
    instArrayType.arrayItems.add(itemTy)
    gen.moveExprTo(argBase + i)

  instArrayType.arrayTy = elemTy
  instArrayType.genericInstArgs = some(@[elemTy])
  # Emit code to construct the array
  let dst = gen.allocTemp()
  gen.chunk.emit(opcRConstrArray)
  gen.chunk.emit(dst.uint16)
  gen.chunk.emit(argBase.uint16)
  gen.chunk.emit(uint16(node.children.len))
  for i in 0..<node.children.len:
    gen.freeTemp(argBase + i)
  gen.setExpr(dst, erkTemp)
  result = instArrayType

proc genObjectStorage*(node: Node, isInstantiation = false): Sym {.codegen.} =
  # Generate code for an object storage. This creates an anonymous object type
  # with the given fields, and emits code to construct it.
  result = newType(ttyObject, name = nil, impl = node)
  var keyIds: seq[uint16]
  let argBase = gen.allocBlock(node.children.len)
  var fieldIdx = 0
  for n in node.children:
    let key =
      if n[0].kind == nkIdent: n[0].ident
      elif n[0].kind == nkString: n[0].stringVal
      else: n[0].error("Invalid object field key: " & $n[0].kind); ""

    keyIds.add(gen.chunk.getString(key))

    # load the field's value into its block slot
    let valTy = gen.genExpr(n[1])
    gen.moveExprTo(argBase + fieldIdx)
    inc(fieldIdx)

    result.objectFields[key] = (
      id: result.objectFields.len,
      name: n[0],
      ty: valTy,
      implVal: valTy
    )

  let dst = gen.allocTemp()
  gen.chunk.emit(opcRConstrObj)
  gen.chunk.emit(dst.uint16)
  gen.chunk.emit(argBase.uint16)
  gen.chunk.emit(uint16(result.objectFields.len))
  for kid in keyIds:
    gen.chunk.emit(kid)
  for i in 0..<node.children.len:
    gen.freeTemp(argBase + i)
  gen.setExpr(dst, erkTemp)

proc genObject*(node: Node, isInstantiation = false): Sym {.codegen.} =
  # Process an object declaration, and add the new type into the current
  # module or scope.
  #
  # Supported shapes:
  #   object Name[T] { ... }   -> [name, genericParams, recFields]
  #   type Name = object ...   -> [name, recFields]

  var
    nameNode = node[0]
    genericNode = ast.newEmpty()
    recFieldsNode: Node
    exportType = false

  if node.len >= 3:
    # legacy/full object declaration shape
    genericNode = node[1]
    recFieldsNode = node[^1]
  elif node.len == 2 and node[1].kind == nkRecFields:
    # type Alias = object ...
    recFieldsNode = node[1]
  else:
    node.error("Invalid object declaration shape: " & node.render)

  # `type Name* = object` marks the type exported, matching `func f*()`. The
  # marker is a postfix wrapper, the same shape `newProc` reads.
  if nameNode.kind == nkPostfix:
    exportType = nameNode[0].kind == nkIdent and nameNode[0].ident == "*"
    nameNode = nameNode[1]

  # create a new type for the object. `newType` stamps it with this file and a
  # per-file ordinal, which is what tells an object named `Veg` in one file
  # apart from a `Veg` declared in another.
  result = newType(ttyObject, name = nameNode, impl = node,
                   src = some(gen.chunk.file))
  result.impl = node
  result.typeExport = exportType

  # check if the object is generic
  if not isInstantiation and genericNode.kind == nkGenericParams:
    gen.pushScope()
    result.genericParams = gen.collectGenericParams(genericNode)

  # process object fields. `objectId` is the VM's runtime type tag and stays a
  # separate global counter; `stamp` (assigned by `newType`) is the
  # compile-time identity. Id 0 belongs to the built-in `object` top type
  # (see `sameType`), so the first declaration skips it the same way
  # `genEnumDef` does; otherwise it would be indistinguishable from it.
  if globalTypeCounter == 0: inc(globalTypeCounter)
  result.objectId = globalTypeCounter
  inc(globalTypeCounter)

  for fields in recFieldsNode:
    let fieldsTy = gen.lookup(fields[^2])
    var fieldImplSym: Sym = nil
    if fields[^1].kind != nkEmpty:
      fieldImplSym = newSym(
        skConst,
        newIdent("__field_default_" & $gen.count()),
        impl = fields[^1]
      )

    # create all fields declared in this ident-defs group
    for name in fields[0..^3]:
      result.objectFields[name.ident] = (
        id: result.objectFields.len,
        name: name,
        ty: fieldsTy,
        implVal: fieldImplSym
      )

  # if object had generic params, pop their scope
  if not isInstantiation and result.isGeneric:
    gen.popScope()
  gen.addSym(result)

proc genIterator*(node: Node, isInstantiation = false): Sym {.codegen.} =
  ## Process an iterator declaration,
  ## and add it into the current module or scope.
  var iterExport: bool
  let identNode: Node = 
    case node[0].kind
    of nkPostfix:
      assert node[0][0].ident == "*"
      iterExport = true
      node[0][1]
    else:
      node[0]
      
  # create a new symbol for the iterator
  result = newSym(skIterator, name = identNode, impl = node)

  # collect the generic params from the iterator into a new, temporary scope
  if not isInstantiation and node[1].kind != nkEmpty:
    gen.pushScope()
    result.genericParams = gen.collectGenericParams(node[1])

  # get some metadata about its params
  let
    formalParams = node[2]
    params = gen.collectParams(formalParams, result.genericParams)

  # get the yield type
  if formalParams[0].kind == nkEmpty:
    node.error(ErrIterMustHaveYieldType)

  let yieldTy = gen.lookup(formalParams[0])
  if yieldTy.kind == skType and yieldTy.tyKind == ttyVoid:
    node.error(ErrIterMustHaveYieldType)

  # fill in the iterator
  result.iterParams = params
  result.iterYieldTy = yieldTy
  result.iterExport = iterExport

  # remove the generic param scope
  if not isInstantiation and result.isGeneric:
    gen.popScope()

  # add the resulting iterator to the current scope
  gen.addSym(result)

proc genCoroutineDecl*(node: Node, isInstantiation = false): Sym {.codegen.} =
  ## Process and compile a coroutine declaration.
  if not isInstantiation and node[1].kind != nkEmpty:
    gen.pushScope()
  let
    name = node[0]
    formalParams = node[2]
    body = node[3]
    genericParams =
      if not isInstantiation:
        gen.collectGenericParams(node[1])
      else:
        seq[Sym].none
    params = gen.collectParams(formalParams, genericParams)
    returnTy =
      if formalParams[0].kind != nkEmpty:
        gen.lookup(formalParams[0])
      else:
        node.error(ErrCoroMustHaveReturnType)
        gen.module.sym"void"

  if body.kind == nkEmpty:
    node.error(ErrCoroMustHaveReturnType)

  let identName =
    if name.kind == nkPostfix: name[1]
    else: name
  if not gen.sensitive:
    identName.ident = lowerName(identName.ident)

  let id = gen.script.procs.len.uint16
  let hasReturnType = returnTy.kind == skType and returnTy.tyKind != ttyVoid
  let theProc = Proc(
    name: identName.ident, kind: pkNative,
    paramCount: params.len, hasResult: hasReturnType
  )
  let sym = newSym(skCoroutine, identName, impl = node)
  sym.coroId = id
  sym.coroParams = params
  sym.coroReturnTy = returnTy
  sym.coroExport = name.kind == nkPostfix

  if not isInstantiation and sym.isGeneric:
    gen.popScope()

  gen.addSym(sym, scopeOffset = ord(sym.genericParams.isSome))

  if not sym.isGeneric or isInstantiation:
    var chunk = newChunk(gen.chunk.file)
    var coroGen = initCodeGen(gen.script, gen.module, chunk, gkCoroutine,
      ctxAllocator =
        if gen.kind == gkToplevel: nil
        else: gen.ctxAllocator
    )
    when defined(features.vancode.gradualTypes):
      coroGen.strictTypes = gen.strictTypes
      coroGen.caseSensitive = gen.caseSensitive
    theProc.chunk = chunk
    chunk.file = gen.chunk.file
    coroGen.coroReturnTy = returnTy
    coroGen.coroYieldTy = returnTy

    theProc.procId = gen.script.procs.len
    gen.script.procs.add(theProc)
    if sym.coroExport:
      gen.script.procsExport.add(theProc)

    coroGen.pushScope()
    for (pname, ty, implSym, isMut, isOpt) in params:
      var varType = if isMut: skVar else: skLet
      let param = coroGen.declareVar(pname, varType, ty)
      param.varSet = true
    when defined(features.vancode.gradualTypes):
      if coroGen.sensitive:
        # JS-like frontends: every function has an `arguments` binding
        let argsIdent = newIdent("arguments")
        if coroGen.lookup(argsIdent, quiet = true) == nil:
          discard coroGen.declareVar(argsIdent, skLet, coroGen.module.sym"any")

    if hasReturnType:
      let res = newIdent("result")
      coroGen.declareVar(res, skVar, returnTy, isMagic = true)
      coroGen.pushDefault(returnTy)
      coroGen.popVar(res)

    discard coroGen.genBlock(body, isStmt = true)

    if hasReturnType:
      let resultSym = coroGen.lookup(newIdent("result"))
      coroGen.chunk.emit(opcRReturnVal)
      coroGen.chunk.emit(resultSym.varStackPos.uint16)
    else:
      coroGen.chunk.emit(opcRReturnVoid)
    coroGen.popScope()

proc genVar*(node: Node) {.codegen.} =
  # handle variable declarations
  if policyAny in gen.policy.disallow or policyAssignments in gen.policy.disallow:
    node.error(ErrPolicyViolation % "assignments are disabled")
  for decl in node.children[0]:
    let implNode = decl[^1]
    if implNode.kind == nkEmpty and node.kind != nkVar:
      if gen.checkTypes:
        decl[^1].error(ErrVarMustHaveValue)
      # unchecked: fall through; the branches below supply the
      # default (by type, or `any` when untyped).
    var valTy: Sym            # the type of the value
    var valTyImpl: Sym        # the specified type of the variable (if any)
    for name in decl[0..^3]:
      # generate the value
      if implNode.kind != nkEmpty:
        # generate the value and check its type
        valTy = gen.genExpr(implNode)
        if decl[^2].kind != nkEmpty:
          # if both the type and the value are specified
          valTyImpl = gen.lookup(decl[^2])
        else:
          valTyImpl = valTy
      elif decl[^2].kind != nkEmpty:
        # otherwise, use the provided type
        # to generate the default value
        valTyImpl = gen.lookup(decl[^2])
        gen.pushDefault(valTyImpl)
      else:
        # if neither the value nor the type is specified, the variable
        # must have a value -- except in gradual mode, where `let x;`
        # declares `any` (JS undefined).
        if not gen.checkTypes:
          valTy = gen.module.sym"any"
          gen.pushDefault(valTy)
        else:
          decl[^1].error(ErrTypeMismatch % ["none", "none"])
      
      # determine the variable's type based on the declaration kind
      # if the variable is declared as `var`, it is mutable
      # otherwise, it is immutable (cannot be reassigned and requires
      # an implicit value to be set)
      let varTy =
        case node.kind
        of nkVar: skVar
        of nkLet: skLet
        else: skConst
      
      # declare the variable
      var varExport: bool # whether the variable is exported
      let name = 
        if name.kind == nkPostfix and name[0].ident == "*":
          # when the variable is suffixed with a '*', it is a
          # public variable declared in the global scope
          varExport = true
          name[1]
        else:
          name # otherwise, it's a private variable
      if valTy != nil and valTyImpl != nil:
        # before declaring the variable, we need to check if
        # the variable's type matches the expected type
        if gen.checkTypes and not unwrapType(valTy).sameType(unwrapType(valTyImpl)):
          decl[^1].error(ErrTypeMismatch % [$unwrapType(valTy).name, $unwrapType(valTyImpl).name])
      else:
        valTy = valTyImpl
      if not gen.checkTypes and valTy == nil:
        # gradual mode: never declare a typeless variable.
        valTy = gen.module.sym"any"

      # declare the variable in the current scope
      gen.declareVar(name, varTy, valTy, varExport = varExport)
      gen.popVar(name) # and pop the value into it

proc genImport*(node: Node) {.codegen.} =
  ## Generate code for an import or include statement
  if policyAny in gen.policy.disallow or policyImports in gen.policy.disallow:
    node.error(ErrPolicyViolation % "imports are disabled")
  for pathNode in node.children:
    # The first child is the path; an `import "x" as alias` also carries the
    # alias ident. Only the path is a path.
    if pathNode.kind != nkString: continue
    var path: string
    var astProgram: Ast
    # handle package imports via manager.pkgResolver (replaces Packager)
    # e.g. `import "pkg/mypackage/mymodule"` — embedder must provide pkgResolver
    if pathNode.stringVal.startsWith("pkg/"):
      if policyAny in gen.policy.disallow or policyPackages in gen.policy.disallow:
        pathNode.error(ErrPolicyViolation % "packages are disabled")
      if gen.manager != nil and gen.manager.pkgResolver.isSome:
        let resolved = gen.manager.pkgResolver.get()(pathNode.stringVal)
        if resolved.isSome:
          path = resolved.get()
        else:
          pathNode.error(ErrImportError % pathNode.stringVal)
      else:
        pathNode.error(ErrImportError % pathNode.stringVal & " (pkg resolver not configured)")
    elif pathNode.stringVal.startsWith("std/"):
      if policyAny in gen.policy.disallow or policyStdlib in gen.policy.disallow:
        pathNode.error(ErrPolicyViolation % "stdlib access is disabled")
      # handle standard library imports
      let stdLibName = pathNode.stringVal.split("/")[1]
      
      # load the standard library module. The system module is found through
      # `systemModule` rather than by indexing `modules["system.timl"]`, since
      # `importModule` keys that table by alias and `load` by source path.
      if gen.stdlibs.hasKey(stdLibName):
        let sysMod = gen.module.systemModule()
        if sysMod == nil:
          pathNode.error(ErrImportError % "system module is not linked")
        gen.module.load(gen.stdlibs[stdLibName](gen.script, sysMod))
      else:
        # lazy stdlib provider (e.g. dfkup dynamic libraries). A nil
        # factory means "cannot provide"; report ErrImportError as before.
        # Factory failures surface with file/line context.
        if gen.stdlibLoader != nil:
          let loaded = gen.stdlibLoader(stdLibName)
          if loaded != nil:
            gen.stdlibs[stdLibName] = loaded
            let sysMod = gen.module.systemModule()
            if sysMod == nil:
              pathNode.error(ErrImportError % "system module is not linked")
            try:
              gen.module.load(loaded(gen.script, sysMod))
            except CatchableError as e:
              pathNode.error(e.msg)
            # skip the rest of the import handling
            # as the stdlib is already preloaded
            # at compile time
            continue
        pathNode.error(ErrImportError % stdLibName)
      # skip the rest of the import handling
      # as the stdlib is already preloaded
      # at compile time
      continue
    else:
      # handle file imports and includes.
      # Keep real file extensions (.bass, .css, ...); `.timl` is only appended
      # when the path carries no extension at all. Imports resolve relative to
      # the importing module's directory (falls back to CWD); includes keep
      # their as-written form so an optional includeBasePath still applies.
      let rawPath = pathNode.stringVal
      let withExt =
        if splitFile(rawPath).ext.len > 0: rawPath
        else: rawPath & ".timl"
      if node.kind == nkImport:
        let baseDir =
          if gen.module.src.isSome: parentDir(absolutePath(gen.module.src.get()))
          else:
            when defined(wasm):
              # no CWD on wasm32-standalone; pkg imports resolve via pkgResolver
              "."
            else:
              getCurrentDir()
        path = absolutePath(withExt, baseDir)
      else:
        path = withExt
    case node.kind
    of nkImport:
      # resolve the module's path
      let aFile = absolutePath(gen.module.src.get())
      try:
        gen.resolver.resolveFile(aFile, path)
      except ResolverError as e:
        pathNode.error(ErrImportError % [e.msg])

      if gen.kind != gkToplevel:
        node.error(ErrImportOnlyTopLevel)
        return
      # try manager hash cache first, then legacy codegenCache
      var fromManager = false
      if gen.manager != nil:
        let cached = gen.manager.getModule(path)
        if cached.isSome and cached.get().ast != nil:
          astProgram = cached.get().ast
          fromManager = true
        else:
          # try persistent cache via hash of source (if readable)
          try:
            let src = gen.resolver.readFile(path)
            let h = gen.manager.hashSource(src)
            let pers = gen.manager.tryLoadPersistent(h)
            if pers.isSome and pers.get().ast != nil:
              astProgram = pers.get().ast
              fromManager = true
          except: discard
      if not fromManager:
        if codegenCache.cachedAst.hasKey(path):
          astProgram = codegenCache.cachedAst[path]
        else:
          gen.parserCallback(astProgram, path, gen.resolver)

      var
        importChunk = newChunk(astProgram.sourcePath)
        importScript = newScript(importChunk)
        importModule = newModule(path.extractFilename, some(path))

      # load the system module (see the note on the stdlib path above for why
      # this is not an indexed lookup)
      let sysMod = gen.module.systemModule()
      if sysMod != nil:
        importModule.load(sysMod)

      let stdpos = gen.script.stdpos
      importScript.procs = gen.script.procs[0..stdpos]
      importScript.stdpos = stdpos

      # initialize the code generator
      var moduleGen: CodeGen = initCodeGen(importScript, importModule, importChunk, manager = gen.manager)
      moduleGen.resolver = gen.resolver
      moduleGen.manager = gen.manager
      moduleGen.stdlibs = gen.stdlibs
      moduleGen.stdlibLoader = gen.stdlibLoader
      moduleGen.parserCallback = gen.parserCallback
      moduleGen.policy = gen.policy
      when defined(features.vancode.gradualTypes):
        moduleGen.strictTypes = gen.strictTypes
        moduleGen.caseSensitive = gen.caseSensitive
      
      # generate the module's script based
      # on the parsed module AST program
      moduleGen.genScript(astProgram, gen.includeBasePath)
      
      # `import "x" as alias` binds the module under a name so its types can be
      # reached as `alias.Type`, which is the only way to disambiguate a type
      # name that two imported modules both declare.
      var alias = ""
      if node.kind == nkImport and node.len > 1 and node[1].kind == nkIdent:
        alias = gen.normName(node[1].ident)
        if gen.module.importAlias(alias):
          node.error(ErrDuplicateImportAlias % node[1].ident)

      # once the module is generated, we can load it
      # into the current module
      if not gen.module.load(moduleGen.module, fromOtherModule = true,
                             alias = alias):
        node.warn(WarnModuleAlreadyImported % pathNode.stringVal)

      # add the module to the current script's modules
      gen.script.scripts[importChunk.file] = moduleGen.script

      # emit the import opcode
      gen.chunk.emit(opcRImportModule)
      gen.chunk.emit(gen.chunk.getString(importChunk.file))

      # store in manager LRU (hash-keyed)
      if gen.manager != nil and not fromManager:
        try:
          let src = gen.resolver.readFile(path)
          let h = gen.manager.hashSource(src)
          let entry = ModuleEntry(normPath: normalizedPath(path), hash: h, ast: astProgram, script: moduleGen.script, module: moduleGen.module, chunk: importChunk, deps: @[], fbeVersion: gen.manager.fbeVersion)
          gen.manager.put(entry)
        except: discard

    of nkInclude:
      if gen.includeBasePath.isSome:
        path = absolutePath(gen.includeBasePath.get() / path)
      else:
        # No base path (e.g. the `tim src` CLI): resolve relative to the
        # importing file first, mirroring `@import`. The as-written form
        # stays valid as a CWD-relative fallback.
        try:
          let relPath = absolutePath(path,
            parentDir(absolutePath(gen.module.src.get())))
          if gen.resolver.fileExists(relPath):
            path = relPath
        except CatchableError:
          discard

      let aFile = absolutePath(gen.module.src.get())
      
      try:
        gen.resolver.resolveFile(aFile, path)
      except ResolverError as e:
        pathNode.error(ErrImportError % [e.msg])
      var incFromManager = false
      if gen.manager != nil:
        let cached = gen.manager.getModule(path)
        if cached.isSome and cached.get().ast != nil:
          astProgram = cached.get().ast
          incFromManager = true
      if not incFromManager:
        if codegenCache.cachedAst.hasKey(path):
          astProgram = codegenCache.cachedAst[path]
        else:
          gen.parserCallback(astProgram, path, gen.resolver)
      for n in astProgram.nodes:
        gen.genStmt(n)
      if gen.manager != nil and not incFromManager:
        try:
          let src = gen.resolver.readFile(path)
          let h = gen.manager.hashSource(src)
          let entry = ModuleEntry(normPath: normalizedPath(path), hash: h, ast: astProgram, script: nil, module: nil, chunk: nil, deps: @[], fbeVersion: gen.manager.fbeVersion)
          gen.manager.put(entry)
        except: discard
    else: discard

    # legacy cache for callers without manager
    if gen.manager == nil:
      codegenCache.cachedAst[path] = astProgram

proc genComment*(node: Node) {.codegen.} =
  ## Generate an HTML comment.
  # this is a no-op, because comments are not compiled
  # into the final code, but they are useful for documentation
  gen.chunk.emit(opcRNoop)

proc genTry*(node: Node): Sym {.codegen.} =
  ## `try { body } catch (e)? { ... } finally? { ... }` codegen.
  ## Positional children: [tryBody, catchParam|Empty,
  ## catchBody|Empty, finallyBody|Empty]. Any language frontend can emit
  ## `nkTry`; abrupt completions that would leave the region must pop
  ## the handler first (frontends rewrite `return`/`break`/`continue`
  ## accordingly — e.g. to `nkTryEnd` plus a finally copy).
  ##
  ## Normal path: TryBegin, body, TryEnd, finally?, jump end.
  ## Throw path (via `opcThrow`, which pops the handler): the thrown
  ## value rides the stack; with a catch it binds the param, then an
  ## optional finally runs; without a catch the finally runs and the
  ## value is rethrown to the outer handler.
  let hasCatch = node[2].kind != nkEmpty
  let hasFinally = node[3].kind != nkEmpty
  gen.chunk.emit(opcRTryBegin)
  let catchHole = gen.chunk.emitHole(2)
  discard gen.genBlock(node[0], true)
  gen.chunk.emit(opcRTryEnd)
  var endHoles: seq[int] = @[]
  if hasFinally:
    discard gen.genBlock(node[3], true)
  gen.chunk.emit(opcRJump)
  endHoles.add(gen.chunk.emitHole(2))
  gen.chunk.patchHole(catchHole)
  if hasCatch:
    if node[1].kind != nkEmpty:
      gen.pushScope()
      let catchSym = gen.declareVar(node[1], skLet, gen.module.sym"any")
      # Bind the routed exception value directly into the param slot.
      gen.chunk.emit(opcRCatchValue)
      gen.chunk.emit(catchSym.varStackPos.uint16)
      discard gen.genBlock(node[2], true)
      gen.popScope()
    else:
      # `catch {}` (no binding): the routed value is simply never read.
      discard gen.genBlock(node[2], true)
    if hasFinally:
      discard gen.genBlock(node[3], true)
  else:
    if hasFinally:
      discard gen.genBlock(node[3], true)
    # Rethrow the pending value to the outer handler (the VM keeps it in
    # its routed-value slot across the balanced finally body).
    let dst = gen.allocTemp()
    gen.chunk.emit(opcRCatchValue)
    gen.chunk.emit(dst.uint16)
    gen.chunk.emit(opcRThrow)
    gen.chunk.emit(dst.uint16)
    gen.freeTemp(dst)
  for h in endHoles:
    gen.chunk.patchHole(h)
  result = gen.module.sym"void"

proc genStmt*(node: Node) {.codegen.} =
  ## Generate code for a statement.
  gen.clearExpr()
  extendableCase "codeGenStmt":
    case node.kind:
    of nkVar, nkLet, nkConst: gen.genVar(node)    # variable declaration
    of nkBlock: discard gen.genBlock(node, true)  # block statement
    of nkIf: discard gen.genIf(node, true)        # if statement
    of nkWhile: gen.genWhile(node)                # while loop
    of nkFor: gen.genFor(node)                    # for loop
    of nkBreak: gen.genBreak(node)                # break statement
    of nkDiscard: gen.genDiscard(node)             # discard statement
    of nkContinue: gen.genContinue(node)          # continue statement
    of nkReturn: gen.genReturn(node)              # return statement
    of nkYield: gen.genYield(node)                # yield statement
    of nkTry: discard gen.genTry(node)            # try/catch/finally
    of nkThrow:                                  # throw statement
      discard gen.genExpr(node[0])
      gen.chunk.emit(opcRThrow)
      gen.chunk.emit(max(gen.exprReg, 0).uint16)
      gen.clearExpr()
    of nkTryEnd: gen.chunk.emit(opcRTryEnd)        # pop one handler
    of nkProc: discard gen.genProc(node)          # procedure declaration
    of nkIterator: discard gen.genIterator(node)  # iterator declaration
    of nkCoroutine: discard gen.genCoroutineDecl(node)  # coroutine declaration
    of nkObjectStorage:
      discard gen.genObjectStorage(node)      # object declaration
      gen.discardExpr()
    of nkObject: discard gen.genObject(node)
    of nkTypeDef: discard gen.genTypeDef(node)    # type definition
    of nkImport, nkInclude: gen.genImport(node) # import statement
    of nkDocComment: gen.genComment(node) # generate HTML comment
    else:                                         # expression statement
      let ty = gen.genExpr(node)
      # if ty != gen.module.sym"void":
      var needsDiscard = not ty.sameType(gen.module.sym"void")
      var anyDiscard = false
      when defined(features.vancode.discardAny):
        # JS discardable completions: an `any`-typed statement drops its
        # value like any other non-void one. Without this, `any` matches
        # `void` in `sameType` (any matches anything), so dynamic calls,
        # subscripts, and other `any` expressions leak one stack slot per
        # statement in file mode — and whatever lands on top at halt
        # surfaces as the program's completion. `any` statements never
        # raised the strict unused-value error, so their discards bypass
        # `checkTypes` too.
        if not needsDiscard and ty != nil and ty.kind == skType and
            ty.tyKind == ttyAny:
          anyDiscard = true
          needsDiscard = true
      if gen.exprKind != erkNone:
        # Completion candidate for `opcRHalt`: REPL results, plus the
        # stack backend's leak-to-halt quirk (any-typed statements whose
        # value survives to halt in file mode). A held temp stays
        # allocated until the script halts.
        gen.stmtResultReg = gen.exprReg
      if needsDiscard and not gen.allowExprResult:
        if anyDiscard or not gen.checkTypes:
          # gradual mode: JS allows value-dropping expression
          # statements (`'use strict';`, `a + b;`).
          gen.discardExpr()
          gen.stmtResultReg = -1
        else:
          node.error(ErrUseOrDiscard % [node.render, $ty.name])

proc genBlock*(node: Node, isStmt: bool): Sym {.codegen.} =
  ## Generate a block of code. Every block creates a new scope
  gen.pushScope()
  for i, s in node:
    if isStmt:
      # if it's a statement block,
      # generate its children normally
      gen.genStmt(s)
    else:
      # otherwise, treat the last statement as
      # an expression (and the value of the block)
      if i < node.len - 1:
        gen.genStmt(s)
      else:
        result = gen.genExpr(s)
  # pop the block's scope
  gen.popScope()
  
  if isStmt:
    # if it was a statement, the block's type is void
    gen.clearExpr()
    result = gen.module.sym"void"
  
  # if node.children.len > 0 == false:
    # warn if the block is empty. not sure if this works
    # all the time, but it should warn when node has no 
    # node.warn(WarnEmptyStmt)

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

proc genScript*(program: Ast, includePath: Option[string],
                  emitHalt: static bool = true) {.codegen.} =
  ## Generates the code for a full script.
  gen.includeBasePath = includePath
  when astSupportForwardDecl(program):
    gen.fwdDecl = program.forwardDecl
  for node in program.nodes:
    gen.genStmt(node)
  when emitHalt == true:
    gen.chunk.emit(opcRHalt)
    gen.chunk.emit(
      if gen.stmtResultReg >= 0: gen.stmtResultReg.uint16
      else: 0xFFFF'u16)

proc hashIdentity(id: string): Hash {.inline.} =
  let id = id[0] & id[1..^1].toLowerAscii
  hashIgnoreStyle(id, 1, id.high)

proc addIterator*(script: Script, module: Module, name: string) =
  ## Add a foreign iterator into the specified module.
  discard # todo
  ## Add a foreign iterator into the specified module.
  discard # todo

proc initCompiler*(script: Script, module: Module,
          chunk: Chunk, manager: ModuleManager = nil,
          stdlibs: StandardLibrary,
          parserCallback: ParserCallback = nil,
          triggerFromPath: Option[string] = none(string),
          policy: CompilationPolicy = CompilationPolicy(),
          stdlibLoader: StdlibLoader = nil
  ): CodeGen =
  ## Initialize a new code generator with a new script and module
  result = initCodeGen(script, module, chunk, manager = manager, policy = policy)
  result.triggerFromPath = triggerFromPath
  result.stdlibs = stdlibs
  result.parserCallback = parserCallback
  result.stdlibLoader = stdlibLoader
