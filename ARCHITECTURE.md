# VanCode Architecture

How the VanCode VM/JIT works internally: layers, data formats, execution
tiers, extension points, and the invariants that keep them correct.

This document is written for two readers at once. Humans get the narrative,
the rationale, and the diagrams. LLMs (and engineers searching with grep)
get exact file paths, type and proc names, constants, and checklists. Every
section names its source files; when this document and the code disagree,
the code wins. Symbol names are given instead of line numbers because lines
drift; names do not.

For user-facing material (feature list, examples, roadmap), see
`README.md`. For the C contract, see `include/vancode.h`, which is the
authoritative header. This file owns the internals those two do not cover.

## 0. How to use this document

- New to the codebase: read sections 1, 2, 6, and 13 in order.
- Embedding VanCode from Nim: sections 9 and 10, then `examples/`.
- Embedding from C: section 11 and `include/vancode.h`.
- Working on the JIT: sections 4, 6, 7, 8, and 14.
- Working on a language frontend: sections 5, 8, and 14.

Conventions used below: `file.nim:Symbol` means the named declaration in
that file. Code blocks with `nim` show real API shapes; ellipses mark
omitted detail, never invented API.

## 1. System at a glance

VanCode is a language-agnostic dynamic VM/JIT core in Nim, built so that
many different language frontends (typed DSLs, dynamic scripting languages,
game scripting layers) can share one execution engine. The engine knows
nothing about any specific language: semantics that differ per language
live in the frontend (AST lowering) and in host hooks, while the engine
owns values, heap, bytecode execution, JIT tiers, and feedback.

```
 host process (Nim managed types, normal GC)
 ┌──────────────────────────────────────────────────────────────┐
 │ frontend/                                                    │
 │   ast.nim       extensible AST (NodeKind via Voodoo)         │
 │   symbols.nim   Script/Module/Sym, host registration, bindFn │
 │   resolver.nim  name/type resolution                         │
 │   codegen.nim   AST -> Instr CodeBlocks (guard anchors)      │
 │   script.nim    module graph -> CompiledScript               │
 │        │  Compiled* plain-data hand-off (frontend/compiler)  │
 │ ffi/loader.nim  CompiledScript -> runtime modules + execute  │
 │ ffi/client.nim  Nim wrappers over the C ABI (dlopen path)    │
 └──────────────────────────┬───────────────────────────────────┘
                            │  C ABI: uint64 values, opaque ptrs,
                            │  int32 statuses (backend/embed.nim)
                            ▼
 backend process image (--mm:none, no Nim managed types)
 ┌──────────────────────────────────────────────────────────────┐
 │ abi/      value encoding, opcode/status ABI, primitive ids  │
 │ backend/  heap+GC, UnlinkedCode/CodeBlock, feedback, VM loop│
 │ jit/      Baseline template compiler, runtime helpers       │
 │ jit/opt/  SSA IR, CSE/LICM, regalloc, emitter, deopt        │
 └──────────────────────────────────────────────────────────────┘
```

Two hard boundaries organize everything:

1. **The `--mm:none` boundary.** Backend code (`abi/`, `backend/`) never
   touches Nim managed types. Heap cells, frames, and code are raw
   pointers into runtime-owned memory. The same sources build standalone
   as a static/shared library (`src/vancode/vancode_embed.nim`) and inside a host
   process. Guarded by `tests/test_core_none.nim` (`--mm:none` build).
2. **The C ABI boundary.** Only opaque runtime pointers, `uint64` value
   words, C strings, and `int32` statuses cross from host to backend
   (`backend/embed.nim`, mirrored by `ffi/client.nim` and
   `include/vancode.h`). No Nim exceptions, closures, or managed values
   cross it; host functionality enters through hook function pointers
   with explicit context pointers (section 8).

The host Nim API most embedders use is small: build an AST, compile it
against a `Script`/`Module` pair, register host procs, run a session. See
`examples/miniscript.nim` (full pipeline), `examples/calculator.nim`
(minimal), `examples/typed_calc.nim` (typed frontend), and
`examples/bindings.nim` (library bindings tier).

## 2. Repository map

All runtime sources live under `src/vancode/` (35 files). The package
entry points are `src/vancode.nim` (backend facade) and
`src/vancode/vancode_embed.nim` (library build entry; see section 12 for build
commands). Tests live in `tests/`, examples in `examples/`, the C header
in `include/vancode.h`.

### `src/vancode/abi/`: shared ABI, mm:none-safe

| File | Owns | Key declarations |
|---|---|---|
| `types.nim` | Primitive identities | `KeyId` (interned name ids) |
| `value.nim` | Value encoding, cell header | `Value`, `CellKind`/`cell*`, `CellHeader`, tags, `initValue`, `try*Val` |
| `instr.nim` | Bytecode and status ABI | `Instr` (40 bytes), `op*` opcodes, `run*` statuses, `hostCall*` codes, flags |

### `src/vancode/frontend/`: host-side, managed types OK

| File | Owns | Key declarations |
|---|---|---|
| `ast.nim` | Extensible AST | `Node`, `nk*` kinds, `newTree`/`newCall`/`newIdentDefs` builders |
| `symbols.nim` | Modules, symbols, host registry | `Script`, `Module`, `Sym`, `HostProcDef`, `addProc` (raw + friendly), `ForeignProc`, `bindFn`, `declareGlobal`/`addVar` |
| `resolver.nim` | Name and type resolution | qualified names, overload selection by arity (dynamic) or argument types (typed) |
| `policy.nim` | Compilation policies | `PolicyKind` forbiddens checked at resolve time |
| `codegen.nim` | AST to bytecode lowering | `VanCodeCodeGen`, guard anchors (`vancodeExprGuard`, `vancodeCallGuard`, `vancodeBinaryGuard`, `vancodeUnaryGuard`, `vancodePostfixGuard`, `vancodeStmtGuard`) |
| `compiler.nim` | Compiled hand-off format | `CompiledFunction`, `CompiledModule`, `CompiledHostVar`, `CompiledModuleUnit`, `CompiledScript` |
| `script.nim` | Module graph compilation | `compileScript`, `initCompiler`/`genScript` friendly pipeline, `CodeGen` binding |
| `errors.nim` | Frontend error types | compile-time diagnostics |
| `utils.nim` | Convenience re-exports | `paramDef`/`p`, `addProc`/`addVar`/`load` shortcuts |

### `src/vancode/backend/`: mm:none execution core

| File | Owns | Key declarations |
|---|---|---|
| `heap.nim` | Owned heap, cells, roots, GC | `Runtime`, `newRuntime`, `pushRoot`/`popRoot`, `collectGarbage`, shapes, `objectLookup` |
| `code.nim` | Program metadata split | `UnlinkedCode` (immutable), `CodeBlock` (mutable), `SiteFeedback` |
| `feedback.nim` | Profiles and tier counters | `ValueProfile`, `TierState`, thresholds, `record*At` procs, backoff state |
| `vm.nim` | Exec contexts and hook contracts | `ExecContext`, `VmHooks`, handler stack, interpreter loop |
| `runtime.nim` | Run-state and execution entry | `VanCodeRunState`, combined hook wrappers, `setHostResolve2` etc. |
| `embed.nim` | C ABI exports | `vancode_*` procs (section 11) |
| `jit.nim` | JIT facade | re-exports `jit/engine` |

### `src/vancode/backend/jit/` and `jit/opt/`

| File | Owns | Key declarations |
|---|---|---|
| `jit/state.nim` | Shared JIT ownership | `JitRuntime` |
| `jit/engine.nim` | Hook wiring, tier entry | `jitEnterIfCompiled` routing |
| `jit/entry.nim` | Compiled-target invocation | call/enter helpers shared by tiers |
| `jit/layout.nim` | Generated-code offsets | `offsetof`-derived `off*` constants (static-asserted) |
| `jit/baseline.nim` | Baseline template compiler | `emitCallHostFast`, inline fast paths, slow-path calls |
| `jit/helpers.nim` | Runtime helpers for slow paths | `jitCallHostOpHelper` (IC learning), interpreter fallbacks |
| `jit/opt/ir.nim` | SSA IR construction and optimization | `IrFunction`, translate, conversion folding, global load forwarding, int specialization, CSE, LICM, liveness |
| `jit/opt/emit.nim` | SSA code emission | `emitSingleInst`, guards, `ioHostCall` emission, fast-entry ABI, deferred boxes, OSR stubs |
| `jit/opt/deopt.nim` | Deopt materialization | `jitOptDeoptHelper`, `jitOptHostCallDynamic`, closure/capture helpers |
| `jit/opt/compile.nim` | Optimizing compile entry | IR build + emit + `JitCode` setup |
| `jit/opt/tier.nim` | Tier transition and OSR entry | Baseline-to-optimizing promotion |
| `jit/opt/policy.nim` | Install/backoff decisions | `installOptimizing`, `maybeOptimizeOnCall`, backoff entry/refresh (with `refreshOptimizingPolicy` in `code.nim`) |
| `jit/opt/rawvec.nim` | Raw vectors for IR storage | allocation-free growable arrays |

### `src/vancode/ffi/`: host Nim bindings

| File | Owns | Key declarations |
|---|---|---|
| `client.nim` | C ABI client wrappers | `Runtime`, string/object/array constructors, `setHostResolve2`, `setHostIntrinsic`, `stringVal`/`tryStringVal` |
| `loader.nim` | Script loading and sessions | `LoadedModule`, `RuntimeSession`, `runScript`, `interpret`, session trampolines |

## 3. Values, heap, and GC

### 3.1 The one-word value

Every dynamic value is one machine word (`Value = distinct uint64` in
`abi/value.nim`). Primitives are immediates; heap values are aligned cell
pointers with the top 16 bits clear. NaNs are purified to one canonical
bit pattern on encode, so bitwise equality is value equality for doubles.

| Kind | Encoding (from `abi/value.nim`) |
|---|---|
| `empty` | `0x0`: array holes/uninitialized slots; never a usable program value |
| `deleted` | `0x4`: hash-table tombstone; never visible |
| `null` | `otherTag` (`0x2`) |
| `undefined` | `otherTag or undefinedTag` (`0x2 or 0x8`) |
| `false` / `true` | `otherTag or boolTag` (`0x2 or 0x4`, plus `0x1`) |
| int32 | top bits `0xfffe000000000000` (`numberTag`) with the low 32 bits holding the integer |
| double | raw IEEE bits plus `doubleEncodeOffset` (1 shl 49); any high bit set but not all means double |
| cell | aligned pointer, top 16 bits clear |

