## Host-side Script compilation: module graph, imports, and CompiledScript
## construction. No backend implementation is imported here.

import std/[options, tables, strutils, os]
import ./ast
import ./compiler
import ./symbols
import ./codegen
import ./resolver

## Compile one module (see the definition below for the full contract).
proc compileModule*(script: Script, module: Module,
    program: Ast): CompiledModuleUnit

proc resolveSourcePath(script: Script, importer: Module,
    path: string): string =
  var baseDir = getCurrentDir()
  if importer != nil and importer.src.isSome:
    let src = importer.src.get()
    if src.len > 0:
      baseDir = parentDir(absolutePath(src))
  var resolved = if isAbsolute(path): path else: absolutePath(path, baseDir)
  if splitFile(resolved).ext.len == 0 and
      not script.resolver.fileExists(resolved):
    let withExt = resolved & ".timl"
    if script.resolver.fileExists(withExt):
      resolved = withExt
  if not script.resolver.fileExists(resolved):
    raise newException(ValueError, "module not found: " & path)
  normalizedPath(resolved)

proc expandIncludes(script: Script, importer: Module, program: Ast,
    stack: var seq[string]): Ast =
  var needed = false
  for node in program.nodes:
    if node.kind == nkInclude:
      needed = true
      break
  if not needed:
    return program
  result = Ast(sourcePath: program.sourcePath, otherPaths: program.otherPaths,
    nodes: @[])
  for node in program.nodes:
    if node.kind == nkInclude:
      if node.len < 1 or node[0].kind != nkString:
        raise newException(ValueError, "invalid include path")
      let resolved = resolveSourcePath(script, importer, node[0].stringVal)
      if resolved in stack:
        raise newException(ValueError, "circular include: " &
          node[0].stringVal)
      if script.parserCallback == nil:
        raise newException(ValueError,
          "no parser callback configured for include: " & resolved)
      var included: Ast
      script.parserCallback(included, resolved, script.resolver)
      stack.add(resolved)
      let expanded = expandIncludes(script, importer, included, stack)
      discard stack.pop()
      for child in expanded.nodes:
        result.nodes.add(child)
    else:
      result.nodes.add(node)

## Default `import`/`include` resolution: `std/<name>` via the script stdlib table/loader, `pkg/...` via the package resolver, otherwise a file path (with `.timl` fallback), compiled on first use.
proc defaultImportResolver*(script: Script, importer: Module, path: string,
    alias: string, isInclude: bool): Module =
  discard alias
  discard isInclude
  if script == nil:
    raise newException(ValueError, "vancode script: missing script")
  if path.startsWith("std/"):
    let parts = path.split('/')
    if parts.len < 2:
      raise newException(ValueError, "invalid stdlib import: " & path)
    let stdName = parts[1]
    let sys = if importer != nil: importer.systemModule() else: nil
    if stdName in script.stdlibs:
      result = script.stdlibs[stdName](script, sys)
    elif script.stdlibLoader != nil:
      let factory = script.stdlibLoader(stdName)
      if factory != nil:
        script.stdlibs[stdName] = factory
        result = factory(script, sys)
    if result == nil:
      raise newException(ValueError, "unknown stdlib module: " & path)
    return
  var resolvedPath = path
  if resolvedPath.startsWith("pkg/"):
    if script.pkgResolver.isNone:
      raise newException(ValueError,
        "package resolver not configured for: " & path)
    let found = script.pkgResolver.get()(resolvedPath)
    if found.isNone:
      raise newException(ValueError, "package module not found: " & path)
    resolvedPath = found.get()
  let key = resolveSourcePath(script, importer, resolvedPath)
  if key in script.modules:
    let existing = script.modules[key]
    if existing.compiling:
      raise newException(ValueError, "circular module import: " & path)
    return existing
  if script.parserCallback == nil:
    raise newException(ValueError, "no parser callback configured for: " &
      path)
  var program: Ast
  script.parserCallback(program, key, script.resolver)
  result = newModule(key.extractFilename, some(key))
  discard registerModule(script, result)
  discard compileModule(script, result, program)

