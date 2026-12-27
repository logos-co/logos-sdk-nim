## Route leases for module code [IMPL] (logos-sdk-common docs/ROUTE-LEASE.md; DECISIONS
## G1400-G1414): one route kept usable for as long as a consumer needs it.
##
## `newLease(set, root, schema, …)` makes a lease that a `RouteSet` holds. A lease
## stands where a route handle stands: `lease.invoke(request)`,
## `lease.prepareInvoke(request, onDone, …)` and `lease.subscribe(<Event>, onEvent, …)`
## take what the generated helpers of a handle take, for every contract.
##
## - It renews the route ahead of its expiry, or after its handle's end (R2), and opens
##   a new one after the route's end (R4). A renewal keeps the handle and its
##   subscriptions wherever the Runtime applied it to them.
## - `invoke` retries once, and only what never reached the provider (R7).
## - Where a new handle is needed, the lease moves its subscriptions to it, then calls
##   `onReplaced` (R6), and keeps the old handle until its own end (R5).
## - `onEnd` hears that the lease is over: only with a remote binding (R11).
##
## **Blocking.** A use may block on a renewal or an open. A confined module's thread may
## not: there `kit/confinedlease` gives `invokeAsync` and the other futures, the
## blocking `invoke` is refused and starts nothing, and `handle` gives the current
## handle or NOT_READY while the renewal runs behind it (R8).
##
## **Threads and memory.** A lease may be used from any thread. It is shared memory of
## its own, with `nimcall` callbacks and a `user` pointer: no value of a collected heap
## crosses a thread, so it works under refc. The set's `close` closes its leases, and a
## use that comes too late is refused NOT_READY. Do not keep a lease for one: a lease made
## later may have its address.
##
## **Callbacks** (R12) run after the lease's own work and never under its lock: on the
## module thread of a confined kit; else on the thread of the use that found them due,
## or on a thread of the lease's when that use is made inside a handler or a completion,
## or when moving a subscription would have to wait for a handler or for an operation of
## another thread; and what arrived for a subscription while it moved is handled on such a
## thread too. Each may close the lease; `onReplaced` and `onEnd` may close its set.
##
## **A handler runs one event at a time,** across a move too. In a plain module an event
## that arrives while the subscription moves, or while another thread runs its handler,
## is copied, and delivered next, in order. The thread that brings it never waits. One that
## finds `LeaseEventsKept` of its part's waiting, or twice that of all parts together, ends
## the subscription: the handler gets what waits, then `onEnd` hears MODULE_ERROR (G339).

{.push raises: [], gcsafe.}

import std/[atomics, locks, monotimes, times]
import results
import logos_sdk_common/abi/types
import logos_sdk_common/base/[entry, ptrset, wipe]
import logos_sdk_common/iface/outcome
import ../codegen/[consumert, handover]
import ./[leaseterm, rcclient, remotereg, routes]

export routes
export leaseterm.retryIsSafe

const
  LeaseRetiredKept* = 4
    ## [ROUTE-LEASE R5; IMPL] How many replaced handles that have not ended a lease
    ## keeps.
  LeaseCarryPauseMs* = 1_000'u64
    ## [ROUTE-LEASE R6; DECISIONS G1417; IMPL] The pause before refused resubscriptions
    ## are tried again. It doubles for each try that left one refused, up to
    ## `LeaseCarryPauseMaxMs`.
  LeaseCarryPauseMaxMs* = 30_000'u64
  LeaseCarryRefusals* = 5
    ## [The same] A subscription to which nothing comes any more ends at so many refusals
    ## in a row, `LeaseCarryEndMs` or more after the first of them.
  LeaseCarryEndMs* = 15_000'u64
  LeaseEventsKept* = 1024
    ## [DECISIONS G339; IMPL] In a plain module: how many events of one part of a
    ## subscription wait for its handler, before one more ends the subscription. As many
    ## as a confined module's queue has. What an earlier part had left is not counted, so
    ## a move alone ends none. All that waits, of whichever part, stays within
    ## `PartsAtBound` times that, or a handler that does not return would hold ever more
    ## events with each move.
  PartsAtBound = 2
  MaxGoneKept = 64
    ## [IMPL] How many released handles stay known, so that a late use of one is refused
    ## NOT_READY instead of as a misuse.

type
  EstablishResponse = LogosNSRuntimeControlEstablishRouteResponse
  RenewResponse = LogosNSRuntimeControlRenewRouteResponse
  CloseResponse = LogosNSRuntimeControlCloseRouteResponse

  LeaseReplacedProc* = proc(old, new: RouteHandle, reopened: bool, user: pointer) {.
    nimcall, gcsafe, raises: []
  .}
    ## [ROUTE-LEASE R6] Once for each new handle, after the lease has moved its own
    ## subscriptions: subscribe on `new` what was made on `old`, then end it there.
    ## `reopened`: `new` is of a new route. A use of the lease in here gets `new` and
    ## renews nothing.

  LeaseEndProc* = proc(code: ErrorCode, user: pointer) {.nimcall, gcsafe, raises: [].}
    ## [ROUTE-LEASE R11] The lease is over, with its remote binding: NOT_AUTHORISED when
    ## the admission ended, NOT_READY when the binding was released. Once; every later
    ## use answers `code`.

  LeaseSubEndProc* = proc(sub: LeaseSubscription, reason: ErrorCode, user: pointer) {.
    nimcall, gcsafe, raises: []
  .}
    ## [ROUTE-LEASE R6] The subscription's own end, or the lease's, once. A handle's end
    ## is none, and is carried past.

  LeaseInvalidProc* = proc(sub: LeaseSubscription, reason: string, user: pointer) {.
    nimcall, gcsafe, raises: []
  .} ## As `InvalidEventProc`.

  LeaseClockProc* = proc(user: pointer): uint64 {.nimcall, gcsafe, raises: [].}

  LeaseClock* = object
    ## [ROUTE-LEASE R3; G1401] The two clocks of a lease, in milliseconds; for tests. The
    ## default is the system's two. One given a wall clock only uses it for both.
    wallMs*: LeaseClockProc ## Unix milliseconds
    monoMs*: LeaseClockProc
    user*: pointer

  LeaseAnswer* = proc(r: Result[RouteHandle, InvocationFailure], user: pointer) {.
    nimcall, gcsafe, raises: []
  .}
    ## For `kit/confinedlease`: a handle, which the lease does not release before this
    ## returns.

  LeaseDone* = proc(user: pointer) {.nimcall, gcsafe, raises: [].}

  NeedKind* = enum
    ndHandle ## a handle for a call
    ndDue ## `renewIfDue`
    ndNow ## `renewNow`

  Need* = object ## What a use asks of the lease.
    kind*: NeedKind
    ms*: uint64 ## the least the handle must have left; 0: any time
    refused*: RouteHandle ## the handle that refused its call
    inHandler*: bool ## it did because the call was made in a handler of its route

  Bytes = object ## In shared memory.
    data: ptr UncheckedArray[byte]
    len: int

  HandleNode = object
    h: RouteHandle
    next: ptr HandleNode

  HandleList = object ## Oldest first.
    first, last: ptr HandleNode
    n: int

  Waiter = object ## [ROUTE-LEASE R8] A use that is called back.
    task: TaskNode
    lease: RouteLease
    need: Need
    answer: LeaseAnswer
    user: pointer
    handle: RouteHandle
    failure: StatusCopy
    next: ptr Waiter

  Closer = object ## One that waits for the end of all the lease's work.
    task: TaskNode
    done: LeaseDone
    user: pointer
    next: ptr Closer

  CloseCall = object ## One `close_route` that nobody waits for.
    task: TaskNode
    lease: RouteLease
    call: PreparedCall
    route: Bytes
    next, prev: ptr CloseCall

  Tell = object ## [ROUTE-LEASE R12] One thing the consumer has still to hear.
    over: bool ## the lease's end, `code`; else a replacement
    code: ErrorCode
    old, new: RouteHandle
    reopened: bool
    hook: bool ## false: only the subscriptions move
    next: ptr Tell

  Job = object
    ## One replacement, from when `renewing` is set until `settle` clears it. Whoever
    ## carries it out writes it: the use that blocks on it, the module thread, or the
    ## helper thread, one after the other.
    serial: uint64
    reopen: bool ## an open; else a renewal
    gone: bool ## no handle, its end was reported, or it refused the call
    inHandler: bool
      ## `gone` only by a refusal in a handler of its route (R7). Under the lock
    onDemand: bool ## `renewNow`, with a live handle
    start: LeaseTime
    call: PreparedCall ## under the lock: the confined form's, until its step ran
    # The answer, as `leaseterm` read it.
    what: LeaseDo
    renewed, reopened, moves, ends, afterDescriptor, failed: bool
    limit: LeaseLimit
    revision: Opt[uint64]
    route: Bytes
    failure: StatusCopy

  RouteLeaseObj = object
    ## Up to the first lock: set when the lease is made, then only read.
    rc: ptr LogosRuntimeControlBinding
    gate: ptr Gate ## a remote binding's, or nil
    dispatch: Dispatcher ## a confined kit's module thread, or none
    root: ContractRoot
    schema: Bytes
    request: Bytes ## the `establish_route` request, encoded
    firstKey: Bytes ## the caller's request key, for the first open only
    clock: LeaseClock
    user: pointer
    refs: Atomic[int] ## the set's, one for each use, job, thread and task
    forgotten: Atomic[bool]
      ## no use begins any more: its set's close gives it up, or its module has stopped

    lock: Lock
    changed: Cond ## with `lock`: whatever a wait below asks for
    registry: pointer ## nil once it may go: it is used under this lock
    onReplaced: LeaseReplacedProc ## these two until the close or the end takes them
    onEnd: LeaseEndProc
    closed: bool
    moduleGone: bool ## its own destroy has run: no hook, no end, no given clock
    isOver: bool ## R11: ended with its remote binding
    over: ErrorCode ## and what every use answers from then on
    tells: bool ## the binding's release has still to tell the consumer

    route: Bytes
    opened: bool ## `route` is a route
    routeOver: bool ## a renewal was refused, and its handle was gone (R4)
    routeRefusal: Opt[ErrorCode] ## that refusal
    routeClosed: bool ## closed by its name, by this lease
    firstKeyUsed: bool
    current: RouteHandle
    stale: bool
      ## `current` is of the route before: the new one's handle could not be made
    afterDescriptor: bool ## R2: `current` was made after such a `not-continued`
    revision: Opt[uint64] ## of the last `continued`
    term: LeaseTerm

    renewing: bool ## one renewal or open at a time [G348]
    started, settled: uint64
    lastFailed, lastRenewed: bool ## what the last replacement came to
    lastFailure: StatusCopy
    job: Job
    stepTask: TaskNode ## after the job's Runtime Control call
    waiters: ptr Waiter

    retired: HandleList ## R5
    deferred: HandleList ## to release where that is allowed
    releasing: int ## handles taken out to be released, those in `deferred` included
    dropPosted: bool
    dropTask: TaskNode
    gone: HandleList ## released

    tellFirst, tellLast: ptr Tell
    telling: bool ## a thread runs them
    reading: int ## threads in the consumer's clock
    tellPosted: bool
    tellTask: TaskNode

    subs: ptr LeaseSubObj ## R6: the subscriptions made through the lease
    carryAt: Opt[uint64]
      ## when a use tries again what is not on `current`, on the monotonic clock [G1417]
    carryPause: uint64 ## before the time after that; 0: the first
    carryRefused: bool ## the try that is made now has left one refused
    closeCalls: int ## `close_route` calls that were not answered
    holdsGate: bool ## R11: the binding's release waits for `renewing` and `closeCalls`
    closing: ptr CloseCall ## those of the module thread
    closers: ptr Closer
    final: Final ## for a module that stops without closing the lease

  RouteLease* = ptr RouteLeaseObj ## One route's lease; its `RouteSet` holds it.

  EventNode = object ## One event that waits for the handler; its bytes follow.
    next: ptr EventNode
    len: int

  EventQueue = object
    first, last: ptr EventNode
    n: int
    earlier: int ## of these, at the front: what an earlier part had left
    full: bool ## one past the bound was dropped, and so is each that comes after it

  MakePart = proc(
    s: ptr LeaseSubObj, h: RouteHandle
  ): Result[Subscription, InvocationFailure] {.nimcall, gcsafe, raises: [].}

  Redeliver =
    proc(s: ptr LeaseSubObj, data: openArray[byte]) {.nimcall, gcsafe, raises: [].}

  LeaseSubObj = object
    lease: RouteLease
    next, prev: ptr LeaseSubObj ## under the lease's lock
    linked: bool ## the same
    refs: Atomic[int]
    confined: bool
    make: MakePart
    redeliver: Redeliver
    onEvent: pointer
    onEnd: LeaseSubEndProc
    onInvalid: LeaseInvalidProc
    user: pointer
    lock: Lock
    idle: Cond ## with `lock`: `running` or `moving` ended
    over: bool ## no handler begins any more
    leaving: bool ## an `unsubscribe` of it runs: it is not moved
    part: Subscription
    given: bool ## `part` is given up at the binding, and what waits still runs
    on: RouteHandle ## `part`'s
    target: RouteHandle ## while it moves, the new part's
    tried: RouteHandle ## the last handle it was, or could not be, moved to
    refused: int ## how often in a row; this and the next are the mover's
    refusedAt: uint64 ## the first time, on the monotonic clock
    # A plain module's: its handlers run on the binding's threads.
    moving: bool ## events wait until the old part is ended
    running: bool ## a thread runs the handler, or the end callback
    leaves: bool ## and that one unsubscribed it, so `unlinkSub` follows when it returns
    ending: bool ## its own end came: `endCode`, told after what waits
    endCode: ErrorCode
    queue: EventQueue ## in order
    newer: EventQueue ## of the new part, while it moves
    freeTask: TaskNode

  LeaseSubscription* = object
    ## One subscription that a lease carries (R6): the same for as long as it does.
    p: ptr LeaseSubObj

  SubFrame = object ## A handler or an end callback of one, on this thread's stack.
    sub: ptr LeaseSubObj
    outer: ptr SubFrame

  TellFrame = object ## The hook or the end callback of a lease, on this thread.
    lease: RouteLease
    hook: bool
    outer: ptr TellFrame

