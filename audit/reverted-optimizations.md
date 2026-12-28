# Audit: reverted JIT optimization attempts

Record of optimization attempts that were implemented, measured, and
reverted (or deliberately not landed), with the evidence and the
conditions under which revisiting them makes sense. Kept so future work
does not repeat the same experiments. All measurements are Carne
hyperfine (warmup 2, min-runs 3) unless noted; startup floor is ~24ms.

## 1. otInt32 GPR phi pinning (Dec 2026)

- What: pin `otInt32` loop-header phis to GPRs (amd64 r10/r11, arm64
  x25-x28), mirroring the existing xmm double-phi pins: phiReg-style
  map, pin-aware operand loads in `emitIntOp`/`emitIntCompare`, deopt
  stores, OSR reload. Eligibility was restricted to safepoint-free
  full-allocation loops without inline guards or double-bitwise/array
  ops (those emissions write r10/r11).
- Why: `fizzbuzz_count` header phis are `otInt32` and round-trip
  through spills every iteration; pinning covers only `otDouble` phis.
- Evidence: first cut regressed fizzbuzz_count 152.6ms to 172.5ms
  (+13%): the pinned edge path stages all target phis through temps
  on every backedge. Second cut (direct edge assignment with identity
  elision, pin only phis with >= 3 in-loop uses, i.e. just the
  induction variable) measured 154.4ms vs 152.6ms bypass-only:
  neutral-to-negative. Int ops load operands into rax/rcx anyway, and
  the spill loads being replaced are L1 hits whose latency is hidden.
- Decision: reverted entirely (`emit.nim` restored; dylib
  byte-identical to the bypass build, md5-verified).
- Revival condition: only alongside register-resident int arithmetic
  (results staying in pin registers across ops), or new evidence of a
  loop where int spill loads dominate. Not expected to pay off alone.

## 2. otInt64 exact accumulator (Dec 2026)

- What: new `otInt64` type; `ioAddI64`/`ioSubI64` with +/-2^53 range
  checks (sar-53 sign test), `ioGuardInt64(D)`, `ioInt64ToDouble`,
  `ioBoxInt64`, snapshot kind 7; translate gate fires only where the
  profile shows recorded int32 overflow with no non-integral /
  non-numeric / negative-zero evidence.
- Why: `range_sum` int32 loop overflows at i~=65536, backoff recompiles
  a double-add loop (78.2ms). An int64 accumulator should keep GPR
  arithmetic to 2^53.
- Evidence: correct exact output and clean install after fixing the
  `foldConversionRoundtrips` convOps omission (see section 6), but
  82.5ms vs 78.2ms for the double version. `total` is a module global,
  so both shapes pay guard+box+load+store per iteration, and a checked
  i64 add costs more than the pinned double add.
- Decision: reverted (`ir.nim`/`emit.nim`/`deopt.nim` restored to HEAD).
- Revival condition: after loop-global promotion (see
  `~/.opencode/plan/vancode-jit-priority-plan.md` spike), where the
  accumulator becomes a phi and guard/box vanish. Expected then:
  range_sum ~40ms. Do not retry on the global shape.
- Retry with promotion (Dec 28, same day): implemented again on top
  of loop-global promotion (424c912), including the convOps fix from
  the start and sar-53 range checks. The promoted otInt64 phi loop
  measured 82.4ms vs 71.4ms for the promoted double loop: otInt64
  phis get no xmm pinning (spill load/store per iteration), the
  otInt32 induction variable needs a widening move per iteration,
  the int64-to-int32 narrowing conversion for the loop compare runs
  per iteration, and the sar range check costs more than the pinned
  `addsd`. Reverted again. Revival would need GPR pinning for int64
  phis plus compare-on-int64 typing; expected gain over the pinned
  double loop is small. Do not retry without all three.

## 3. Code-id call guard (pre-Dec 2026)

- What: replace the cell-identity guard in `ioCall` emission with a
  code-id compare on the callee cell.
- Evidence: misdirected calls in concarne dispatch-shaped tiered code
  under load (500 `{"error":"undefined"}` responses) while passing
  isolated probes.
- Decision: reverted; cell-identity guard retained (rationale comment
  at the guard site in `emitCall`). Fast-entry self-calls additionally
  require identity because their body reads the caller activation's
  env.
- Revival condition: needs in-process tracing under load first; do not
  re-attempt on isolated-probe evidence alone.

## 4. Dispatch optimization (not landed)

- What: specialized dispatch path for object-form dispatch code.
- Evidence: net-negative in measurement (~19.6k req/s vs ~20.3k for
  the Baseline object form).
- Decision: do not land; identity guard retained. Root cause needs
  in-process tracing before any retry.

## 5. Layer 2 slices 3-4: live-in pin extension, full regallocV2 (Dec 2026 layers plan)

