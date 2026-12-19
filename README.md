<p align="center">
  A flexible AST, Codegen and VM + JIT framework library<br>
  for building your own toy language, scripting engines and DSLs.
</p>

<p align="center">
  <code>nimble install vancode</code>
</p>

<p align="center">
  <a href="https://openpeeps.github.io/vancode">API reference</a><br>
  <img src="https://github.com/openpeeps/vancode/workflows/test/badge.svg" alt="Github Actions">  <img src="https://github.com/openpeeps/vancode/workflows/docs/badge.svg" alt="Github Actions">
</p>

## About
VanCode is a tiny library for building bytecode interpreters and virtual machines in Nim. It provides a simple and efficient way to define and execute bytecode instructions, making it easier to create custom programming languages, scripting engines and DSLs (domain-specific languages).

This is a _bring-your-own-parsing_ library, so it doesn't come with a built-in Parser or Lexer. When implementing your own Parser you must use the [VanCode AST](https://openpeeps.github.io/vancode/vancode/interpreter/ast.html) provided by the library. No worries, most of the AST is pretty self-explanatory and easy to use.

It's also pretty flexible so you can easily extend it with your own custom nodes via Nim's macro system at compile-time without having to modify the library's source code.

## 😍 Key Features
- [x] Bring-your-own Lexer and Parser for maximum flexibility
- [x] Built-in AST (Abstract Syntax Tree) representation
- [x] Simple and efficient bytecode instruction definition and execution
- [x] Support for multiple data types and operations
- [x] FFI for calling Nim code or external libraries
- [x] JIT (Just-In-Time) compilation for improved performance
- [x] Choice of stack or register VM backend at compile time (`-d:features.vancode.registerVm`)
- [x] Written in Nim language

> [!NOTE]
> VanCode is far from being a complete solution, I'm planning to add more features and
> improvements as I go, while still learning about how to design a good flexible interpreter and VM.

## Examples
Let's showcase some cool examples!

### Calculator example

Here is a simple calculator example that demonstrates how to use VanCode to construct the AST for a simple expression, pass it trough the code generator to produce bytecode, and then execute it in the VM.

```nim
import std/options
import vancode/interpreter/[ast, codegen, chunk, value, vm, sym]
import vancode/interpreter/stdlib/syslib

# 1. Build the AST for: 1 + 2 * 3
let astExpr =
  ast.newCall(
    ast.newIdent("echo"),
    ast.newTree(nkInfix,
      ast.newIdent("+"),
      ast.newIntLit(1),
      ast.newTree(nkInfix,
        ast.newIdent("*"),
        ast.newIntLit(2),
        ast.newIntLit(3)
      )
    )
  )

# 2. Wrap in a script AST node
let astScript = Ast(
  sourcePath: "calculator",
  nodes: @[astExpr]
)

# 3. Prepare codegen context
let mainChunk = newChunk("calculator")
let script = newScript(mainChunk)

let module = newModule("calculator", some("calculator"))
block init_system_module:
  module.initSystemTypes()
  script.initSystemOps(module)

  # Adding a FFI proc for `echo` so we can see the output of the calculation
  script.addProc(module, "echo", @[paramDef("x", ttyInt)], ttyVoid,
    proc (args: StackView, argc: int): Value =
      echo args[0].intVal)

  script.addProc(module, "echo", @[paramDef("x", ttyFloat)], ttyVoid,
    proc (args: StackView, argc: int): Value =
      echo args[0].floatVal)

# 4. Generate bytecode from AST
let gen = initCompiler(script, module, mainChunk, nil, nil)
gen.genScript(astScript, none(string))

# 5. Run in the VM
let vmInstance = newVm()
discard vmInstance.interpret(script, mainChunk)
```