var
  leasesLock: Lock
  liveLeases: RawPtrSet
  liveLeaseSubs: RawPtrSet
  keptSubs: RawPtrSet ## what `keep` keeps, for a leak check
  subFrames {.threadvar.}: ptr SubFrame
  tellFrames {.threadvar.}: ptr TellFrame

initLock(leasesLock)

# Shared memory ---------------------------------------------------------------------

proc clear(b: var Bytes) =
  if b.data != nil:
    secureZero(b.data, b.len)
    deallocShared(b.data)
  b = Bytes()

proc put(b: var Bytes, x: openArray[byte]) =
  b.clear()
  if x.len > 0:
    b.data = cast[ptr UncheckedArray[byte]](allocShared(x.len))
    copyMem(b.data, unsafeAddr x[0], x.len)
    b.len = x.len

proc put(b: var Bytes, x: string) =
  b.put(x.toOpenArrayByte(0, x.high))

proc text(b: Bytes): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], b.data, b.len)

template view(b: Bytes): openArray[byte] =
  b.data.toOpenArray(0, b.len - 1)

proc add(l: var HandleList, n: ptr HandleNode) =
  n.next = nil
  if l.last == nil:
    l.first = n
  else:
    l.last.next = n
  l.last = n
  inc l.n

proc add(l: var HandleList, h: RouteHandle) =
  let n = cast[ptr HandleNode](allocShared0(sizeof(HandleNode)))
  n.h = h
  l.add n

proc take(l: var HandleList): ptr HandleNode =
  ## The oldest, or nil.
  result = l.first
  if result != nil:
    l.first = result.next
    if l.first == nil:
      l.last = nil
    dec l.n
    result.next = nil

proc failureIn(c: StatusCopy): InvocationFailure =
  var copy = c
  var r = readCopy(copy)
  if r.isErr:
    result = move(r.unsafeError)
  else:
    result = moduleError("a failure without a code")

# Failures --------------------------------------------------------------------------

func closedFailure(): InvocationFailure =
  failure(ecNotReady, "the route lease is closed")

func overFailure(code: ErrorCode): InvocationFailure =
  failure(code, "the route lease ended with its remote Runtime Control binding")

func shortFailure(): InvocationFailure =
  failure(ecNotReady, "no handle of the route lease has the deadline left")

func emptyFailure(): InvocationFailure =
  failure(ecInvalidParams, "a null route lease")

func blockingRefused(): InvocationFailure =
  ## [ROUTE-LEASE R7] Not the Runtime's: no handle was asked.
  failure(
    ecNotReady,
    "a blocking call through a route lease on a confined module's thread: use invokeAsync (kit/confinedlease)",
  )

# References ------------------------------------------------------------------------

proc ref1(l: RouteLease) =
  ## For a caller that has a reference, or runs what the set's close waits for.
  discard l.refs.fetchAdd(1, moRelaxed)

proc tryRef(l: RouteLease): bool =
  ## For any other: only while there is one yet. Under a lock that the freeing thread
  ## takes first, so the memory is there.
  var n = l.refs.load(moRelaxed)
  while n > 0:
    if l.refs.compareExchange(n, n + 1, moRelaxed, moRelaxed):
      return true
  false

proc unref(s: ptr LeaseSubObj)

proc freeLease(l: RouteLease) =
  pauseAt("last")
  acquire(leasesLock)
  discard liveLeases.remove(l)
  release(leasesLock)
  dropFinal(l.registry, addr l.final)
  while l.subs != nil:
    let s = l.subs
    l.subs = s.next
    acquire(leasesLock)
    discard liveLeaseSubs.remove(s)
    release(leasesLock)
    s.unref()
  for list in [addr l.retired, addr l.deferred, addr l.gone]:
    while true:
      let n = list[].take()
      if n == nil:
        break
      if list == addr l.gone:
        forgetHandle(n.h)
      deallocShared(n)
  l.schema.clear()
  l.request.clear()
  l.firstKey.clear()
  l.route.clear()
  l.job.route.clear()
  l.lastFailure.clear()
  l.job.failure.clear()
  deinitCond(l.changed)
  deinitLock(l.lock)
  deallocShared(l)

proc leave(l: RouteLease) =
  if l.refs.fetchSub(1, moAcquireRelease) == 1:
    freeLease(l)

proc enter(l: RouteLease): Result[void, InvocationFailure] =
  ## One use of the lease begins, which keeps its memory. Pair with `leave`. A lease that
  ## its set's close has forgotten is a closed one: a thread may lose the race with its
  ## module's stop, and that is no misuse.
  if l.isNil:
    return err(emptyFailure())
  acquire(leasesLock)
  var held = liveLeases.contains(l) and not l.forgotten.load
  if held:
    pauseAt("enter")
    held = l.tryRef # the set's may have gone since
  release(leasesLock)
  if not held:
    return err(closedFailure())
  ok()

proc free(n: ptr EventNode) =
  secureZero(n, sizeof(EventNode) + n.len)
  deallocShared(n)

proc clear(q: var EventQueue) =
  ## All but `full`.
  while q.first != nil:
    let n = q.first
    q.first = n.next
    n.free()
  q = EventQueue(full: q.full)

proc unref(s: ptr LeaseSubObj) =
  if s.refs.fetchSub(1, moAcquireRelease) != 1:
    return
  acquire(leasesLock)
  discard liveLeaseSubs.remove(s)
  release(leasesLock)
  s.queue.clear()
  s.newer.clear()
  deinitCond(s.idle)
  deinitLock(s.lock)
  deallocShared(s)

proc forgetSub(s: ptr LeaseSubObj) =
  ## Another `unsubscribe` of it is a misuse from now on.
  acquire(leasesLock)
  discard liveLeaseSubs.remove(s)
  release(leasesLock)

proc keep(s: ptr LeaseSubObj) =
  ## A binding would not end one of its parts, and so still has this memory as that
  ## part's user data [SPEC INTERFACE l.1438-1439]: it is never freed.
  discard s.refs.fetchAdd(1, moRelaxed)
  acquire(leasesLock)
  discard keptSubs.insert(s)
  release(leasesLock)

# Time ------------------------------------------------------------------------------

proc mayCallLocked(l: RouteLease): bool =
  ## [ROUTE-LEASE R11, R12] No hook, no end and no reading of a given clock begins once the
  ## module's own destroy has run. A handler of events may, until the set is closed.
  if not l.moduleGone:
    l.moduleGone = moduleGone(l.registry)
  not l.moduleGone

proc mayCall(l: RouteLease): bool =
  acquire(l.lock)
  result = l.mayCallLocked
  release(l.lock)

proc runOnHelper(
    l: RouteLease, run: proc(arg: pointer) {.nimcall, gcsafe, raises: [].}, arg: pointer
): bool =
  ## [ROUTE-LEASE R8] On a thread of the lease's. False when none could be started, or the
  ## registry has gone. Under the lock, for whoever ends the registry takes it out there
  ## first: this thread may be in a use that the module's stop did not wait for.
  acquire(l.lock)
  result = startHelper(l.registry, run, arg)
  release(l.lock)

proc now(l: RouteLease): LeaseTime =
  ## Never under a lock: a test's clock is its own code. [ROUTE-LEASE R3, R12] It is the
  ## consumer's as the callbacks are: a lease that is closed, or whose module is gone, reads
  ## the system's instead, and the set's close waits for a reading.
  var clock: LeaseClock
  if l.clock.wallMs != nil or l.clock.monoMs != nil:
    acquire(l.lock)
    if not l.closed and l.mayCallLocked:
      clock = l.clock
      inc l.reading
    release(l.lock)
  let given = clock.wallMs != nil or clock.monoMs != nil
  if clock.wallMs != nil:
    result.wall = clock.wallMs(clock.user)
  else:
    let t = getTime()
    result.wall = uint64(t.toUnix) * 1000 + uint64(t.nanosecond div 1_000_000)
  if clock.monoMs != nil:
    result.mono = clock.monoMs(clock.user)
  elif clock.wallMs != nil:
    result.mono = result.wall
  else:
    result.mono = uint64(getMonoTime().ticks div 1_000_000)
  if given:
    acquire(l.lock)
    dec l.reading
    if l.reading == 0:
      broadcast(l.changed)
    release(l.lock)

# What the lease holds, under its lock ------------------------------------------------

proc hasHandle(l: RouteLease, refused: RouteHandle): bool =
  ## A call may use the current handle: it is the route's, its end was not reported, and
  ## it is not `refused`.
  l.current != nil and not l.stale and not l.routeOver and l.current != refused and
    l.current.ended.isNone

proc lives(l: RouteLease, refused: RouteHandle, t: LeaseTime): bool =
  ## As far as the lease knows it lives, too.
  l.hasHandle(refused) and l.term.left(t) > 0

proc addTell(l: RouteLease, x: Tell) =
  let n = cast[ptr Tell](allocShared0(sizeof(Tell)))
  n[] = x
  n.next = nil
  if l.tellLast == nil:
    l.tellFirst = n
  else:
    l.tellLast.next = n
  l.tellLast = n

proc clearTells(l: RouteLease) =
  while l.tellFirst != nil:
    let n = l.tellFirst
    l.tellFirst = n.next
    deallocShared(n)
  l.tellLast = nil

proc endLocked(l: RouteLease, code: ErrorCode) =
  ## [ROUTE-LEASE R11; G1403] The lease is over: its consumer is told, and nothing is
  ## asked of the Runtime again.
  l.isOver = true
  l.over = code
  l.addTell(Tell(over: true, code: code))
  if l.current != nil:
    l.retired.add l.current
    l.current = nil

proc refusalLocked(l: RouteLease, t: LeaseTime): Opt[InvocationFailure] =
  ## What every use answers once the lease is over or closed. It finds the end that an
  ## admission's deadline makes (R11).
  if not l.isOver and not l.closed and l.term.over(t):
    l.endLocked(ecNotAuthorised)
  if l.isOver:
    return Opt.some(overFailure(l.over))
  if l.closed:
    return Opt.some(closedFailure())
  if not l.gate.isOpen:
    # Its release has begun, and will come to this lease.
    return Opt.some(overFailure(ecNotReady))
  Opt.none(InvocationFailure)

proc allDoneLocked(l: RouteLease): bool =
  l.closed and not l.renewing and l.closeCalls == 0 and l.releasing == 0

proc holdGateLocked(l: RouteLease) =
  ## [ROUTE-LEASE R11] With `renewing` or one more of `closeCalls`: the binding's release
  ## waits for them itself, since the lease's set may be closed and gone by then.
  if l.gate != nil and not l.holdsGate:
    l.holdsGate = beginGate(l.gate, own = true)

proc leavesGateLocked(l: RouteLease): bool =
  ## With one of them less: whether `endGate` is to follow, after the lock.
  result = l.holdsGate and not l.renewing and l.closeCalls == 0
  if result:
    l.holdsGate = false

proc checkDone(l: RouteLease) =
  ## Something that a close or a release of the binding may wait for has ended.
  var c: ptr Closer
  acquire(l.lock)
  if l.allDoneLocked:
    c = l.closers
    l.closers = nil
  broadcast(l.changed)
  release(l.lock)
  while c != nil:
    let next = c.next
    discard l.dispatch.post(l.dispatch.context, addr c.task)
    c = next
  pokeGate(l.gate)

# Runtime Control calls ---------------------------------------------------------------

func toFailure(f: RcFailure): InvocationFailure =
  failure(f.code, f.message)

func bindingEndRefused(): InvocationFailure =
  failure(
    ecNotReady,
    "a Runtime Control operation from the binding's subscription-end callback (INTERFACE l.1484)",
  )