Detection (`isInt32`, `isDouble`, `isCell`, `isNumber`, truthiness) is pure
bit inspection and never dereferences. Friendly projections live in the
same module: `initValue` constructors (bool/int/int64/float64, with int64
falling back to double out of int32 range), lossy `intVal`/`floatVal`/
`boolVal`, and checked `tryIntVal`/`tryFloatVal`/`tryBoolVal` returning
`(ok, value)` tuples. String projections need the client layer:
`stringVal`/`tryStringVal` in `ffi/client.nim`. `valueEquals` normalizes
the `empty` sentinel to `undefined`, because bare `return;` completions
can leak `empty` as a value and guest projections read it as undefined.

### 3.2 Cells

Every heap allocation starts with a `CellHeader` (≤ 32 bytes, asserted):
`next` (allocation-list link while live, free-list link after sweep),
`size`, `kind`, `marked`, and `shapeId` (objects only). Cell kinds:

| Id | Kind | Payload |
|---|---|---|
| 0 | `cellInvalid` | absent |
| 1 | `cellString` | rope or flat string (Latin-1 bytes or UTF-16 units) |
| 2 | `cellArray` | growable value array (holes are `empty`) |
| 3 | `cellObject` | shaped record (shape id + slot array) |
| 4 | `cellFunction` | code-block function or host-function cell |
| 5 | `cellCodeBlock` | linked code block identity |
| 6 | `cellBuilder` | optimizing-tier rope-concat accumulator |
| 7 | `cellArrayBuffer` | inline byte storage |
| 8 | `cellUint8Array` | typed-array view (buffer + offset + length; clamped flag) |
| 9 | `cellRegExp` | pattern cell, flag bits, mutable `lastIndex` |
| 10 | `cellDataView` | buffer + offset + length over an `ArrayBuffer` |
| 11 | `cellAccessor` | getter/setter pair stored in an object slot |

Cell addresses are stable: the collector never moves objects. That
stability is what makes raw `Value` bits usable as identity in tables
(hosts do this legitimately), and it is also why stale bits can be
dangerous if a value was not rooted (see 3.4).

### 3.3 Shapes, keys, and strings

- **Keys** are interned per runtime (`KeyId`, `abi/types.nim`,
  `internKey`/`internKeyZ` in `ffi/client.nim`). Property instructions
  carry a `KeyId` baked at compile time; there is no per-access string
  hashing on hot paths.
- **Objects** are records laid out by an immutable **shape**: an ordered
  key list plus a prototype link. Adding a property transitions the shape;
  `objectLookup` walks own slots then the prototype chain (capped walk),
  `objectLookupOwn` does not. Shape ids drive property ICs (section 7).
  Shapes also carry an optional per-slot kind byte array (bit 0:
  accessor slot, bit 1: hidden from host enumeration, bit 2:
  non-writable data slot, bit 3: non-configurable slot) and a `sealed`
  flag (no new properties; the C ABI exposes `vancode_object_set_sealed`,
  `vancode_object_is_sealed`, and `vancode_object_is_frozen`). An accessor
  slot holds a `cellAccessor` descriptor (getter/setter values);
  reads and writes through the slot invoke the callable with the
  receiver as `this` in every tier (interpreter direct,
  `vm.invokeCallableValue`; Baseline and optimizing slow helpers
  likewise, with throws routed through the normal handler machinery).
  Kind flips transition to a cached sibling shape, so shape-keyed
  inline caches stay sound. Data-slot property ICs are never learned or
  baked over accessor slots; Baseline has a separate accessor-read IC
  keyed by learned getter bits (section 7). `opDefineAccessor` defines
  accessors from bytecode (undefined side slots merge on redefinition);
  the C ABI exposes define/clear/query plus the slot-kind bits for hosts
  implementing descriptor semantics (`Object.defineProperty` and
  friends live in the guest layer, not the core). Transition lookups
  go through an open-addressing hash index over shapes keyed by
  (parent, transition key, prototype cell, sealed, count): shapes
  are minted per distinct prototype cell (capture envs, per-request
  wrapper objects), so the previous linear scans were quadratic in
  closures created. Each shape also carries an interned `layoutId`
  (`internLayout`, key sequence + slot kinds + sealed, ignoring the
  prototype cell) so optimizing property guards can compare layouts when
  exact shape identity is too specific. The optimizing tier lowers
  `opDefineAccessor` to a generic helper call (`ioDefineAccessor`)
  instead of declining whole functions that define accessors.
- **Strings** are ropes: concatenation is O(1) structure sharing
  (`vancode_string_concat`), materialized on demand by
  `flattenString`. Encodings are Latin-1 bytes (id 1) or UTF-16 units
  (id 2); `stringLength` counts per encoding, `stringUnitAt` reads one
  unit, `stringEquals` compares through rope structure, and
  `vancode_string_copy_utf8` decodes a whole string to UTF-8 in one
  backend pass (ASCII payloads memcpy; lone surrogates become
  U+FFFD) so hosts need no per-unit reads. The optimizing
  tier additionally recognizes string-builder patterns and lowers them to
  rope-builder cells instead of repeated concatenation. Builder SCC
  discovery also absorbs alias phis whose incoming values are all
  builder members, covering duplicate slot-sync phis left by compound
  assignment such as `out += x`. At emission, a sole-use
  `ioStringIndex` immediately followed by its `ioBuilderAppend`
  fuses into one append-by-index sequence (latin1 fast path stores
  the code unit directly; everything else goes to
  `jitOptBuilderAppendIndex`, which roots builder and base itself
  because the fused piece spill is never written).

### 3.4 Roots and mark-sweep GC

The heap is owned by one `Runtime` (`backend/heap.nim`). Garbage
collection is non-moving mark-and-sweep over runtime-owned cells,
completely independent of the host Nim GC. Reachable set:

- the explicit root stack (`pushRoot`/`popRoot`, LIFO);
- registered root ranges (code-block constants, IC root arrays; see
  `backend/code.nim` header notes);
- live frames (slots), module global arrays, exec-context trees;
- feedback records are **never** roots: profiles store primitive facts
  only (type masks, shape ids, offsets), never sampled `Value`s, so they
  need no write barriers (`backend/feedback.nim`).

Consequences that bite in practice:

- A freshly created value that is not stored anywhere reachable may be
  collected at the next allocation. Host code must `pushRoot` temporaries
  across allocations that can trigger collection (the C header states
  this contract; Nim client code follows the same rule).
- Raw ctx pointers stored in backend-visible records (ICs, host cells)
  do not keep Nim-side objects alive. Anything a host cell captures must
  be retained on the host side for the run (see the box-retention rule in
  section 13).
- Host-side Nim objects referenced from cells (closures in host tables)
  are the host process’s GC problem, never the backend’s.

## 4. Bytecode ABI

### 4.1 Instructions

One instruction is 40 bytes (`Instr` in `abi/instr.nim`; layout asserted
for the C ABI): opcode, destination slot `dst` (-1 = stores nowhere),
source slots `a`/`b`, instruction flags, immediate `imm`, and property
key `key` (valid only with `instrFlagHasKey`). Flags: `instrFlagHasKey`,
`instrFlagIsCall`, `instrFlagIsLoopHint` (tier/OSR charge point), and
`instrFlagThisBeforeArgs` (method-call shape: receiver sits immediately
before the argument block).

Operand conventions worth memorizing (full per-opcode list is in
`abi/instr.nim` and summarized in `include/vancode.h`):

- Stores write to `dst` and record feedback at the instruction’s pc;
  `opSetIndex`/`opSetProperty` are the exceptions: the value slot travels
  in `dst` and nothing is written back.
- `opCallHost`: callee slot holds the host id constant (int32 host-proc
  id) or a string-cell builtin name; args at `b`, `imm` = argc.
- `opCall`: script call, callee in `a`, args at `b`, `imm` = argc;
  with `instrFlagThisBeforeArgs`, `this` is the slot at `b - 1`.

### 4.2 Opcode space

| Range | Meaning |
|---|---|
| 0–63 | Core opcodes (`opNop` … `opModNumberImm`): loads, int32/number arithmetic, comparison, jumps, return/throw, loop hint, halt, host call, index/property access, script call, bitwise ops, `opNe`, `opIsNumber`, `opDefineAccessor` (accessor definition, section 3.3), `opNegNumber` (numeric negation; int32 zero negates to double `-0.0`, non-numbers delegate to the extension hook), `opNot` (core truthiness negation), `opTypeof` (core typeof result string), fused compare-and-branch (`opJumpIf*Imm`/`opJumpIf*`, 47-58; target pc in `dst`, statically numeric operands only), number arithmetic with immediate operand (`op*NumberImm`, 59-63; float64 bits in `imm`) |
| 1000+ | Host-extension opcodes (`opExtension`): dispatch to the extension hook; declined everywhere yields `runUnhandledOp`. `opCustom` (1001) is identifier-keyed: the host binds the `key` name to a generic `CustomOpKind` per runtime (`vancode_register_custom_op`, register-once); registered kinds (today: entry-this load in every tier; entry-callee load for `new.target` in Baseline/interpreter, with the optimizing tier declining such functions) are implemented inline, unregistered identifiers take the hook path |
| 2100–2111 | Named extension ops used by the generic frontend: module globals (2100/2101, 2110/2111 cross-module), array/object/function construction (2102/2103/2106), handlers (2104/2105), captures (2107/2108), env scopes (2109) |

Hosts allocate their own extension ids above 1000 (e.g. AST node kinds and
custom ops in downstream frontends start in the same range; the exact
allocation is the host’s contract with its hooks).

### 4.3 Program metadata: UnlinkedCode vs CodeBlock

The split mirrors JSC and is load-bearing for tiering:

- **`UnlinkedCode`** (`backend/code.nim`): immutable per-function-body
  metadata shared by executions: instruction array copy, `paramCount`,
  `frameSize`, name key, `isAsync` flag.
- **`CodeBlock`**: mutable per-executable state: one `SiteFeedback` per
  pc, constant pool copy, tier state/counters, IC root array (64 slots),
  compiled-code pointers, feedback version. Invalidate via
  `invalidateCodeBlock` when semantics change; compiled code checks the
  feedback version it was built against. Live blocks are also indexed by
  id in the runtime's open-addressing `codeById` table (`findCodeBlock`,
  inserted on registration and cluster-rehashed on removal).

