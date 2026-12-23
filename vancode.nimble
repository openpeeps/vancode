# Package

version       = "0.5.0"
author        = "George Lemon"
description   = "Language-agnostic dynamic VM/JIT core: owned heap, values, roots, GC, and C embed ABI"
license       = "MIT"
srcDir        = "src"
installExt    = @["nim", "h"]


# Dependencies

requires "nim >= 2.2.0"
requires "voodoo >= 0.2.2"
requires "openparser >= 0.4.1"
requires "dynasm >= 0.1.0"


# Tasks

task buildStatic, "Build the vancode static library":
  exec "clue build src/vancode_embed.nim --app:staticlib --mm:none --release --nimMainPrefix:vancode --out:dist/libvancode.a"

task buildShared, "Build the vancode shared library":
  exec "clue build src/vancode_embed.nim --app:lib --mm:none --release --nimMainPrefix:vancode --out:dist/libvancode.dylib"

task embedSpike, "Build the static library and run the C embed spike":
  exec "clue build src/vancode_embed.nim --app:staticlib --mm:none --nimMainPrefix:vancode --out:dist/libvancode.a"
  exec "cc -Iinclude -o dist/embed_c examples/embed_c/main.c dist/libvancode.a"
  exec "./dist/embed_c"

task embedInterpSpike, "Build the static library and run the C interpreter spike":
  exec "clue build src/vancode_embed.nim --app:staticlib --mm:none --nimMainPrefix:vancode --out:dist/libvancode.a"
  exec "cc -Iinclude -o dist/embed_interp examples/embed_c/interp.c dist/libvancode.a"
  exec "./dist/embed_interp"

task embedHooksSpike, "Build the static library and run the C hooks spike":
  exec "clue build src/vancode_embed.nim --app:staticlib --mm:none --nimMainPrefix:vancode --out:dist/libvancode.a"
  exec "cc -Iinclude -o dist/embed_hooks examples/embed_c/hooks.c dist/libvancode.a"
  exec "./dist/embed_hooks"

task nimHostSpike, "Build the shared library and run the Nim-host spike":
  exec "clue build src/vancode_embed.nim --app:lib --mm:none --nimMainPrefix:vancode --out:dist/libvancode.dylib"
  exec "clue build examples/embed_nim/main.nim --out:dist/embed_nim"
  exec "./dist/embed_nim"

task testNone, "Run the standalone --mm:none core guard":
  exec "clue test test_core_none --mm:none"
