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

## `==` for key ids (raw comparison).
proc `==`*(a, b: KeyId): bool {.inline.} =
  uint32(a) == uint32(b)