- What: extend phi pinning via general live-in sets; general
  cross-block register allocation beyond block-local + pinned phis.
- Evidence: regressions in hot loops during the layer-2 series.
  Slices 1-2 (block liveness, phi compare specialization) landed in
  `df91b35`; slices 3-4 were dropped.
- Decision: use the landed middle ground instead: per-block
  allocation (`cc8a209`: call-free blocks allocate even when the
  function has calls elsewhere; safepoint blocks spill-only), pinned
  loop-header double phis, segment allocation in safepoint blocks
  (Dec 2026), and inline-guard spill/reload around mismatch calls.
- Revival condition: only with per-loop evidence that a hot value
  crosses blocks repeatedly and cannot be handled by pinning or
  segment allocation.

## 6. Full snapshot liveness for OSR/DCE (Dec 2026)

- What: keep every slotMap-referenced value live in DCE and
  materialize every snapshot value at OSR entry.
- Evidence: severe hot-loop regressions (dead phis/constants kept
  alive and materialized on paths that never consume them).
- Decision: reverted. Kept only the narrow fix: DCE seeds from
  in-block instructions and keeps constant/entry-slot snapshot values;
  OSR materializes only live snapshot constants/entry values.
- Related trap found later (Dec 2026, otUInt32 round):
  `foldConversionRoundtrips` rebuilds ALL conversion chains from its
  `convOps` set. Any new conversion op must be added there or its
  chain is silently dropped (operand then reads a stale spill).
  `ioUIntToInt32`/`ioIntToUInt32` were missing initially.

## 7. All-slots extension-op recording (earlier)

- What: record extension-op barrier operands in all snapshot slots.
- Decision: reverted; landed form records slots a/b (+imm when
  valid) for extension ops >= 1000 barrier-deopting in the optimizing
  tier.

## 8. Segalloc phase 6: crossing allocation (Dec 2026)

- What: allow segment-block values whose live range crosses a
  safepoint clobber to take a register when they have at least two
  distinct uses after their last crossed clobber (tracked via a
  second-last-use position in prepareBlockRegs); emitSegPreSpill
  syncs them before the clobber, a new emitSegPostReload reloads
  them after it, and a clobbered-register mask makes deopt/catch
  owner stores skip registers whose spills were just synced.
- Evidence: a dedicated scenario (`crossing double reloads after
  call and throw snapshot exact` in test_jit_scenarios) and a JS
  probe of its shape both fire the gate and stay exact, but the
  gate never fires in any of the 28 Carne benchmarks (jitLog
  counter over the full suite: zero crossings). All measured
  benchmarks were flat (collatz 127.0ms, fib_recursive 107.2ms,
  montecarlo_pi 87.6ms, rot13 85.7ms, fizzbuzz_count 153.6ms,
  hanoi_count 62.5ms). Crossing doubles in real code are phis
  (crossBlock, never allocated) or globals (reloaded per use), so
  same-block locals used twice after a call are rarer than
  expected.
- Decision: reverted (emit.nim byte-identical restore, md5
  verified); the scenario stays as exactness coverage for the
  shape.
- Revival condition: a workload profile (lldb/jitLog) showing
  hot same-block doubles crossing calls with multiple post-call
  uses. The implementation sketch above is recoverable from git
  history around this commit if that evidence appears.

## 9. Eliminating the hoisted guard-load move (Dec 2026)

- What: remove the in-loop `ioMove` that copies the preheader
  guard-cell load into the original load's spill (2 spill movs per
  iteration in collatz), by rewiring the inline guard operand and
  slotMap rows directly to the preheader load value (targeted
  version) or by re-running `eliminateMoves` after
  `hoistLoopGuardLoads` (global version).
- Evidence: both variants measured collatz at 95.8-96.4ms vs
  92.9-93.0ms with the move kept (repeated hyperfine, tight
  sigmas). The move is not dead weight: rewiring changes snapshot
  liveness/OSR materialization sets and hot spill locality, and
  the net effect is reliably negative.
- Decision: reverted both variants (byte-identical restore,
  md5-verified). The move stays.
- Revival condition: only with new evidence that spill locality
  of the guard operand is not the cause (e.g. a layout-controlled
  A/B). Do not retry move elimination for hoisted guard loads on
  instruction-count reasoning alone.

## Standing rules distilled from the above

- Profile with lldb/`sample` first; a plausible mechanism is not
  evidence (pins, magic mods, and global shapes all surprised us).
- A/B with dylib swaps; keep changes that improve or hold, revert
  neutral-negative ones completely (byte-identical restores make
  this cheap).
- When adding a conversion op, grep every op-category list
  (shaped checks, roundtrip folding convOps, failing-guard lists,
  pure-op lists, chase lists, snapshot kinds) before measuring.
- Correctness guards (identity, snapshot sync) are load-bearing:
  removing them needs load evidence, not probe evidence.