func bindingReleased(): InvocationFailure =
  failure(ecNotReady, "the route lease's remote binding is released")

type Asked[R] = object ## One blocking call's end.
  asked: bool ## the Runtime was
  r: Result[R, InvocationFailure]

proc ask[R](
    l: RouteLease, bare: string, params: openArray[byte], T: typedesc[R], own = false
): Asked[R] =
  ## `own`: also while the binding's release runs, for that release.
  if insideBindingEnd(l.rc):
    return Asked[R](r: Result[R, InvocationFailure].err(bindingEndRefused()))
  if not beginGate(l.gate, own):
    return Asked[R](r: Result[R, InvocationFailure].err(bindingReleased()))
  let bytes = callBytes(l.rc, bare, params)
  endGate(l.gate)
  result.asked = true
  if bytes.isErr:
    result.r = Result[R, InvocationFailure].err(toFailure(bytes.unsafeError))
    return
  let d = R.decode(bytes.unsafeGet)
  result.r =
    if d.isOk:
      Result[R, InvocationFailure].ok(d.unsafeGet)
    else:
      Result[R, InvocationFailure].err(
        moduleError("the " & bare & " response does not decode: " & d.unsafeError)
      )

proc jobParams(l: RouteLease, reopen: var bool): Result[seq[byte], InvocationFailure] =
  ## [ROUTE-LEASE R4; G339] The first open has the caller's key, or a fresh one when it
  ## gave none; every later open and every renewal a fresh one [SPEC RUNTIME
  ## l.3310-3320].
  var key, route: string
  acquire(l.lock)
  reopen = l.job.reopen
  route = l.route.text
  if reopen and not l.firstKeyUsed:
    l.firstKeyUsed = true
    key = l.firstKey.text
  release(l.lock)
  if key.len == 0:
    key = freshKey()
  let encoded =
    if reopen:
      var req = LogosNSRuntimeControlEstablishRouteRequest.decode(l.request.view).valueOr:
        return err(moduleError("the lease's own request does not decode: " & error))
      req.request_key = key
      encode(req)
    else:
      encode(LogosNSRuntimeControlRenewRouteRequest(request_key: key, route: route))
  if encoded.isErr:
    return err(
      failure(ecInvalidParams, "the request has no encoding: " & encoded.unsafeError)
    )
  ok(encoded.unsafeGet)

# One replacement -----------------------------------------------------------------------

proc beginLocked(l: RouteLease, need: Need, t: LeaseTime) =
  ## The job has a reference of its own, until `settle` or `abandon`.
  inc l.started
  l.renewing = true
  l.holdGateLocked()
  l.job.serial = l.started
  l.job.reopen = not l.opened or l.routeOver
  l.job.gone = not l.hasHandle(need.refused)
  l.job.inHandler = need.inHandler and l.hasHandle(nil)
  l.job.onDemand = need.kind == ndNow and l.lives(need.refused, t)
  l.job.start = t
  l.ref1()

proc joinLocked(l: RouteLease, need: Need) =
  ## A use whose call the Runtime refused on the current handle waits for a renewal that
  ## a call in a handler began: from now on a refused renewal re-opens (R4).
  if need.refused != nil and not need.inHandler and need.refused == l.current:
    l.job.inHandler = false

proc putPlan(l: RouteLease, plan: LeasePlan) =
  let j = addr l.job
  j.what = plan.what
  j.renewed = plan.renewed
  j.reopened = plan.reopened
  j.moves = plan.moves
  j.ends = plan.ends
  j.limit = plan.limit
  j.revision = plan.revision
  j.afterDescriptor = plan.afterDescriptor
  j.route.put(plan.route)
  j.failed = plan.failure.isSome
  j.failure.clear()
  if j.failed:
    copyFailure(j.failure, plan.failure.unsafeGet)

proc putFailure(l: RouteLease, f: InvocationFailure) =
  ## The job ends with `f`, and changes nothing else.
  l.putPlan(LeasePlan(failure: Opt.some(f)))

proc putDead(l: RouteLease, plan: var LeasePlan) =
  ## A lease that is over or closed makes no handle. `reopened` stays: that route is
  ## closed by its name.
  if (l.closed or l.isOver) and plan.what == ldMake:
    plan.what = ldKeep
    plan.failure = Opt.some(closedFailure())
  l.putPlan(plan)

proc readRenewed(
    l: RouteLease, asked: bool, r: Result[RenewResponse, InvocationFailure]
) =
  ## The answer to the job's `renew_route`. After `ldOpen` the job is the open.
  let t = l.now
  acquire(l.lock)
  let dead = l.closed or l.isOver
  # The handle may have ended since the renewal was asked for.
  let gone = l.job.gone or not l.hasHandle(nil)
  var plan: LeasePlan
  if r.isOk:
    plan = readRenewal(
      r.unsafeGet,
      RenewalContext(
        gone: gone,
        afterDescriptor: l.afterDescriptor,
        revision: l.revision,
        start: l.job.start,
        now: t,
      ),
    )
    plan.route = l.route.text
  else:
    let code = r.unsafeError.code
    plan.failure = Opt.some(r.unsafeError)
    # [ROUTE-LEASE R4; G1408; SPEC RUNTIME l.2840] A refusal alone does not say that the
    # route ended. [ROUTE-LEASE R7; G1413] Nor does a call that this SDK refused in a
    # handler of the route: that handle lives.
    let refused = asked and (code == ecNotAuthorised or code == ecNotReady)
    let ended =
      if l.job.inHandler:
        not l.hasHandle(nil)
      else:
        gone
    if refused and not dead and (ended or l.term.left(t) <= 0):
      l.routeOver = true
      l.routeRefusal = Opt.some(code)
      l.job.reopen = true
      plan.what = ldOpen
  l.putDead(plan)
  release(l.lock)

proc readOpened(l: RouteLease, r: Result[EstablishResponse, InvocationFailure]) =
  let t = l.now
  var plan: LeasePlan
  if r.isOk:
    plan = readOpen(r.unsafeGet, t)
  else:
    plan.failure = Opt.some(r.unsafeError)
  acquire(l.lock)
  l.putDead(plan)
  release(l.lock)

proc makeHandle(l: RouteLease): Result[RouteHandle, InvocationFailure] =
  ## On the job's route. It waits for as long as a connection takes [SPEC RUNTIME l.741].
  if not beginGate(l.gate):
    return err(bindingReleased())
  let raw = materializeRaw(l.rc, l.job.route.text, l.root, l.schema.view)
  endGate(l.gate)
  let h = ?wrapRoute(?raw, nil, nil, l.dispatch)
  discard leaseHandle(h, l)
  ok(h)

proc tell(l: RouteLease, here: bool)
proc letGo(l: RouteLease, list: var HandleList)
proc closeByName(l: RouteLease, route: string)
proc sweep(l: RouteLease)

proc applyLocked(l: RouteLease, fresh: RouteHandle, t: LeaseTime) =
  ## [ROUTE-LEASE R2, R4] Takes what the replacement gave, in a lease that goes on.
  let j = addr l.job
  if j.reopened:
    l.route.put(j.route.view)
    l.opened = true
    l.routeClosed = false
    l.routeOver = false
    l.routeRefusal = Opt.none(ErrorCode)
    # The route is open: the next use renews it, and tries for a handle again.
    l.stale = fresh == nil
  var gained = false
  if not j.failed:
    l.revision = j.revision
    l.afterDescriptor = j.afterDescriptor
    if j.moves:
      gained = l.term.take(j.ends, j.limit, t, fresh = fresh != nil)
  if fresh != nil:
    let old = l.current
    l.current = fresh
    l.stale = false
    if old != nil:
      l.retired.add old
      l.addTell(Tell(old: old, new: fresh, reopened: j.reopened, hook: true))
  # [G1402, G1411] A renewal on demand begins no pause, and only a gain ends one.
  if gained:
    l.term.paused = false
  elif not j.onDemand:
    l.term.pause(t, failed = j.failed)
  if l.term.over(t):
    l.endLocked(ecNotAuthorised)
  elif l.term.capped and j.reopen and not j.renewed and j.failed and
      j.failure.code == int64(ord(ecNotAuthorised)) and
      l.routeRefusal == Opt.some(ecNotAuthorised) and l.current != nil and
      l.current.ended.isSome:
    # [ROUTE-LEASE R11; SPEC RUNTIME l.2840, l.2999] Both refused, and the handle's end
    # reported: an admission that ends closes its sessions. The two refusals alone prove
    # nothing.
    l.endLocked(ecNotAuthorised)

proc afterLocked(
    l: RouteLease, need: Need, t: LeaseTime
): Result[RouteHandle, InvocationFailure] =
  ## [ROUTE-LEASE R2] For a use that waited for a replacement, or ran it: the handle,
  ## whatever it has left, since no better one exists; after a failure the handle while it
  ## has the deadline left, else the failure.
  let alive = l.hasHandle(need.refused)
  if need.kind == ndNow and l.lastRenewed and alive:
    return ok(l.current)
  if l.lastFailed:
    if need.kind != ndHandle or not alive or not l.term.fits(t, need.ms):
      return err(failureIn(l.lastFailure))
    return ok(l.current)
  if alive:
    return ok(l.current)
  err(failure(ecNotReady, "the route lease has no usable handle"))

proc runWaiter(task: ptr TaskNode, drop: bool) {.nimcall, gcsafe, raises: [].} =
  ## On the module thread: one answer. Dropped once the module is gone.
  let w = cast[ptr Waiter](task)
  let l = w.lease
  if not drop:
    if w.handle != nil:
      w.answer(Result[RouteHandle, InvocationFailure].ok(w.handle), w.user)
    else:
      w.answer(Result[RouteHandle, InvocationFailure].err(failureIn(w.failure)), w.user)
  if w.handle != nil:
    unholdHandle(w.handle)
  w.failure.clear()
  deallocShared(w)
  l.leave()

proc answerLocked(l: RouteLease, w: ptr Waiter, t: LeaseTime) =
  ## [ROUTE-LEASE R8] Never a handle with less than its deadline left. `w` is posted
  ## outside the lock.
  let fits = l.lives(nil, t) and l.term.fits(t, w.need.ms)
  let r =
    if l.isOver:
      Result[RouteHandle, InvocationFailure].err(overFailure(l.over))
    elif l.closed:
      Result[RouteHandle, InvocationFailure].err(closedFailure())
    elif w.need.kind != ndNow and not l.lastFailed and not fits:
      Result[RouteHandle, InvocationFailure].err(shortFailure())
    else:
      l.afterLocked(w.need, t)
  if r.isOk:
    w.handle = r.unsafeGet
    holdHandle(w.handle)
  else:
    copyFailure(w.failure, r.unsafeError)

proc postAll(l: RouteLease, first: ptr Waiter) =
  var w = first
  while w != nil:
    let next = w.next
    discard l.dispatch.post(l.dispatch.context, addr w.task)
    w = next

proc settle(
    l: RouteLease, made: Result[RouteHandle, InvocationFailure], hasMade, here: bool
) =
  ## The end of a replacement, in either form: what it changed, then the waiting uses,
  ## then what there is to tell. `here`: a use blocks on it on this thread.
  let t = l.now
  var drop: HandleList
  var stray = ""
  acquire(l.lock)
  let j = addr l.job
  l.renewing = false
  l.settled = j.serial
  var fresh: RouteHandle = nil
  if hasMade:
    if made.isOk:
      fresh = made.unsafeGet
    else:
      j.failed = true
      copyFailure(j.failure, made.unsafeError)
  l.lastRenewed = j.renewed
  l.lastFailed = j.failed
  l.lastFailure = j.failure
  if l.closed or l.isOver:
    if fresh != nil:
      drop.add fresh
      inc l.releasing
    if j.reopened:
      # Nobody else knows this route. A lease that is not closed yet closes it by its
      # name later.
      if l.closed:
        stray = j.route.text
        inc l.closeCalls
        l.holdGateLocked()
      else:
        l.route.put(j.route.view)
        l.opened = true
        l.routeClosed = false
    l.lastRenewed = false
    l.lastFailed = true
    copyFailure(l.lastFailure, (if l.isOver: overFailure(l.over)
      else: closedFailure()))
  else:
    l.applyLocked(fresh, t)
  let waiting = l.waiters
  l.waiters = nil
  var w = waiting
  while w != nil:
    l.answerLocked(w, t)
    w = w.next
  let leaves = l.leavesGateLocked
  broadcast(l.changed)
  release(l.lock)
  if leaves:
    endGate(l.gate)
  # [ROUTE-LEASE R12] The tasks before the waiting uses, so that a hook comes first where
  # it can.
  l.tell(here)
  l.postAll(waiting)
  l.letGo(drop)
  if stray.len > 0:
    l.closeByName(stray)
  l.sweep()
  l.checkDone()
  l.leave()

const NoHandle = Result[RouteHandle, InvocationFailure].ok(nil)

