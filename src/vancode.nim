## Language-agnostic dynamic VM/JIT core facade.
##
## The runtime-facing core is exported from the shared ABI modules and the
## backend modules. Host frontends should import the frontend/ffi modules
## separately and talk to the backend through the C ABI.

import ./vancode/abi/value
import ./vancode/abi/types
import ./vancode/abi/instr
import ./vancode/backend/heap
import ./vancode/backend/feedback
import ./vancode/backend/code
import ./vancode/backend/vm

export value, types, instr, heap, feedback, code, vm
