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

import std/[options, tables]
import ./[ast, chunk, sym, resolver, policy, manager]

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
