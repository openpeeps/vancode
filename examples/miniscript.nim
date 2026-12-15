# MiniScript — a tiny scripting language built on VanCode.
#
# Shows the full embedder pipeline: lex + parse a small language into
# VanCode AST nodes, generate bytecode with initCompiler/genScript,
# expose host builtins through addProc FFI, and run it in the VM.
#
#   nim c -r examples/miniscript.nim                 # runs the embedded demo
#   nim c -r examples/miniscript.nim examples/fizzbuzz.ms
#
# Language cheatsheet:
#   let name = "Ada"        # variable declaration
#   n = n + 1               # assignment
#   print expr              # host builtin (int, float, string, bool)
#   len(s)                  # host builtin -> string length
#   if cond { ... } else { ... }
#   while cond { ... }      # ints, "strings", true/false,
#                           # + - * / %, & (string concat),
#                           # == != < <= > >=, ( ) and calls
#   # line comments start with `#`
import std/[options, os, strutils]

import ../src/vancode/interpreter/[ast, codegen, chunk, value, vm, sym]
import ../src/vancode/interpreter/stdlib/syslib

# ---------------------------------------------------------------- lexing ---

type
  TokKind = enum
    tkInt, tkStr, tkBool, tkIdent, tkOp,
    tkLParen, tkRParen, tkLBrace, tkRBrace, tkComma, tkEof
  Token = object
    kind: TokKind
    lexeme: string
    intVal: int64
    line: int

const multiOps = ["==", "!=", "<=", ">="]

proc tokenize(src: string): seq[Token] =
  var i = 0
  var line = 1
  while i < src.len:
    let c = src[i]
    case c
    of ' ', '\t', '\r': inc i
    of '\n': inc line; inc i
    of '#': # comment to end of line
      while i < src.len and src[i] != '\n': inc i
    of '0'..'9':
      let start = i
      while i < src.len and src[i] in {'0'..'9'}: inc i
      result.add Token(kind: tkInt, lexeme: src[start ..< i],
                       intVal: parseBiggestInt(src[start ..< i]), line: line)
    of '"':
      let startLine = line
      inc i
      let start = i
      while i < src.len and src[i] != '"':
        if src[i] == '\n':
          raise newException(ValueError,
            "Unterminated string starting on line " & $startLine)
        inc i
      if i >= src.len:
        raise newException(ValueError,
          "Unterminated string starting on line " & $startLine)
      result.add Token(kind: tkStr, lexeme: src[start ..< i], line: startLine)
      inc i
    of 'a'..'z', 'A'..'Z', '_':
      let start = i
      while i < src.len and src[i] in {'a'..'z', 'A'..'Z', '0'..'9', '_'}: inc i
      let word = src[start ..< i]
      let kind =
        if word == "true" or word == "false": tkBool
        else: tkIdent
      result.add Token(kind: kind, lexeme: word, line: line)
    else:
      let two = if i + 1 < src.len: src[i .. i + 1] else: ""
      if two in multiOps:
        result.add Token(kind: tkOp, lexeme: two, line: line)
        i += 2
      elif c in {'+', '-', '*', '/', '%', '<', '>', '=', '&'}:
        result.add Token(kind: tkOp, lexeme: $c, line: line)
        inc i
      elif c == '(':
        result.add Token(kind: tkLParen, lexeme: "(", line: line); inc i
      elif c == ')':
        result.add Token(kind: tkRParen, lexeme: ")", line: line); inc i
      elif c == '{':
        result.add Token(kind: tkLBrace, lexeme: "{", line: line); inc i
      elif c == '}':
        result.add Token(kind: tkRBrace, lexeme: "}", line: line); inc i
      elif c == ',':
        result.add Token(kind: tkComma, lexeme: ",", line: line); inc i
      else:
        raise newException(ValueError,
          "Unexpected character '" & $c & "' on line " & $line)
  result.add Token(kind: tkEof, line: line)

# --------------------------------------------------------------- parsing ---

type Parser = object
  toks: seq[Token]
  pos: int

proc peek(p: Parser): Token = p.toks[p.pos]
proc next(p: var Parser): Token =
  result = p.toks[p.pos]
  if p.pos < p.toks.high: inc p.pos

proc expect(p: var Parser, kind: TokKind, what: string): Token =
  result = p.next()
  if result.kind != kind:
    raise newException(ValueError, "Expected " & what & ", got '" &
      result.lexeme & "' on line " & $result.line)

proc expectOp(p: var Parser, op: string): Token =
  result = p.next()
  if result.kind != tkOp or result.lexeme != op:
    raise newException(ValueError, "Expected '" & op & "', got '" &
      result.lexeme & "' on line " & $result.line)

proc parseExpr(p: var Parser): Node # forward
proc parseStmt(p: var Parser): Node # forward

proc parsePrimary(p: var Parser): Node =
  let t = p.next()
  case t.kind
  of tkInt: result = ast.newIntLit(t.intVal)
  of tkStr: result = ast.newStringLit(t.lexeme)
  of tkBool: result = ast.newBoolLit(t.lexeme == "true")
  of tkIdent:
    if p.peek().kind == tkLParen:
      discard p.next() # (
      var args: seq[Node] = @[]
      if p.peek().kind != tkRParen:
        args.add p.parseExpr()
        while p.peek().kind == tkComma:
          discard p.next()
          args.add p.parseExpr()
      discard p.expect(tkRParen, "')'")
      result = ast.newCall(ast.newIdent(t.lexeme), args)
    else:
      result = ast.newIdent(t.lexeme)
  of tkLParen:
    result = p.parseExpr()
    discard p.expect(tkRParen, "')'")
  else:
    raise newException(ValueError, "Unexpected '" & t.lexeme &
      "' in expression on line " & $t.line)

