import std/[unittest, options, tables, os, strutils]
import vancode/abi/value
import vancode/abi/instr
import vancode/frontend/ast
import vancode/frontend/compiler
import vancode/frontend/symbols
import vancode/frontend/script
import vancode/frontend/resolver
import vancode/ffi/client
import vancode/ffi/loader

proc hostAdd1(rt: pointer, args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  discard rt
  if argc < 1 or args == nil or not isInt32(args[0]):
    return 0
  outValue[] = int32Value(asInt32(args[0]) + 1)
  1

proc hostStringLen(rt: pointer, args: ptr UncheckedArray[Value], argc: int32,
    outValue: ptr Value): cint =
  discard rt
  if argc < 1 or args == nil:
    return 0
  outValue[] = int32Value(int32(stringLength(args[0])))
  1

type
  SessionBox = ref object
    session: RuntimeSession
    child: Module
    childProgram: Ast

suite "vancode modules and scripts":
  test "script/module API registers host procs and module-local globals":
    let script = newScript()
    let sys = newModule("system", some("system.timl"))
    sys.initSystemTypes()
    script.addProc(sys, "add1", @[paramDef("x", ttyInt)], ttyInt, hostAdd1)
    script.addVar(sys, "seed", ttyInt, int32Value(7))
    let entry = newModule("main", some("main.timl"))
    entry.load(sys)
    let program = Ast(sourcePath: "main.timl", nodes: @[
      newCall(newIdent("add1"), newIdent("seed"))
    ])
    let compiled = compileScript(script, entry, program)
    check compiled.modules.len == 2
    let session = runScript(script)
    check session != nil
    check session.status == runReturn
    check isInt32(session.result)
    check asInt32(session.result) == 8
    check moduleInitState(session.rt, uint64(entry.id)) == 2
    let ns = hostStringValue(session.rt, "main-ns")
    check setModuleNamespace(session.rt, uint64(entry.id), ns)
    check moduleNamespace(session.rt, uint64(entry.id)) == ns
    closeLoadedModule(session)

  test "host procs execute through compiled Baseline/JIT paths":
    let script = newScript()
    let host = newModule("host")
    host.initSystemTypes()
    script.addProc(host, "add1", @[paramDef("x", ttyInt)], ttyInt, hostAdd1)
    let entry = newModule("main")
    entry.load(host)
    let program = Ast(nodes: @[
      newTree(nkVar, newIdentDefs(@[newIdent("total")], newEmpty(),
        newIntLit(0))),
      newTree(nkVar, newIdentDefs(@[newIdent("i")], newEmpty(),
        newIntLit(0))),
      newTree(nkWhile,
        newInfix(newIdent("<"), newIdent("i"), newIntLit(2000)),
        newTree(nkBlock,
          newTree(nkAssign, newIdent("total"),
            newCall(newIdent("add1"), newIdent("total"))),
          newTree(nkAssign, newIdent("i"),
            newInfix(newIdent("+"), newIdent("i"), newIntLit(1))))),
      newIdent("total")
    ])
    discard compileScript(script, entry, program)
    let session = runScript(script)
    check session != nil
    check session.status == runReturn
    check isInt32(session.result)
    check asInt32(session.result) == 2000
    closeLoadedModule(session)

  test "runtime session loads modules reentrantly from host procs":
    let script = newScript()
    let host = newModule("host")
    host.initSystemTypes()
    let box = SessionBox()
    script.addProc(host, "loadChild", @[], ttyAny,
      proc (rt: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint =
        discard rt
        discard args
        discard argc
        if box.session == nil or box.child == nil:
          return 0
        let loaded = box.session.compileAndLoadModule(box.child,
          box.childProgram)
        let res = box.session.executeModule(loaded)
        if res.status != runReturn and res.status != runDone:
          return 0
        outValue[] = res.result
        1)
    let entry = newModule("entry")
    entry.load(host)
    let session = newRuntimeSession(script)
    check session != nil
    box.session = session
    box.child = newModule("child")
    box.childProgram = Ast(nodes: @[newIntLit(42)])
    let loaded = session.compileAndLoadModule(entry, Ast(nodes: @[
      newCall(newIdent("loadChild"))
    ]))
    let res = session.executeModule(loaded)
    check res.status == runReturn
    check isInt32(res.result)
    check asInt32(res.result) == 42
    check moduleInitState(session.rt, uint64(box.child.id)) == 2
    closeRuntimeSession(session)

  test "session module globals survive collection after reentrant load":
    let script = newScript()
    let host = newModule("host")
    host.initSystemTypes()
    let box = SessionBox()
    script.addProc(host, "loadChild", @[], ttyAny,
      proc (rt: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint =
        discard rt
        discard args
        discard argc
        if box.session == nil or box.child == nil:
          return 0
        let loaded = box.session.compileAndLoadModule(box.child,
          box.childProgram)
        let res = box.session.executeModule(loaded)
        if res.status != runReturn and res.status != runDone:
          return 0
        outValue[] = res.result
        1)
    let entry = newModule("entry")
    entry.load(host)
    let session = newRuntimeSession(script)
    check session != nil
    box.session = session
    box.child = newModule("child")
    box.childProgram = Ast(nodes: @[
      newTree(nkLet, newIdentDefs(@[newIdent("x")], newEmpty(),
        newStringLit("alive"))),
      newIdent("x")
    ])
    let loaded = session.compileAndLoadModule(entry, Ast(nodes: @[
      newCall(newIdent("loadChild"))
    ]))
    let res = session.executeModule(loaded)
    check res.status == runReturn
    discard collectGarbage(session.rt)
    let stored = moduleGetGlobal(session.rt, uint64(box.child.id), 0)
    check stored.ok
    check isCell(stored.value) and kindOfCell(stored.value) == cellString
    check stringLength(stored.value) == 5
    closeRuntimeSession(session)

  test "host procs can throw catchable values":
    let script = newScript()
    let host = newModule("host")
    host.initSystemTypes()
    script.addProc(host, "fail", @[], ttyAny,
      proc (rt: pointer, args: ptr UncheckedArray[Value], argc: int32,
          outValue: ptr Value): cint =
        discard rt
        discard args
        discard argc
        outValue[] = int32Value(77)
        hostCallThrow)
    let entry = newModule("entry")
    entry.load(host)
    let session = newRuntimeSession(script)
    check session != nil
    let program = Ast(nodes: @[
      newTree(nkTry,
        newTree(nkBlock, newCall(newIdent("fail"))),
        newIdent("e"),
        newTree(nkBlock, newIdent("e")))
    ])
    let loaded = session.compileAndLoadModule(entry, program)
    let res = session.executeModule(loaded)
    check res.status == runReturn
    check isInt32(res.result)
    check asInt32(res.result) == 77
    closeRuntimeSession(session)

  test "script/module API initializes host string vars and calls host procs":
    let script = newScript()
    let host = newModule("host")
    host.initSystemTypes()
    script.addProc(host, "slen", @[paramDef("s", ttyString)], ttyInt,
      hostStringLen)
    script.addVar(host, "text", ttyString,
      ConstDesc(kind: ckString, str: "hello"))
    let entry = newModule("main")
    entry.load(host)
    let program = Ast(nodes: @[
      newCall(newIdent("slen"), newIdent("text"))
    ])
    discard compileScript(script, entry, program)
    let session = runScript(script)
    check session != nil
    check session.status == runReturn
    check asInt32(session.result) == 5
    closeLoadedModule(session)

  test "module imports isolate globals and merge exported symbols":
    let script = newScript()
    let libSrc = """
let value* = 41
"""
    let libAst = Ast(sourcePath: "/virtual/lib.timl", nodes: @[
      newTree(nkLet, newIdentDefs(
        @[newTree(nkPostfix, newIdent("*"), newIdent("value"))],
        newEmpty(), newIntLit(41)))
    ])
    let fsMap = newTable[string, string]()
    fsMap[normalizedPath("/virtual/lib.timl")] = libSrc
    script.resolver.fs = newInMemoryFS(fsMap)
    script.parserCallback = proc (program: var Ast, path: string,
        resolver: FileResolver) =
      discard resolver
      if path.endsWith("lib.timl"):
        program = libAst
      else:
        raise newException(ValueError, "unexpected import: " & path)
    let entry = newModule("main", some("/virtual/main.timl"))
    let program = Ast(sourcePath: "/virtual/main.timl", nodes: @[
      newTree(nkImport, newStringLit("lib.timl")),
      newInfix(newIdent("+"), newIdent("value"), newIntLit(1))
    ])
    let compiled = compileScript(script, entry, program)
    check compiled.modules.len == 2
    check compiled.modules[0].name == "lib.timl"
    check compiled.modules[1].moduleId == entry.id
    let session = runScript(script)
    check session != nil
    check session.status == runReturn
    check isNumber(session.result)
    check asNumber(session.result) == 42.0
    check moduleInitState(session.rt, uint64(entry.id)) == 2
    closeLoadedModule(session)

  test "cross-module globals execute through interpreter, Baseline, and OSR":
    let script = newScript()
    let libAst = Ast(sourcePath: "/virtual/lib.timl", nodes: @[
      newTree(nkVar, newIdentDefs(
        @[newTree(nkPostfix, newIdent("*"), newIdent("counter"))],
        newEmpty(), newIntLit(0)))
    ])
    let fsMap = newTable[string, string]()
    fsMap[normalizedPath("/virtual/lib.timl")] = "var counter* = 0"
    script.resolver.fs = newInMemoryFS(fsMap)
    script.parserCallback = proc (program: var Ast, path: string,
        resolver: FileResolver) =
      discard resolver
      if path.endsWith("lib.timl"):
        program = libAst
      else:
        raise newException(ValueError, "unexpected import: " & path)
    let entry = newModule("main", some("/virtual/main.timl"))
    let program = Ast(sourcePath: "/virtual/main.timl", nodes: @[
      newTree(nkImport, newStringLit("lib.timl")),
      newTree(nkVar, newIdentDefs(@[newIdent("i")], newEmpty(),
        newIntLit(0))),
      newTree(nkWhile,
        newInfix(newIdent("<"), newIdent("i"), newIntLit(2000)),
        newTree(nkBlock,
          newTree(nkAssign, newIdent("counter"),
            newInfix(newIdent("+"), newIdent("counter"), newIntLit(1))),
          newTree(nkAssign, newIdent("i"),
            newInfix(newIdent("+"), newIdent("i"), newIntLit(1))))),
      newIdent("counter")
    ])
    let compiled = compileScript(script, entry, program)
    check compiled.modules.len == 2
    let libId = compiled.modules[0].moduleId
    let session = runScript(script)
    check session != nil
    check session.status == runReturn
    check isNumber(session.result)
    check asNumber(session.result) == 2000.0
    let stored = moduleGetGlobal(session.rt, uint64(libId), 0)
    check stored.ok
    check isNumber(stored.value)
    check asNumber(stored.value) == 2000.0
    closeLoadedModule(session)

  test "includes splice declarations into the current module namespace":
    let script = newScript()
    let fsMap = newTable[string, string]()
    fsMap[normalizedPath("/virtual/inc.timl")] = "let hidden = 7"
    script.resolver.fs = newInMemoryFS(fsMap)
    script.parserCallback = proc (program: var Ast, path: string,
        resolver: FileResolver) =
      discard resolver
      if path.endsWith("inc.timl"):
        program = Ast(sourcePath: path, nodes: @[
          newTree(nkLet, newIdentDefs(@[newIdent("hidden")], newEmpty(),
            newIntLit(7)))
        ])
      else:
        raise newException(ValueError, "unexpected include: " & path)
    let entry = newModule("main", some("/virtual/main.timl"))
    let program = Ast(sourcePath: "/virtual/main.timl", nodes: @[
      newTree(nkInclude, newStringLit("inc.timl")),
      newInfix(newIdent("+"), newIdent("hidden"), newIntLit(1))
    ])
    discard compileScript(script, entry, program)
    let session = runScript(script)
    check session != nil
    check session.status == runReturn
    check isNumber(session.result)
    check asNumber(session.result) == 8.0
    closeLoadedModule(session)

  test "aliased module imports support qualified globals and procs":
    let script = newScript()
    let libAst = Ast(sourcePath: "/virtual/lib.timl", nodes: @[
      newTree(nkLet, newIdentDefs(
        @[newTree(nkPostfix, newIdent("*"), newIdent("value"))],
        newEmpty(), newIntLit(41))),
      newTree(nkProc,
        newTree(nkPostfix, newIdent("*"), newIdent("addOne")),
        newEmpty(),
        newTree(nkFormalParams, newEmpty(),
          newIdentDefs(@[newIdent("x")], newEmpty())),
        newTree(nkBlock, newTree(nkReturn,
          newInfix(newIdent("+"), newIdent("x"), newIntLit(1)))))
    ])
    let fsMap = newTable[string, string]()
    fsMap[normalizedPath("/virtual/lib.timl")] = "let value* = 41"
    script.resolver.fs = newInMemoryFS(fsMap)
    script.parserCallback = proc (program: var Ast, path: string,
        resolver: FileResolver) =
      discard resolver
      if path.endsWith("lib.timl"):
        program = libAst
      else:
        raise newException(ValueError, "unexpected import: " & path)
    let entry = newModule("main", some("/virtual/main.timl"))
    let program = Ast(sourcePath: "/virtual/main.timl", nodes: @[
      newTree(nkImport, newStringLit("lib.timl"), newIdent("lib")),
      newCall(newTree(nkDot, newIdent("lib"), newIdent("addOne")),
        newTree(nkDot, newIdent("lib"), newIdent("value")))
    ])
    discard compileScript(script, entry, program)
    let session = runScript(script)
    check session != nil
    check session.status == runReturn
    check isNumber(session.result)
    check asNumber(session.result) == 42.0
    closeLoadedModule(session)

  test "stdlib module providers register host procs into scripts":
    let script = newScript()
    script.stdlibs["math"] = proc (s: Script, sys: Module): Module =
      discard sys
      result = newModule("math", some("math.timl"))
      result.initSystemTypes()
      s.addProc(result, "twice", @[paramDef("x", ttyInt)], ttyInt,
        proc (rt: pointer, args: ptr UncheckedArray[Value], argc: int32,
            outValue: ptr Value): cint =
          discard rt
          if argc < 1 or args == nil or not isInt32(args[0]):
            return 0
          outValue[] = int32Value(asInt32(args[0]) * 2)
          1)
    let entry = newModule("main")
    let program = Ast(nodes: @[
      newTree(nkImport, newStringLit("std/math")),
      newCall(newIdent("twice"), newIntLit(21))
    ])
    discard compileScript(script, entry, program)
    let session = runScript(script)
    check session != nil
    check session.status == runReturn
    check isInt32(session.result)
    check asInt32(session.result) == 42
    closeLoadedModule(session)

  test "typed/dynamic feature switch governs implicit module globals":
    let script = newScript()
    let entry = newModule("main")
    let program = Ast(nodes: @[
      newTree(nkAssign, newIdent("missing"), newIntLit(5)),
      newIdent("missing")
    ])
    when vancodeDynamic:
      discard compileScript(script, entry, program)
      let session = runScript(script)
      check session != nil
      check session.status == runReturn
      check isInt32(session.result)
      check asInt32(session.result) == 5
      closeLoadedModule(session)
    else:
      var rejected = false
      try:
        discard compileScript(script, entry, program)
      except ValueError:
        rejected = true
      check rejected

  test "circular module imports are rejected":
    let script = newScript()
    let fsMap = newTable[string, string]()
    fsMap[normalizedPath("/virtual/a.timl")] = "import b"
    fsMap[normalizedPath("/virtual/b.timl")] = "import a"
    script.resolver.fs = newInMemoryFS(fsMap)
    script.parserCallback = proc (program: var Ast, path: string,
        resolver: FileResolver) =
      discard resolver
      var target = ""
      if path.endsWith("a.timl"):
        target = "b.timl"
      elif path.endsWith("b.timl"):
        target = "a.timl"
      program = Ast(sourcePath: path, nodes: @[
        newTree(nkImport, newStringLit(target))
      ])
    let entry = newModule("main", some("/virtual/main.timl"))
    let program = Ast(sourcePath: "/virtual/main.timl", nodes: @[
      newTree(nkImport, newStringLit("a.timl"))
    ])
    var rejected = false
    try:
      discard compileScript(script, entry, program)
    except ValueError:
      rejected = true
    check rejected
