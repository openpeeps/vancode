# VanCode - A fast, extensible bytecode generator and VM for building
# Domain-Specific Languages (DSLs), or general-purpose programming language
#
# Powered by Nim.
#
# (c) 2025 George Lemon | MIT License
#          Made by Humans from OpenPeeps
#          https://github.com/openpeeps/vancode

## Backend-neutral intermediate representation shared by the JIT
## frontends. Both bytecode dialects lower into `IrProgram`:
## register bytecode directly (its operands are already explicit
## register indexes), stack bytecode via an abstract-stack simulation
## that assigns virtual registers above the local slots. One IR
## instruction is emitted per source opcode (adjustment-free ops
## become `irNop`), so jump targets map 1:1 between a chunk's
## `CachedOps` and its IR.
##
## The IR is a compile-time-of-script representation only: it exists
## while the JIT compiles a proc and is never interpreted. The stack
## JIT frontend still consumes stack `CachedOps` directly (its
## simulation/optimisations are tuned over a decade of shapes); the
## register frontend consumes this IR. Analyses both frontends need
## (slot kinds, result kinds) live in `jit_values`.
import ../[chunk, value]
import ../[vm]

type
  IrOp* = enum
    irNop, irLoadBool, irLoadNil, irLoadJNil, irLoadInt, irLoadFloat,
    irLoadString, irLoadGlobal, irLoadProc, irLoadPointer, irMove,
    irStoreGlobal, irInc, irDec,
    irAddI, irSubI, irMulI, irDivI, irModI, irNegI, irInvB,
    irAddF, irSubF, irMulF, irDivF, irNegF,
    irEqB, irEqI, irLessI, irGreaterI, irEqF, irLessF, irGreaterF,
    irEqS, irConcatStr,
    irGetField, irSetField, irGetIndex, irSetIndex, irGetJson,
    irSetJson, irGetDyn, irSetDyn, irDynOp, irPatOp,
    irConstrArray, irConstrObj,
    irJump, irJumpIfTrue, irJumpIfFalse, irJumpBack,
    irCallDirect, irCallIndirect, irReturnVal, irReturnVoid, irHalt,
    irTryBegin, irTryEnd, irThrow, irCatchValue, irImportModule,
    irCreateCoro, irCoroResume, irCoroYield, irCustom
      ## Host-defined opcode (Voodoo `extendEnum Opcode`): `aux`
      ## carries the opcode ordinal, `a`/`b`/`c`/`ops` mirror the
      ## host decoder's packing as written by its
      ## `vmParseChunkCase` branch. The JIT compiles it only when a
      ## host `vmJitNimAllowCase` branch admits it and a
      ## `vmJitNimEmitCase` branch emits it; otherwise the proc
      ## stays interpreted.

  IrInstr* = object
    op*: IrOp
    dst*: int = -1      ## destination register/slot (-1 = none)
    a*: int = -1        ## first source register/slot
    b*: int = -1        ## second source register/slot
    c*: int = -1        ## third source (SetIndex/SetJson/SetDyn value)
    aux*: int = 0       ## field id, type id, dynop/patop id, proc id
                        ## (createCoro), or argBase (indirect/resume)
    immI*: int64 = 0    ## int immediate / bool payload
    immF*: float64 = 0  ## float immediate
    str*: string = ""   ## resolved string-table entry (loads, stores,
                        ## call source file, import path)
    keys*: seq[string]  ## constructor object keys (resolved)
    ops*: seq[int]      ## operand register list (constructors, calls)
    target*: int = -1   ## IR index for jumps (-1 = none)
    argc*: int = 0      ## call/resume argument count

  IrProgram* = object
    instrs*: seq[IrInstr]
    frameSize*: int     ## register-file width (slots 0..<frameSize)
    ok*: bool           ## false when stack lowering hit an opcode it
                        ## cannot normalise (register lowering is total)

proc irInstr(op: IrOp, dst, a, b, c: int): IrInstr {.inline.} =
  IrInstr(op: op, dst: dst, a: a, b: b, c: c)