### 4.4 Statuses

Run statuses (`abi/instr.nim`): `runRunning` 0, `runDone` 1 (halted, no
result), `runReturn` 2, `runUncaughtThrow` 3 (result slot holds the thrown
value), `runError` 4 (hard error: invalid operands, step exhaustion),
`runTierCheck` 5 (step budget spent at a tier boundary; re-running
resumes), `runUnhandledOp` 6 (extension op declined by every hook),
`runSuspended` 7 (async root parked; exec tree stays alive for
`resumeSuspended`, distinct from every terminal status). Helpers:
`isRunOk` (done/return), `isRunOkOrSuspended`, `isRunOkThrow`.

Host-hook return codes: `hostCallUnhandled` 0 (declined; caller may fall
back), `hostCallHandled` 1 (`outValue` written), `hostCallThrow` 2
(`outValue` holds the thrown value; the VM routes it through the handler
stack).

## 5. Frontend

The frontend is host-side Nim (managed types allowed) and language-owned
in spirit: VanCode provides the AST, symbol/module model, resolver, and
code generator; each language supplies its parser and any custom lowering
through guard anchors.

### 5.1 AST

`frontend/ast.nim` defines `Node`/`NodeKind`. The kind enum is extensible
via Voodoo (`extendEnum NodeKind`), which is how downstream languages add
kinds (classes, pattern ops, indirect-call shapes) without forking the
core. Builders (`newTree`, `newCall`, `newIdent`, `newIdentDefs`,
literal constructors) are the supported construction API; the legacy
friendly shapes from the original VanCode are preserved where they do not
conflict with the typed model.

### 5.2 Symbols, modules, scripts

`frontend/symbols.nim` is the center of the host API:

- **`Script`**: one whole compilation: module graph, host-proc registry
  (`hostProcs`, indexed by host id), host variables, resolver/policy
  configuration, friendly-overload groups.
- **`Module`**: a namespace with its own symbol table and global-slot
  allocation. Modules declare globals, import other modules (`load`),
  and register procs. Runtime module namespaces are isolated per module
  (section 9); the frontend `Module` is the compile-time mirror.
- **`Sym`**: one declared entity (var/const/proc/type/generic) with
  owner, type, slot, mutability, optionality/defaults, and host id for
  procs. Object types carry stamps and field lists; aliases and pointers
  are first-class type syms (see `examples/typed_calc.nim`).
- **`initSystemTypes`** declares scalar type symbols on a module so
  `paramDef` kinds resolve. Call it once per module before registering
  typed procs.
- Registration: raw `addProc` (HostProcImpl, int32 ids) and the friendly
  overload (`ForeignProc`, section 9), plus `addVar` (load-time host
  variables) and `declareGlobal` (host-supplied slots).

Resolution (`frontend/resolver.nim`) is name-based with canonicalization
rules (below) and, in typed builds, type-aware overload selection;
proc registration is two-phase so forward references and mutual recursion
resolve in strict mode.

### 5.3 Compile-time modes

Three independent feature defines shape frontend behavior. Hosts select
them in their own build config; there is no runtime strictness policy.

| Define | Default | Effect |
|---|---|---|
| `features.vancode.dynamic` | off (typed mode) | Off: static checking of annotations, assignments, returns, calls, overloads by argument types, immutable `let`/`const`, read-before-assignment, field/index/condition checks; homogeneous arrays enforced. On: relaxed dynamic semantics, checks fold away. |
| `features.vancode.caseSensitive` | off | Off: names canonicalize Nim-style (`lowerName`: first letter kept, rest lowered) at symbol boundaries only, never on literal string keys, so `myVar`/`myVAR` are one symbol. On: exact spellings. |
| `features.vancode.jitLog` | off | Enables JIT diagnostic `stderr` lines in tier/policy code. |

Mode matrix: default = strict + case-insensitive; `caseSensitive` = strict
+ exact; `dynamic` = relaxed + case-insensitive; both = relaxed + exact
(hosts embedding dynamic languages typically pick the last). Numeric
policy in typed mode: implicit `int` to `float` widening only, never
float to int; `any` is assignable both ways; type identity (`sameType`)
stays exact (nominal objects by id/stamp, generics by base plus args).

### 5.4 Codegen and hand-off

`frontend/codegen.nim` lowers AST to `Instr` arrays in `CodeBlock`s:
slot allocator, constant pool, closure capture analysis, control-flow
lowering shared by all frontends. Language-specific lowering plugs in
through Voodoo guard anchors evaluated during lowering:
`vancodeExprGuard`, `vancodeCallGuard`, `vancodeBinaryGuard`,
`vancodeUnaryGuard`, `vancodePostfixGuard`, `vancodeStmtGuard`. Guards
return handled/not-handled; unhandled nodes fall through to generic
lowering. Guard code is injected into the codegen module
(`extendModule "vancode/frontend/codegen.nim"`), so guard procs can use
codegen-private helpers such as `internName` and the slot allocator.

The hand-off format (`frontend/compiler.nim`) is plain data:
`CompiledFunction` (per-function bytecode + frame info),
`CompiledModule` (functions, host vars, globals), `CompiledHostVar`,
`CompiledModuleUnit` (runtime module identity + init wiring), and
`CompiledScript` (whole program). `frontend/script.nim` builds the
module graph (imports, includes) and produces the `CompiledScript`;
`ffi/loader.nim` consumes it. Frontends never hand backend objects
across this boundary directly.

## 6. Execution tiers

Execution is tiered per `CodeBlock`: interpreter first, then Baseline,
then optimizing SSA. Every tier works on the same canonical frame (slot
array) and the same feedback records; tiers differ only in how much
speculation they bake in and how they exit. This is the central design
invariant: **a compiled tier must be able to rebuild the canonical
`ExecContext` at any safepoint, and deoptimization resumes by restoring
it and dispatching at the exact pc in a lower tier**
(`backend/vm.nim` header contract).

Tier promotion is charge-based (`backend/feedback.nim`): execution
accumulates charge (loop hints and calls cost; `runTierCheck` returns at
the bytecode boundary when budget is spent). Thresholds: Baseline at
500, optimizing at 1000, top reserved at 64000. Async functions never
enter JIT tiers (`UnlinkedCode.isAsync`).

### 6.1 Interpreter

`backend/vm.nim` runs the dispatch loop over `ExecContext` trees: one
context per activation (code, frame, pc, handler stack, child link for
nested calls). It handles core opcodes directly, property ICs warmed per
site, extension opcodes via the extension hook, and host calls via
`callHost`. Interpreter code also records all feedback (profiles, ICs,
exit accounting); JIT tiers mostly read it. Numeric array index reads
and writes at holes (and out-of-bounds reads) consult the extension
hook before the core fallback (undefined / store): extensions can
supply virtual elements at hole indices, while dense accesses never
reached the hook. Baseline and optimizing tiers mirror this by
slowing/deopting hole stores and reads of empty elements. `opEq`/`opNe`
consult the extension hook for string pairs and for distinct plain-object
pairs (guest payload objects may be value-equal); when no hook handles
them, the bare fallback compares string content or `valueEquals` bit
equality with the `empty` sentinel normalized to `undefined`.

Handler records (`Handler` in `backend/vm.nim`) carry `isFinally`.
The frontend encodes finally landing pads through negative catch-slot
values: `-1` is catch-no-param and values below `-1` mean a finally save
slot (the VM and JIT push helpers mask off bit 31 and set
`Handler.isFinally`). `raiseThrown` also supports a pending return
unwind (`ctx.resumeReturn`): catch handlers are skipped, finally pads
execute and their trailing rethrow continues the unwind, and the context
then finishes with `runReturn`.

### 6.2 Baseline JIT

`backend/jit/baseline.nim` is one shared template compiler emitting
native code for x64 and ARM64 through dynasm (same source, two backends;
offsets from `jit/layout.nim` are `offsetof`-derived and static-asserted
so layout changes fail at compile time, never silently miscompile).

- Common operations get inline fast paths with kind guards; guard
  failure branches to runtime helpers in `jit/helpers.nim` (C ABI, raw
  pointers only), which re-read operands from canonical frame slots.
  The typed int32 opcodes (`opAddInt32` and friends, hand-built
  bytecode from C hosts) have int64 fast paths (`emitIntArith`)
  matching interpreter `intArith` semantics exactly (tagged int32
  in range, double on overflow, NaN on div/mod by zero); without
  them these opcodes fell back to the interpreter on iteration one
  and never accumulated loop-hint charge toward the optimizing tier.
  The optimizing translator (`ir.nim`) likewise accepts them,
  mapping straight to the int IR ops.
- Host calls inline through the host IC: cached fast entry plus context
  called directly when the callee matches; misses and declines go to the
  slow helper (`jitCallHostOpHelper`), which resolves-and-learns or
  falls back to the generic host hook, and propagates throws to the
  handler epilogue.
- Baseline also carries specialized inline paths and feedback ICs:
  own-property shape+offset guards, direct-prototype inherited-data
  bake (`propIcProtoShape`/`propIcProtoOffset`, live prototype slot
  load), accessor-read IC (`propIcGetter`, getter bits compared only),
  set-property shape-transition append (`propIcParentShape`, geometric
  object slot growth), bracket-index object accesses through an
  allocation-free ASCII key probe (`bracketKeyOf`), a numeric bit-equality
  fallback for `opEq`/`opNe`, and direct named-op helpers for
  object/array/function/env-scope construction.
- Unsupported core opcodes fall back to the interpreter on the canonical
  frame at the exact pc. Compiled handlers (push/pop on a shared
  compiled handler stack) support try/catch/finally in compiled code;
  throws from compiled code route through `jitEnterIfCompiled` into the
  interpreter handler stack when needed.

### 6.3 Optimizing tier (SSA)

`backend/jit/opt/` builds a typed SSA IR from bytecode
(`ir.nim` translate), optimizes it, and emits native code (`emit.nim`):