## Compile one module (and, via the import resolver, its imports) into the script; returns the module unit. Modules compile once; re-compiling returns the cached unit.
proc compileModule*(script: Script, module: Module,
    program: Ast): CompiledModuleUnit =
  ## Compile one module's AST into script-wide functions and module-local
  ## globals. Imported modules are compiled first by the import resolver.
  if script == nil or module == nil or program == nil:
    raise newException(ValueError, "vancode script: invalid module compile")
  if module.compiled:
    return module.compiledUnit
  if module.compiling:
    raise newException(ValueError, "circular module compile: " & module.name)
  discard registerModule(script, module)
  if script.importResolver == nil:
    script.importResolver = proc (s: Script, importer: Module, p: string,
        a: string, inc: bool): Module =
      defaultImportResolver(s, importer, p, a, inc)
  module.compiling = true
  try:
    var includeStack: seq[string] = @[]
    if module.src.isSome:
      includeStack.add(normalizedPath(module.src.get()))
    let expanded = expandIncludes(script, module, program, includeStack)
    let built = compileModuleProgram(script, module, expanded)
    module.initId = built.topId
    module.initFrameSize = built.frameSize
    module.compiled = true
    module.compiling = false
    module.compiledUnit = CompiledModuleUnit(
      moduleId: module.id,
      name: module.name,
      globalCount: int(module.globalCount),
      initId: built.topId,
      initFrameSize: built.frameSize)
    if module notin script.initOrder:
      script.initOrder.add(module)
    result = module.compiledUnit
  except CatchableError:
    module.compiling = false
    raise

proc compileScript*(script: Script, entryModule: Module,
    program: Ast): CompiledScript =
  ## Compile `entryModule` and its imports, returning a runnable script with
  ## dependency-ordered module init functions and host var initializers.
  if script == nil or entryModule == nil:
    raise newException(ValueError, "vancode script: invalid entry module")
  discard compileModule(script, entryModule, program)
  script.entryModule = entryModule
  var cs = CompiledScript(
    functions: snapshotFunctions(script.ctx),
    entryModuleId: entryModule.id,
    topId: entryModule.initId,
    topFrameSize: entryModule.initFrameSize,
    keys: script.ctx.module.keys)
  for m in script.initOrder:
    if m.compiled:
      cs.modules.add(m.compiledUnit)
  for m in script.moduleList:
    if not m.compiled:
      cs.modules.add(CompiledModuleUnit(
        moduleId: m.id,
        name: m.name,
        globalCount: int(m.globalCount),
        initId: 0'u32,
        initFrameSize: 0))
  for hv in script.hostVars:
    cs.hostVars.add(CompiledHostVar(
      moduleId: hv.moduleId,
      slot: hv.slot,
      value: hv.value))
  script.compiled = cs
  script.hasCompiled = true
  result = cs

proc compileVanCodeScript*(script: Script, module: Module,
    program: Ast): CompiledScript =
  ## Convenience overload mirroring the legacy single-module helper.
  compileScript(script, module, program)

# Friendly compile pipeline (legacy vancode ergonomics): bind a
# script+module pair once, then generate the whole program.

type
  CodeGen* = ref object
    ## Bound script+module pair for one-shot program generation.
    script*: Script
    module*: Module

proc initCompiler*(script: Script, module: Module): CodeGen =
  ## Start a friendly compile session for `script`/`module`
  ## (legacy `initCompiler` shape, minus chunk/manager slots the
  ## vancode pipeline does not need).
  CodeGen(script: script, module: module)

proc genScript*(gen: CodeGen, program: Ast): CompiledScript {.discardable.} =
  ## Compile `program` as the generator's entry module, storing the
  ## result on the script for `ffi/loader.interpret`.
  compileScript(gen.script, gen.module, program)
