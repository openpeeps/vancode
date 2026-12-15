## Coroutine scheduler with worker thread pool.

import std/locks
import ./[vm, value, chunk]

type
  SchedMsgKind* = enum
    smtCoroutine
    smtStop

  SchedMsgObj* = object
    kind*: SchedMsgKind
    coroutine*: Coroutine

  SchedulerConfig* = object
    threadCount*: int
    channelSize*: int

  CompletedObj* = object
    coro*: Coroutine
    res*: CoroutineResult

  CoroutineScheduler* = ref object
    threadCount*: int
    threads: seq[Thread[tuple[threadIdx: int, sched: CoroutineScheduler]]]
    readyQueue: Channel[pointer]
    completedQueue: Channel[pointer]
    lock: Lock
    ## Single global lock serializing every scheduler entry point.
    ## Coroutine/Value/Script objects are ORC-managed (thread-local heaps,
    ## non-atomic refcounts) yet shared across pool threads via raw
    ## pointer messages (see the `cast[gcsafe]` in `stepCoroutine`).
    ## Without serialization, concurrent refcount traffic on shared
    ## objects corrupts counts; on weak-memory ARM64 this reliably kills
    ## workers, leaving the main thread blocked in `receive()` forever.
    ## The lock is never held across a blocking channel op (all sends
    ## here target unbounded queues and all receives happen outside it),
    ## so this cannot deadlock. Worker steps serialize; correctness
    ## first — revisit with isolated heaps if pool parallelism matters.
    running: bool

proc newCoroutineScheduler*(config: SchedulerConfig): CoroutineScheduler =
  new(result)
  result.threadCount = config.threadCount
  result.threads = newSeq[Thread[tuple[threadIdx: int, sched: CoroutineScheduler]]](config.threadCount)
  if config.channelSize > 0:
    result.readyQueue.open(config.channelSize)
    result.completedQueue.open(config.channelSize)
  else:
    result.readyQueue.open()
    result.completedQueue.open()
  initLock(result.lock)
  result.running = true

proc workerFunc(arg: tuple[threadIdx: int, sched: CoroutineScheduler]) {.thread.} =
  let vm = newVm()
  let sched = arg.sched
  while true:
    var p: pointer
    withLock sched.lock:
      if not sched.running:
        break
    # Blocking recv happens WITHOUT the lock: shutdown sends from
    # threads that never touch it, so holding it here could deadlock
    # stop().
    try:
      p = sched.readyQueue.recv()
    except:
      break
    if p == nil:
      break
    var kind: SchedMsgKind
    var coro: Coroutine
    withLock sched.lock:
      let msg = cast[ptr SchedMsgObj](p)
      # copy and free
      kind = msg[].kind
      coro = if kind == smtCoroutine: msg[].coroutine else: nil
      dealloc(msg)
    if kind == smtStop:
      break
    if coro == nil:
      break
    var coroResult: CoroutineResult
    try:
      withLock sched.lock:
        coroResult = stepCoroutine(vm, coro)
    except:
      coroResult = CoroutineResult(kind: crErrored, errorMsg: getCurrentExceptionMsg())
    var outPtr: pointer
    withLock sched.lock:
      let outMsg = cast[ptr CompletedObj](alloc0(sizeof(CompletedObj)))
      outMsg[].coro = coro
      outMsg[].res = coroResult
      outPtr = cast[pointer](outMsg)
      # NOTE: the struct's anchor refs are deliberately never released
      # (dealloc frees the shell only). The permanent +1 keeps
      # cross-thread result Values alive for the receiving thread;
      # see receive(). Do not "fix" this leak without replacing the
      # lifetime scheme (e.g. isolated heaps + GC_ref).
    # Sends stay outside the lock: unbounded queues never block, and
    # even bounded ones must not meet a lock-holding sender.
    try: sched.completedQueue.send(outPtr) except: discard
    if coroResult.kind == crYielded:
      var redoPtr: pointer
      withLock sched.lock:
        let redoMsg = cast[ptr SchedMsgObj](alloc0(sizeof(SchedMsgObj)))
        redoMsg[].kind = smtCoroutine
        redoMsg[].coroutine = coro
        redoPtr = cast[pointer](redoMsg)
      try: sched.readyQueue.send(redoPtr) except: discard

proc start*(sched: CoroutineScheduler) =
  for i in 0..<sched.threadCount:
    createThread(sched.threads[i], workerFunc, (i, sched))

proc stop*(sched: CoroutineScheduler) =
  withLock sched.lock:
    sched.running = false
  for i in 0..<sched.threadCount:
    let p = cast[ptr SchedMsgObj](alloc0(sizeof(SchedMsgObj)))
    p[].kind = smtStop
    try: sched.readyQueue.send(cast[pointer](p)) except: discard
  for i in 0..<sched.threadCount:
    joinThread(sched.threads[i])
  sched.readyQueue.close()
  sched.completedQueue.close()
  deinitLock(sched.lock)

proc schedule*(sched: CoroutineScheduler, coro: Coroutine) =
  var p: pointer
  withLock sched.lock:
    let m = cast[ptr SchedMsgObj](alloc0(sizeof(SchedMsgObj)))
    m[].kind = smtCoroutine
    m[].coroutine = coro
    p = cast[pointer](m)
  try: sched.readyQueue.send(p) except: discard

proc receive*(sched: CoroutineScheduler, timeout: int = -1):
    tuple[coro: Coroutine, result: CoroutineResult] =
  # Blocking recv happens WITHOUT the lock (see workerFunc).
  let p = sched.completedQueue.recv()
  withLock sched.lock:
    let msg = cast[ptr CompletedObj](p)
    result = (msg[].coro, msg[].res)
    dealloc(msg)

proc tryReceive*(sched: CoroutineScheduler):
    tuple[dataAvailable: bool, msg: (Coroutine, CoroutineResult)] =
  let (ok, p) = sched.completedQueue.tryRecv()
  if ok:
    withLock sched.lock:
      let msg = cast[ptr CompletedObj](p)
      result = (true, (msg[].coro, msg[].res))
      dealloc(msg)
  else:
    result = (false, (nil, CoroutineResult(kind: crErrored)))