- **Canonical frame discipline:** SSA values live in unboxed native
  spills (one 8-byte slot per SSA value; doubles/bools/int32 unboxed
  with int32 values sign-extended, rest tagged), and callee-visible
  results are also boxed into canonical frame slots at bytecode
  boundaries. Deopt therefore only needs a compact snapshot per pc:
  materialize slots (snapshot kind 6 writes int32-tagged values,
  kind 8 writes uint32 values as exact doubles), resume Baseline at
  the exact resume pc (`jitOptDeoptHelper` in `deopt.nim`). Unsigned
  `>>>` sites with an integral profile emit `ioUShrI` on
  zero-extended `otUInt32` spills, converting to int32/double only
  at their use boundaries.
- **Int32 specialization and strength reduction:** arithmetic sites
  whose feedback profile is numeric-only with enough samples and no
  overflow/non-integral/negative-zero fact (`intArithProfileOk` in
  `ir.nim`, gated by `ctx.allowIntSpec` in `pureIntArithAt`; integral
  doubles qualify via the `arithFlagNonIntegral` poison bit in
  `feedback.nim`) emit guarded int ops (`ioAddI` and friends) with
  overflow exits; JS `/` never specializes to int division.
  `intSpecPoisoned` checks per-site optimizing exits (`exitTotal` +
  `lastExitKind` `exitOverflow`/`exitNegativeZero`) and keeps the site
  on the double path on recompilation, so an overflowing loop does not
  recompile and deopt the same int32 shape forever. Int arithmetic
  specialization stays off inside inlined bodies and self-recursive
  functions (conversion overhead in inlined arithmetic; tail accumulator
  overflow would deopt into unbounded Baseline recursion); typed int32
  opcodes still emit int ops directly. Bitwise ops
  (`ioBitAndI`/`ioBitOrI`/`ioBitXorI`/`ioShlI`/`ioShrI`/`ioBitNotI`)
  also use `intArithProfileOk`, and since `ToInt32` semantics already
  require integer conversion they specialize inside inlined bodies too;
  `ioUShr` stays on the double path because its unsigned 32-bit result
  can exceed int32 range. The interpreter records `binaryArith`
  profiles for bitwise ops as well. Number arithmetic also takes the
  int path when both operands are int-origin (`isIntOrigin`: int32
  constants/results, moves and phis over those, and `ioStringCharCodeAt`
  results), which needs no profile samples and inserts no guard on a
  live double.
  `opDivNumber` by a power-of-two constant strength-reduces to an exact
  reciprocal `ioMulD` (bit-identical for every input, including
  subnormal results and overflow). x64 `ioDivI`/`ioModI` with an
  SSA-constant divisor use magic-multiply reciprocal reconstruction
  (special cases for `|d| = 1`, INT_MIN / -1 overflow deopt, and
  negative-zero remainder deopt; ARM keeps `sdiv`).
  Comparisons specialize at translate time through `liveIntCompareAt`
  (one int-origin operand and one tagged non-phi operand, integral
  numeric profile; the blanket profile compare gate stays absent because
  its guard conversions regress JS-shaped loops), or both operands
  int-origin. After translation, `specializeIntCompares` flips double
  compares for phi-shaped loop bounds using `intShaped`,
  `guardableShape`, `phiIntCandidate`, and `phiSnapshotCovered` block
  liveness so every snapshot row referencing a phi lies in its live
  range. `specializeFloorScales` then strength-reduces power-of-two
  scaling of int32-origin values (`int32Origin`: int32-domain chains,
  with guardable phi-edge incomings): `floor(v * 2^-k)` and
  `floor(v / 2^k)` become arithmetic shifts (which round toward
  negative infinity, matching floor), `floor(v * 2^k)` becomes a
  shift left, and a standalone `v * 2^k` becomes a shift left. The
  flipped ops demand `otInt32` from the version machinery, so
  non-int32 runtime values deopt to the exact double computation;
  int32-origin values cannot be negative zero, so `-0.0` semantics
  are preserved. The same pass flips a sole-use `(a - b) == 0` /
  `!= 0` pair over int32-origin operands to an int subtract plus
  int compare (non-inlined compares additionally require an
  integral, unpoisoned site profile). `ioGuardInt32` accepts integral double-tagged sources as well
  as int32-tagged ones, so tagged-source operands of int arith do not
  deopt-churn. Double modulo (`numberArith` in the interpreter,
  Baseline `opModNumber`, optimizing `ioModD`) preserves `-0.0`:
  the trunc formula yields `+0.0` for exact divisions, so each
  emitter re-applies the dividend's sign bit when the result is
  zero (`1 / (-4 % 2)` is `-Infinity` in every tier, matching JS).
  Direct-call emission must set `frameLinked`/`argc` in the callee
  entry-args scratch: the deopt helper reads `frameLinked` to decide
  whether to link/unlink the frame around Baseline resume, and a
  stale byte there double-links the frame. `emitDeopt` jumps to
  the shared epilogue forward from blocks and backward from
  restart/OSR sections (`ctx.epiDefined`); a forward jump after the
  epilogue label targets a nonexistent next definition and fails
  dynasm commit with unknown-label.
- **String `charCodeAt` specialization:** the `hiStringCharCodeAt`
  intrinsic translates to `ioStringCharCodeAt`. When the result is
  consumed as int32, `materializeTypes` types it `otInt32` and demands
  an `otInt32` index for integral index values. The emitter fast path
  returns the raw int32 char code for flat in-range strings and deopts
  to Baseline for out-of-range/NaN or slow string shapes; the tagged
  double result path (NaN out of range) remains the default for other
  consumers. `ioStringCharCodeAt` results count as int-origin and
  int-shaped, so compares and arithmetic over them specialize without
  profile samples. `ioStringIndex` likewise takes the raw-int index
  path for integral-typed indices (the emitter already had it; the
  materializer now demands `otInt32` there too).
- **Conversion folding and global forwarding:** `forwardGlobalLoads`
  forwards block-local module-global loads from a prior store/load of
  the same slot while no side-effecting op can clobber globals, turning
  the reload into `ioMove` so guards and moves fold away.
  `foldConversionRoundtrips` folds exact inverse conversions through
  `ioMove` chains (`ioToBool`/`ioGuardBool` over `ioBoxBool`,
  `ioGuardNumber` over `ioBoxDouble`, `ioGuardInt32` over
  `ioBoxInt32`, `ioGuardInt32D` over `ioIntToDouble`), rebuilds the
  conversion chains, and aliases sole-use intermediates so snapshot slot
  maps keep a live value. `foldIsNumberBoxes` folds `ioIsNumber` on
  numeric boxes/constants, and `materializeTypes` folds it directly on
  typed numeric/bool SSA values without boxing them to tagged first.
  `foldConstantBranches` then folds branches on constant bools, removes
  the unreachable fallback blocks, remaps block ids, phi edges,
  predecessor lists, branch targets, and `valDefBlock`, and recomputes
  loop-header flags; `collapseTrivialPhis` replaces single-incoming
  phis with their (same-typed, conversion-free) incoming value;
  `bypassTrivialBlocks` then redirects edges around blocks holding
  only phis and a final jump, expanding successor phi incomings per
  predecessor (and retargeting predecessor terminators), so merge
  chains copy each value once instead of once per merge block. The
  bypassed block remains as dead code with no predecessors, and the
  emitter skips its outgoing phi copies. Bypass is declined when a
  predecessor already edges directly to the successor (both branch
  edges would merge into one, breaking branch emission and making
  phi incomings ambiguous by predecessor). Conversion resume pcs
  (`resumePcFor`) clamp back one pc when they would land on another
  block's phi start: that snapshot row holds phi versions whose
  edge copies have not run on a guard-fail path out of the source
  block.
  `sinkConversions` sinks non-failing conversions to the nearest common
  dominator of their use blocks; `pruneDeadCode` keeps constant and
  entry-slot values referenced by snapshot rows live because Baseline
  resume of a folded host-call setup can still read those canonical
  slots, and seeds only from instructions still present in a reachable
  block (orphans left by block removal must not keep values live).
- **Array index paths:** integral-typed indices (`otInt32` versions,
  demanded for `ioArrayGet`/`ioArraySet` when the index base type is
  double/int32) emit a raw-int index path with no tag dispatch or
  double conversion. When a loop header compares a nonneg induction
  phi strictly against `ioGetLength(base)` and the loop body has no
  call/property/string-concat ops that could shrink or swap the
  array, accesses indexed by that phi drop the length compare
  (`irFlagNoBoundsCheck`, `eliminateBoundsChecks` in `ir.nim`; kind
  and hole checks remain). Conversion sources are never
  register-allocated (`markConvUses` forces spill residency): conv
  emitters read the source spill directly, and a register-resident
  source would leave it stale.
- **Register allocation and phi pinning:** block-local double
  allocation is per-block (`blockAlloc` in `emit.nim`): blocks
  containing a safepoint op (`isSafepointOp`, except `ioInlineGuard`)
  stay spill-only because their helper/host calls may clobber
  caller-saved xmm registers, but call-free blocks of a function that
  has calls elsewhere (inner loops of sieve/mat_mul shaped code)
  allocate. Cross-block values remain spill-resident in every block.
  Blocks containing safepoint ops other than `ioInlineGuard` run
  in segment mode (`blockSeg`): allocation is restricted to values
  whose live range does not cross a safepoint clobber (uses at the
  clobber itself count as segment-local; clobber results and direct
  `otDouble` `ioCall` args stay unallocated), and
  `emitSegPreSpill` syncs allocated registers to their spills
  before each clobber so spill-reading paths and snapshots stay
  exact. Phi results may share a spill slot with an incoming
  value (`computeSpillCoalesce`: same type, pairwise
  block-liveness-disjoint equivalence classes, pin-eligible
  header double phis excluded) via a threadvar remap consulted by
  `spillOff`; snapshot entries store the slot owner id, and edge
  copies between coalesced slots are skipped. The remap is
  bounds-guarded and cleared at `emitOptimized` entry/exit so a
  failed compile cannot leak it into the next one. Deferred `ioBoxDouble` sources are exempt
  from conversion-source spill residency because their boxing paths
  are register-aware (`emitBox`, `emitBoxValueToScratch`, fast args,
  returns). Loop headers whose loops contain segment blocks are
  excluded from phi pinning. Module globals accessed only inside
  one natural loop (no calls/property ops/returns in the loop, a
  single outside predecessor, numeric-shaped store operands whose
  chain contains a double arith op) are promoted to a header phi
  by `promoteLoopGlobals` before typing: in-loop loads become
  phi/move reads, stores are deleted, exit edges write back via
  stub blocks, and deopt snapshots carry kind 9-12 writeback
  entries so mid-loop deopts restore the global before resuming
  Baseline. Dominators are refreshed after the transform (new stub
  blocks would otherwise stall `domNcd` walks). A loop whose only
  inline guard loads its callee cell from a module global gets that
  load hoisted to the single entry predecessor by
  `hoistLoopGuardLoads` (after the first post-typing prune, so dead
  extension markers are already gone): the in-loop load becomes a
  move from the preheader load, eligibility requires no store to
  the slot and no other user-code-observing op in the loop, OSR
  stubs materialize the preheader load (`ioLoadGlobal` is an
  OSR-materializable def), and the guard-mismatch dynamic fallback
  reloads the current cell before calling so a mid-loop rebind by
  a previous dynamic callee is honored. Promotion is
  default-on, disabled by `-d:features.vancode.globalPromoteDisable`.
  (Excluding `ioInlineGuard` blocks regressed collatz 0.16s -> 0.20s:
  its hot block inlines `isEven` behind a guard whose mismatch path is
  as rare as the other slow paths.) Loop-header `otDouble` phis are
  pinned to xmm registers (`pinVals`/`pinRegs`/`pinMask`, outermost
  loops first, at most `regCount - 2` pins); phi-edge copies stage
  through scratch temps for parallel-assignment safety, spills stay
  synced at phi edges, `emitPinReloads` reloads pinned phis after
  allocation-off predecessors, and `emitDeopt` stores register owners
  before snapshotting. Inline guards may nest to depth 2
  (`optMaxInlineDepth`); the emitter tracks them on a stack with end
  positions derived from the completing move recorded at translation
  time (`inlineEnds`), and spills/reloads allocated doubles around the
  guard-mismatch dynamic call, whose helper and callee clobber
  caller-saved xmm registers live across it.
