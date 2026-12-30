## Optimizing-tier installation, entry policy, and backoff handling.
##
## Kept separate from runtime helpers so tier checks and call helpers can
## share the same compile/backoff decisions without a module cycle.

from dynasm/types import DynasmError
import ../../code
import ../../feedback
import ../layout
import ../entry
import ../state
import ./compile

## Compile `cb` with the optimizing tier and install it (false = declined/backed off).
proc installOptimizing*(exec: JitExec, cb: CodeBlock): bool =
  if exec == nil or cb == nil:
    return false
  if activeOptimizingCode(cb) != nil:
    return true
  var jc: JitCode
  try:
    jc = compileOptimizing(exec, cb)
  except DynasmError:
    # As in Baseline: emission failures back off to the lower tier
    # instead of surfacing as a hard runtime error.
    jc = nil
  if jc == nil:
    inc cb.tier.compileFailures
    enterOptBackoff(cb.tier)
    cb.tier.optFeedbackVersion = cb.feedbackVersion
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt backoff cb=" & $cb.id & " reason=compile budget=" &
        $(-cb.tier.counter) & " count=" & $cb.tier.optBackoffCount)
    return false
  if not addJitCode(exec, jc):
    destroyJitCode(jc)
    inc cb.tier.compileFailures
    enterOptBackoff(cb.tier)
    cb.tier.optFeedbackVersion = cb.feedbackVersion
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt backoff cb=" & $cb.id & " reason=install budget=" &
        $(-cb.tier.counter) & " count=" & $cb.tier.optBackoffCount)
    return false
  cb.optCode = cast[pointer](jc)
  cb.tier.tier = tierOptimizing
  cb.tier.optDisabled = false
  cb.tier.optExits = 0
  cb.tier.optFeedbackVersion = cb.feedbackVersion
  when defined(features.vancode.jitLog):
    stderr.writeLine("opt install cb=" & $cb.id & " feedback=" &
      $cb.feedbackVersion & " backoffs=" & $cb.tier.optBackoffCount)
  true

## Call-site tier policy: refresh stale optimizing code, then install/refresh when due.
proc maybeOptimizeOnCall*(exec: JitExec, cb: CodeBlock) =
  if exec == nil or cb == nil or cb.jitCode == nil:
    return
  if refreshOptimizingPolicy(cb):
    when defined(features.vancode.jitLog):
      stderr.writeLine("opt invalidate cb=" & $cb.id & " feedback=" &
        $cb.feedbackVersion)
  if activeOptimizingCode(cb) != nil:
    return
  if cb.tier.optDisabled:
    if advanceOptBackoff(cb):
      when defined(features.vancode.jitLog):
        stderr.writeLine("opt reenable cb=" & $cb.id)
    else:
      return
  if cb.tier.counter < 0:
    inc cb.tier.counter
    if cb.tier.counter < 0:
      return
  cb.tier.counter = -thresholdForOptimizing
  discard installOptimizing(exec, cb)
