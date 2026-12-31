## Shared ABI primitive identities.
##
## This module contains no Nim managed types and is safe to build
## standalone with `--mm:none`.

const
  globalSlotCount* = 64
    ## Maximum module-global slots the bare (module-less) frontend allocates.

type
  KeyId* = distinct uint32
    ## Interned property key identity. Zero is invalid.

  GcKind* = enum
    gcMarkSweep, gcArena
    ## Runtime lifetime policy. `gcMarkSweep` (the default) reclaims
    ## dead cells at heap thresholds. `gcArena` defers reclamation
    ## (bump allocation, no collections) until the arena threshold
    ## projection crosses, then flips one-way to `gcMarkSweep` for the
    ## rest of the runtime's life. Arena is a lifetime policy, not a
    ## collector: arena cells are ordinary cells, and arena memory is
    ## reclaimed only by destroying the runtime (or by the triggered
    ## collection at the flip).

const
  defaultArenaThresholdBytes* = 64 * 1024 * 1024
    ## Finite soft cutoff for `gcArena` when none is specified. It
    ## bounds how long a session may stay in arena mode; it is not a
    ## memory limit. After the flip, pages are retained and the heap
    ## may grow past it under normal mark-sweep rules.

## `==` for key ids (raw comparison).
proc `==`*(a, b: KeyId): bool {.inline.} =
  uint32(a) == uint32(b)