- **Fast-entry self-call ABI:** `analyzeFastEntry` recognizes
  monomorphic self-recursive functions whose script calls all target
  self with declared arity, no unsupported ops, and at most four
  unboxed double/int parameters. A separate entry point after the
  epilogue takes args in xmm0..3/d0..3 and returns an unboxed double in
  xmm0/d0 with a status register: 0 for a converted result, nonzero
  tells the fast-entry caller to deopt to Baseline at the call pc. The
  hot prologue does not materialize the canonical `Frame`/`EntryArgs`:
  `rbx` points at the scratch frame-slots area, the entry-info block is
  built only when a live `ioEntryValue` reads `this`, parameters are
  boxed into raw entry slots only when a live use reads them (the
  skipped top `ioGuardNumber` serves numeric params from xmm directly),
  and unused entry slots are not zero-filled. Any deopt while
  `fastMode` is set returns status 1 through the epilogue instead of
  calling the deopt helper, because there is no canonical frame to
  resume from; the caller re-executes the pure call in Baseline.
  Self tail calls jump to the shared restart path under the same rules.
  Functions whose parameters and return are int32-typed use ABI 1
  (`JitCode.fastEntryAbi`): int args travel in GPRs (amd64 r8-r11,
  arm64 x12-x15, by int ordinal) and an int result in r10/x16, with
  no conversions at the boundary; callers compare the target's ABI
  word against their own compiled expectation and fall back to the
  dynamic path on mismatch (e.g. after a recompile with different
  typing). ABI 0 keeps the xmm conversions. Number-op int promotion
  nevertheless stays off for self-recursive functions (overflow
  checks outweigh double-op savings there, measured on fib).
  `unboxFastCallResults` types a fast self-call result `otDouble` when
  its only use is an immediate `ioGuardNumber` (the caller then stores
  the raw xmm0 result instead of boxing and re-guarding), and
  `typeFastEntryReturnValues` retypes return-only phis/constants over
  boxed doubles or guarded params to raw `otDouble` so the fast return
  needs no untag. `markDeferredBoxes` skips eager `ioBoxDouble` spills
  whose result is used only as a fast-entry call argument or fast
  return; the fast path reads the unboxed source directly while the
  dynamic-call fallback and regular return box on demand. Fast
  self-calls also skip root push/pop: analyzed bodies are
  allocation-free, so no GC safepoint can occur across them.
- **Deferred NaN purification:** unboxed double spills may carry raw
  IEEE NaN payloads internally. `purifyNanInReg` runs only at observable
  boundaries: `ioBoxDouble` emission, `emitBoxValueToScratch` (call and
  host arguments), tagged fast-entry call results, deferred-box fast
  returns, and raw entry-slot boxing in the fast restart. Double
  arithmetic, modulo, and intrinsic ops no longer purify per operation;
  comparisons already handle unordered operands, and snapshot
  materialization re-encodes through `doubleValue`, which purifies.
- **Guards:** kind/shape/index guards exit to Baseline at the failing
  instruction’s pc with an exit kind recorded per site
  (`exit*` constants in `feedback.nim`). In fast-entry mode a guard
  exit instead returns status 1 to the fast-entry caller, which deopts
  at its call pc (see below). `ioGuardInt32D` fuses when its source
  is a multiply/divide by `2^-k` of an `otInt32` value converted to
  double: integrality is `(s >> k) << k == s` checked with integer
  shifts (the range check is implied), avoiding the FP convert
  round-trip on the loop-carried path; when the multiply's only
  use is that guard and no snapshot row outside the guard's
  resume pc (or later rows in the same block, whose remaining
  instructions cannot deopt) reads its spill, the multiply itself
  is skipped and recomputed cold on the guard's fail path for the
  snapshot (`mulPow2SkipOk`). Int compares fused with a
  following branch skip the bool set/store on both architectures
  (`intCmpFusedAt`, mirroring the double-compare fusion). Compare
  fusion's snapshot check rejects only when the result appears in a
  snapshot row for a snapshot-used pc (guards, calls, barrier ops);
  slotMap appearances at other pcs never reach a snapshot
  (`snapUsedSet` mirrors the snapshot-build marking). Double binops on
  amd64 fold a non-register-resident right operand (or, for
  commutative ops, left operand) as a memory operand
  (`x64AluXmmMem`) instead of loading it into a scratch register.
  `ioModI` by a constant divisor fused with a following
  `== 0`/`!= 0` compare and branch computes quotient, signed
  remainder, and bool in one sequence, leaving EQ flags for the
  branch (`modEqZeroFusedAt`); both spills are written so snapshot
  rows stay correct. Dividends proven nonnegative (`nonnegIntValue`:
  nonnegative constants and self-stepping phis) skip the magic-mod
  absolute-value and sign-fixup sequences on amd64. When a 32-bit
  magic exists (`magic32For`: smallest shift with
  `ceil(2^(32+s)/d) < 2^32` and error numerator `<= 2^s`, exact for
  all dividends up to 2^31), quotient computation uses a 32-bit
  `mul` mulhi instead of the 64-bit magic sequence. Note int32/double constant `imm` payloads are
  tagged at translate time but raw (sign-extended int / float64
  bits) by emission time; emit-side constant readers must use the
  raw interpretation. Add/subtract of constant 1 (`ioAddI`/`ioSubI`
  counter increments) peephole to a boundary compare plus
  `inc`/`dec` instead of the shift-pair range check (a generalized
  constant bound-compare variant measured layout-worse and was
  not kept).
- **Optimizations today:** the `buildOptimizedIr` pipeline is
  `specializeIntCompares` -> `promoteLoopGlobals` ->
  `specializeFloorScales` -> `materializeTypes` -> `forwardGlobalLoads`
  -> `foldConversionRoundtrips` -> `eliminateMoves` -> DCE ->
  `hoistLoopGuardLoads` -> `foldIsNumberBoxes` -> `sinkConversions` ->
  `lowerStringBuilders` ->
  CSE -> LICM -> `hoistConstants` -> `foldConstantBranches` ->
  `collapseTrivialPhis` -> `bypassTrivialBlocks` ->
  `eliminateBoundsChecks` ->
  `computeBlockLiveness`. Dominator-ordered CSE runs over pure
  arithmetic with alias rewriting (uses, call args, phi edges,
  conversions, slot maps), and also merges identical `ioConst`
  values (same payload and type, no failing guard conversion) so a
  literal used from several blocks materializes once; LICM hoists
  pure invariant ops to the loop
  entry when operands are available there and uses are dominated by it;
  memory ops, guards, and calls are never hoisted or eliminated.
  `materializeTypes` prefers `otInt32` for phis with int uses when
  constant incomings are representable, and conversion sinking keeps
  non-failing conversions off paths that never consume them.
- **IR coverage:** arithmetic/comparison, branches and phis, guarded
  array get/set and property get/set (shape/layout ICs or generic
  helpers), array/object/function/env/capture construction, handlers
  (push/pop/throw deopt), calls (script inlining for known targets,
  polymorphic dynamic calls, unlearned sites routed to the dynamic
  helper which learns the IC at runtime, and receiver-`this` calls with
  the receiver recorded on the call; capture-env ops are rejected from
  inlined bodies), host calls (section 7), string-builder lowering
  (rope accumulation instead of repeated concat when operands
  escape-check clean), and extension-opcode barriers (section 8).
- **OSR:** hot loops can enter optimized code mid-activation via OSR
  stubs that materialize live-in values at the loop header; live-in
  computation must agree with prune/move-elimination liveness (see
  footguns, section 13). `computeOsrLiveIn` also includes constant and
  entry-slot values referenced by snapshot rows (limited to values DCE
  kept live) so a deopt inside the loop can materialize them after OSR
  entry. `computeBlockLiveness` computes per-block `liveIn`/`liveOut`
  bitsets including every snapshot slotMap row; compare specialization
  consults it for phi live-range coverage, and jitLog validates that the
  OSR live-in set agrees with it. Exception handlers sit outside the
  optimized CFG (throws resume Baseline at the catch pc), so
  `placePhis` forces loop-header phis for slots written only in
  uncovered handler pcs; without them OSR would materialize pre-loop
  constants and later deopts would write stale values back into the
  frame (the `hostthrow2` bug: a catch counter stalled at 503).
- **Self tail calls:** in typed builds, direct self-recursive
  `return f(args)` is lowered to argument moves plus a jump to the
  prologue (disabled in try bodies, coroutines, dynamic builds, and
  shadowed-name cases). Interpreter nesting depth is additionally
  guarded (`call stack overflow` as a catchable throw) so deep
  non-tail recursion unwinds instead of overflowing the C stack.

