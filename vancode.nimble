# Package

version       = "0.5.5"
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

task build_lib, "Build the vancode library":
  exec "nim c --path:src --app:staticlib --mm:none -d:release --nimMainPrefix:vancode --out:dist/libvancode.a src/vancode/vancode_embed.nim"
  exec "nim c --path:src --app:lib --mm:none -d:release --nimMainPrefix:vancode --out:dist/libvancode.dylib src/vancode/vancode_embed.nim"

task embedSpike, "Build the static library and run the C embed spike":
  exec "nim c --path:src --app:staticlib --mm:none --nimMainPrefix:vancode --out:dist/libvancode.a src/vancode/vancode_embed.nim"
  exec "cc -Iinclude -o dist/embed_c examples/embed_c/main.c dist/libvancode.a"
  exec "./dist/embed_c"

task embedInterpSpike, "Build the static library and run the C interpreter spike":
  exec "nim c --path:src --app:staticlib --mm:none --nimMainPrefix:vancode --out:dist/libvancode.a src/vancode/vancode_embed.nim"
  exec "cc -Iinclude -o dist/embed_interp examples/embed_c/interp.c dist/libvancode.a"
  exec "./dist/embed_interp"

task embedHooksSpike, "Build the static library and run the C hooks spike":
  exec "nim c --path:src --app:staticlib --mm:none --nimMainPrefix:vancode --out:dist/libvancode.a src/vancode/vancode_embed.nim"
  exec "cc -Iinclude -o dist/embed_hooks examples/embed_c/hooks.c dist/libvancode.a"
  exec "./dist/embed_hooks"

task nimHostSpike, "Build the shared library and run the Nim-host spike":
  exec "nim c --path:src --app:lib --mm:none --nimMainPrefix:vancode --out:dist/libvancode.dylib src/vancode/vancode_embed.nim"
  exec "nim c --path:src --out:dist/embed_nim examples/embed_nim/main.nim"
  exec "./dist/embed_nim"

task testNone, "Run the standalone --mm:none core guard":
  exec "nim c -r --path:src --mm:none tests/test_core_none.nim"

# Runs in the installed package directory, where nimble hoists the
# srcDir contents to the root, so the entry point is relative to `.`
# here (unlike the source-checkout tasks above, which use src/).
after install:
  var ext = "dylib"
  when defined(windows):
    ext = "dll"
  elif not defined(macosx):
    ext = "so"
  exec "nim c --path:. --app:staticlib --mm:none -d:release --nimMainPrefix:vancode --out:dist/libvancode.a vancode/vancode_embed.nim"
  exec "nim c --path:. --app:lib --mm:none -d:release --nimMainPrefix:vancode --out:dist/libvancode." & ext & " vancode/vancode_embed.nim"