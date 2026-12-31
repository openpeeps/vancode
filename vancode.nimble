# Package

version       = "0.5.10"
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

# Runs with the .nimble file's directory as cwd, which is either a
# source checkout (src/ layout) or the installed package directory
# (srcDir hoisted to the root). Detect the layout and build
# accordingly; getPathsClause() supplies the dependency paths
# (dynasm) that a bare `nim c` would not otherwise find.
import std/os

after install:
  var ext = "dylib"
  when defined(windows):
    ext = "dll"
  elif not defined(macosx):
    ext = "so"
  let pkgDir = thisDir()
  var entry = "vancode/vancode_embed.nim"
  var pathRoot = pkgDir
  if fileExists(pkgDir / "src/vancode/vancode_embed.nim"):
    entry = "src/vancode/vancode_embed.nim"
    pathRoot = pkgDir / "src"
  echo "after install dep paths: " & getPathsClause()
  exec "nim c " & getPathsClause() & " --path:" & pathRoot &
    " --app:staticlib --mm:none -d:release -d:features.vancode.jitLog --nimMainPrefix:vancode --out:" &
    (pkgDir / "dist/libvancode.a") & " " & (pkgDir / entry)
  exec "nim c " & getPathsClause() & " --path:" & pathRoot &
    " --app:lib --mm:none -d:release -d:features.vancode.jitLog --nimMainPrefix:vancode --out:" &
    (pkgDir / "dist/libvancode." & ext) & " " & (pkgDir / entry)