proc abandon(l: RouteLease) =
  ## The job's call never completes: the module stops.
  acquire(l.lock)
  l.renewing = false
  l.settled = l.started
  l.lastRenewed = false
  l.lastFailed = true
  copyFailure(l.lastFailure, moduleError("the lease's renewal or open did not end"))
  let waiting = l.waiters
  l.waiters = nil
  var w = waiting
  while w != nil:
    copyFailure(w.failure, failureIn(l.lastFailure))
    w = w.next
  let leaves = l.leavesGateLocked
  broadcast(l.changed)
  release(l.lock)
  if leaves:
    endGate(l.gate)
  l.postAll(waiting)
  l.checkDone()
  l.leave()

proc runBlocking(l: RouteLease) =
  ## The whole replacement on this thread.
  while true:
    var reopen = false
    let params = l.jobParams(reopen)
    if params.isErr:
      l.putFailure(params.unsafeError)
    elif reopen:
      l.readOpened(l.ask("establish_route", params.unsafeGet, EstablishResponse).r)
    else:
      let a = l.ask("renew_route", params.unsafeGet, RenewResponse)
      l.readRenewed(a.asked, a.r)
    case l.job.what
    of ldOpen:
      continue
    of ldMake:
      l.settle(l.makeHandle(), hasMade = true, here = true)
    of ldKeep:
      l.settle(NoHandle, hasMade = false, here = true)
    return

# The same in the background (R8) ---------------------------------------------------------

proc runStep(task: ptr TaskNode, drop: bool) {.nimcall, gcsafe, raises: [].}

proc postStep(l: RouteLease) =
  l.stepTask.run = runStep
  l.stepTask.counted = false
  l.stepTask.duringDestroy = true
    # The module's destroy may wait for what this ends (`closeAsync`).
  discard l.dispatch.post(l.dispatch.context, addr l.stepTask)