👉 Check the [examples/calculator.nim](https://github.com/openpeeps/vancode/blob/main/examples/calculator.nim) for a more complete REPL implementation of the calculator example.

### MiniScript example

A tiny scripting language built on the same embedder pipeline: lex + parse a small language into VanCode AST nodes, generate bytecode, expose host builtins through `addProc` FFI, and run it in the VM.

```text
let name = "Ada"
print "Hello, " & name   # & concatenates strings
print len(name)          # host builtin -> 3
let total = 0
let i = 1
while i <= 10 {
  total = total + i
  i = i + 1
}
if total == 55 {
  print "1+...+10 = 55, math checks out"
} else {
  print "hmm, unexpected"
}
```

```sh
nim c -r examples/miniscript.nim                 # runs the embedded demo
nim c -r examples/miniscript.nim examples/fizzbuzz.ms
```

👉 Check the [examples/miniscript.nim](https://github.com/openpeeps/vancode/blob/main/examples/miniscript.nim) for the lexer, parser, AST lowering, FFI builtins (`print`, `len`) and CLI, plus the [examples/fizzbuzz.ms](https://github.com/openpeeps/vancode/blob/main/examples/fizzbuzz.ms) sample script.

### Extending VanCode with Voodoo

VanCode's `ast`, `codegen` and `vm` are open for extension without forking:
extension points are declared with `extendableCase "<anchor>"` (plus
`injectExtendedModule()` sites for new procs), and hosts inject branches
with `pkg/voodoo/extensibles` macros. This is how Tim adds HTML opcodes
and how Dfkup adds `enum` declarations. Simplified example — a
compile-time `unless cond { ... }` statement reusing the existing
`if` lowering:

```nim
import pkg/voodoo/extensibles

block extendVancode:
  extendEnum NodeKind:
    nkUnless                      # 1. new AST node kind

  extendCase do:
    type Node = ref object        # required by `extendCase`
      case kind: NodeKind
      of nkUnless:
        unlessCond*: Node         # 2. its fields
        unlessBody*: Node

  extendCaseStmt "codeGenStmt":   # 3. lower it in codegen...
    case node.kind
    of nkUnless:
      # ...by reusing vancode's own builders (or emit custom opcodes)
      discard gen.genIf(newTree(nkIf, node.unlessCond, node.unlessBody), true)
```

Custom opcodes follow the same shape (Tim's HTML backend does this):
`extendEnum Opcode` declares `opcMyOp`, then `extendCaseStmt "vmParseChunkCase"`
decodes its operands and `extendCaseStmt "vmInterpretCase"` executes it.
`injectSnippet "VanCodeVMBeforeMainLoop"` runs setup code when the VM starts,
and `extendModule "vancode/interpreter/codegen.nim"` injects helper procs
(Dfkup registers per-enum builtins this way).

Available anchors: `astHashCase` (ast); `codeGenStmt`, `codeGenExpr`,
`codegenInfixExpr`, `codegenGetField`, `codeGenTypeDef` (codegen);
`vmParseChunkCase`, `vmInterpretCase` (vm); `vmJitNimAllowCase`,
`vmJitNimEmitCase`, `vmJitNimTraceEmitCase` (JIT).

### VM backends: stack (default) and register

VanCode ships two interchangeable backends behind the same API: the
original **stack VM** (the default) and a **register VM** with
three-address instructions over a frame register file (params at
R0.., then locals, then temps). Choosing is compile-time only, in the
host program:

```sh
# Direct nim build:
nim c -d:features.vancode.registerVm your_main.nim

# clue consumers: declare the feature on the dependency, or in your
# project's config.nims:
#   requires "vancode [registerVm]"
#   switch("define", "features.vancode.registerVm")
```

What stays identical across backends: import paths
(`vancode/interpreter/[codegen, vm]` resolve through shims to
`stack/` or `register/`), `initCompiler`/`gen*` signatures,
`interpret`, the `ForeignProc`/`StackView` FFI contract (register
calls pass arguments in consecutive registers, zero-copy), the
**Voodoo extension points** (`vmParseChunkCase`, `vmInterpretCase`,
`codeGenStmt`, `codeGenExpr`, `codegenInfixExpr`, `codegenGetField`,
`codeGenTypeDef`, `dynFallbackName`, `patFallbackName`, plus the JIT
anchors), and **JIT support** (opt-in via `-d:vancodeJitNim` in both
modes; frontends compile each dialect's `CachedOps` directly through
the shared emitter). Host-defined opcodes work in both backends: the
injected parse/interpret branches are written against the active
dialect (operand stack vs register packing), and a procs using them
JIT-compiles when `vmJitNimAllowCase` admits the opcode and
`vmJitNimEmitCase` emits it (`tests/test_custom_opcode.nim` proves
the full path in both modes).

What differs:

- **Bytecode is backend-specific** (register dumps show `r*` opcodes);
  chunks are not interchangeable between backends, and injected
  Voodoo branches must use the active backend's operand conventions.
- **JIT coverage is close but not identical.** Both frontends share
  the emitter and bridges. The register frontend compiles whole
  procs (call-threshold, hot-loop and whole-main promotion, direct
  self-calls with tail-loop conversion, indirect calls via a
  resolving bridge, leaf inlining, guarded float lanes,
  TOS-in-register operand cache) plus validated loop
  fragments with guarded side exits (diamonds, calls, nested
  loops, break and multiple exits). The stack frontend keeps its
  provenance/versioning ladder (unguarded lanes on proven flows,
  loop versioning for mixed-encoding loop-carried slots). Shapes
  neither frontend proves (try/catch, coroutines) bail to the
  interpreter in both modes; indirect calls bail in the stack
  frontend only.
- **Performance:** on arithmetic/control-heavy loops the register
  interpreter measured ~3.5x the stack interpreter with JIT off
  (`tests/bench_backends.nim`), and register-JIT measures at or
  above stack-JIT on the bench workloads (sum loop, fib, float,
  string build, array/object access, DynOp). The JIT remains the
  larger win where it applies. Measure with your workload before
  choosing.

Tests: `clue test` (stack, default) and
`clue test -d:features.vancode.registerVm` (register) both run the
full dual-mode suite (JIT define on in both, via `tests/config.nims`);
hand-emitted stack suites skip in register mode, with equivalents in
`tests/test_register.nim`, `tests/test_jit_register.nim` and
`tests/test_custom_opcode.nim`.

### Standard library: adding a `std/` module

A stdlib module is an `initX(script, module)` proc that registers foreign
procs with `addProc` (`p` is vancode's shorthand for `paramDef`).
From Dfkup's `libstrings.nim`:

```nim
import pkg/vancode/interpreter/[chunk, sym, value]
import pkg/vancode/interpreter/stdlib/[syslib, utils]

proc initStrings*(script: Script, module: Module) =
  script.addProc(module, "contains",
    @[p("s", ttyString), p("sub", ttyString)], ttyBool,
    proc (args: StackView, argc: int): Value =
      result = initValue(args[0].stringVal[].contains(args[1].stringVal[])))

  script.addProc(module, "find",
    @[p("s", ttyString), p("sub", ttyString),
      p("start", ttyInt, initValue(0.int64))], ttyInt,
    proc (args: StackView, argc: int): Value =
      result = initValue(args[0].stringVal[].find(
        args[1].stringVal[], args[2].intVal.int).int64)
```

Register each module once at startup, then hand VanCode a lazy loader so
`import "std/strings"` resolves (and initializes) on first use —
Dfkup's `stdlib_loader.nim` pattern:

```nim
var stdlibInits = initTable[string, StdlibInit]()
proc registerStdlib*(name: string, init: StdlibInit) =
  stdlibInits[name] = init                                  # called once per module

proc loadStdlibFactory*(name: string): ModuleLibrary =
  if name notin stdlibInits: return nil                     # unknown -> ErrImportError
  var cached: Module = nil
  var done = false
  result = proc(scr: Script, sysMod: Module): Module =
    if not done:                                            # init once, reuse after
      cached = newModule(name, some(name))
      cached.importModule(sysMod, "system")
      stdlibInits[name](scr, cached)
      done = true
    return cached

# when building the compiler:
let gen = initCompiler(..., stdlibLoader = loadStdlibFactory, ...)
# scripts then simply do:  import "std/strings"

## What's included

### Codegen prebuilt operations
VanCode comes with a set of prebuilt operations for common tasks like arithmetic, logic, control flow, function calls and more. [Check Codegen API reference](https://openpeeps.github.io/vancode/vancode/interpreter/codegen.html) for the full list of prebuilt operations and how to use them.

Find the system operation functions in the [`vancode/interpreter/stdlib/syslib.nim`](https://github.com/openpeeps/vancode/blob/main/src/vancode/interpreter/stdlib/syslib.nim) module. You can use these prebuilt functions to quickly add common
functionality to your language without having to implement them from scratch.

#### FFI support
VanCode provides a simple FFI (Foreign Function Interface) mechanism that allows you to call Nim code or C libraries directly from your Script modules. From there you can easily expose any functionality you want to your scripts.

### AST prebuilt nodes
VanCode also comes with a set of prebuilt AST nodes for common constructs like literals, variables, function calls, control flow and more. [Check AST API reference](https://openpeeps.github.io/vancode/vancode/interpreter/ast.html) for the full list.

### Operation Codes
VanCode's VM comes with a set of prebuilt instructions for executing the bytecode generated by the Codegen. These instructions cover a wide range of operations, from basic arithmetic and logic to control flow and function calls. [Check Chunk API reference](https://openpeeps.github.io/vancode/vancode/interpreter/chunk.html#Opcode) for more details.

## Extend AST, Codegen and VM with Voodoo
VanCode provides a powerful and flexible way to extend the AST, Codegen and VM with your own custom nodes, instructions and operations using Nim's macro system.


## Projects using VanCode
Here you can find some cool little projects and DSLs engines.

- [tim](https://github.com/openpeeps/tim) - A beautiful template engine and DSL for generating HTML templates
- [dfkup](https://github.com/dfkup/dfkup) - A scripting language easy to learn and work with so you don't f*ck up!
- [bowdy](https://github.com/openpeeps/bowdy) - A CSS preprocessor and DSL for writing CSS (alternative to SassC, DartSass)

Notes:
- https://github.com/liquidev/hayago - VanCode contains work from hayago, a very interesting project that is no longer maintained but provides a good reference for Nim-based bytecode VMs. Cheers to the author! 😻

### ❤ Contributions & Support
- 🐛 Found a bug? [Create a new Issue](https://github.com/openpeeps/vancode/issues)
- 👋 Wanna help? [Fork it!](https://github.com/openpeeps/vancode/fork)

### 🎩 License
MIT license. [Made by Humans from OpenPeeps](https://github.com/openpeeps).<br>
Copyright OpenPeeps & Contributors &mdash; All rights reserved.
