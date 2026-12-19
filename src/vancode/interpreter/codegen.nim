# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Backend-selecting shim: the public `vancode/interpreter/codegen` path
## resolves to the stack backend (`stack/codegen.nim`, the default) or the
## register backend (`register/codegen.nim`) when the program is built with
## `-d:features.vancode.registerVm` (or clue `--features:registerVm`).
## Hosts import this path unchanged regardless of backend; only Voodoo
## `extendModule` path strings should point at the backend file actually
## being compiled.

when defined(features.vancode.registerVm):
  import ./register/codegen as registerCodegen
  export registerCodegen
else:
  import ./stack/codegen as stackCodegen
  export stackCodegen