proc onRenewed(
    r: Result[RenewResponse, InvocationFailure], user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let l = cast[RouteLease](user)
  l.readRenewed(asked = true, r)
  l.postStep() # the call is not released in its own completion

proc onOpened(
    r: Result[EstablishResponse, InvocationFailure], user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let l = cast[RouteLease](user)
  l.readOpened(r)
  l.postStep()

proc startCall(l: RouteLease) =
  ## The job's next Runtime Control call, prepared: its answer comes to the module
  ## thread.
  var reopen = false
  let params = l.jobParams(reopen)
  var c = Result[PreparedCall, InvocationFailure].err(bindingReleased())
  if params.isErr:
    c = Result[PreparedCall, InvocationFailure].err(params.unsafeError)
  elif beginGate(l.gate):
    c =
      if reopen:
        prepareRc(
          l.rc, l.dispatch, "establish_route", params.unsafeGet, EstablishResponse,
          onOpened, l,
        )
      else:
        prepareRc(
          l.rc, l.dispatch, "renew_route", params.unsafeGet, RenewResponse, onRenewed, l
        )
    endGate(l.gate)
  if c.isErr:
    # Not asked: a failure of the renewal, and no refusal by the Runtime.
    l.putFailure(c.unsafeError)
    l.settle(NoHandle, hasMade = false, here = false)
    return
  acquire(l.lock)
  l.job.call = c.unsafeGet
  release(l.lock)
  l.ref1() # `submit` returns after the answer, perhaps
  c.unsafeGet.submit()
  l.leave()

proc makeOnHelper(arg: pointer) {.nimcall, gcsafe, raises: [].} =
  ## [ROUTE-LEASE R8; G1404] `materialize_route` has no asynchronous form.
  let l = cast[RouteLease](arg)
  l.settle(l.makeHandle(), hasMade = true, here = false)

proc takeCall(l: RouteLease): PreparedCall =
  acquire(l.lock)
  result = l.job.call
  l.job.call = PreparedCall()
  release(l.lock)

proc runStep(task: ptr TaskNode, drop: bool) =
  let l = cast[RouteLease](cast[uint](task) - uint(offsetOf(RouteLeaseObj, stepTask)))
  discard l.takeCall().release()
  if drop:
    l.abandon()
    return
  case l.job.what
  of ldOpen:
    l.startCall()
  of ldMake:
    if not l.runOnHelper(makeOnHelper, l):
      # Never on this thread instead, which is the module's.
      l.settle(
        Result[RouteHandle, InvocationFailure].err(
          failure(ecNotReady, "no thread for the route lease's new handle")
        ),
        hasMade = true,
        here = false,
      )
  of ldKeep:
    l.settle(NoHandle, hasMade = false, here = false)

# Letting handles go (R5) -------------------------------------------------------------------

proc releaseNodes(l: RouteLease, list: var HandleList): HandleList =
  ## Releases them, outside the lock. The result is what this thread may not release: it
  ## runs a callback of that handle.
  while true:
    let n = list.take()
    if n == nil:
      break
    if n.h.releaseFromSet(l).isErr:
      result.add n
      continue
    var forgotten: ptr HandleNode = nil
    acquire(l.lock)
    l.gone.add n
    if l.gone.n > MaxGoneKept:
      forgotten = l.gone.take()
    dec l.releasing
    broadcast(l.changed)
    release(l.lock)
    if forgotten != nil:
      forgetHandle(forgotten.h)
      deallocShared(forgotten)

proc append(l: var HandleList, more: var HandleList) =
  while true:
    let n = more.take()
    if n == nil:
      break
    l.add n

proc releaseDeferred(l: RouteLease) =
  acquire(l.lock)
  var list = l.deferred
  l.deferred = HandleList()
  release(l.lock)
  var left = l.releaseNodes(list)
  if left.n > 0:
    acquire(l.lock)
    l.deferred.append(left)
    release(l.lock)

proc runDrop(task: ptr TaskNode, drop: bool) {.nimcall, gcsafe, raises: [].} =
  let l = cast[RouteLease](cast[uint](task) - uint(offsetOf(RouteLeaseObj, dropTask)))
  if insideOperation() and not drop:
    afterOperations(l.dispatch, task)
    return
  acquire(l.lock)
  l.dropPosted = false
  release(l.lock)
  l.releaseDeferred()
  l.checkDone()
  l.leave()

proc dropOnHelper(arg: pointer) {.nimcall, gcsafe, raises: [].} =
  runDrop(addr cast[RouteLease](arg).dropTask, false)

proc letGo(l: RouteLease, list: var HandleList) =
  ## Releases handles that were taken out of the lease and counted in `releasing`. Those
  ## that this thread may not release now go later: after the handler or the operation
  ## that runs on it.
  if list.n == 0:
    return
  var later: HandleList
  if insideOperation():
    later = list
    list = HandleList()
  else:
    later = l.releaseNodes(list)
  if later.n == 0:
    return
  acquire(l.lock)
  l.deferred.append(later)
  let post = not l.dropPosted
  l.dropPosted = true
  release(l.lock)
  if not post:
    return
  l.ref1()
  if l.dispatch.confined:
    l.dropTask.run = runDrop
    l.dropTask.counted = false
    l.dropTask.duringDestroy = true
    afterOperations(l.dispatch, addr l.dropTask)
  elif not l.runOnHelper(dropOnHelper, l):
    # The set's close has them still.
    acquire(l.lock)
    l.dropPosted = false
    release(l.lock)
    l.leave()

proc sweep(l: RouteLease) =
  ## [ROUTE-LEASE R5] Releases the replaced handles that ended and are idle, then, past
  ## `LeaseRetiredKept` that have not ended, the oldest idle ones. A call in flight is
  ## never cancelled by it, and no event is dropped. Not before the consumer was told of
  ## the replacement: what it has on the old handle is still to be moved.
  var drop: HandleList
  acquire(l.lock)
  if l.retired.n > 0 and l.tellFirst == nil and not l.telling:
    var kept: HandleList
    var unended = 0
    while true:
      let n = l.retired.take()
      if n == nil:
        break
      if n.h.ended.isSome and n.h.isIdle:
        drop.add n
      else:
        if n.h.ended.isNone:
          inc unended
        kept.add n
    while true:
      let n = kept.take()
      if n == nil:
        break
      if unended > LeaseRetiredKept and n.h.ended.isNone and n.h.isIdle:
        dec unended
        drop.add n
      else:
        l.retired.add n
    l.releasing += drop.n
  release(l.lock)
  if drop.n > 0:
    l.letGo(drop)
    l.checkDone()

# Carried subscriptions (R6) -----------------------------------------------------------------

proc insideSub(s: ptr LeaseSubObj): bool =
  var f = subFrames
  while f != nil:
    if f.sub == s:
      return true
    f = f.outer
  false

template inFrame(s: ptr LeaseSubObj, body: untyped) =
  var frame = SubFrame(sub: s, outer: subFrames)
  subFrames = addr frame
  body
  subFrames = frame.outer

proc add(q: var EventQueue, n: ptr EventNode) =
  n.next = nil
  if q.last == nil:
    q.first = n
  else:
    q.last.next = n
  q.last = n
  inc q.n

proc take(q: var EventQueue): ptr EventNode =
  result = q.first
  if result != nil:
    q.first = result.next
    if q.first == nil:
      q.last = nil
    dec q.n
    if q.earlier > 0:
      dec q.earlier

proc append(q: var EventQueue, more: var EventQueue) =
  if more.first == nil:
    return
  if q.last == nil:
    q.first = more.first
  else:
    q.last.next = more.first
  q.last = more.last
  q.n += more.n
  q.full = more.full
  more = EventQueue()

func bytesOf(n: ptr EventNode): ptr UncheckedArray[byte] =
  cast[ptr UncheckedArray[byte]](cast[uint](n) + uint(sizeof(EventNode)))

proc callEnd(s: ptr LeaseSubObj, code: ErrorCode) =
  if s.onEnd != nil and s.lease.mayCall:
    s.inFrame:
      s.onEnd(LeaseSubscription(p: s), code, s.user)

proc unlinkSub(l: RouteLease, s: ptr LeaseSubObj)

proc rest(s: ptr LeaseSubObj): RouteLease =
  ## Under `s.lock`: this thread is out of its handler. When that one unsubscribed `s`,
  ## the result is the lease, held, for `unlinkRested`. Until here the lease has `s` in its
  ## list, where its set's close finds the handler and waits for it.
  s.running = false
  broadcast(s.idle)
  if s.leaves:
    s.leaves = false
    result = s.lease
    result.ref1()

proc unlinkRested(s: ptr LeaseSubObj, l: RouteLease) =
  if l != nil:
    l.unlinkSub(s)
    l.leave()

proc pump(s: ptr LeaseSubObj) =
  ## A plain module's: this thread has `running`, and runs what waits, then the
  ## subscription's own end. While it moves, what waits is the mover's.
  while true:
    var n: ptr EventNode = nil
    var ends, gives = false
    var leaves: RouteLease = nil
    acquire(s.lock)
    if s.over:
      s.queue.clear()
    elif not s.moving:
      n = s.queue.take()
      if n == nil and s.ending:
        s.over = true
        ends = true
        gives = s.queue.full and not s.given and not s.leaving
    let part = s.part
    if n == nil and not ends:
      leaves = s.rest()
    release(s.lock)
    s.unlinkRested(leaves)
    if n != nil:
      s.inFrame:
        s.redeliver(s, n.bytesOf.toOpenArray(0, n.len - 1))
      n.free()
    elif ends:
      # Ended at the bound, so the binding still has the part. Whoever brought the event
      # does not do this: it could wait for the handler.
      if gives and retire(part).isErr:
        s.keep()
      s.callEnd(s.endCode)
    else:
      return

type Admitted* = enum
  adRun ## this thread runs the handler
  adWait ## it is queued instead
  adDrop

proc admit*(s: ptr LeaseSubObj): Admitted =
  ## For `forward`. After `adRun`, `handled`.
  acquire(s.lock)
  if s.over or (s.ending and not s.moving):
    result = adDrop
  elif s.confined:
    result = adRun
  elif s.moving or s.running:
    result = adWait
  else:
    s.running = true
    result = adRun
  release(s.lock)
  if result == adRun:
    discard s.refs.fetchAdd(1, moRelaxed)

proc handled*(s: ptr LeaseSubObj) =
  if not s.confined:
    s.pump()
  s.unref()

proc queueEvent*(s: ptr LeaseSubObj, data: openArray[byte]) =
  ## For `forward`, after `adWait`. [DECISIONS G339; SPEC INTERFACE l.1474-1475] It never
  ## waits: the handler may be in a call to the module whose thread this is. An event past
  ## the bound is dropped, and ends the subscription after what waits, unless it has ended
  ## during this move: that end came first, and keeps its code.
  let n = cast[ptr EventNode](allocShared0(sizeof(EventNode) + data.len))
  n.len = data.len
  if data.len > 0:
    copyMem(n.bytesOf, unsafeAddr data[0], data.len)
  var kept = false
  acquire(s.lock)
  let ofTarget = s.moving and s.target != nil and insideCallbackOf(s.target)
  let q =
    if ofTarget:
      addr s.newer
    else:
      addr s.queue
  if s.over or q.full:
    discard
  elif q.n - q.earlier < LeaseEventsKept and
      s.queue.n + s.newer.n < PartsAtBound * LeaseEventsKept:
    q[].add n
    kept = true
  else:
    q.full = true
    if not s.ending:
      s.ending = true
      s.endCode = ecModule
  let mine = not s.moving and not s.running
  if mine:
    s.running = true
  release(s.lock)
  if not kept:
    n.free()
  if mine:
    discard s.refs.fetchAdd(1, moRelaxed)
    s.pump()
    s.unref()

proc runHandler*[E](s: ptr LeaseSubObj, ev: E) =
  s.inFrame:
    cast[EventProc[E]](s.onEvent)(ev, s.user)

proc forward*[E](ev: E, user: pointer) {.nimcall, gcsafe, raises: [].} =
  ## The event handler of each part.
  mixin encode
  let s = cast[ptr LeaseSubObj](user)
  case s.admit()
  of adDrop:
    discard
  of adRun:
    s.runHandler(ev)
    s.handled()
  of adWait:
    var bytes = encode(ev)
    # It was decoded from bytes a moment ago, so it has an encoding.
    if bytes.isOk:
      s.queueEvent(bytes.unsafeGet)
      wipe(bytes.unsafeGet)

proc deliverAgain*[E](
    s: ptr LeaseSubObj, data: openArray[byte]
) {.nimcall, gcsafe, raises: [].} =
  mixin decode
  let ev = E.decode(data)
  if ev.isOk:
    s.runHandler(ev.unsafeGet)

proc partEnded(
    sub: Subscription, reason: ErrorCode, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  ## [ROUTE-LEASE R6] A handle's end is never a subscription's [SPEC INTERFACE l.1477], so
  ## each end that comes here is the subscription's own: the Runtime's [SPEC RUNTIME
  ## l.961], or the SDK's (past the delivery bound, an event that does not decode).
  let s = cast[ptr LeaseSubObj](user)
  let h = sub.handleOf
  acquire(s.lock)
  var now = false
  if not s.over and (h == s.on or (s.target != nil and h == s.target)):
    if s.confined and h == s.on:
      s.over = true
      now = true
    elif not s.ending:
      s.ending = true
      s.endCode = reason
      if not s.confined and not s.moving and not s.running:
        s.running = true
        now = true
  release(s.lock)
  if not now:
    return # told by the one that runs its handler or moves it
  discard s.refs.fetchAdd(1, moRelaxed)
  if s.confined:
    s.callEnd(reason)
  else:
    s.pump()
  s.unref()

proc partInvalid(
    sub: Subscription, reason: string, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr LeaseSubObj](user)
  acquire(s.lock)
  let open = not s.over
  release(s.lock)
  if open:
    s.inFrame:
      s.onInvalid(LeaseSubscription(p: s), reason, s.user)

proc invalidProc*(s: ptr LeaseSubObj): InvalidEventProc =
  if s.onInvalid != nil: partInvalid else: nil

proc makePart*[E](
    s: ptr LeaseSubObj, h: RouteHandle
): Result[Subscription, InvocationFailure] {.nimcall, gcsafe, raises: [].} =
  ## The generated `subscribe` of the event `E`, on `h`.
  mixin subscribe
  subscribe(h, E, forward[E], partEnded, s.invalidProc, s)

func carryAgain(code: ErrorCode): bool =
  ## A refusal of a resubscription that a later handle may not repeat.
  code == ecNotAuthorised or code == ecNotReady or code == ecTransport

proc pumpOnHelper(arg: pointer) {.nimcall, gcsafe, raises: [].} =
  ## With a reference to `s`, and one to its lease, so that neither goes while this runs,
  ## whatever closes or stops beside it.
  let s = cast[ptr LeaseSubObj](arg)
  let l = s.lease
  s.pump()
  s.unref()
  l.leave()

proc moved(s: ptr LeaseSubObj, onHelper: bool) =
  ## The move is over: what waited for it is delivered, never on the thread of a use of
  ## the lease, which may hold a lock that the handler takes.
  acquire(s.lock)
  s.moving = false
  s.target = nil
  if s.queue.full:
    s.newer.clear() # they came after the one that was dropped
  else:
    s.queue.append(s.newer)
  let mine =
    not s.confined and not s.running and not s.over and
    (s.queue.first != nil or s.ending)
  if mine:
    s.running = true
  broadcast(s.idle)
  let ends = s.confined and s.ending and not s.over
  if ends:
    s.over = true
  release(s.lock)
  if ends:
    s.callEnd(s.endCode)
  if not mine:
    return
  discard s.refs.fetchAdd(1, moRelaxed)
  s.lease.ref1()
  if onHelper or not s.lease.runOnHelper(pumpOnHelper, s):
    pumpOnHelper(s)

proc carryOne(s: ptr LeaseSubObj, to: RouteHandle, mayWait: bool): bool =
  ## [ROUTE-LEASE R6; G1412] Moves `s` to the handle `to`: subscribes there, ends the part
  ## on the old handle at the binding, and delivers first what the old one had left.
  ## False, with nothing done, when it would wait and may not: for a handler that runs, or
  ## for an operation on one of the two handles: another thread's, or, on a module
  ## thread, the one below this on the stack (a blocking call that re-entered, G337).
  if s.confined and insideOperation():
    return false
  var old: Subscription
  acquire(s.lock)
  if s.over or s.leaving or s.on == to:
    s.tried = to
    release(s.lock)
    return true
  if not s.confined:
    if not mayWait and (s.running or not s.on.isIdle or not to.isIdle):
      release(s.lock)
      return false
    s.moving = true
  s.tried = to
  s.target = to
  old = s.part
  let on = s.on
  release(s.lock)
  let next = s.make(s, to)
  if next.isErr:
    let code = next.unsafeError.code
    var ends = true
    if carryAgain(code):
      let t = s.lease.now.mono
      if s.refused == 0:
        s.refusedAt = t
      inc s.refused
      ends =
        s.refused >= LeaseCarryRefusals and t >= msAfter(s.refusedAt, LeaseCarryEndMs) and
        on.isCutOff
      if not ends:
        acquire(s.lease.lock)
        s.lease.carryRefused = true
        release(s.lease.lock)
    if ends:
      # Any other refusal ends the subscription, with that code, after its events. So does
      # one that stays, once nothing comes from the old handle any more [G1417].
      if retire(old).isErr:
        s.keep()
      acquire(s.lock)
      s.given = true
      if not s.ending:
        s.ending = true
        s.endCode = code
      release(s.lock)
    s.moved(onHelper = mayWait)
    return true
  s.refused = 0
  if retire(old).isErr:
    s.keep()
  acquire(s.lock)
  let gone = s.over or s.ending
  if gone:
    s.given = true
  else:
    s.part = next.unsafeGet
    s.on = to
    s.queue.earlier = s.queue.n
  release(s.lock)
  if gone:
    # Ended meanwhile, and so is the new part.
    if unsubscribe(next.unsafeGet).isErr:
      s.keep()
  s.moved(onHelper = mayWait)
  true

proc finishSub(s: ptr LeaseSubObj, code: ErrorCode, mayWait: bool): bool =
  ## [ROUTE-LEASE R11, R12] Ends it for its consumer with the lease, unless it has ended:
  ## no handler of it starts any more, then its end callback runs. One that its own end
  ## has begun has returned after this. False when it would wait for a handler and may not.
  acquire(s.lock)
  if not s.confined and not s.insideSub:
    while s.running or (s.moving and not s.over):
      if not mayWait:
        release(s.lock)
        return false
      wait(s.idle, s.lock)
  let tells = not s.over
  s.over = true
  broadcast(s.idle)
  if tells and not s.confined:
    s.running = true
  s.queue.clear()
  s.newer.clear()
  release(s.lock)
  if tells:
    s.callEnd(code)
    if not s.confined:
      acquire(s.lock)
      let leaves = s.rest()
      release(s.lock)
      s.unlinkRested(leaves)
  true

type SubFilter = enum
  sfOpen ## not over, or a handler of it still runs on another thread
  sfUntried ## and not moved to the handle yet
  sfBehind ## goes on, and is not on the handle

func isBehind(s: ptr LeaseSubObj, h: RouteHandle): bool =
  ## Under `s.lock`.
  not s.over and not s.ending and s.on != h

proc nextSub(l: RouteLease, which: SubFilter, to: RouteHandle): ptr LeaseSubObj =
  ## One of the lease's subscriptions, with a reference; nil when none is left, or the
  ## lease was closed.
  acquire(l.lock)
  if not l.closed:
    var s = l.subs
    while s != nil and result == nil:
      acquire(s.lock)
      let wanted =
        case which
        of sfOpen:
          not s.over or (s.running and not s.confined and not s.insideSub)
        of sfUntried:
          not s.over and s.on != to and s.tried != to
        of sfBehind:
          s.isBehind(to)
      if wanted:
        result = s
      release(s.lock)
      s = s.next
    if result != nil:
      discard result.refs.fetchAdd(1, moRelaxed)
  release(l.lock)

proc carryLater(l: RouteLease, to: RouteHandle) =
  ## [ROUTE-LEASE R6; G1417] After a move to `to`: when a use tries again what is not there.
  let s = l.nextSub(sfBehind, to)
  if s == nil:
    acquire(l.lock)
    l.carryAt = Opt.none(uint64)
    l.carryPause = 0
    l.carryRefused = false
    release(l.lock)
    return
  s.unref()
  let t = l.now
  acquire(l.lock)
  let pause = max(l.carryPause, LeaseCarryPauseMs)
  l.carryAt = Opt.some(msAfter(t.mono, pause))
  l.carryPause = pause
  if l.carryRefused:
    l.carryPause = min(2 * pause, LeaseCarryPauseMaxMs)
    l.carryRefused = false
  release(l.lock)

proc carryIfDue(l: RouteLease): bool =
  ## [ROUTE-LEASE R6; G1417] A use tries again what is not on the current handle, once its
  ## pause is over: a renewal that keeps the handle makes no replacement, so that alone
  ## would leave it silent. True when there is something to tell. Before the use holds the
  ## handle, on which the subscription is then made without a wait. Not in a lease that is
  ## over, or whose binding's release has begun and will come to it: it holds its handle
  ## still while that waits for a renewal, and refuses the use (R11).
  acquire(l.lock)
  let waits = l.carryAt.isSome
  release(l.lock)
  if not waits:
    return false
  let t = l.now
  acquire(l.lock)
  if l.carryAt.isSome and t.mono >= l.carryAt.unsafeGet and not (l.isOver or l.closed) and
      l.gate.isOpen and l.hasHandle(nil):
    result = true
    l.carryAt = Opt.none(uint64)
    var s = l.subs
    while s != nil:
      acquire(s.lock)
      if s.isBehind(l.current):
        s.tried = nil
      release(s.lock)
      s = s.next
    l.addTell(Tell(new: l.current))
  release(l.lock)

# What the consumer is told (R6, R11, R12) -----------------------------------------------------

proc tellingHere(l: RouteLease): bool =
  var f = tellFrames
  while f != nil:
    if f.lease == l:
      return true
    f = f.outer
  false

proc inHook(l: RouteLease): bool =
  tellFrames != nil and tellFrames.hook and tellFrames.lease == l

proc tellOne(l: RouteLease, x: Tell, mayWait: bool): bool =
  ## False when the rest of it needs a thread that may wait.
  if not l.mayCall:
    return true
  if not x.over:
    while true:
      let s = l.nextSub(sfUntried, x.new)
      if s == nil:
        break
      let done = s.carryOne(x.new, mayWait)
      s.unref()
      if not done:
        return false
    l.carryLater(x.new)
    acquire(l.lock)
    let hook = (if x.hook and not l.closed and l.mayCallLocked: l.onReplaced else: nil)
    release(l.lock)
    if hook != nil:
      var frame = TellFrame(lease: l, hook: true, outer: tellFrames)
      tellFrames = addr frame
      hook(x.old, x.new, x.reopened, l.user)
      tellFrames = frame.outer
    return true
  # [ROUTE-LEASE R11] Each carried subscription's end, then the lease's own. A close in
  # one of them stops it.
  while true:
    let s = l.nextSub(sfOpen, nil)
    if s == nil:
      break
    let done = s.finishSub(x.code, mayWait)
    s.unref()
    if not done:
      return false
  acquire(l.lock)
  # None when the lease was closed.
  let cb = (if l.mayCallLocked: l.onEnd else: nil)
  l.onEnd = nil
  l.onReplaced = nil
  release(l.lock)
  if cb != nil:
    var frame = TellFrame(lease: l, outer: tellFrames)
    tellFrames = addr frame
    cb(x.code, l.user)
    tellFrames = frame.outer
  true

proc tellOnHelper(arg: pointer) {.nimcall, gcsafe, raises: [].}
proc runTellTask(task: ptr TaskNode, drop: bool) {.nimcall, gcsafe, raises: [].}

proc postTell(l: RouteLease) =
  ## With a reference and `tellPosted`.
  l.tellTask.run = runTellTask
  l.tellTask.counted = false
  l.tellTask.duringDestroy = false # as an end report (G437)
  afterOperations(l.dispatch, addr l.tellTask)

proc runTells(l: RouteLease, mayWait: bool) =
  ## One at a time, in their order, never under the lock. A thread that finds another one
  ## at it leaves its own to it. A close stops the rest.
  acquire(l.lock)
  let mine = not l.telling and l.tellFirst != nil
  if mine:
    l.telling = true
  release(l.lock)
  if not mine:
    return
  while true:
    var x: Tell
    acquire(l.lock)
    let any = l.tellFirst != nil
    if any:
      let n = l.tellFirst
      x = n[]
      l.tellFirst = n.next
      if l.tellFirst == nil:
        l.tellLast = nil
      deallocShared(n)
    else:
      l.telling = false
      broadcast(l.changed)
    release(l.lock)
    if not any:
      break
    if l.tellOne(x, mayWait):
      continue
    # The rest waits for another thread's handler or call: on a thread of the lease's.
    var hands = false
    acquire(l.lock)
    if not l.closed:
      let n = cast[ptr Tell](allocShared0(sizeof(Tell)))
      n[] = x
      n.next = l.tellFirst
      l.tellFirst = n
      if l.tellLast == nil:
        l.tellLast = n
      l.telling = false
      l.tellPosted = true
      hands = true
    release(l.lock)
    if hands:
      l.ref1()
      if l.dispatch.confined:
        l.postTell()
      elif not l.runOnHelper(tellOnHelper, l):
        tellOnHelper(l)
      return
  l.sweep()
  l.checkDone()

proc tellOnHelper(arg: pointer) =
  let l = cast[RouteLease](arg)
  acquire(l.lock)
  l.tellPosted = false
  release(l.lock)
  l.runTells(mayWait = true)
  l.leave()

proc runTellTask(task: ptr TaskNode, drop: bool) =
  let l = cast[RouteLease](cast[uint](task) - uint(offsetOf(RouteLeaseObj, tellTask)))
  if drop:
    acquire(l.lock)
    l.tellPosted = false
    l.clearTells()
    broadcast(l.changed)
    release(l.lock)
    l.leave()
  else:
    tellOnHelper(l)

proc tell(l: RouteLease, here: bool) =
  ## [ROUTE-LEASE R12] Has the consumer told: on the module thread of a confined kit, as a
  ## task of its own; else on this thread, when a use waits `here` and no callback and no
  ## operation of a handle is below it on the stack; else on a thread of the lease's.
  let mine =
    here and not l.dispatch.confined and not insideAnyCallback() and
    not insideOperation() and subFrames == nil
  acquire(l.lock)
  let any = l.tellFirst != nil and not l.telling and (mine or not l.tellPosted)
  if any and not mine:
    l.tellPosted = true
  release(l.lock)
  if not any:
    return
  if mine:
    l.runTells(mayWait = false)
    return
  l.ref1()
  if l.dispatch.confined:
    l.postTell()
  elif not l.runOnHelper(tellOnHelper, l):
    # The next use tells it.
    acquire(l.lock)
    l.tellPosted = false
    release(l.lock)
    l.leave()

# The uses -------------------------------------------------------------------------------------

proc hookHandle(l: RouteLease): Result[RouteHandle, InvocationFailure] =
  ## [ROUTE-LEASE R6] Inside the hook: the new handle, and no renewal.
  acquire(l.lock)
  result =
    if l.isOver:
      Result[RouteHandle, InvocationFailure].err(overFailure(l.over))
    elif l.closed:
      Result[RouteHandle, InvocationFailure].err(closedFailure())
    elif l.current == nil:
      Result[RouteHandle, InvocationFailure].err(
        failure(ecNotReady, "the route lease has no handle")
      )
    else:
      holdHandle(l.current)
      Result[RouteHandle, InvocationFailure].ok(l.current)
  release(l.lock)

proc acquireBlocking(
    l: RouteLease, need: Need
): Result[RouteHandle, InvocationFailure] =
  ## [ROUTE-LEASE R2, R4, R7] A handle for the use, which may block on a renewal or an
  ## open.
  if l.carryIfDue():
    l.tell(here = true)
  var waitedFor = 0'u64 # the replacement that this use waited for or ran
  var ran = false
  while true:
    let t = l.now
    var done, begins = false
    acquire(l.lock)
    let refusal = l.refusalLocked(t)
    if refusal.isSome:
      result = Result[RouteHandle, InvocationFailure].err(refusal.unsafeGet)
      done = true
    elif waitedFor != 0 and l.settled >= waitedFor:
      # One that waited for another's renewal may still have only the handle that refused
      # its call.
      if ran or l.lastFailed or need.refused == nil or l.current != need.refused:
        result = l.afterLocked(need, t)
        done = true
      else:
        waitedFor = 0
    if not done:
      if l.renewing:
        l.joinLocked(need)
        # [G348] Rather than take a handle that may end first.
        waitedFor = l.started
        while l.settled < waitedFor and not l.closed and not l.isOver:
          wait(l.changed, l.lock)
        release(l.lock)
        continue
      if l.lives(need.refused, t) and need.kind != ndNow and
          l.term.next(t, need.ms) != lsRenew:
        result = Result[RouteHandle, InvocationFailure].ok(l.current)
        done = true
      else:
        l.beginLocked(need, t)
        waitedFor = l.started
        begins = true
    if done and result.isOk:
      holdHandle(result.unsafeGet)
    release(l.lock)
    if done:
      l.tell(here = true)
      l.sweep()
      return
    if begins:
      l.runBlocking()
      ran = true

proc acquireHere(
    l: RouteLease, need: Need, w: ptr Waiter
): Result[RouteHandle, InvocationFailure] =
  ## [ROUTE-LEASE R8] On a thread that no blocking call may hold: the current handle while
  ## it has the deadline left, with the renewal or the open begun in the background when
  ## due; NOT_READY meanwhile. With a waiter that is not answered at once the result is
  ## OK without a handle, and the waiter is called back.
  if not l.dispatch.confined:
    return err(
      failure(
        ecNotReady,
        "a route lease on a confined module's thread needs a route set made from the module's services",
      )
    )
  let t = l.now
  var begins = false
  acquire(l.lock)
  let refusal = l.refusalLocked(t)
  if refusal.isSome:
    result = Result[RouteHandle, InvocationFailure].err(refusal.unsafeGet)
  else:
    let lives = l.lives(need.refused, t)
    let step =
      if lives and need.kind != ndNow:
        l.term.next(t, need.ms)
      else:
        lsRenew
    if step == lsRenew and not l.renewing:
      l.beginLocked(need, t)
      begins = true
    elif l.renewing:
      l.joinLocked(need)
    if lives and (
      (need.kind == ndHandle and l.term.fits(t, need.ms)) or
      (need.kind == ndDue and step != lsRenew)
    ):
      result = Result[RouteHandle, InvocationFailure].ok(l.current)
      holdHandle(l.current)
    elif w != nil and l.renewing:
      l.ref1()
      w.next = l.waiters
      l.waiters = w
      result = Result[RouteHandle, InvocationFailure].ok(nil)
    elif step == lsShort:
      result = Result[RouteHandle, InvocationFailure].err(shortFailure())
    else:
      result = Result[RouteHandle, InvocationFailure].err(
        failure(ecNotReady, "the route lease is renewing its route")
      )
  release(l.lock)
  discard l.carryIfDue()
  l.tell(here = true)
  l.sweep()
  if begins:
    l.startCall()

proc take*(l: RouteLease, need: Need): Result[RouteHandle, InvocationFailure] =
  ## For this SDK's own helpers: a handle for one use, which the lease does not release
  ## before `untake`. A retry gives back the first handle before it takes another.
  ?l.enter()
  result =
    if l.inHook:
      l.hookHandle()
    elif onConfinedThread():
      l.acquireHere(need, nil)
    else:
      l.acquireBlocking(need)
  l.leave()

proc untake*(h: RouteHandle) =
  unholdHandle(h)

proc keepLease*(l: RouteLease): Result[void, InvocationFailure] =
  ## For `kit/confinedlease`: a use that outlives its procedure begins. Until
  ## `dropLease` the lease's memory stays, also past its set's close.
  l.enter()

proc dropLease*(l: RouteLease) =
  l.leave()

proc takeLater*(l: RouteLease, need: Need, answer: LeaseAnswer, user: pointer) =
  ## [ROUTE-LEASE R8] For `kit/confinedlease`, on the module thread, after `keepLease`:
  ## calls `answer` with a handle that has the deadline left, or with the renewal's or the
  ## open's failure; at once when the current handle has it, or when no renewal can give
  ## it. A lease that is closed meanwhile answers NOT_READY.
  let w = cast[ptr Waiter](allocShared0(sizeof(Waiter)))
  w.task.run = runWaiter
  w.task.duringDestroy = true # a future that the module's destroy may wait for
  w.lease = l
  w.need = need
  w.answer = answer
  w.user = user
  w.failure.clear()
  let r =
    if l.inHook:
      l.hookHandle()
    else:
      l.acquireHere(need, w)
  if r.isErr or r.unsafeGet != nil:
    deallocShared(w)
    answer(r, user)
    if r.isOk:
      unholdHandle(r.unsafeGet)

proc handle*(
    lease: RouteLease, needsMs = 0'u64
): Result[RouteHandle, InvocationFailure] =
  ## The handle for a call that needs `needsMs` (0: any time left). It renews first when
  ## due (R2) or when the handle's end was reported, and opens a new route when a refused
  ## renewal finds the handle gone (R4). A failed renewal keeps the current handle while
  ## it has the time left. The lease keeps and releases it: do not `release` it.
  ##
  ## On a confined module's thread it never blocks: see `kit/confinedlease`.
  result = lease.take(Need(ms: needsMs))
  if result.isOk:
    untake(result.unsafeGet)

proc handleInstead*(
    lease: RouteLease, refused: RouteHandle, needsMs = 0'u64
): Result[RouteHandle, InvocationFailure] =
  ## [ROUTE-LEASE R7] A handle other than `refused`, which refused a call with a code that
  ## `retryIsSafe` allows: after a renewal, or an open when the route ended. The failure
  ## when there is none. Inside a handler of `refused` it opens no route: the refusal may
  ## be this SDK's own (`codegen/consumert`, the handler rule), and only a renewal gives
  ## another handle there.
  result = lease.take(
    Need(ms: needsMs, refused: refused, inHandler: insideCallbackOf(refused))
  )
  if result.isOk:
    untake(result.unsafeGet)

proc renewIfDue*(lease: RouteLease): Result[void, InvocationFailure] =
  ## [ROUTE-LEASE R6] For a consumer that only listens, and so never uses the lease for a
  ## call: renews when due, and re-opens when the route ended. Call it from a loop or a
  ## timer, at most half of max(validity / 10, 5 s) apart; once a second is a good default.
  ## It answers a failed renewal, the current handle staying: act on it, since nothing else
  ## tells a listener that the lease has nothing for it.
  ##
  ## On a confined module's thread the renewal runs in the background, and only a lease
  ## that is over or closed is refused: use `keepRenewed` there (`kit/confinedlease`).
  let r = lease.take(Need(kind: ndDue))
  if r.isOk:
    if r.unsafeGet != nil:
      untake(r.unsafeGet)
    return ok()
  if lease.isNil or not onConfinedThread() or lease.inHook:
    return err(r.unsafeError)
  ?lease.enter()
  acquire(lease.lock)
  result =
    if lease.isOver:
      Result[void, InvocationFailure].err(overFailure(lease.over))
    elif lease.closed or not lease.dispatch.confined:
      Result[void, InvocationFailure].err(r.unsafeError)
    else:
      Result[void, InvocationFailure].ok()
  release(lease.lock)
  lease.leave()

proc renewNow*(lease: RouteLease): Result[void, InvocationFailure] =
  ## [ROUTE-LEASE R2; G1411] One renewal although none is due, also in the pause after one
  ## that gained nothing. For a listener whose provider ends an admission that had no
  ## traffic for a while (R11). OK when the Runtime renewed the route and the lease has a
  ## handle, also when nothing was gained. While a renewal runs it takes that one's answer.
  ## Refused on a confined module's thread: use `renewNowAsync` there.
  if onConfinedThread() and not lease.inHook:
    return err(blockingRefused())
  let r = lease.take(Need(kind: ndNow))
  if r.isErr:
    return err(r.unsafeError)
  untake(r.unsafeGet)
  ok()

proc leftMs*(lease: RouteLease): Opt[uint64] =
  ## [ROUTE-LEASE R2; G1411] How many milliseconds the current handle still lives, as far
  ## as the lease knows: the largest value when it has no known end, none when there is no
  ## live handle. It asks the Runtime nothing.
  if lease.enter().isErr:
    return Opt.none(uint64)
  let t = lease.now
  acquire(lease.lock)
  if not lease.isOver and not lease.closed and lease.lives(nil, t):
    let left = lease.term.left(t)
    result = Opt.some(
      if left == NoLeaseEnd:
        high(uint64)
      else:
        uint64(left)
    )
  release(lease.lock)
  lease.leave()

proc routeId*(lease: RouteLease): string =
  ## The Runtime's identifier of the current route; empty before the first open.
  if lease.enter().isErr:
    return ""
  acquire(lease.lock)
  result = lease.route.text
  release(lease.lock)
  lease.leave()

proc expiresAt*(lease: RouteLease): Opt[uint64] =
  ## The end that the lease counts to, Unix milliseconds: the route's `expires_at`, or the
  ## earlier end of a remote session or of an admission (R2). None when it knows none.
  if lease.enter().isErr:
    return Opt.none(uint64)
  acquire(lease.lock)
  if lease.term.ends:
    result = Opt.some(lease.term.limit.wall)
  release(lease.lock)
  lease.leave()

# The generated helpers, on a lease ----------------------------------------------------------------

proc invoke*[Q](lease: RouteLease, request: Q, needsMs = 0'u64): auto =
  ## [ROUTE-LEASE R7] The method of `request`'s type, as the generated `invoke` of a
  ## handle calls it, on the lease's handle, and once more on another one when that refused
  ## it with a code that `retryIsSafe` allows. `needsMs`: the least the handle must have
  ## left. It may block on a renewal or an open.
  ##
  ## Inside a handler of the lease's own route the handle refuses a call (the
  ## handler rule), and the lease makes it on another handle for the same route: each such
  ## call costs a renewal, a handle and a move of the subscriptions. When that renewal is
  ## refused, the first failure stands. Better make the call after the handler.
  ##
  ## On a confined module's thread it is refused NOT_READY, and starts nothing.
  mixin invoke
  type Answer = typeof(invoke(RouteHandle(nil), request))
  if onConfinedThread():
    return Answer.err(blockingRefused())
  let h = lease.take(Need(ms: needsMs)).valueOr:
    return Answer.err(error)
  var first = invoke(h, request)
  untake(h)
  if first.isOk or not retryIsSafe(first.unsafeError.code):
    return first
  let other = lease.take(Need(ms: needsMs, refused: h, inHandler: insideCallbackOf(h))).valueOr:
    return first
  if other == h:
    untake(other)
    return first
  wipeError(first)
  result = invoke(other, request)
  untake(other)

proc prepareInvoke*[Q, R](
    lease: RouteLease,
    request: Q,
    onDone: CallDone[R],
    user: pointer = nil,
    timeoutMs: uint64 = 0,
): Result[PreparedCall, InvocationFailure] =
  ## The generated `prepareInvoke` on the lease's handle, which has `timeoutMs` left. It is
  ## one call on one handle, and is not retried: `submit`, `cancel` and `release` it as a
  ## handle's. The lease keeps the handle until the call is released. A completion that
  ## `retryIsSafe` allows may prepare it again, on `handleInstead`.
  mixin prepareInvoke
  let h = ?lease.take(Need(ms: timeoutMs))
  result = prepareInvoke(h, request, onDone, user, timeoutMs)
  untake(h)

proc subscribeCarried*(
    l: RouteLease,
    make: MakePart,
    redeliver: Redeliver,
    onEvent: pointer,
    onEnd: LeaseSubEndProc,
    onInvalid: LeaseInvalidProc,
    user: pointer,
): Result[LeaseSubscription, InvocationFailure] =
  if onEvent.isNil:
    return err(failure(ecInvalidParams, "a null event handler"))
  let h = ?l.take(Need())
  l.enter().isOkOr:
    untake(h) # its set's close came between
    return err(error)
  let s = cast[ptr LeaseSubObj](allocShared0(sizeof(LeaseSubObj)))
  s.lease = l
  s.refs.store(2) # the lease's, and this procedure's
  s.confined = l.dispatch.confined
  s.make = make
  s.redeliver = redeliver
  s.onEvent = onEvent
  s.onEnd = onEnd
  s.onInvalid = onInvalid
  s.user = user
  s.on = h # before the part, whose end may come at once
  initLock(s.lock)
  initCond(s.idle)
  acquire(leasesLock)
  discard liveLeaseSubs.insert(s)
  release(leasesLock)
  let part = make(s, h)
  untake(h)
  var refusal = Opt.none(InvocationFailure)
  acquire(l.lock)
  if part.isErr:
    refusal = Opt.some(part.unsafeError)
  elif l.isOver:
    refusal = Opt.some(overFailure(l.over))
  elif l.closed:
    refusal = Opt.some(closedFailure())
  else:
    acquire(s.lock)
    s.part = part.unsafeGet
    release(s.lock)
    s.next = l.subs
    if l.subs != nil:
      l.subs.prev = s
    l.subs = s
    s.linked = true
    if l.current != nil and l.current != h:
      # A replacement since the use: moved now, as at the replacement.
      l.addTell(Tell(old: h, new: l.current))
  release(l.lock)
  if refusal.isSome:
    acquire(s.lock)
    s.over = true
    release(s.lock)
    if part.isOk and unsubscribe(part.unsafeGet).isErr:
      s.keep()
    # A callback may have shown it to the consumer, and it may outlive the lease.
    s.forgetSub()
    s.unref()
    s.unref()
    l.leave()
    return err(refusal.unsafeGet)
  l.tell(here = true)
  l.leave()
  s.unref()
  ok(LeaseSubscription(p: s))

proc subscribe*[E](
    lease: RouteLease,
    event: typedesc[E],
    onEvent: EventProc[E],
    onEnd: LeaseSubEndProc = nil,
    onInvalid: LeaseInvalidProc = nil,
    user: pointer = nil,
): Result[LeaseSubscription, InvocationFailure] =
  ## [ROUTE-LEASE R6] A subscription that the lease carries. It is made on the current
  ## handle, stays there across each renewal that keeps the handle, and moves with the lease
  ## to each new one, before `onReplaced` runs. `unsubscribe` it, or close the lease.
  ##
  ## - `onEnd` hears the subscription's own end, once: the Runtime's (NOT_AUTHORISED when
  ##   the consumer may no longer receive the event), the SDK's (MODULE_ERROR), a
  ##   resubscription refused with a contract error (that code), or the lease's end (R11).
  ##   A closed lease ends it without `onEnd`.
  ## - A resubscription refused with NOT_AUTHORISED, NOT_READY or TRANSPORT_ERROR is tried
  ##   again [G1417]: at the next replacement, and at a use of the lease after a pause of
  ##   1 s, doubled each time up to 30 s. The old part goes on until its handle ends. After
  ##   that a refusal ends the subscription when it is at least the fifth in a row and comes
  ##   15 s or more after the first: `onEnd` hears its code, with a use each second after
  ##   about 15 s.
  ## - An event may come twice at a replacement. Nothing is replayed, and a gap is possible
  ##   when the old session ended before the new part was made: read the state again where
  ##   that matters. A consumer that only listens calls `renewIfDue`.
  lease.subscribeCarried(
    makePart[E], deliverAgain[E], cast[pointer](onEvent), onEnd, onInvalid, user
  )

proc runFree(task: ptr TaskNode, drop: bool) {.nimcall, gcsafe, raises: [].} =
  cast[ptr LeaseSubObj](cast[uint](task) - uint(offsetOf(LeaseSubObj, freeTask))).unref()

proc unlinkSub(l: RouteLease, s: ptr LeaseSubObj) =
  ## The consumer is done with it: the lease's reference goes.
  acquire(l.lock)
  let mine = s.linked
  if mine:
    s.linked = false
    if s.prev != nil:
      s.prev.next = s.next
    else:
      l.subs = s.next
    if s.next != nil:
      s.next.prev = s.prev
  release(l.lock)
  if not mine:
    return
  s.forgetSub()
  if s.confined:
    # Behind what its parts have queued for the module thread.
    s.freeTask.run = runFree
    s.freeTask.duringDestroy = true
    discard l.dispatch.post(l.dispatch.context, addr s.freeTask)
  else:
    s.unref()

proc unsubscribe*(sub: LeaseSubscription): Result[void, InvocationFailure] =
  ## Ends the subscription, and its carrying: no handler of it begins afterwards, and
  ## outside its own handler this waits for one that runs. A refusal changes nothing. OK
  ## for one that has ended.
  let s = sub.p
  if s.isNil:
    return err(failure(ecInvalidParams, "a null subscription"))
  acquire(leasesLock)
  # While it is known, the lease has its reference to it, and the lease's memory is there.
  let known = liveLeaseSubs.contains(s)
  let held = known and s.lease.tryRef
  if held:
    discard s.refs.fetchAdd(1, moRelaxed)
  release(leasesLock)
  if not held:
    # No misuse while the lease's last use on another thread is just freeing it.
    if not known:
      writeDiagnostic(
        "[logos-sdk] misuse: unsubscribe of an already unsubscribed LeaseSubscription, or after its route set's close"
      )
    return
      err(failure(ecInvalidParams, "subscription already unsubscribed or released"))
  let l = s.lease
  let own = s.insideSub
  acquire(s.lock)
  let busy = s.leaving
  let part = s.part
  let given = s.given
  let ends = not s.over
  let moves = s.moving
  if not busy and ends:
    if moves:
      # The thread that moves it ends both parts.
      s.over = true
    else:
      s.leaving = true
    broadcast(s.idle)
  release(s.lock)
  result = Result[void, InvocationFailure].ok()
  if busy:
    result = Result[void, InvocationFailure].err(
      failure(ecNotReady, "another unsubscription of the same subscription is running")
    )
  elif ends and not moves:
    if not given:
      result = unsubscribe(part)
    acquire(s.lock)
    s.leaving = false
    if result.isOk:
      s.over = true
    elif s.over and s.queue.full:
      s.keep() # it ended meanwhile, and left the part to this one
    let on = s.on
    release(s.lock)
    if result.isErr:
      # It goes on. A replacement meanwhile has passed it by.
      acquire(l.lock)
      if l.current != nil and l.current != on and not l.closed:
        s.tried = nil
        l.addTell(Tell(old: on, new: l.current))
      release(l.lock)
      l.tell(here = true)
  if result.isOk and not busy:
    var later = false
    if not s.confined:
      acquire(s.lock)
      if own:
        # The lease's list keeps it until the handler has returned.
        later = s.running
        s.leaves = later
      else:
        while s.running or s.moving:
          wait(s.idle, s.lock)
      release(s.lock)
    if later:
      s.forgetSub()
    else:
      l.unlinkSub(s)
  s.unref()
  l.leave()

# The close (R4, R8, R11, R12) ----------------------------------------------------------------------

proc closeAnswered(l: RouteLease) =
  acquire(l.lock)
  dec l.closeCalls
  let leaves = l.leavesGateLocked
  release(l.lock)
  if leaves:
    endGate(l.gate)
  l.checkDone()

proc freeCloseCall(c: ptr CloseCall) =
  c.route.clear()
  deallocShared(c)

proc closeParams(route: string): seq[byte] =
  encode(LogosNSRuntimeControlCloseRouteRequest(route: route)).valueOr:
    newSeq[byte]()

proc runClosed(task: ptr TaskNode, drop: bool) {.nimcall, gcsafe, raises: [].} =
  ## `close_route` was answered, or never will be.
  let c = cast[ptr CloseCall](task)
  let l = c.lease
  acquire(l.lock)
  if c.prev != nil:
    c.prev.next = c.next
  else:
    l.closing = c.next
  if c.next != nil:
    c.next.prev = c.prev
  release(l.lock)
  discard c.call.release()
  freeCloseCall(c)
  l.closeAnswered()
  l.leave()

proc onRouteClosed(
    r: Result[CloseResponse, InvocationFailure], user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let c = cast[ptr CloseCall](user)
  discard c.lease.dispatch.post(c.lease.dispatch.context, addr c.task)

proc closeRouteNow(l: RouteLease, route: string) =
  discard l.ask("close_route", closeParams(route), CloseResponse, own = true)
  l.closeAnswered()

proc closeOnHelper(arg: pointer) {.nimcall, gcsafe, raises: [].} =
  let c = cast[ptr CloseCall](arg)
  let l = c.lease
  l.closeRouteNow(c.route.text)
  freeCloseCall(c)
  l.leave()

proc closeByName(l: RouteLease, route: string) =
  ## [ROUTE-LEASE R11] Closes a route, counted in `closeCalls` already, by its name: until
  ## then it keeps an admission alive [SPEC RUNTIME l.2988]. On a thread that may not block
  ## it is a prepared call that nobody waits for.
  let confined = onConfinedThread()
  if not confined and not insideBindingEnd(l.rc):
    l.closeRouteNow(route)
    return
  let c = cast[ptr CloseCall](allocShared0(sizeof(CloseCall)))
  c.lease = l
  c.route.put(route)
  l.ref1()
  if not confined:
    if not l.runOnHelper(closeOnHelper, c):
      freeCloseCall(c)
      l.closeAnswered()
      l.leave()
    return
  c.task.run = runClosed
  c.task.duringDestroy = true
  var call = Result[PreparedCall, InvocationFailure].err(bindingReleased())
  if beginGate(l.gate, own = true):
    call = prepareRc(
      l.rc,
      l.dispatch,
      "close_route",
      closeParams(route),
      CloseResponse,
      onRouteClosed,
      c,
    )
    endGate(l.gate)
  if call.isErr:
    freeCloseCall(c)
    l.closeAnswered()
    l.leave()
    return
  c.call = call.unsafeGet
  acquire(l.lock)
  c.next = l.closing
  if l.closing != nil:
    l.closing.prev = c
  l.closing = c
  release(l.lock)
  call.unsafeGet.submit()

proc takeHandlesLocked(l: RouteLease): HandleList =
  if l.current != nil:
    result.add l.current
    l.current = nil
  result.append(l.retired)
  l.releasing += result.n

proc cancelRenewalLocked(l: RouteLease) =
  ## A renewal in the background is not worth waiting for. An open that was asked for goes
  ## on: its route is closed when the answer names it.
  if l.renewing and not l.job.reopen and not l.job.call.isNil:
    # Its completion is only posted, so nothing of the lease runs in here.
    l.job.call.cancel()

proc shut(l: RouteLease) =
  ## Closes the lease, once, and waits for nothing.
  var drop: HandleList
  var route = ""
  var waiting: ptr Waiter = nil
  acquire(l.lock)
  if not l.closed:
    l.closed = true
    # [ROUTE-LEASE R12] They are the consumer's again.
    l.onReplaced = nil
    l.onEnd = nil
    l.clearTells()
    l.cancelRenewalLocked()
    waiting = l.waiters
    l.waiters = nil
    var w = waiting
    while w != nil:
      copyFailure(w.failure, (if l.isOver: overFailure(l.over)
        else: closedFailure()))
      w = w.next
    # [ROUTE-LEASE R6] Its subscriptions end, without their `onEnd`.
    var s = l.subs
    while s != nil:
      acquire(s.lock)
      s.over = true
      broadcast(s.idle)
      release(s.lock)
      s = s.next
    drop = l.takeHandlesLocked()
    if l.opened and not l.routeClosed:
      l.routeClosed = true
      route = l.route.text
      inc l.closeCalls
      l.holdGateLocked()
  broadcast(l.changed)
  release(l.lock)
  l.postAll(waiting)
  l.letGo(drop)
  if route.len > 0:
    l.closeByName(route)
  l.checkDone()

proc close*(lease: RouteLease): Result[void, InvocationFailure] =
  ## Releases the lease's handles and closes its route at the Runtime. The lease opens
  ## nothing more and calls no callback any more. From any callback of the lease or of its
  ## handles: there, and on a confined module's thread, what cannot end at once ends in the
  ## background. Off the module thread, a callback that another thread has begun may still
  ## run when it returns. The set's `close` closes the lease too. A second close is OK.
  if lease.isNil:
    return err(emptyFailure())
  if lease.enter().isErr:
    return ok() # its set has closed it
  lease.shut()
  lease.leave()
  ok()

proc whenClosed*(lease: RouteLease, done: LeaseDone, user: pointer): bool =
  ## [ROUTE-LEASE R8] For `kit/confinedlease`, on the module thread, after `close`: calls
  ## `done` there when nothing of the lease runs any more. False when that is now.
  if lease.enter().isErr:
    return false
  let c = cast[ptr Closer](allocShared0(sizeof(Closer)))
  proc run(task: ptr TaskNode, drop: bool) {.nimcall, gcsafe, raises: [].} =
    let c = cast[ptr Closer](task)
    if not drop:
      c.done(c.user)
    deallocShared(c)

  c.task.run = run
  c.task.duringDestroy = true
  c.done = done
  c.user = user
  acquire(lease.lock)
  result = not lease.allDoneLocked
  if result:
    c.next = lease.closers
    lease.closers = c
  release(lease.lock)
  if not result:
    deallocShared(c)
  lease.leave()

proc dispatcher*(lease: RouteLease): Dispatcher =
  ## Where the lease's callbacks run: a confined kit's module thread, or none.
  if lease.enter().isErr:
    return Dispatcher()
  result = lease.dispatch
  lease.leave()

proc isDone*(lease: RouteLease): bool =
  ## Whether the lease is closed or over.
  if lease.enter().isErr:
    return true
  acquire(lease.lock)
  result = lease.closed or lease.isOver
  release(lease.lock)
  lease.leave()

# For the set that holds it --------------------------------------------------------------------------

proc guestInside(p: pointer): bool {.nimcall, gcsafe, raises: [].} =
  let l = cast[RouteLease](p)
  var f = subFrames
  while f != nil:
    if f.sub.lease == l:
      return true
    f = f.outer
  acquire(l.lock)
  result = l.current != nil and insideCallbackOf(l.current)
  for list in [addr l.retired, addr l.deferred]:
    var n = list.first
    while n != nil and not result:
      result = insideCallbackOf(n.h)
      n = n.next
  release(l.lock)

proc guestTells(p: pointer): bool {.nimcall, gcsafe, raises: [].} =
  cast[RouteLease](p).tellingHere

proc guestIsOpen(p: pointer): bool {.nimcall, gcsafe, raises: [].} =
  let l = cast[RouteLease](p)
  acquire(l.lock)
  result = not l.allDoneLocked
  release(l.lock)

proc guestClose(p: pointer) {.nimcall, gcsafe, raises: [].} =
  ## With its set, which may not go before the lease's handles, and whose owner then frees
  ## what the callbacks and the clock use: it waits for one that another thread runs.
  let l = cast[RouteLease](p)
  l.shut()
  l.releaseDeferred()
  acquire(l.lock)
  while l.releasing > 0 or l.reading > 0 or (l.telling and not l.tellingHere):
    wait(l.changed, l.lock)
  release(l.lock)
  if l.dispatch.confined:
    return
  while true:
    # The handles are released: only a handler of a queued event may still run.
    var busy: ptr LeaseSubObj = nil
    acquire(l.lock)
    var s = l.subs
    while s != nil and busy == nil:
      acquire(s.lock)
      if s.running and not s.insideSub:
        busy = s
        discard s.refs.fetchAdd(1, moRelaxed)
      release(s.lock)
      s = s.next
    release(l.lock)
    if busy == nil:
      return
    acquire(busy.lock)
    while busy.running:
      wait(busy.idle, busy.lock)
    release(busy.lock)
    busy.unref()

proc guestWindDown(p: pointer, mayWait: bool): bool {.nimcall, gcsafe, raises: [].} =
  ## [ROUTE-LEASE R11; G1409] Its remote binding is released. In order: no use begins and
  ## none is left, the route is closed by its name, the handles are released, the consumer
  ## is told, and the lease is closed.
  let l = cast[RouteLease](p)
  acquire(l.lock)
  if not l.closed and not l.isOver:
    l.isOver = true
    l.over = ecNotReady
    l.tells = true
  l.cancelRenewalLocked()
  broadcast(l.changed)
  while true:
    # Under the lock.
    while l.renewing or l.closeCalls > 0:
      if not mayWait:
        release(l.lock)
        return false
      wait(l.changed, l.lock)
    if l.closed or not l.opened or l.routeClosed:
      break
    l.routeClosed = true
    inc l.closeCalls
    l.holdGateLocked()
    let route = l.route.text
    release(l.lock)
    l.closeByName(route)
    acquire(l.lock)
  var drop: HandleList
  if not l.closed:
    drop = l.takeHandlesLocked()
  release(l.lock)
  l.letGo(drop)
  acquire(l.lock)
  if l.tells and not l.closed:
    l.tells = false
    l.addTell(Tell(over: true, code: ecNotReady))
  release(l.lock)
  l.runTells(mayWait = true)
  acquire(l.lock)
  while l.telling or l.tellFirst != nil:
    if not mayWait:
      release(l.lock)
      return false # asked again when the callback has returned
    wait(l.changed, l.lock)
  release(l.lock)
  l.shut()
  acquire(l.lock)
  while l.releasing > 0:
    if not mayWait:
      release(l.lock)
      return false
    wait(l.changed, l.lock)
  release(l.lock)
  true

proc guestForget(p: pointer) {.nimcall, gcsafe, raises: [].} =
  let l = cast[RouteLease](p)
  if not l.dispatch.confined:
    # The set's own registry goes with it.
    acquire(l.lock)
    # Under the lock, for a stop beside this close ends the registry after `finalLease`.
    dropFinal(l.registry, addr l.final)
    l.registry = nil
    release(l.lock)
  pauseAt("forget")
  l.forgotten.store(true)
  l.leave()

proc leaseOf(f: ptr Final): RouteLease =
  cast[RouteLease](cast[uint](f) - uint(offsetOf(RouteLeaseObj, final)))

proc holdLease(f: ptr Final): bool {.nimcall, gcsafe, raises: [].} =
  ## A reference for `finalLease`, while there is one yet. In a confined module the set's
  ## goes with its close, and the last may be that of a use on a thread of the author's,
  ## which the stop does not join. The answer to a `close_route` is none of those: once the
  ## module's thread has ended it is dropped before it reaches the lease (`runDone`).
  leaseOf(f).tryRef

proc finalLease(f: ptr Final) {.nimcall, gcsafe, raises: [].} =
  ## [ROUTE-LEASE R8] The module stops, its threads are joined, and something of the lease
  ## is left: nobody closed it, or a call or a use is still under way. After `holdLease`.
  ## Not on the module thread. The set's reference is not given up here: its close may run
  ## beside this, or come later, and has only a pointer. So a lease in a set that nobody
  ## closes stays in memory with it, and what it holds is not erased.
  let l = leaseOf(f)
  acquire(l.lock)
  l.moduleGone = true
  l.registry = nil # it goes next, and a use on another thread may outlive it
  release(l.lock)
  l.shut()
  let c = l.takeCall()
  if not c.isNil:
    discard c.release()
    l.abandon()
  while true:
    acquire(l.lock)
    let k = l.closing
    release(l.lock)
    if k == nil:
      break
    runClosed(addr k.task, true)
  l.releaseDeferred()
  l.forgotten.store(true)
  l.leave()

var guestOps = GuestOps(
  inside: guestInside,
  tells: guestTells,
  isOpen: guestIsOpen,
  close: guestClose,
  windDown: guestWindDown,
  forget: guestForget,
)

proc newLease*(
    set: RouteSet,
    root: ContractRoot,
    schema: openArray[byte],
    access = LogosNSRuntimeControlRouteAccess(),
    provider = Opt.none(LogosNSRuntimeModuleProviderAddress),
    requestKey = "",
    onReplaced: LeaseReplacedProc = nil,
    onEnd: LeaseEndProc = nil,
    user: pointer = nil,
    clock = LeaseClock(),
): Result[RouteLease, InvocationFailure] =
  ## [ROUTE-LEASE R1] A lease on one route to the contract `root`, as `openRoute` would
  ## open it, which `set` holds from now on. It asks the Runtime nothing yet: the first use
  ## opens the route. `requestKey` is for that open only; every later one has a fresh key.
  ?set.admitsLease
  if schema.len == 0:
    return err(failure(ecInvalidParams, "an empty schema"))
  let registry = set.registryOf
  if registry.isNil:
    return err(
      failure(
        ecInvalidParams,
        "a route lease in a confined module needs a route set made from its services",
      )
    )
  let request = encode(
    LogosNSRuntimeControlEstablishRouteRequest(
      request_key: "lease",
      contract: SchemaCommitment(schema_root: @root),
      cardinality:
        LogosNSRuntimeControlProviderRequirementCardinality(kind: Cardinality.Single),
      provider: provider,
      access: access,
    )
  ).valueOr:
    return err(failure(ecInvalidParams, "the request has no encoding: " & error))
  let l = cast[RouteLease](allocShared0(sizeof(RouteLeaseObj)))
  l.rc = set.binding
  l.gate = set.gateOf
  l.dispatch = set.dispatcher
  l.registry = registry
  l.root = root
  l.schema.put(schema)
  l.request.put(request)
  l.firstKey.put(requestKey)
  l.clock = clock
  l.user = user
  l.onReplaced = onReplaced
  l.onEnd = onEnd
  l.refs.store(1) # the set's
  l.lastFailure.clear()
  l.job.failure.clear()
  initLock(l.lock)
  initCond(l.changed)
  if l.gate != nil and l.gate.admissionValidUntil > 0:
    # [ROUTE-LEASE R11] None under Mutual Runtime Enrollment.
    l.term.capped = true
    l.term.cap = atWall(l.gate.admissionValidUntil, l.now)
  acquire(leasesLock)
  discard liveLeases.insert(l)
  release(leasesLock)
  l.final.hold = holdLease
  l.final.run = finalLease
  addFinal(registry, addr l.final)
  let held = set.addGuest(addr guestOps, l)
  if held.isErr:
    l.leave()
    return err(held.unsafeError)
  ok(l)

{.pop.}
