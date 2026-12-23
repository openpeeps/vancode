## VanCode - policy
import std/options

type
  PolicyKind* = enum
    ## A compilation-policy dimension a frontend can forbid (see
    ## `CompilationPolicy.disallow`).
    policyAny = "any"
    policyStdlib = "stdlib"
    policyPackages = "packages"
    policyImports = "imports"
    policyLoops = "loops"
    policyConditionals = "conditionals"
    policyAssignments = "assignments"
    policyLoadDynlib = "loadDynlib"

  CompilationPolicy* = object
    ## Host-chosen restrictions on what generated code may do. Empty
    ## (the default) allows everything.
    disallow*: set[PolicyKind]
      ## Policy dimensions that are forbidden in this build.
