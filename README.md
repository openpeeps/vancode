<p align="center">
  A flexible AST, bytecode VM and multi-tier JIT framework library<br>
  for building your own toy language, scripting engines and DSLs in Nim.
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

This is a _bring-your-own-parsing_ library, so it doesn't come with a built-in Parser or Lexer. When implementing your own Parser you must use the VanCode AST provided by the library (`vancode/frontend/ast`, re-exported by the frontend layer). No worries, most of the AST is pretty self-explanatory and easy to use.

It's also pretty flexible so you can easily extend it with your own custom nodes and operators via Nim's macro system at compile-time without having to modify the library's source code.

## 😍 Key Features
- [x] Bring-your-own Lexer and Parser for maximum flexibility
- [x] Built-in AST (Abstract Syntax Tree) representation shared by all frontends
- [x] Register-based bytecode VM over a frame register file, with mostly three-address instructions
- [x] Two JIT tiers on top of the interpreter: a fast Baseline compiler, then an optimizing SSA tier with inlining, OSR (on-stack replacement) and deoptimization to the tiers below
- [x] Feedback-guided optimization: per-site type/call feedback, exit profiling with exponential backoff, and recompilation when observed shapes change
- [x] Rope strings with lazy flattening, plus a generic optimizing string-builder lowering for `+=` loops (no quadratic copying, no special-casing in your frontend)
- [x] Its own garbage collector: a mark-and-sweep collector over a runtime-owned heap, independent of the host language GC (the backend builds with `--mm:none` and never uses Nim's GC)
- [x] Module-isolated runtime namespaces: every compiled module owns its globals, init state and GC-traced namespace object; imports and host variables are resolved per module
- [x] Persistent runtime sessions: compile and load modules incrementally into one live runtime while globals, GC state and JIT code stay warm
- [x] Async functions with suspended contexts (await points park the frame; hosts resume or settle them)
- [x] Friendly host FFI: register Nim procs with `addProc` (legacy `ForeignProc` shape or the raw `HostProcImpl`), overloads dispatch by runtime argument kinds, and native addons can be built as `.addon` shared libraries exporting callable host-function cells
- [x] Embeddable C ABI: build `libvancode` (static or shared, `--mm:none`) and drive the runtime from C or any other language
- [x] Typed or dynamic languages, chosen per host build at compile time: the default frontend statically checks annotated declarations, assignments, returns, calls and overloads (with int→float widening and nominal object types); `-d:features.vancode.dynamic` relaxes every check to gradual `any` semantics for JS-like frontends, and `-d:features.vancode.caseSensitive` switches symbol-name matching from Nim-style canonicalization to exact spelling
- [x] Written in Nim language

> [!NOTE]
> VanCode is far from being a complete solution, I'm planning to add more features and
> improvements as I go, while still learning about how to design a good flexible interpreter and VM.

## Examples
Let's showcase some cool examples!

### Calculator example

Here is a simple calculator example that demonstrates how to use VanCode to construct the AST for a simple expression, pass it through the code generator to produce bytecode, and then execute it in the VM.

```nim
import std/options
import ../src/vancode/frontend/[ast, script, symbols]
import ../src/vancode/abi/value
import ../src/vancode/ffi/loader

# 1. Build the AST for: 1 + 2 * 3 wrapped in a call to `echo`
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

# 3. Prepare the script and module, with a type system to resolve against
let script = newScript()
let module = newModule("calculator", some("calculator"))
module.initSystemTypes()

# Adding FFI procs for `echo`, overloaded for int and float: the same
# name registered twice, dispatched by the runtime argument kind.
script.addProc(module, "echo", @[paramDef("x", ttyInt)], ttyVoid,
  proc (rt: Runtime, args: StackView, argc: int): Value =
    echo args[0].intVal)

script.addProc(module, "echo", @[paramDef("x", ttyFloat)], ttyVoid,
  proc (rt: Runtime, args: StackView, argc: int): Value =
    echo args[0].floatVal)

# 4. Generate bytecode from AST
let gen = initCompiler(script, module)
gen.genScript(astScript)

# 5. Run it (fresh runtime per call; raises CatchableError on failure)
discard interpret(script)
```

👉 Check the [examples/calculator.nim](examples/calculator.nim) for a more complete REPL implementation of the calculator example.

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
nim c -r --path:src examples/miniscript.nim            # embedded demo
nim c -r --path:src examples/miniscript.nim examples/fizzbuzz.ms
```

👉 Check the [examples/miniscript.nim](examples/miniscript.nim) for the lexer, parser, AST lowering, FFI builtins (`print`, `len`) and CLI, plus the [examples/fizzbuzz.ms](examples/fizzbuzz.ms) sample script.

### Embedding without a language: the imgfilter example

Not every embedder wants a scripting language. [examples/imgfilter.c](examples/imgfilter.c) and [examples/imgfilter.nim](examples/imgfilter.nim) show the C embedding API (`include/vancode.h`, mirrored by the Nim FFI client) used directly: the host hand-builds one bytecode kernel (contrast plus brightness plus clamp over an RGB framebuffer), links it once, and re-runs it per frame. The host owns the pixel buffer and verifies the first frame against its own reference implementation, writes `imgfilter.ppm`, and the per-frame timings show the kernel tiering up from the interpreter through Baseline to the optimizing JIT. Both examples build the identical instruction stream and produce byte-identical output.

```sh
nim c -r --path:src examples/imgfilter.nim
cc -Iinclude -O2 examples/imgfilter.c dist/libvancode.dylib -o imgfilter_c && ./imgfilter_c
```

### Extending VanCode with Voodoo

VanCode's frontend `ast` and `codegen` are open for extension without forking:
extension points are declared with `extendableCase "<anchor>"`, and hosts
inject branches with `pkg/voodoo/extensibles` macros. Frontends use this to
give operators and calls language-specific semantics on top of the core
opcodes — for example a JavaScript frontend lowers `==`/`&`/indexing through
guard branches and extension opcodes, while the bare frontend compiles them
to core instructions directly.

Available frontend anchors: `astHashCase` (ast); `vancodeStmtGuard`,
`vancodeExprGuard`, `vancodeBinaryGuard`, `vancodeUnaryGuard`,
`vancodeCallGuard`, `vancodePostfixGuard` (codegen). Custom nodes follow the
same pattern: `extendEnum NodeKind` declares the kind, `extendCaseStmt` on a
guard anchor lowers it, and compile-time extension opcodes (ids ≥ 1000)
route to the host's extension hook at run time, falling back to the
interpreter when unhandled.

### Typed or dynamic languages

The frontend's static type system is compile-time gated with Nim
`features` defines, so one library serves both kinds of language —
pick a row per host build in your `.nims`/nimble:

| Defines | Semantics | Typical host |
|---|---|---|
| *(none)* | strict type checking, case-insensitive names (Nim-style: first letter kept, rest lowered) | typed DSLs in the Tim style |
| `caseSensitive` | strict type checking, exact name spelling | case-sensitive typed languages |
| `dynamic` | checks relaxed to gradual `any`, case-insensitive | (rare alone) |
| `dynamic` + `caseSensitive` | checks relaxed, exact spelling | JavaScript-like runtimes (Carne) |

```sh
# typed language host:  no defines
# dynamic language host:
--define:features.vancode.dynamic
--define:features.vancode.caseSensitive
```

In strict mode the code generator infers expression types and
rejects, at compile time: undeclared names and unknown type
annotations, assignment/return/argument type mismatches (the one
implicit conversion is int→float widening; `any` is assignable both
ways), reassignment of `let`/`const`, reads of never-assigned
variables, missing fields on declared object types, non-int
indexes, non-bool conditions, and heterogeneous array literals.
Overloads resolve by static argument types (exact match beats
widening beats `any`); script procs, host procs and qualified
module calls all participate. Declared types include nominal
objects (`newObjectType`), aliases (`newAliasType`), pointers,
JSON kinds, generic instantiation with caching (`array[T]`,
`coroutine[T]`, custom generics via `newGenericParam` /
`instantiateType`), and coroutine result/yield types. Declare them
on the module, annotate AST declarations (`nkIdentDefs` type slot,
`nkFormalParams` slot/return slot), and the checker does the rest —
see `examples/typed_calc.nim` and `tests/test_typed.nim`, which must
pass in both mode configurations. Dynamic builds fold every check
away (`when defined(features.vancode.dynamic)`), so dynamic
frontends pay nothing and guard-lowered operations (dynamic ops,
pattern ops, JS coercion hooks) stay entirely in host territory.

### Execution tiers: interpreter, Baseline JIT, optimizing JIT

One bytecode format, three execution strategies, chosen automatically per
code block as it heats up:

- **Interpreter** — the reference semantics. Every opcode is implemented
  here first; anything the JITs decline stays correct by construction.
- **Baseline JIT** — a fast one-pass compiler to native code. Hot blocks are
  promoted on a call/loop counter; guard and shape failures fall back to
  the interpreter at the same pc, so a misprediction costs a deopt exit,
  never a wrong answer.
- **Optimizing tier** — SSA-based compilation with leaf inlining, loop
  versioning, string-builder lowering for concat loops, and guarded
  side exits. Per-pc exit profiling watches where optimized code gives up:
  sites that keep failing back off exponentially (up to 32×) instead of
  recompiling forever, and a feedback-version change invalidates stale
  code so shape changes are relearned rather than obeyed forever.

Cold code never pays for compilation; hot loops — including loops that are
already running when they get promoted (OSR) — speed up in place. Both JIT
tiers run on macOS/Linux x86_64 and ARM64. Two stack-safety measures keep
deep recursion from taking the host down: typed-mode frontends get self
tail-call lowering (`return f(args)` inside `f` compiles to argument moves
plus a jump, so tail recursion runs in constant stack in every tier), and
the interpreter refuses to nest past `maxInterpreterDepth` activations,
unwinding as a catchable `call stack overflow` throw instead of
exhausting the C stack on cold call chains.

Tests: `nim c -r --path:src tests/test_vancode.nim`,
`nim c -r --path:src tests/test_jit.nim`,
`nim c -r --path:src tests/test_codegen.nim`,
`nim c -r --path:src tests/test_modules.nim`,
`nim c -r --path:src tests/test_typed.nim` (typed and dynamic modes: retry
the last with `--define:features.vancode.dynamic
--define:features.vancode.caseSensitive`), and
`nim c -r --path:src --mm:none tests/test_core_none.nim` for the
`--mm:none` embed build.

### Embedding and native addons

Two ways to drive the runtime from a host:

- **In-process (Nim hosts):** compile with the frontend (`compileScript`),
  then run with `ffi/loader.interpret`, or keep a `RuntimeSession` alive
  and load modules incrementally (`compileAndLoadModule`). Sessions keep
  module globals, GC roots and JIT code between runs, which is how the
  Carne JavaScript runtime hosts its CommonJS loader on top.
- **Embedded (C/other hosts):** build the C ABI library and call it like
  any C library:

  ```sh
  nim c --path:src --app:lib --mm:none -d:release \
    --nimMainPrefix:vancode --out:dist/libvancode.dylib src/vancode/vancode_embed.nim
  ```

  C hosts call `vancodeNimMain()` once, then create runtimes, load compiled
  modules and execute them through the stable `vancode_*` entry points
  (see `src/vancode/backend/embed.nim` and the Nim-side wrappers in
  `src/vancode/ffi/client.nim`).

Native addons are shared libraries that export host-function cells created
with `vancode_new_host_function`: calling them from script code dispatches
straight into the addon, with the usual handled/throw/unhandled result
contract. The host loads the library once per process and initializes a
fresh exports object per session.

### Standard library: adding a `std/` module

A stdlib module is an `initX(script, module)` proc that registers foreign
procs with `addProc` (`p` is the shorthand for `paramDef`). The friendly
overload takes legacy-shaped procs — plain `Value` arguments in, plain
`Value` out — and dispatches same-name overloads by runtime argument kind:

```nim
import vancode/frontend/[symbols, script]
import vancode/abi/value
import vancode/ffi/client   # stringVal accessors

proc initStrings(script: Script, module: Module) =
  script.addProc(module, "contains",
    @[p("s", ttyString), p("sub", ttyString)], ttyBool,
    proc (rt: Runtime, args: StackView, argc: int): Value =
      initValue(args[0].stringVal.contains(args[1].stringVal)))

  script.addProc(module, "find",
    @[p("s", ttyString), p("sub", ttyString),
      p("start", ttyInt)], ttyInt,
    proc (rt: Runtime, args: StackView, argc: int): Value =
      initValue(int64(args[0].stringVal.find(
        args[1].stringVal, args[2].intVal.int))))
```

Register each module once at startup (`initSystemTypes` first so the
primitive types exist), compile, and run. Hosts that need the full
`HostProcImpl` contract (runtime pointer, out-value, error channels) can
use the lower-level `addProc` overload directly.

## Roadmap

What has landed and what is planned next. Items are checked off as they
ship; unchecked items are ordered roughly by priority within each group.

### Execution tiers and JIT

- [x] Interpreter tier as the exact reference semantics, with per-pc fallback from every compiled tier
- [x] Baseline JIT for x86_64 and ARM64: slot-direct code, inline fast paths for arithmetic, comparisons, branches, globals and loop hints
- [x] Baseline inline caches: property shape/offset, array and string length/index (including integral double indices), monomorphic call IC, and host-call IC through the resolver hook
- [x] Baseline try/catch/finally support (compiled handler stack with cross-tier unwinding)
- [x] Baseline OSR entry at any pc through the pc-to-native table
- [x] Optimizing SSA tier: CFG construction, dominators, phi placement, and demand-driven double/bool specialization with explicit guards
- [x] Optimizing tier passes: move elimination, dead-code elimination, and constant hoisting
- [x] Leaf inlining for small straight-line callees (bounded instr/frame budget, depth 1)
- [x] Monomorphic direct calls in optimized code, with polymorphic sites staying compiled via a dynamic-call fallback
- [x] Pure intrinsic inlining via the host classifier hook (`floor`, `ceil`, `abs`, `sqrt`, `round` (half away from zero), `trunc`, string `charCodeAt`/`charAt`)
- [x] Loop OSR for the optimizing tier, including nested loops and live-in materialization from the canonical frame
- [x] Unboxed fast entry for self-recursive numeric functions, plus tail calls as jumps to a shared restart path
- [x] String operations in the optimizing tier: concat, index, `charCodeAt`, with inline rope allocation and safepoint root sync
- [x] Generic string-builder lowering for concat loops, with escape freezing and deopt materialization
- [x] Feedback-guided policy: per-site profiles, per-pc exit profiling, exponential backoff (up to 32x), and feedback-versioned invalidation with reoptimization when observed facts change
- [x] Array and property operations in the optimizing tier: guarded inline `opGetIndex`/`opSetIndex` and shape-IC `opGetProperty`/`opSetProperty`, plus generic helper fallbacks for unlearned sites and `opNewArray`/`opNewObject` allocation, so array/object literals no longer exclude a function from the tier
- [x] Handler ops in the optimizing tier: native push/pop on the shared compiled handler stack, throws and in-try calls deopt to Baseline at the exact pc so catch blocks execute there, and return/call-throw exits pop the frame's handlers
- [x] Closures in the optimizing tier (`opNewFunction`, capture load/store, env scopes) via runtime helpers with full prototype-chain capture semantics
- [x] Extension opcodes in the optimizing tier as deopt barriers: the conventional operand slots (a/b, plus an `imm`-encoded slot when in range) are recorded as uses, and Baseline executes the op at the exact pc
- [x] CSE and LICM for pure arithmetic operations (dominator-ordered common-subexpression elimination; loop-invariant hoisting into the unique entry predecessor for dominated uses)
- [x] Int32 specialization in the optimizing tier: feedback-gated guarded int arithmetic/comparison ops (`otInt32`) with overflow exits to Baseline, integral-double loop values included via a non-integral poison flag; disabled inside inlined bodies and self-recursive fast-entry functions
- [x] Bounds- and check-elimination in loops: raw-int index paths for integral-typed indices, and length-compare elimination when the loop condition proves `phi < ioGetLength(base)` for a nonneg induction phi (kind/hole checks retained)
- [ ] Induction strength reduction in loops
- [ ] Broader inlining: multi-block callees, callees with loops, and nesting depth above 1
- [x] Optimizing-tier call coverage: unlearned call sites resolve dynamically and learn their monomorphic IC at runtime (instead of declining the whole function), receiver-`this` calls compile in the optimizing tier, and host-function cells invoke directly from the dynamic helper
- [ ] Polymorphic inline-cache stubs for multi-target call sites
- [ ] More pure intrinsic classifications for common host builtins (rounding, string and array methods)
- [ ] Full cross-block register allocation (currently stack spills plus block-local double allocation)
- [ ] Dictionary-mode shapes for very large objects (layout reserved, not yet implemented)

### Frontend

- [x] AST contract shared by all frontends, with Voodoo guards for custom nodes and operators
- [x] Typed mode (default): static checks on annotations, assignments, returns, calls and overloads, immutable `let`/`const`, and read-before-assignment
- [x] Dynamic mode (`features.vancode.dynamic`) and exact-name mode (`features.vancode.caseSensitive`), selectable per host build
- [x] Nominal object types, aliases, pointers, generics with constraints and cached instantiation, arrays, JSON-shaped values, and coroutines in the type system
- [x] Script/module system with imports, includes, exports, and host proc/variable registration
- [x] Self tail-call lowering in typed builds (`return f(args)` inside `f` compiles to argument moves plus a jump)
- [ ] Proc-type signatures, so calls through proc-typed variables are type-checked instead of returning `any`
- [ ] Declared default arguments filled at script call sites (currently filled with undefined at runtime)
- [ ] Uniform function call syntax (UFCS) in the frontend

### Runtime, embedding and safety

- [x] Its own garbage collector: VanCode's mark-and-sweep collector over a runtime-owned heap, independent of the host language GC (for Nim hosts, independent of Nim's GC, since the backend builds with `--mm:none`); explicit roots, GC-scanned frames, and registered root ranges for code-block constants and IC roots
- [x] Rope strings with lazy, cached flattening and Latin-1 to UTF-16 promotion
- [x] Module-isolated runtime namespaces with a GC-traced namespace object per module
- [x] Persistent runtime sessions for incremental module loading with warm globals, GC state and JIT code
- [x] Async functions with suspended contexts that hosts can resume or settle
- [x] Catchable host throws routed through the normal handler stack in every tier
- [x] Interpreter nesting-depth guard, so deep cold call chains unwind as a catchable `call stack overflow` instead of exhausting the host stack
- [x] Embeddable C ABI (`libvancode`, static or shared, built `--mm:none`) with a friendly C header
- [x] Native addon support: host-function cells exportable from `.addon` shared libraries
- [ ] Generational or incremental collection for large long-lived heaps

## What's included

### Codegen prebuilt operations
VanCode comes with a set of prebuilt operations for common tasks like arithmetic, logic, control flow, function calls and more. Arithmetic (`+ - * / %`), comparisons (`== != < <= > >=`), bitwise ops, string concatenation (`&` — concat for strings, bit-and for numbers), indexing, property access, calls and closures are all compiled by the frontend codegen; language-specific extras (loose equality, spread, destructuring…) layer on through the Voodoo guards above.

### AST prebuilt nodes
VanCode also comes with a set of prebuilt AST nodes for common constructs like literals, variables, function calls, control flow and more. The frontend AST (`Ast`, `Node`, `newTree`, `newIntLit`…) is the contract every frontend builds against.

### Operation Codes
VanCode's VM comes with a set of prebuilt instructions for executing the bytecode generated by the Codegen. These instructions cover a wide range of operations, from basic arithmetic and logic to control flow and function calls. Core opcodes live below 1000 (`src/vancode/abi/instr.nim`); language extensions claim ids from 1000 up and are dispatched to the host's extension hook.

### Runtime, GC and strings
VanCode has its own garbage collector. Script values live in a heap owned by the runtime and are collected by VanCode's mark-and-sweep collector, independent of any host-language garbage collector (for Nim hosts, independent of Nim's GC: the backend is built with `--mm:none` and manages its heap itself). Values are tagged 64-bit words (small ints, doubles, bools, nil/undefined) or pointers to GC cells (strings, arrays, objects, functions, builders). Strings are ropes: concatenation builds a tree in O(1) and flattening is lazy, cached, and encoding-aware (Latin-1 fast path with UTF-16 promotion). The optimizing tier recognizes concat loops and lowers them to a mutable builder cell with geometric growth and escape-freezing, which is how string-heavy loops avoid quadratic copying without frontend help. Frames are explicit slot arrays scanned as GC roots; module namespaces are GC-traced so sessions can keep modules alive across runs.

## Extend AST, Codegen and VM with Voodoo
VanCode provides a powerful and flexible way to extend the AST, Codegen and VM with your own custom nodes, instructions and operations using Nim's macro system.

## Projects using VanCode
Here you can find some cool little projects and DSLs engines.

- [tim](https://github.com/openpeeps/tim) - A beautiful template engine and DSL for generating HTML templates
- [dfkup](https://github.com/dfkup/dfkup) - A scripting language easy to learn and work with so you don't f*ck up!
- [bowdy](https://github.com/openpeeps/bowdy) - A CSS preprocessor and DSL for writing CSS (alternative to SassC, DartSass)
- [carne](https://github.com/openpeeps/carne) - A JavaScript runtime in Nim, built on VanCode's frontend, JIT tiers and session loader

> VanCode contains work adapted from [hayago](https://github.com/liquidev/hayago), a Nim bytecode VM that is no longer maintained. Thanks to its author for the solid reference implementation. VanCode has since been heavily modified and extended far beyond that foundation.

### ❤ Contributions & Support
- 🐛 Found a bug? [Create a new Issue](https://github.com/openpeeps/vancode/issues)
- 👋 Wanna help? [Fork it!](https://github.com/openpeeps/vancode/fork)

### 🎩 License
MIT license. [Made by Humans from OpenPeeps](https://github.com/openpeeps).<br>
Copyright OpenPeeps & Contributors &mdash; All rights reserved.
