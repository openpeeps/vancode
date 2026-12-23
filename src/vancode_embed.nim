# Static/shared library entry point for the vancode C ABI.
#
# Build with, for example:
#   clue build src/vancode_embed.nim --app:staticlib --mm:none \
#     --nimMainPrefix:vancode --out:dist/libvancode.a
#
# C hosts call `vancodeNimMain()` once before `vancode_create_runtime`.

import ./vancode/backend/embed