Declined translations (unsupported opcode/shape, unlearned required IC
in older paths) simply keep the block at its current tier; the tier
policy in `jit/opt/policy.nim` owns install/backoff decisions (below).

### 6.4 Backoff and reoptimization

Pure optimization attempts that keep exiting are worse than useless, so
the optimizing tier backs off exponentially (`backend/feedback.nim`):
after `optExitThreshold` (4) exits at a site, the block enters backoff
with budget `optBackoffBase` (4000 charge) shifted left by consecutive
backoff count (max shift 5, so the budget caps at 128000 charge).
Planned barrier deopts and throw-to-handler exits are exempt from
backoff accounting. `refreshOptimizingPolicy` (`backend/code.nim`)
retires stale optimizing code and clears backoff when feedback facts
changed since the last compile/backoff decision (feedback version
moved); otherwise re-enabling after backoff recompiles with the same
facts. To stop identical failure loops, `intSpecPoisoned` consults the
per-site exit record (`exitTotal`/`lastExitKind`) and declines int32
specialization at sites that already exited with `exitOverflow` or
`exitNegativeZero`. Compile/install budget failures also enter backoff
with diagnostic logging under `features.vancode.jitLog`.

## 7. Feedback and inline caches

Feedback is the contract between tiers. One `SiteFeedback` record per pc
(`backend/code.nim`), mutated only through `record*At` procs which bump
the block’s `feedbackVersion` whenever observed facts change. Compiled
code stamps the version it was built against; a mismatch retires it.
Bare shape-id changes do not bump: workloads minting fresh shapes per
activation (per-request wrapper objects, capture envs whose prototype
is a distinct cell) would otherwise retire optimizing code on every
request, and every shape-sensitive optimized guard rechecks the exact
shape at runtime. Call targets are recorded by code-block id, and the
call IC also hits for fresh closure cells of the learned code (the IC
root slot is refreshed without a bump), so per-request closures of one
proc stay monomorphic.

Per-site record contents:

- **Profiles:** `value`/`argValue` type masks, `array` access modes,
  `binaryArith`/`unaryArith` operand-result masks, `call` target
  polymorphism, `property` shape/offset polymorphism. `binaryArith`
  receives bitwise profiles from the interpreter and comparison operand
  masks plus the non-integral poison flag from `recordCompareAt`.
  Profiles store primitive facts only, never sampled values (section
  3.4).
- **Property IC:** `propIcShape` + `propIcOffset` (own-data fast path;
  offset -1 unlearned or prototype-baked mode), hit/miss counters.
  Data-slot ICs are never learned or baked for accessor slots (shape
  kind bit 0); the optimizing tier keeps the generic helper, which
  invokes the accessor (section 3.3). Baseline additionally keeps an
  accessor-read IC in `propIcGetter` (learned getter bits compared only
  against the live descriptor, never dereferenced as a GC root) and
  routes the hit through `jitAccessorCallHelper`. Inherited-data bake
  stores the direct-prototype owner in `propIcProtoShape` and its slot in
  `propIcProtoOffset` (receiver `propIcOffset` stays -1) and emits a live
  prototype slot load. The set-property transition IC stores the
  pre-write shape in `propIcParentShape` and the appended offset in
  `propIcOffset`. Optimizing property guards may compare interned
  `Shape.layoutId` when exact shape identity differs across prototype
  cells with the same layout.
- **Call IC:** `callIcCodeId`/`callIcCode` (learned script target,
  validated by id plus IC root slot), hit/miss counters. Sites whose IC
  is unlearned at compile time emit a dynamic-only call: the runtime
  helper (`jitOptCallDynamicHelper`) resolves the callee, records the
  target, learns the monomorphic IC (feedback bump retires the code for
  recompilation with the direct guarded call), and also invokes
  host-function cells directly. Optimizing direct calls guard callee cell
  identity against the learned `calleeBits`; a code-id runtime guard was
  tried and reverted because it misdispatched under load. Within one
  block, a repeated site with the same learned bits compares against a
  scratch copy stored by the first site (`chaseBitsOff`): the bits are
  immutable per compiled code object, and the store precedes the guard
  branch, so the copy stays valid even when the first site falls back
  to the dynamic call; the cache resets per block because a block can
  be entered without executing the filling site. Fast-entry self-call
  sites additionally cache the verified fast-entry pointer in a scratch
  slot (`chaseEntryOff`): later same-block sites test it and skip the
  optCode/ABI chase, falling back to the full chase when it is zero;
  dynamic-call returns zero it, and the identity guard and global load
  still run at every site. Inlining
  resolves by code block and accepts only a monomorphic IC whose root and
  code id validate. `OptCallInfo` carries the caller block (`targetCb`),
  site (`reserved`), and an optional receiver override
  (`thisValue`/`hasThis`) for `thisBeforeArgs` calls.
- **Mid-activation invalidation:** a feedback bump retires optimized
  code at the next entry (`activeOptimizingCode`), but a long-running
  activation would otherwise keep executing dynamic-only code compiled
  before its sites learned (measured: 39,999 monomorphic dynamic-helper
  calls in one `binary_search` main activation). Optimizing code for
  functions with call sites therefore checks `cb.feedbackVersion`
  (layout offset `offCodeFeedbackVersion`, cb held in r12/x20) against
  the version captured at emit time at every non-entry loop header,
  after the header phi conversions, and deopts to Baseline at the
  exact header pc (`exitInvalidation`) on mismatch; the header snapshot
  is marked used at build time for exactly these blocks. Pure loops
  without call sites emit no check. Variant counting saturates once a
  call/property profile goes megamorphic, so polymorphic sites stop
  bumping the version on every call and the header exit cannot thrash
  into recompile cycles.
- **Host IC:** `hostIcCallee` (the exact callee value learned for),
  `hostIcFn` (fast-entry pointer), `hostIcCtx` (context pointer for
  ctx-carrying entries, nil for context-free ones), hit/miss counters.
- **Exit accounting:** per-site `exitTotal`, `lastExitKind` (and block
  `optExitSites` counts) drive backoff and `intSpecPoisoned`; barrier and
  throw-to-handler exits are recorded but excluded from backoff.

Host-call resolution is two-layer and identical in spirit across tiers:

1. **Legacy resolver** (`HostResolveProc`): callee + argc to a
   context-free `HostFastProc(rt, args, argc, out)`.
2. **Ctx-carrying resolver** (`HostResolveProc2`, preferred when
   installed): additionally returns an opaque context stored beside the
   entry in the IC (`HostFastProc2(ctx, rt, args, argc, out)`). Legacy
   entries adapt through a trampoline whose ctx is the old fn pointer.

Baseline learns ICs in its slow helper on miss (version bump retires
stale compiled code). The optimizing tier loads fn/ctx/callee from
feedback at runtime and, on miss, uses `jitOptHostCallDynamic`
(`jit/opt/deopt.nim`): resolve through the hooks, learn into feedback
with a version bump, call; if unresolvable it returns 0 and deopts
*before* the call so the generic hook still executes exactly once via
Baseline. Throw status (`hostCallThrow`) from a fast entry in the
optimizing emitter routes to the enclosing catch through the
throw-to-handler deopt channel, or propagates `runUncaughtThrow` through
the optimized epilogue when no catch exists; Baseline propagates it to
its throw epilogue. The dynamic helper mirrors this, so the `ioCall`
precedent holds. Host entries that decline must do so before mutating,
since deopt re-executes the call below.

## 8. Hooks and extension points

All host customization enters through `VmHooks` (`backend/vm.nim`), one
table per execution, copied to child contexts. Nil means “not handled”:
core semantics apply, or the operation errors. Return codes follow
section 4.4 (`hostCallHandled`/`hostCallUnhandled`/`hostCallThrow`).

| Hook | Contract |
|---|---|
| `callHost` | Generic `opCallHost` dispatch: callee value (host id or name cell), args, `outValue`. The workhorse; most hosts implement everything here. |
| `resolveHostCall` / `resolveHostCall2` | Fast-entry resolvers for JIT inline caches (section 7). Resolve2 preferred; legacy adapts via trampoline. |
| `resolveHostIntrinsic` | Classify a callee as a pure intrinsic for optimizing-tier inlining. Codes: `hiNone` 0, `hiFloorDouble` 1, `hiCeilDouble` 2, `hiAbsDouble` 3, `hiSqrtDouble` 4, `hiStringCharCodeAt` 5 (argc 2: string, index; returns integer code or NaN out of range, with an int32 specialized path when the consumer demands int32), `hiStringCharAt` 6, `hiRoundDouble` 7 (half away from zero, C `round`), `hiTruncDouble` 8 (argc 1 for the numeric codes). Unknown callees must return `hiNone`. |
| `execExtension` | Extension-opcode dispatch (`ExtensionProc`): receives the `ExecContext` pointer and instruction; nonzero return means handled with `outValue` as the destination result. Returning `hostCallThrow` signals a language-level throw instead: the interpreter routes it through `raiseThrown`, and the Baseline extension slow helper propagates it as `runUncaughtThrow` with the thrown value in the entry out slot (the arith/property slow helpers, which have no out slot, keep the handled-with-value treatment). This is how a host turns a core decline into a catchable script throw, e.g. Carne's non-callable `opCall` TypeError. In the optimizing tier, unknown ops at or above `opExtension` become barrier deopts (below). |
| `getProperty` / `setProperty` | Property interception hooks (nil = core semantics, including prototype walk). |
| `throwValue` | Throw-value normalization/interception hook. |
| `jitCall` / `jitEnter` / `jitCompile` / `jitEnsureCompiled` | JIT tier entry points wired by `jit/engine.nim`; hosts rarely replace these. |
| `asyncMint` / `asyncSettle` / `onSuspended` | Async function support (section 11). Nil mint makes async calls fail loudly with `runError`. |
| `stringAddConcat` | Language policy flag: `opAddNumber` on two string cells concatenates instead of erroring/coercing. |

**Context unwrapping chain.** Raw hooks receive the backend’s internal
`VanCodeHookCtx`, which wraps the run state plus the host’s external
context pointer. The runtime installs *combined* wrappers
(`combinedHostResolve2Hook`, `combinedIntrinsicHook`, and siblings in
`backend/runtime.nim`) that unwrap to the external context before
calling the run-state hooks; the loader adds a second unwrap layer
(`SessionHostCtx` trampolines in `ffi/loader.nim`) mirroring the same
pattern. Casts in this chain must be pointer casts
(`cast[ptr VanCodeHookCtx](ctx)`): an object-value cast reads garbage
fields and fails silently (wrong classification, occasional crashes).
This has bitten in practice; treat it as a standing invariant.