when defined(features.vancode.registerVm):
  proc lowerRegister*(cached: CachedOps, chunk: Chunk): IrProgram =
    ## Normalise register bytecode. Operands come from the decoder
    ## packing (`regDst`/`regA`/`regB` in `register/vm.nim`); string
    ## and key ids resolve against the chunk table here so JIT
    ## consumers never re-derive them.
    result.ok = true
    result.frameSize = cached.frameSize
    for pc in 0 ..< cached.opcodes.len:
      let oc = cached.opcodes[pc]
      var ins = IrInstr(op: irNop)
      template strArg2(): string =
        chunk.strings[cached.arg2[pc].uint16]
      case oc
      of opcRNoop, opcRTryEnd, opcRReturnVoid:
        discard
      of opcRLoadTrue:
        ins = irInstr(irLoadBool, cached.regDst(pc), -1, -1, -1)
        ins.immI = 1
      of opcRLoadFalse:
        ins = irInstr(irLoadBool, cached.regDst(pc), -1, -1, -1)
      of opcRLoadNil:
        ins = irInstr(irLoadNil, cached.regDst(pc), -1, -1, -1)
        ins.aux = cached.arg2[pc].int
      of opcRLoadJNil:
        ins = irInstr(irLoadJNil, cached.regDst(pc), -1, -1, -1)
        ins.aux = cached.arg2[pc].int
      of opcRLoadPointer:
        ins = irInstr(irLoadPointer, cached.regDst(pc), -1, -1, -1)
        ins.aux = cached.arg2[pc].int
      of opcRLoadI:
        ins = irInstr(irLoadInt, cached.regDst(pc), -1, -1, -1)
        ins.immI = cached.arg2[pc]
      of opcRLoadF:
        ins = irInstr(irLoadFloat, cached.regDst(pc), -1, -1, -1)
        ins.immF = cast[float64](cached.arg2[pc])
      of opcRLoadS:
        ins = irInstr(irLoadString, cached.regDst(pc), -1, -1, -1)
        ins.str = strArg2()
      of opcRLoadG:
        ins = irInstr(irLoadGlobal, cached.regDst(pc), -1, -1, -1)
        ins.str = strArg2()
      of opcRLoadProc:
        ins = irInstr(irLoadProc, cached.regDst(pc), -1, -1, -1)
        ins.str = strArg2()
        ins.aux = cached.arg3[pc].int
      of opcRMove:
        ins = irInstr(irMove, cached.regDst(pc), cached.regA(pc), -1, -1)
      of opcRStoreG:
        ins = irInstr(irStoreGlobal, -1, cached.regDst(pc), -1, -1)
        ins.str = strArg2()
      of opcRAddI, opcRSubI, opcRMultI, opcRDivI, opcRModI:
        let iop = case oc
          of opcRAddI: irAddI
          of opcRSubI: irSubI
          of opcRMultI: irMulI
          of opcRDivI: irDivI
          else: irModI
        ins = irInstr(iop, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcRAddF, opcRSubF, opcRMultF, opcRDivF:
        let iop = case oc
          of opcRAddF: irAddF
          of opcRSubF: irSubF
          of opcRMultF: irMulF
          else: irDivF
        ins = irInstr(iop, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcRNegI:
        ins = irInstr(irNegI, cached.regDst(pc), cached.regA(pc), -1, -1)
      of opcRNegF:
        ins = irInstr(irNegF, cached.regDst(pc), cached.regA(pc), -1, -1)
      of opcRInvB:
        ins = irInstr(irInvB, cached.regDst(pc), cached.regA(pc), -1, -1)
      of opcRInc:
        ins = irInstr(irInc, cached.regDst(pc), -1, -1, -1)
      of opcRDec:
        ins = irInstr(irDec, cached.regDst(pc), -1, -1, -1)
      of opcREqB:
        ins = irInstr(irEqB, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcREqI:
        ins = irInstr(irEqI, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcRLessI:
        ins = irInstr(irLessI, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcRGreaterI:
        ins = irInstr(irGreaterI, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcREqF:
        ins = irInstr(irEqF, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcRLessF:
        ins = irInstr(irLessF, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcRGreaterF:
        ins = irInstr(irGreaterF, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcREqS:
        ins = irInstr(irEqS, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcRConcatStr:
        ins = irInstr(irConcatStr, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), -1)
      of opcRGetF:
        ins = irInstr(irGetField, cached.regDst(pc), cached.regA(pc),
                      -1, -1)
        ins.aux = cached.arg2[pc].int
      of opcRSetF:
        ins = irInstr(irSetField, -1, cached.regDst(pc),
                      cached.regA(pc), -1)
        ins.aux = cached.arg2[pc].int
      of opcRGetI:
        ins = irInstr(irGetIndex, cached.regDst(pc), cached.regA(pc),
                      cached.arg2[pc].int, -1)
      of opcRSetI:
        ins = irInstr(irSetIndex, -1, cached.regDst(pc),
                      cached.regA(pc), cached.arg2[pc].int)
      of opcRGetJ:
        ins = irInstr(irGetJson, cached.regDst(pc), cached.regA(pc),
                      cached.arg2[pc].int, -1)
      of opcRSetJ:
        ins = irInstr(irSetJson, -1, cached.regDst(pc),
                      cached.regA(pc), cached.arg2[pc].int)
      of opcRGetDyn:
        ins = irInstr(irGetDyn, cached.regDst(pc), cached.regA(pc),
                      cached.arg2[pc].int, -1)
      of opcRSetDyn:
        ins = irInstr(irSetDyn, cached.regDst(pc), cached.regA(pc),
                      cached.regB(pc), cached.arg2[pc].int)
      of opcRDynOp:
        let bReg = cached.regB(pc)
        ins = irInstr(irDynOp, cached.regDst(pc), cached.regA(pc),
                      (if bReg == 0xFFFF: -1 else: bReg), -1)
        ins.aux = cached.arg2[pc].int
      of opcRPatOp:
        let bReg = cached.regB(pc)
        ins = irInstr(irPatOp, cached.regDst(pc), cached.regA(pc),
                      (if bReg == 0xFFFF: -1 else: bReg), -1)
        ins.aux = cached.arg2[pc].int
      of opcRConstrArray:
        ins = irInstr(irConstrArray, cached.regDst(pc), -1, -1, -1)
        ins.aux = cached.arg2[pc].int
        for i in 0 ..< ins.aux:
          ins.ops.add(cached.regA(pc) + i)
      of opcRConstrObj:
        ins = irInstr(irConstrObj, cached.regDst(pc), -1, -1, -1)
        ins.aux = cached.arg2[pc].int
        for i in 0 ..< ins.aux:
          ins.ops.add(cached.regA(pc) + i)
        for kid in cached.strKeys[pc]:
          ins.keys.add(chunk.strings[kid])
      of opcRJump:
        ins = irInstr(irJump, -1, -1, -1, -1)
        ins.target = cached.jumpTargets[pc]
      of opcRJumpBack:
        ins = irInstr(irJumpBack, -1, -1, -1, -1)
        ins.target = cached.jumpTargets[pc]
      of opcRJumpIfTrue:
        ins = irInstr(irJumpIfTrue, -1, cached.regDst(pc), -1, -1)
        ins.target = cached.jumpTargets[pc]
      of opcRJumpIfFalse:
        ins = irInstr(irJumpIfFalse, -1, cached.regDst(pc), -1, -1)
        ins.target = cached.jumpTargets[pc]
      of opcRCallD:
        ins = irInstr(irCallDirect, cached.regDst(pc), -1, -1, -1)
        ins.aux = cached.arg2[pc].int
        ins.argc = (cached.arg3[pc] and 0xFF).int
        ins.str = chunk.strings[(cached.arg3[pc] shr 16).uint16]
        let argBase = cached.regA(pc)
        for i in 0 ..< ins.argc:
          ins.ops.add(argBase + i)
      of opcRCallI:
        ins = irInstr(irCallIndirect, cached.regDst(pc),
                      cached.regA(pc), -1, -1)
        ins.aux = cached.arg2[pc].int
        ins.argc = cached.arg3[pc].int
        for i in 0 ..< ins.argc:
          ins.ops.add(ins.aux + i)
      of opcRReturnVal:
        ins = irInstr(irReturnVal, -1, cached.regDst(pc), -1, -1)
      of opcRThrow:
        ins = irInstr(irThrow, -1, cached.regDst(pc), -1, -1)
      of opcRCoroYield:
        ins = irInstr(irCoroYield, -1, cached.regDst(pc), -1, -1)
      of opcRCatchValue:
        ins = irInstr(irCatchValue, cached.regDst(pc), -1, -1, -1)
      of opcRTryBegin:
        ins = irInstr(irTryBegin, -1, -1, -1, -1)
        # The decoder leaves try targets out of `jumpTargets`; resolve
        # the u16 byte distance the way the interpreter does.
        let dist = cached.arg2[pc].int
        let targetByte = cached.byteOffsets[pc] + 1 + (dist - 1)
        ins.target = -1
        for i in 0 ..< cached.byteOffsets.len:
          if cached.byteOffsets[i] == targetByte:
            ins.target = i
            break
      of opcRImportModule:
        ins = irInstr(irImportModule, -1, -1, -1, -1)
        ins.str = strArg2()
      of opcRHalt:
        let src = cached.regDst(pc)
        ins = irInstr(irHalt, -1, (if src == 0xFFFF: -1 else: src), -1, -1)
      of opcRCreateCoro:
        ins = irInstr(irCreateCoro, cached.regDst(pc), -1, -1, -1)
        ins.aux = cached.arg2[pc].int
      of opcRCoroResume:
        ins = irInstr(irCoroResume, cached.regDst(pc), cached.regA(pc),
                      -1, -1)
        ins.aux = cached.arg2[pc].int
        ins.argc = cached.arg3[pc].int
        for i in 0 ..< ins.argc:
          ins.ops.add(ins.aux + i)
      else:
        # Host-defined opcode: preserve its ordinal and packing.
        # `arg1` still packs dst/a/b for hosts that follow the
        # register convention (see `register/vm.nim`); `arg2`
        # carries an optional fourth register/immediate, or a
        # string-table id when the decoder flag says `akString`
        # (flags packing mirrors `arg1Kind` in `register/vm.nim`:
        # bits 0-1, akString = 3). `ops` lists the source registers
        # in order (a, b, c) for emit branches that prefer a list.
        let dstR = cached.regDst(pc)
        let aR = cached.regA(pc)
        let bR = cached.regB(pc)
        ins = irInstr(irCustom, dstR,
          (if aR == 0xFFFF: -1 else: aR),
          (if bR == 0xFFFF: -1 else: bR), -1)
        ins.aux = oc.ord
        ins.immI = cached.arg2[pc]
        let k1 = (cached.flags[pc] and 0b11).int
        if k1 == 3: # akString
          let sid = cached.arg2[pc].int
          if sid >= 0 and sid < chunk.strings.len:
            ins.str = chunk.strings[sid]
        elif ins.immI >= 0 and ins.immI <= 0xFFFF:
          ins.c = ins.immI.int
        if ins.a >= 0: ins.ops.add(ins.a)
        if ins.b >= 0: ins.ops.add(ins.b)
        if ins.c >= 0: ins.ops.add(ins.c)
      result.instrs.add(ins)

when not defined(features.vancode.registerVm):
  proc lowerStack*(cached: CachedOps, chunk: Chunk,
      callInfo: proc (procId: int, file: string):
        tuple[argc: int, hasResult: bool] = nil): IrProgram =
    ## Normalise stack bytecode by simulating the operand stack.
    ## Local slots keep their indexes; expression temps allocate
    ## fresh virtual registers above the widest local slot. One IR
    ## instruction per source opcode. Direct calls need `callInfo` to
    ## resolve arity/result (the interpreter resolves them from the
    ## callee `Proc`); without it the program is marked not-ok.
    result.ok = true
    var maxLocal = 0
    for pc in 0 ..< cached.opcodes.len:
      let oc = cached.opcodes[pc]
      if oc in {opcPushL, opcPopL, opcIncL, opcDecL}:
        let idx = cached.getArg1Int(pc).int
        if idx + 1 > maxLocal: maxLocal = idx + 1
    var nextTemp = max(maxLocal, 1)
    var vstack: seq[int] = @[]
    proc freshTemp(): int =
      result = nextTemp
      inc nextTemp
    proc popReg(): int =
      if vstack.len == 0: -1 else: vstack.pop()
    for pc in 0 ..< cached.opcodes.len:
      let oc = cached.opcodes[pc]
      var ins = IrInstr(op: irNop)
      template strArg1(): string = cached.getArg1Str(pc, chunk)
      case oc
      of opcNoop: discard
      of opcPushTrue, opcPushFalse:
        ins = irInstr(irLoadBool, freshTemp(), -1, -1, -1)
        ins.immI = (if oc == opcPushTrue: 1 else: 0)
        vstack.add(ins.dst)
      of opcPushNil, opcPushJNil:
        ins = irInstr((if oc == opcPushNil: irLoadNil else: irLoadJNil),
                      freshTemp(), -1, -1, -1)
        ins.aux = cached.getArg1Int(pc).int
        vstack.add(ins.dst)
      of opcPushI:
        ins = irInstr(irLoadInt, freshTemp(), -1, -1, -1)
        ins.immI = cached.getArg1Int(pc)
        vstack.add(ins.dst)
      of opcPushF:
        ins = irInstr(irLoadFloat, freshTemp(), -1, -1, -1)
        ins.immF = cached.getArg1Float(pc)
        vstack.add(ins.dst)
      of opcPushS:
        ins = irInstr(irLoadString, freshTemp(), -1, -1, -1)
        ins.str = strArg1()
        vstack.add(ins.dst)
      of opcPushG:
        ins = irInstr(irLoadGlobal, freshTemp(), -1, -1, -1)
        ins.str = strArg1()
        vstack.add(ins.dst)
      of opcPushProc:
        ins = irInstr(irLoadProc, freshTemp(), -1, -1, -1)
        result.ok = false
        vstack.add(ins.dst)
      of opcPushPointer:
        ins = irInstr(irLoadPointer, freshTemp(), -1, -1, -1)
        ins.aux = cached.getArg1Int(pc).int
        vstack.add(ins.dst)
      of opcPushL:
        vstack.add(cached.getArg1Int(pc).int)
      of opcPopL:
        let v = popReg()
        let slot = cached.getArg1Int(pc).int
        if v != slot:
          ins = irInstr(irMove, slot, v, -1, -1)
      of opcPopG:
        ins = irInstr(irStoreGlobal, -1, popReg(), -1, -1)
        ins.str = strArg1()
      of opcIncL:
        ins = irInstr(irInc, cached.getArg1Int(pc).int, -1, -1, -1)
      of opcDecL:
        ins = irInstr(irDec, cached.getArg1Int(pc).int, -1, -1, -1)
      of opcNegI:
        let a = popReg()
        ins = irInstr(irNegI, freshTemp(), a, -1, -1)
        vstack.add(ins.dst)
      of opcNegF:
        let a = popReg()
        ins = irInstr(irNegF, freshTemp(), a, -1, -1)
        vstack.add(ins.dst)
      of opcInvB:
        let a = popReg()
        ins = irInstr(irInvB, freshTemp(), a, -1, -1)
        vstack.add(ins.dst)
      of opcAddI, opcSubI, opcMultI, opcDivI, opcModI,
         opcAddF, opcSubF, opcMultF, opcDivF,
         opcEqB, opcEqI, opcLessI, opcGreaterI,
         opcEqF, opcLessF, opcGreaterF, opcEqS, opcConcatStr:
        let b = popReg()
        let a = popReg()
        let iop = case oc
          of opcAddI: irAddI
          of opcSubI: irSubI
          of opcMultI: irMulI
          of opcDivI: irDivI
          of opcModI: irModI
          of opcAddF: irAddF
          of opcSubF: irSubF
          of opcMultF: irMulF
          of opcDivF: irDivF
          of opcEqB: irEqB
          of opcEqI: irEqI
          of opcLessI: irLessI
          of opcGreaterI: irGreaterI
          of opcEqF: irEqF
          of opcLessF: irLessF
          of opcGreaterF: irGreaterF
          of opcEqS: irEqS
          else: irConcatStr
        ins = irInstr(iop, freshTemp(), a, b, -1)
        vstack.add(ins.dst)
      of opcGetF:
        let recv = popReg()
        ins = irInstr(irGetField, freshTemp(), recv, -1, -1)
        ins.aux = cached.getArg1Int(pc).int
        vstack.add(ins.dst)
      of opcSetF:
        let val = popReg()
        let recv = popReg()
        ins = irInstr(irSetField, -1, recv, val, -1)
        ins.aux = cached.getArg1Int(pc).int
      of opcGetI:
        let idx = popReg()
        let recv = popReg()
        ins = irInstr(irGetIndex, freshTemp(), recv, idx, -1)
        vstack.add(ins.dst)
      of opcSetI:
        let val = popReg()
        let idx = popReg()
        let recv = popReg()
        ins = irInstr(irSetIndex, -1, recv, idx, val)
      of opcGetJ:
        let key = popReg()
        let recv = popReg()
        ins = irInstr(irGetJson, freshTemp(), recv, key, -1)
        vstack.add(ins.dst)
      of opcSetJ:
        let val = popReg()
        let key = popReg()
        let recv = popReg()
        ins = irInstr(irSetJson, -1, recv, key, val)
      of opcGetDyn:
        let key = popReg()
        let recv = popReg()
        ins = irInstr(irGetDyn, freshTemp(), recv, key, -1)
        vstack.add(ins.dst)
      of opcSetDyn:
        let val = popReg()
        let key = popReg()
        let recv = popReg()
        ins = irInstr(irSetDyn, freshTemp(), recv, key, val)
        vstack.add(ins.dst)
      of opcDynOp:
        let opId = cached.getArg1Int(pc).int
        if opId < dopNeg.int:
          let b = popReg()
          let a = popReg()
          ins = irInstr(irDynOp, freshTemp(), a, b, -1)
        else:
          ins = irInstr(irDynOp, freshTemp(), popReg(), -1, -1)
        ins.aux = opId
        vstack.add(ins.dst)
      of opcPatOp:
        let opId = cached.getArg1Int(pc).int
        if opId >= popArrTail.int:
          let b = popReg()
          let a = popReg()
          ins = irInstr(irPatOp, freshTemp(), a, b, -1)
        else:
          ins = irInstr(irPatOp, freshTemp(), popReg(), -1, -1)
        ins.aux = opId
        vstack.add(ins.dst)
      of opcConstrArray:
        let cnt = cached.getArg1Int(pc).int
        ins = irInstr(irConstrArray, freshTemp(), -1, -1, -1)
        ins.aux = cnt
        var elems: seq[int]
        for _ in 0 ..< cnt: elems.add(popReg())
        for i in countdown(elems.len - 1, 0): ins.ops.add(elems[i])
        vstack.add(ins.dst)
      of opcConstrObj:
        let cnt = cached.getArg1Int(pc).int
        ins = irInstr(irConstrObj, freshTemp(), -1, -1, -1)
        ins.aux = cnt
        var elems: seq[int]
        for _ in 0 ..< cnt: elems.add(popReg())
        for i in countdown(elems.len - 1, 0): ins.ops.add(elems[i])
        for kid in cached.strKeys[pc]:
          ins.keys.add(chunk.strings[kid])
        vstack.add(ins.dst)
      of opcDiscard:
        let n = cached.getArg1Int(pc).int
        for _ in 0 ..< n: discard popReg()
      of opcJumpFwd, opcJumpBack:
        ins = irInstr((if oc == opcJumpFwd: irJump else: irJumpBack),
                      -1, -1, -1, -1)
        ins.target = cached.jumpTargets[pc]
      of opcJumpFwdF, opcJumpFwdT:
        # Stack conditionals peek: the condition stays for the
        # codegen-emitted trailing discard, which lowers above.
        let cond = if vstack.len > 0: vstack[^1] else: -1
        ins = irInstr((if oc == opcJumpFwdF: irJumpIfFalse
                       else: irJumpIfTrue), -1, cond, -1, -1)
        ins.target = cached.jumpTargets[pc]
      of opcCallD:
        let procId = cached.arg2[pc].int
        let file = strArg1()
        ins = irInstr(irCallDirect, freshTemp(), -1, -1, -1)
        ins.aux = procId
        ins.str = file
        if callInfo != nil:
          let (argc, hasResult) = callInfo(procId, file)
          ins.argc = argc
          var args: seq[int]
          for _ in 0 ..< argc: args.add(popReg())
          for i in countdown(args.len - 1, 0): ins.ops.add(args[i])
          if hasResult: vstack.add(ins.dst)
        else:
          result.ok = false
      of opcCallI:
        result.ok = false
        let argc = cached.getArg1Int(pc).int
        for _ in 0 ..< argc: discard popReg()
        discard popReg()
        vstack.add(freshTemp())
      of opcReturnVal:
        ins = irInstr(irReturnVal, -1, popReg(), -1, -1)
      of opcReturnVoid:
        ins = irInstr(irReturnVoid, -1, -1, -1, -1)
      of opcHalt:
        let top = if vstack.len > 0: vstack[^1] else: -1
        ins = irInstr(irHalt, -1, top, -1, -1)
      of opcTryBegin:
        ins = irInstr(irTryBegin, -1, -1, -1, -1)
        ins.target = cached.jumpTargets[pc]
      of opcTryEnd:
        ins = irInstr(irTryEnd, -1, -1, -1, -1)
      of opcThrow:
        ins = irInstr(irThrow, -1, popReg(), -1, -1)
      of opcImportModule:
        ins = irInstr(irImportModule, -1, -1, -1, -1)
        ins.str = strArg1()
      of opcCreateCoro:
        ins = irInstr(irCreateCoro, freshTemp(), -1, -1, -1)
        ins.aux = cached.getArg1Int(pc).int
        vstack.add(ins.dst)
      of opcCoroResume:
        result.ok = false
        vstack.add(freshTemp())
      of opcCoroYield:
        ins = irInstr(irCoroYield, -1, popReg(), -1, -1)
      else:
        result.ok = false
      result.instrs.add(ins)
    result.frameSize = nextTemp
