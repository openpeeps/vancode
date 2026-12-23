# Shared ABI primitive identities. No Nim managed types.

const
  globalSlotCount* = 64

type
  KeyId* = distinct uint32
    ## Interned property key identity. Zero is invalid.

proc `==`*(a, b: KeyId): bool {.inline.} =
  uint32(a) == uint32(b)