**Extension ops in the optimizing tier.** Unknown ops at or above
`opExtension` lower to a generic extension call (`ioExtensionCall`):
operand values (recorded in `[a?, b?, dst?, imm-slot?]` order, the
imm only when it is a valid slot index) are boxed into a scratch
frame at their bytecode slot indices, the hook runs through
`jitOptExtensionCall` on a synthesized exec context, and the result
arrives via the out slot. Declined hooks (0) deopt once to Baseline,
which re-executes the op exactly once; throws deliver to the
enclosing catch when present, else propagate uncaught. Host/script
calls inside try bodies use throw-to-handler exits (section 7
snapshot rules apply unchanged). Translation-time specialization
choices also matter here: compares and `+` specialize to typed
double/int forms unless an operand is a compile-time non-number
constant, unobserved `+` sites default to the numeric path (guard
conversions deopt for actual strings), and entry-slot conversion
chains emit only after every entry load in the block has executed,
because all entry slots share snapshot pc 0.

**Frontend extension points** are compile-time, not hooks: Voodoo guard
anchors (section 5.4) plus extensible `NodeKind` and opcode ids. A
language adds AST kinds and lowering in its own wires module, imported
before the backend modules it extends (the registration order is
load-bearing; see downstream wires examples).

## 9. FFI layers (host Nim API)

Three layers, from thinnest to deepest. Pick the lowest tier that covers
your use; do not hand-roll name dispatch when a resolver exists.

### 9.1 `ffi/client.nim`: C ABI client

Loads the backend shared library (`dist/libvancode.dylib` on macOS,
`.so`/`.dll` equivalents; path overridable via the `vancodeLibPath`
strdefine) and exposes Nim-friendly wrappers with the backend
implementation *not* imported. Values cross as `Value` (one word);
`Runtime` here is an opaque pointer. Constructors that allocate
(`newStringValue`, `hostStringValue`, `newArrayValue`, `newObjectValue`,
`newHostFunctionValue`) return unrooted values: root across allocations
(section 3.4). Also home of `stringVal`/`tryStringVal`, shape/property
accessors, host-hook setters (`setHostResolve2`, `setHostIntrinsic`,
`setStringAddConcat`), and run-state creation (`createRunState`).

### 9.2 `ffi/loader.nim`: sessions and execution

Turns `CompiledScript`/`CompiledModule` hand-offs into live runtime
modules and executes them:

- `LoadedModule`: one-shot loaded program (runtime, run state, code
  blocks, result/status). `runScript` loads a compiled script fresh;
  `interpret(script)` is the friendly one-shot wrapper returning the
  completion value and raising `CatchableError` on load failure,
  uncaught throw (message lifted from a string throw when available),
  or non-completion status.
- `RuntimeSession`: persistent runtime + run state + loaded modules.
  `newRuntimeSession` installs session trampolines that unwrap the
  session context to the host’s external context before calling host
  hooks (the second unwrap layer of section 8), prefers the
  ctx-carrying resolver, and falls back to legacy resolvers via
  trampolines. Modules load reentrantly (host procs may load more
  modules mid-execution); module globals are isolated per
  `RuntimeModule` with optional GC-traced namespace values.
- `runCompiledScript` is the lower-level entry used by advanced hosts
  (custom hook sets, string-concat policy, intrinsic classifier).

Lifecycle discipline: destroy loaded modules/sessions with their
`close*` procs; code blocks and unlinked programs passed across the
loader boundary must outlive the session that executes them.

### 9.3 Host-binding tiers (`frontend/symbols.nim`)

For exposing Nim code to scripts, three tiers exist, cheapest first:

1. **`bindFn` macro (recommended for libraries).** Infers param/return
   kinds from a Nim proc literal signature (`string`, `int`, `int64`,
   `float64`, `bool`, raw `Value`; no result type means void),
   generates exact-arity and strict-kind checks (mismatches raise
   `CatchableError`, converted by the friendly trampoline to catchable
   script throws), and converts results (strings via the runtime,
   scalars via `initValue`). Same-name bindings group as overloads.
   Defaults and grouped parameter names are compile errors for now.
2. **Friendly `ForeignProc` + `addProc` overloads.** Register
   `proc (rt: Runtime, args: StackView, argc: int): Value` closures
   with hand-written `paramDef` kinds. Same-name/same-arity
   registrations group behind one dispatching trampoline that picks
   the candidate whose declared kinds match runtime argument kinds
   (the frontend resolver selects by arity only; scoring prefers int
   for integral doubles, a known approximation). `CatchableError`
   becomes a string script throw; Defects propagate as host defects.
   Checked projections (`tryIntVal` and siblings) let impls fail
   cleanly instead of silently coercing.
3. **Raw `HostProcImpl`.** `proc (rt: pointer, args, argc, outValue):
   cint` with manual status codes. Required for fast entries with
   custom contexts, direct cell patching, async providers, and
   anything performance-critical in hot script loops. Registered
   procs automatically become IC-fast in Baseline/opt via the
   resolvers (section 7); friendly-tier procs ride the same path
   through their trampoline.

All tiers end up as int32 host ids in `Script.hostProcs`; script calls
to them are `opCallHost` with the id in the callee slot. String-name
callees (`opCallHost` with a string cell) are the legacy/fallback path
for dynamically named builtins and remain available through the generic
host hook.

## 10. C embedding

`src/vancode/vancode_embed.nim` is the library entry point; it exports the C ABI
implemented in `backend/embed.nim` and declared in `include/vancode.h`
(134 unique `vancode_*` symbols). The header is organized in sections:
library initialization, opaque handles, runtime/GC/roots, primitive
values, instructions and opcodes, strings, objects/shapes/keys
(including shape slot kinds, sealed/frozen state, and layout ids),
arrays and typed arrays/RegExp/DataView accessors, code blocks/modules/
functions, execution contexts and the interpreter, hooks, host-function
cells, module runtimes, and async hooks.

Contract highlights (full text in the header):

- Values cross as `uint64_t` tagged words; check kinds with
  `vancode_is_int32`/`vancode_is_double`/`vancode_is_cell` before
  reading. Wrong-kind reads return 0 rather than trapping.
- Heap values are not rooted automatically; use `vancode_push_root` /
  `vancode_pop_root` around allocations (section 3.4).
- Lifecycle: create runtime, create run state, link code, execute,
  destroy in reverse order. `vancode_nim_init`/`vancode_nim_destroy`
  bracket library use when embedding as a shared library.
- Hook function-pointer types mirror the Nim `VmHooks` (section 8),
  including the preferred ctx-carrying fast-entry resolver
  (`vancode_set_host_resolve2`) and the intrinsic classifier
  (`vancode_set_host_intrinsic`).

Builds (also nimble tasks `buildShared`/`buildStatic`):

```sh
# Shared library (macOS example; .so/.dll on Linux/Windows)
nim c --path:src --app:lib --mm:none -d:release \
  --nimMainPrefix:vancode --out:dist/libvancode.dylib src/vancode/vancode_embed.nim

# Static library
nim c --path:src --app:staticlib --mm:none -d:release \
  --nimMainPrefix:vancode --out:dist/libvancode.a src/vancode/vancode_embed.nim
```

The `--nimMainPrefix:vancode` flag matters: it namespaces the Nim
runtime entry symbols so host processes linking the library do not
collide with the host’s own Nim runtime. The frontend/host layers must
not be compiled into the embed library; only `abi` + `backend` belong
there (enforced by what `vancode_embed.nim` imports and by
`test_core_none`).

## 11. Async functions and coroutines

Async support is hook-based and segment-oriented. A function marked
async (`UnlinkedCode.isAsync`) never enters a JIT tier. Calling it mints
a promise-like value through `asyncMint` and runs the body as a
resumable exec-context tree until the first await, terminal status, or
error. At an await the root parks with status `runSuspended`; the
`suspended` hook hands ownership of the preserved context tree to the
host (keyed by its pointer bits), and the host resumes it later via the
session resumption path. `asyncSettle` is called exactly once per minted
value when its root first reaches a terminal status (fulfilled value or
rejection reason). Nil `asyncMint` makes async calls fail loudly with
`runError` rather than silently misbehaving.

Hosts integrating async own: promise representation, scheduling,
microtask draining, and re-resumption policy. The VM guarantees only the
segment contract above and that suspended context trees stay alive
(heap state, not stack state) while parked. `resumeSuspended` accepts
resume mode 0 (deliver the awaited value), mode 1 (inject a throw), and
mode 2 (inject a return completion: catches are skipped, finally pads run,
then the context finishes with `runReturn`). The C embed shim
(`vancode_resume_suspended`) passes modes 1 and 2 through unchanged and
collapses any other value to 0.

## 12. Build and test workflow

Everything builds with plain `nim c` (the nimble tasks `buildShared` /
`buildStatic` / `testNone` wrap the same commands):

```sh
# Backend shared library (rebuild after ANY backend/abi change, before
# testing anything that loads it through ffi/client, e.g. downstream
# hosts: a stale dylib silently tests old backend code)
nim c --path:src --app:lib --mm:none -d:release \
  --nimMainPrefix:vancode --out:dist/libvancode.dylib src/vancode/vancode_embed.nim

# ARM64 cross-check of the same library
nim c --path:src --app:lib --mm:none -d:release \
  --nimMainPrefix:vancode --cpu:arm64 --os:macosx \
  --out:/tmp/libvancode_arm64.dylib src/vancode/vancode_embed.nim

# Tests: one suite per invocation
nim c -r --path:src tests/test_vancode.nim         # facade + basic execution
nim c -r --path:src tests/test_codegen.nim         # frontend lowering scenarios
nim c -r --path:src tests/test_typed.nim           # typed-mode frontend checks
nim c -r --path:src tests/test_bindings.nim        # bindFn tier
nim c -r --path:src tests/test_jit.nim             # Baseline tier
nim c -r --path:src tests/test_jit_scenarios.nim   # tier-crossing exactness scenarios
nim c -r --path:src tests/test_try_except.nim      # handlers across tiers
nim c -r --path:src tests/test_modules.nim         # sessions, host procs, module isolation
nim c -r --path:src tests/test_custom_opcode.nim   # extension opcodes and barriers
nim c -r --path:src tests/test_addvar.nim          # host variables
nim c -r --path:src tests/test_rope.nim            # string ropes/builders
nim c -r --path:src --mm:none tests/test_core_none.nim  # standalone core guard

# Typed frontend modes: same test file must pass under both
nim c -r --path:src --define:features.vancode.dynamic \
  --define:features.vancode.caseSensitive tests/test_typed.nim

# Examples (each is a self-contained host program)
nim c --path:src -d:release --out:/tmp/miniscript examples/miniscript.nim
nim c --path:src -d:release --out:/tmp/calculator examples/calculator.nim
nim c --path:src -d:release --out:/tmp/typed_calc examples/typed_calc.nim
nim c --path:src -d:release --out:/tmp/bindings examples/bindings.nim
```