proc parseMul(p: var Parser): Node =
  result = p.parsePrimary()
  while p.peek().kind == tkOp and p.peek().lexeme in ["*", "/", "%"]:
    let op = p.next().lexeme
    result = ast.newTree(nkInfix, ast.newIdent(op), result, p.parsePrimary())

proc parseAdd(p: var Parser): Node =
  result = p.parseMul()
  while p.peek().kind == tkOp and p.peek().lexeme in ["+", "-", "&"]:
    let op = p.next().lexeme
    result = ast.newTree(nkInfix, ast.newIdent(op), result, p.parseMul())

proc parseExpr(p: var Parser): Node =
  result = p.parseAdd()
  if p.peek().kind == tkOp and
      p.peek().lexeme in ["==", "!=", "<", "<=", ">", ">="]:
    let op = p.next().lexeme
    result = ast.newTree(nkInfix, ast.newIdent(op), result, p.parseAdd())

proc parseBlock(p: var Parser): Node =
  discard p.expect(tkLBrace, "'{'")
  var stmts: seq[Node] = @[]
  while p.peek().kind != tkRBrace:
    if p.peek().kind == tkEof:
      raise newException(ValueError, "Unterminated block")
    stmts.add p.parseStmt()
  discard p.next() # }
  result = ast.newTree(nkBlock, stmts)

proc parseStmt(p: var Parser): Node =
  let t = p.peek()
  if t.kind == tkIdent and t.lexeme == "let":
    discard p.next()
    let name = p.expect(tkIdent, "variable name")
    discard p.expectOp("=")
    let val = p.parseExpr()
    result = newTree(nkVar, newTree(nkBlock,
      newIdentDefs([newIdent(name.lexeme)], newEmpty(), val)))
  elif t.kind == tkIdent and t.lexeme == "print":
    discard p.next()
    result = ast.newCall(ast.newIdent("print"), p.parseExpr())
  elif t.kind == tkIdent and t.lexeme == "if":
    discard p.next()
    let cond = p.parseExpr()
    let thenBlk = p.parseBlock()
    if p.peek().kind == tkIdent and p.peek().lexeme == "else":
      discard p.next()
      result = newTree(nkIf, cond, thenBlk, p.parseBlock())
    else:
      result = newTree(nkIf, cond, thenBlk)
  elif t.kind == tkIdent and t.lexeme == "while":
    discard p.next()
    result = newTree(nkWhile, p.parseExpr(), p.parseBlock())
  elif t.kind == tkIdent and p.toks[p.pos + 1].lexeme == "=" and
      p.toks[p.pos + 1].kind == tkOp:
    let name = p.next()
    discard p.next() # =
    result = ast.newTree(nkInfix, ast.newIdent("="),
      ast.newIdent(name.lexeme), p.parseExpr())
  else:
    raise newException(ValueError, "Unexpected statement '" & t.lexeme &
      "' on line " & $t.line)

proc parseProgram(src: string): seq[Node] =
  var p = Parser(toks: tokenize(src))
  while p.peek().kind != tkEof:
    result.add p.parseStmt()

# --------------------------------------------------------------- running ---

const demoSource = """
# MiniScript demo: variables, strings, host builtins, branching, loops.
let name = "Ada"
print "Hello, " & name
print len(name)
let n = 10
let total = 0
let i = 1
while i <= n {
  total = total + i
  i = i + 1
}
print total
if total == 55 {
  print "1+...+10 = 55, math checks out"
} else {
  print "hmm, unexpected"
}
"""

proc runSource(src: string, fileName: string) =
  let nodes = parseProgram(src)
  let astScript = Ast(sourcePath: fileName, nodes: nodes)

  let mainChunk = newChunk(fileName)
  let script = newScript(mainChunk)
  let module = newModule("miniscript", some("miniscript"))
  module.initSystemTypes()
  script.initSystemOps(module)

  # Host builtins, exposed to scripts through FFI overloading.
  script.addProc(module, "print", @[paramDef("x", ttyInt)], ttyVoid,
    proc (args: StackView, argc: int): Value =
      echo args[0].intVal)
  script.addProc(module, "print", @[paramDef("x", ttyFloat)], ttyVoid,
    proc (args: StackView, argc: int): Value =
      echo args[0].floatVal)
  script.addProc(module, "print", @[paramDef("x", ttyString)], ttyVoid,
    proc (args: StackView, argc: int): Value =
      echo args[0].stringVal[])
  script.addProc(module, "print", @[paramDef("x", ttyBool)], ttyVoid,
    proc (args: StackView, argc: int): Value =
      echo args[0].boolVal)
  script.addProc(module, "len", @[paramDef("s", ttyString)], ttyInt,
    proc (args: StackView, argc: int): Value =
      initValue(args[0].stringVal[].len.int64))

  let gen = initCompiler(script, module, mainChunk, nil, nil)
  gen.genScript(astScript, none(string))

  let vmInstance = newVm()
  discard vmInstance.interpret(script, mainChunk)

when isMainModule:
  if paramCount() > 0:
    let path = paramStr(1)
    # Note: `Exception`, not `CatchableError` — VM runtime faults
    # (e.g. DivByZeroDefect) are Defects, and a script runner should
    # report them as script errors instead of dumping a host trace.
    try:
      runSource(readFile(path), path)
    except Exception as e:
      stderr.writeLine("Error: " & e.msg)
      quit(1)
  else:
    try:
      runSource(demoSource, "miniscript-demo")
    except Exception as e:
      stderr.writeLine("Error: " & e.msg)
      quit(1)