Notes:

- Fast type checking without codegen: `nim check --path:src <file>`.
- `tests/bench_tiers.nim` and `tests/test_vancode.nim` include
  session-based tier-timing scenarios; treat timing outputs as
  diagnostics, not gates.
- CI (`.github/workflows/test.yml`) builds the shared library per-OS as
  a pre-test command, then runs the suites above.

## 13. Invariants and footguns

Rules whose violation compiles fine and fails later, usually as silent
misbehavior or rare crashes. Treat this list as review checklist material.

1. **mm:none means mm:none.** No Nim managed types (`string`, `seq`,
   `Table`, closures with captured managed state) in visible backend
   data or on paths the embed library compiles. If a type would need
   the GC, it belongs in `frontend/` or `ffi/`, not `backend/`.
2. **Hook casts are pointer casts.** Combined/session hook wrappers
   cast `cast[ptr VanCodeHookCtx](ctx)` / `cast[SessionHostCtx](ctx)`.
   An object-value cast (`cast[VanCodeHookCtx](ctx)`) reads garbage
   fields and fails silently (wrong intrinsic classification, phantom
   nils). This exact bug shipped once; do not reintroduce it.
3. **Unrooted values die at the next allocation.** Anything returned by
   a creator must be stored in a reachable slot or `pushRoot`ed before
   another allocating call (section 3.4). This applies symmetrically to
   host-side boxes referenced only by raw ctx pointers in cells/ICs:
   retain them in a traced host structure for the run, or the GC frees
   them under reuse.
4. **Liveness must be recorded everywhere new uses appear.** When a new
   IR op gains an operand use (callee, call args, barrier operands),
   every consumer must learn it: dead-code prune marking, move
   elimination alias rewriting, safepoint root sets, OSR live-in
   computation, and register-allocation cross-block marking. Missing
   one site has produced zeroed snapshots and silent wrong results.
   Snapshot rows are SSA uses too: `pruneDeadCode` keeps constant and
   entry-slot values referenced by slotMap live, `computeOsrLiveIn`
   materializes the ones a loop deopt can read, and
   `foldConversionRoundtrips` rewrites slotMap aliases when folding a
   conversion across a move. A missing snapshot value surfaces as a
   status-4 error when Baseline resume re-executes a host call whose
   callee/setup slot materialized empty. Two related cases: handler
   blocks are outside the CFG, so slots they write need forced
   loop-header phis (`placePhis`) or OSR/deopt resurrects pre-loop
   values; and in fast-entry mode there is no canonical frame, so
   `emitDeopt` must return status 1 to the caller instead of calling
   the deopt helper (calling it materializes garbage frame slots).
5. **IC learning bumps the feedback version.** Any `record*At` that
   changes observed facts (new shape, new host IC, new call target)
   must bump so compiled code built on old facts retires. Forgetting
   this serves stale guards instead of crashing, which is worse.
6. **Deopt re-executes.** Optimizing-tier exits resume in Baseline at
   the exact pc and re-execute the faulting operation. Guards must
   therefore be side-effect-free up to the exit point, and fast entries
   that decline must decline *before* mutating. (Throwing fast entries
   deopt the same way, per the `ioCall` precedent.)
7. **Profiles never store values.** Feedback holds masks/ids/counts
   only. Storing a sampled `Value` would make it a GC root needing
   barriers and would pin memory.
8. **Layout is ABI.** `Instr` (40 bytes), `CellHeader`, `SiteFeedback`,
   and JIT offsets are read by generated code and the C header. Append
   fields at the end (see `UnlinkedCode.isAsync`), keep static asserts
   green, and regenerate header comments when layout changes.
9. **Extension ops are barriers, not translations.** Do not give an
   unknown extension opcode IR semantics implicitly; the barrier-deopt
   path is the correctness baseline. New translations must preserve
   handler-stack and snapshot semantics exactly.
10. **Frontend mode is compile-time.** Typed/dynamic and
    case-sensitivity behavior come from defines at host build time.
    Library code that must work in both modes may not assume strict
    checks fire; runtime kind checks belong in trampolines/impls.

## 14. Extension recipes

Checklists for the five common changes. File lists are the primary
touchpoints; tests named are the minimum gate.

### Add a core opcode

1. Allocate the id in `abi/instr.nim` (core range below 1000), document
   operand conventions in its comment and in `include/vancode.h`.
2. Interpreter case in `backend/vm.nim`; record feedback if the op has a
   site profile.
3. Baseline: inline fast path in `backend/jit/baseline.nim` or slow-path
   helper in `jit/helpers.nim` (default: interpreter fallback at exact
   pc is acceptable initially).
4. Optimizing tier: translate in `jit/opt/ir.nim` (with liveness rules
   per section 13.4) and emit in `jit/opt/emit.nim`, or deliberately
   barrier-deopt.
5. Frontend: emit from `frontend/codegen.nim` (or a guard) where the AST
   maps to it.
6. Tests: `test_codegen` (lowering), `test_jit`/`test_jit_scenarios`
   (compiled tiers), `test_core_none` (mm:none build).

### Add an intrinsic (`hi*` code)

1. Allocate the code in the `HostIntrinsic` lists in `backend/vm.nim`
   and `ffi/client.nim` (keep them in sync) and document it in
   `include/vancode.h` if exposed there.
2. Classifier side: hosts return the code from their intrinsic hook
   (section 8); the optimizing translator maps it in `jit/opt/ir.nim`
   (`opCallHost` intrinsic branch) to a new or existing `ioIntrinsic*`
   op.
3. Emitter: implement the op in `jit/opt/emit.nim` for x64 and ARM64,
   including NaN purification and operand widening rules.
4. Verify the fast path is only taken when the classifier guarantees
   purity/shape; anything weaker belongs in a guarded IR op instead.
5. Tests: `test_jit_scenarios` with a host classifier double.

### Add a host fast entry

1. Implement the entry as `HostFastProc2(ctx, rt, args, argc, out)`
   (or legacy context-free shape) returning `hostCallHandled`,
   `hostCallUnhandled` (decline *before* mutating), or
   `hostCallThrow` with `outValue` set.
2. Resolver: return it (plus ctx) from `HostResolveProc2`; retain any
   boxed state in a host structure with run lifetime (section 13.3).
3. Confirm all three tiers: Baseline inline IC, optimizing inline IC,
   optimizing dynamic resolve (`jitOptHostCallDynamic`).
4. Tests: hot-loop scenario in `test_jit_scenarios` plus a decline-path
   case (wrong receiver kind must fall back to the generic hook).

### Add a frontend node kind or guard

1. Extend `NodeKind` via Voodoo in the language’s wires module
   (imported before backend modules; order is load-bearing, see
   section 8).
2. Register the guard branch (`extendCaseStmt` on the appropriate
   anchor) returning handled with a slot; set `gen.exprType` when the
   result type is known.
3. If the node needs new semantics at runtime, allocate an extension
   opcode (section 14.1 ranges) and handle it in the host hooks.
4. Tests: codegen scenario in the language’s suite plus execution
   through `ffi/loader` (interpreter at minimum; tiers if compiled).

### Add an optimizing-tier IR op

1. Add the op and operand conventions to `jit/opt/ir.nim`; record uses
   in *every* liveness consumer listed in section 13.4.
2. Translate from bytecode in `ir.nim` with guards that deopt at the
   exact pc; keep canonical-frame boxing discipline (section 6.3).
3. Emit in `jit/opt/emit.nim` for both architectures; route allocation
   and host calls through existing helpers instead of open-coding them.
4. Confirm CSE/LICM eligibility explicitly: pure ops only, never memory
   ops, guards, or calls.
5. Tests: tier-crossing scenario with kind flips and a deopt case in
   `test_jit_scenarios`; full suite pass.

## 15. Glossary

- **CodeBlock / UnlinkedCode**: mutable per-executable state vs
  immutable per-function program metadata (section 4.3). “Linked” means
  an `UnlinkedCode` has been bound to a runtime `CodeBlock`.
- **CodeGen (frontend) vs JitCode (backend)**: `frontend/codegen.nim`’s
  `VanCodeCodeGen` lowers AST to bytecode. Backend `JitCode` holds
  compiled native code pointers per tier on a `CodeBlock`. The shared
  word “code” is historical; context disambiguates.
- **IC (inline cache)**: per-site learned specialization: property
  shape/offset, script call target, or host fast entry (section 7).
- **Feedback version**: per-block counter bumped when observed facts
  change; compiled code stamped with an older version is retired.
- **OSR (on-stack replacement)**: entering optimized code mid-activation
  at a loop header instead of only at function entry.
- **Deopt**: exiting compiled code to a lower tier at an exact pc with
  canonical frame state materialized from the snapshot.
- **Rope**: O(1)-concat string tree (`cellString` with child links),
  flattened on demand; the optimizing tier builds ropes via
  `cellBuilder` accumulators for string-builder patterns.
- **Shape**: immutable ordered key list describing an object’s layout,
  plus prototype link; ids drive property ICs.
- **KeyId**: interned property/global name identity (section 3.3).
- **Guard**: a runtime check in compiled code whose failure exits to a
  lower tier at a recorded site; guards are the optimizing tier’s
  correctness contract (section 6.3).
- **Barrier deopt**: forced exit to Baseline around an operation with
  no IR translation (extension ops, in-try calls), executed exactly
  once below (section 8).
- **Session**: a persistent loader runtime (`RuntimeSession`): one
  heap, one run state, many loadable modules, reentrant execution.
- **Host id**: index into `Script.hostProcs`; the int32 callee value
  for registered host procs in script code.




