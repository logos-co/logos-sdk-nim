## A plain-kit consumer of `meter_module` (`watch_module.cddl`), written with
## the kit's routes and lcn-gen's typed meter helpers, as a module author
## writes one. It is the stand-in's plain-kit proof (SDK-2a, I181;
## `stepSDK-2a-plan.md` §7.1): `tests/test_testing_standin.nim` builds it
## by path and runs it against the meter (`meter_impl.nim`) on the stage, and
## core's `tests/test_standin_runtime.nim` on the Runtime. It sits beside the
## meter and `ledger`, in the SDK package, so core builds it from there.
##
## `initModule` reads `<state_dir>/watch.cmd`: the meter's contract root and
## construction input in hex, one per line, then optional words: `noopen`
## leaves the routes to op 1, `all` asks for `all-runtime-visible`. It makes a
## `RouteSet` over its Runtime Control binding (`kit/routes`) and opens its
## routes to the meter (`openRoute`), each with its end callback.
## `destroyModule` closes the set, which releases what it still holds, then
## writes `<state_dir>/watch.counts`: op 13's note, then the last value heard,
## so a test reads what arrived up to the end of destroy.
##
## `probe` by `op` (`route` and `slot` index what watch holds; `code` is the
## kit's outcome, `ord(ErrorCode)`):
## - 1 opens the routes (`openRoute`): `value` routes, `note` their ids, then
##   `partial` when the response said so;
## - 2 reads `meter.read` of `channel` with the typed `invoke` (repeated `value`
##   times when nonzero): `value` the last reading, `note` its label;
## - 3 prepares and submits `meter.read` of `channel` (`prepareInvoke`), with
##   the deadline `value` ms when nonzero: `value` its slot; 16 does the same
##   but cancels it before `submit`;
## - 4 cancels slot `slot`; 5 releases it through the set;
## - 6 subscribes to `meter.changed_event` on `route`: `value` its slot; 7
##   unsubscribes slot `slot`;
## - 8 holds every handler on a gate; 9 lets them go;
## - 10 closes `route` (`closeRoute`); 11 renews it (`renewRoute`); 15
##   releases its handle through the set;
## - 12 reports a failure (`prepareRc` of `report_failure`) with the reason
##   `watch-<value>`, and waits for its completion: `value` its code;
## - 13 counts: `note` is `done <code>:<n>… | heard <n> | holding <n> | ends
##   <code>:<n>… | subends <code>:<n>…`, and `value` the last value heard;
## - 14 reads slot `slot`: `value` its code, or 255 while it has not
##   completed, and `note` its label.
##
## The route lease (logos-sdk-common docs/ROUTE-LEASE.md), each at the time `value`
## (Unix ms, the stage's clock; 0 keeps the last), for `lcn-conform consumer --lease`:
## - 40 opens it (`value` its `expires_at`, `note` its route id). With a line
##   `remote:HEX` in `watch.cmd` it is over that endpoint's binding (`connectRemote`);
## - 41 reads `channel` with a deadline of `slot` ms by hand: `handle`, then, when
##   `retryIsSafe` allows, once more on `handleInstead`; 46 through `lease.invoke`;
## - 42 is `renewIfDue`; 51 `renewNow`; 52 `leftMs`; 45 renews its route directly;
## - 43 subscribes to `meter.changed_event` through it: the lease carries it to each
##   new handle when `route` is 1, the replacement hook when it is 2;
## - 44 answers `replaced=N reopens=N attempts=N`, `value` its `expiresAt`;
## - 48 sets its monotonic clock (0: it follows the wall clock);
## - 49 closes it (`route` 0), or the set (1), or releases the remote binding (3);
## - 50 answers its own end: `code` 255 until then, `value` how often it was told, and
##   `note` `subends=N`, the subscription ends heard before the first;
## - 54 with `slot` 1 has 43's next handler read `channel` through `lease.invoke`; with
##   `slot` 0 it answers that read.
##
## Handlers, end callbacks and completions record in shared C memory, with no
## GC'd value: they run on whatever thread the binding uses (refc).

{.used.} # imported by the tests for the C symbols it exports
import std/[atomics, locks, os, strutils]
import ../generated/[meter_module_calls, watch_module_kit]
import ../../codegen/rc_root
import ../../kit/[lease, remote]

const
  MaxRoutes = 4
  MaxCalls = 256
  MaxSubs = 64
  Pending = 255
  NoChannel = high(uint32)

type
  LeaseProbe = object ## Ops 40-54.
    now: Atomic[uint64]
    monotonic: Atomic[uint64] ## 0: follows `now`
    endCode: Atomic[int]
    endRuns: Atomic[uint64]
    subEndsAtEnd: Atomic[int]
    replaced: Atomic[int]
    reopens: Atomic[int]
    attempts: Atomic[int]
    lease: Atomic[RouteLease]
    callChannel: Atomic[uint32] ## op 54's
    callCode: Atomic[int]
    callValue: Atomic[uint64]
    # Under `Shared.lock`:
    byHook: bool
    hookSub: Subscription
    carried: LeaseSubscription
    hasHookSub, hasCarried: bool
    remote: RemoteBinding ## op 40's, set once
    remoteSet: RouteSet
    endpoint: ptr UncheckedArray[uint8] ## nil: the module's own binding
    endpointLen: int

  CallSlot = object
    owner: ptr Shared ## the completion's `user` is its slot
    call: PreparedCall
    code: Atomic[int]
    value: Atomic[uint64]
    label: array[65, char]

  Shared = object ## Plain data in shared memory: callbacks run on any thread.
    lock: Lock
    services: ModuleServices
    set: RouteSet
    root: ContractRoot
    schema: ptr UncheckedArray[uint8]
    schemaLen: int
    all: bool
    routes: array[MaxRoutes, RouteHandle]
    routeIds: array[MaxRoutes, array[129, char]]
    nRoutes: int
    calls: array[MaxCalls, CallSlot]
    nCalls: int
    subs: array[MaxSubs, Subscription]
    nSubs: int
    held: Atomic[bool]
    holding: Atomic[int]
    heard: Atomic[int]
    last: Atomic[uint64]
    done: array[16, Atomic[int]]
    ends: array[16, Atomic[int]]
    subEnds: array[16, Atomic[int]]
    reported: Atomic[int]
    dir: array[1025, char] ## the state directory
    leased: LeaseProbe
    setClosed: Atomic[bool]

  Watch* = ref object
    shared: ptr Shared

proc codeOf(f: InvocationFailure): int =
  ord(f.code)

proc codeOf[T](r: Result[T, InvocationFailure]): int =
  if r.isOk:
    0
  else:
    ord(r.error.code)

proc bump(a: var array[16, Atomic[int]], code: int) =
  a[min(max(code, 0), 15)] += 1

proc summary(a: var array[16, Atomic[int]]): string =
  for i in 0 ..< a.len:
    let n = a[i].load
    if n > 0:
      result.add(" " & $i & ":" & $n)

proc text(a: openArray[char]): string =
  for c in a:
    if c == '\0':
      break
    result.add(c)

proc put(dst: var openArray[char], s: string) =
  let n = min(s.len, dst.len - 1)
  for i in 0 ..< n:
    dst[i] = s[i]
  dst[n] = '\0'

# Callbacks ----------------------------------------------------------------------------

proc countsNote(s: ptr Shared): string =
  "done" & summary(s.done) & " | heard " & $s.heard.load & " | holding " &
    $s.holding.load & " | ends" & summary(s.ends) & " | subends" & summary(s.subEnds)

proc onEnd(code: ErrorCode, user: pointer) {.nimcall, gcsafe, raises: [].} =
  cast[ptr Shared](user).ends.bump(ord(code))

proc onSubEnd(
    sub: Subscription, reason: ErrorCode, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  cast[ptr Shared](user).subEnds.bump(ord(reason))

proc onHeard(ev: MeterChangedEvent, user: pointer) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Shared](user)
  s.heard += 1
  s.last.store(ev.value)
  s.holding += 1
  while s.held.load:
    sleep(1)
  s.holding -= 1

# The lease's callbacks ------------------------------------------------------------------

proc wallClock(user: pointer): uint64 {.nimcall, gcsafe, raises: [].} =
  cast[ptr Shared](user).leased.now.load

proc monoClock(user: pointer): uint64 {.nimcall, gcsafe, raises: [].} =
  let p = addr cast[ptr Shared](user).leased
  result = p.monotonic.load
  if result == 0:
    result = p.now.load

proc onLeaseEnd(code: ErrorCode, user: pointer) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Shared](user)
  if s.leased.endRuns.fetchAdd(1) > 0:
    return
  var heard = 0
  for n in s.subEnds.mitems:
    heard += n.load
  s.leased.subEndsAtEnd.store(heard)
  s.leased.endCode.store(ord(code))

proc onReplaced(
    old, new: RouteHandle, reopened: bool, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Shared](user)
  s.leased.replaced += 1
  if reopened:
    s.leased.reopens += 1
  var moves: bool
  withLock s.lock:
    moves = s.leased.byHook
  if not moves:
    return
  # [ROUTE-LEASE R6] Subscribe on the new handle, then end the old subscription.
  let sub = new.subscribe(MeterChangedEvent, onHeard, onSubEnd, nil, s).valueOr:
    return
  var last: Subscription
  withLock s.lock:
    last = s.leased.hookSub
    s.leased.hookSub = sub
  discard last.unsubscribe()

proc onLeasedHeard(
    ev: MeterChangedEvent, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  onHeard(ev, user)
  let p = addr cast[ptr Shared](user).leased
  let channel = p.callChannel.exchange(NoChannel)
  if channel == NoChannel:
    return
  let r = p.lease.load.invoke(MeterReadRequest(channel: channel))
  if r.isOk:
    p.callValue.store(r.get.reading.value)
  p.callCode.store(codeOf(r))

proc onLeasedSubEnd(
    sub: LeaseSubscription, reason: ErrorCode, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  cast[ptr Shared](user).subEnds.bump(ord(reason))

proc onRead(
    outcome: Result[MeterReadResponse, InvocationFailure], user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let c = cast[ptr CallSlot](user)
  let s = c.owner
  if outcome.isOk:
    c.value.store(outcome.get.reading.value)
    c.label.put(outcome.get.label)
  s.done.bump(codeOf(outcome))
  c.code.store(codeOf(outcome), moRelease)

proc onReport(
    outcome: Result[LogosNSRuntimeControlReportFailureResponse, InvocationFailure],
    user: pointer,
) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Shared](user)
  s.reported.store(codeOf(outcome) + 1)

# The module ---------------------------------------------------------------------------

proc unhex(s: string): Result[seq[byte], string] =
  try:
    let raw = parseHexStr(s.strip)
    ok(@(raw.toOpenArrayByte(0, raw.high)))
  except ValueError as e:
    err(e.msg)

proc open(s: ptr Shared): Result[OpenedRoutes, InvocationFailure] =
  let card = (if s.all: Cardinality.All_runtime_visible else: Cardinality.Single)
  let opened = ?s.set.openRoute(
    s.root,
    s.schema.toOpenArray(0, s.schemaLen - 1),
    cardinality = card,
    onRouteEnd = onEnd,
    user = s,
  )
  for o in opened.routes:
    if o.handle.isOk and s.nRoutes < MaxRoutes:
      s.routes[s.nRoutes] = o.handle.get
      s.routeIds[s.nRoutes].put(o.record.route)
      inc s.nRoutes
  ok(opened)

proc initModule(_: type Watch, init: ModuleInit): Result[Watch, InvocationFailure] =
  let dir = init.stateDir.valueOr:
    return err(failure(ecInvalidParams, "no state directory"))
  let words =
    try:
      readFile(dir / "watch.cmd").splitLines()
    except IOError as e:
      return err(failure(ecInvalidParams, "watch.cmd: " & e.msg))
  if words.len < 2:
    return err(failure(ecInvalidParams, "watch.cmd: a root and a schema"))
  let rootBytes = unhex(words[0]).valueOr:
    return err(failure(ecInvalidParams, "the root: " & error))
  let schema = unhex(words[1]).valueOr:
    return err(failure(ecInvalidParams, "the schema: " & error))
  if rootBytes.len != 32 or schema.len == 0:
    return err(failure(ecInvalidParams, "watch.cmd: a 32-byte root and a schema"))
  let s = cast[ptr Shared](allocShared0(sizeof(Shared)))
  initLock(s.lock)
  copyMem(addr s.root[0], unsafeAddr rootBytes[0], 32)
  s.schema = cast[ptr UncheckedArray[uint8]](allocShared0(schema.len))
  copyMem(s.schema, unsafeAddr schema[0], schema.len)
  s.schemaLen = schema.len
  s.dir.put(dir)
  s.services = init.services
  s.all = "all" in words[2 .. ^1]
  s.leased.endCode.store(Pending)
  s.leased.callCode.store(Pending)
  s.leased.callChannel.store(NoChannel)
  for w in words[2 .. ^1]:
    if w.startsWith("remote:"):
      let bytes = unhex(w["remote:".len .. ^1]).valueOr:
        return err(failure(ecInvalidParams, "the endpoint: " & error))
      if bytes.len > 0:
        s.leased.endpoint = cast[ptr UncheckedArray[uint8]](allocShared0(bytes.len))
        copyMem(s.leased.endpoint, unsafeAddr bytes[0], bytes.len)
        s.leased.endpointLen = bytes.len
  s.set = newRouteSet(init.services).valueOr:
    deallocShared(s.schema)
    deallocShared(s)
    return err(error)
  if "noopen" notin words[2 .. ^1]:
    let r = s.open()
    if r.isErr:
      discard s.set.close(initFailed = true)
      deallocShared(s.schema)
      deallocShared(s)
      return err(r.error)
  ok(Watch(shared: s))

proc closeSet(s: ptr Shared) =
  if not s.setClosed.exchange(true):
    discard s.set.close()

proc destroyModule(m: Watch) =
  let s = m.shared
  if s.leased.hasCarried and not s.setClosed.load:
    discard s.leased.carried.unsubscribe()
  if not s.leased.remoteSet.isNil:
    if not s.leased.remote.isReleased:
      discard s.leased.remote.release()
    discard s.leased.remoteSet.close()
  s.closeSet()
  try:
    writeFile(text(s.dir) / "watch.counts", countsNote(s) & "\n" & $s.last.load & "\n")
  except IOError:
    discard # the test then finds no file
  if s.leased.endpoint != nil:
    deallocShared(s.leased.endpoint)
  deallocShared(s.schema)
  deallocShared(s)

proc answer(code: int, value = 0'u64, note = ""): WatchProbeResponse =
  WatchProbeResponse(code: uint32(code), value: value, note: note)

proc routeAt(s: ptr Shared, i: uint32): Result[RouteHandle, InvocationFailure] =
  if int(i) >= s.nRoutes or s.routes[i].isNil:
    return err(failure(ecInvalidParams, "no route " & $i))
  ok(s.routes[i])

proc prepared(
    s: ptr Shared, request: WatchProbeRequest, cancelFirst: bool
): Result[WatchProbeResponse, InvocationFailure] =
  ## Ops 3 and 16: a prepared `meter.read` in a slot of its own, submitted.
  let h = ?s.routeAt(request.route)
  var slot: int
  withLock s.lock:
    if s.nCalls >= MaxCalls:
      return err(failure(ecModule, "no call slot"))
    slot = s.nCalls
    s.calls[slot].owner = s
    s.calls[slot].code.store(Pending, moRelease)
    inc s.nCalls
  let user = cast[pointer](addr s.calls[slot])
  let c = h.prepareInvoke(
    MeterReadRequest(channel: request.channel), onRead, user, request.value
  )
  if c.isErr:
    s.calls[slot].code.store(codeOf(c))
    return ok(answer(codeOf(c), uint64(slot)))
  s.calls[slot].call = c.get
  s.set.adopt(c.get)
  if cancelFirst:
    c.get.cancel()
  c.get.submit()
  ok(answer(0, uint64(slot)))

proc leaseSet(s: ptr Shared): RouteSet =
  ## The set the lease is made from: the remote binding's once there is one.
  if s.leased.remoteSet.isNil: s.set else: s.leased.remoteSet

proc openLease(s: ptr Shared): Result[WatchProbeResponse, InvocationFailure] =
  let p = addr s.leased
  if p.endpoint != nil:
    p.remote = s.services.connectRemote(
      p.endpoint.toOpenArray(0, p.endpointLen - 1), ExpectedRcSchemaRoot
    ).valueOr:
      return ok(answer(ord(error.code), 0, error.message))
    p.remoteSet = ?newRouteSet(p.remote)
  let l = s.leaseSet.newLease(
    s.root,
    s.schema.toOpenArray(0, s.schemaLen - 1),
    onReplaced = onReplaced,
    onEnd = onLeaseEnd,
    user = s,
    clock = LeaseClock(wallMs: wallClock, monoMs: monoClock, user: s),
  )
  if l.isErr:
    return ok(answer(codeOf(l), 0, l.error.message.get("")))
  let first = l.get.handle()
  if first.isErr:
    return ok(answer(codeOf(first), 0, first.error.message.get("")))
  p.lease.store(l.get)
  ok(answer(0, l.get.expiresAt.get(0), l.get.routeId))

proc subscribeLeased(s: ptr Shared, how: uint32): int =
  ## Op 43. A second one ends the first.
  let p = addr s.leased
  var
    old: Subscription
    oldCarried: LeaseSubscription
    hadHook, hadCarried = false
  if how == 1:
    let sub =
      p.lease.load.subscribe(MeterChangedEvent, onLeasedHeard, onLeasedSubEnd, nil, s)
    if sub.isErr:
      return codeOf(sub)
    withLock s.lock:
      hadCarried = p.hasCarried
      oldCarried = p.carried
      hadHook = p.hasHookSub
      old = p.hookSub
      p.carried = sub.get
      p.hasCarried = true
      p.hasHookSub = false
      p.byHook = false
  else:
    let h = p.lease.load.handle().valueOr:
      return codeOf(error)
    let sub = h.subscribe(MeterChangedEvent, onHeard, onSubEnd, nil, s)
    if sub.isErr:
      return codeOf(sub)
    withLock s.lock:
      hadCarried = p.hasCarried
      oldCarried = p.carried
      hadHook = p.hasHookSub
      old = p.hookSub
      p.hookSub = sub.get
      p.hasHookSub = true
      p.hasCarried = false
      p.byHook = how == 2
  if hadHook:
    discard old.unsubscribe()
  if hadCarried:
    discard oldCarried.unsubscribe()

proc leaseOp(
    s: ptr Shared, request: WatchProbeRequest
): Result[WatchProbeResponse, InvocationFailure] =
  let p = addr s.leased
  if request.value > 0 and request.op notin [44'u32, 45]:
    p.now.store(request.value)
  if request.op == 40:
    return s.openLease()
  let l = p.lease.load
  if l.isNil:
    return err(failure(ecInvalidParams, "no lease"))
  let read = MeterReadRequest(channel: request.channel)
  case request.op
  of 41:
    let needsMs = uint64(request.slot)
    p.attempts.store(0)
    let h = l.handle(needsMs).valueOr:
      return ok(answer(codeOf(error), 0, l.routeId))
    p.attempts += 1
    var r = h.invoke(read)
    if r.isErr and retryIsSafe(r.error.code):
      let other = l.handleInstead(h, needsMs)
      if other.isOk:
        p.attempts += 1
        r = other.get.invoke(read)
    if r.isErr:
      return ok(answer(codeOf(r), 0, l.routeId))
    ok(answer(0, r.get.reading.value, l.routeId))
  of 42:
    let r = l.renewIfDue()
    ok(answer(codeOf(r), l.expiresAt.get(0), l.routeId))
  of 43:
    ok(answer(s.subscribeLeased(request.route)))
  of 44:
    ok(
      answer(
        0,
        l.expiresAt.get(0),
        "replaced=" & $p.replaced.load & " reopens=" & $p.reopens.load & " attempts=" &
          $p.attempts.load,
      )
    )
  of 45:
    let r = s.leaseSet.renewRoute(l.routeId)
    if r.isErr:
      return ok(answer(codeOf(r)))
    ok(answer(0, r.get.route.expires_at.get(0), r.get.route.route))
  of 46:
    let r = l.invoke(read)
    if r.isErr:
      return ok(answer(codeOf(r), 0, l.routeId))
    ok(answer(0, r.get.reading.value, l.routeId))
  of 49:
    case request.route
    of 0:
      discard l.close()
    of 1:
      s.closeSet()
    of 3:
      discard p.remote.release()
    else:
      discard
    ok(answer(0))
  of 51:
    let r = l.renewNow()
    ok(answer(codeOf(r), l.expiresAt.get(0), l.routeId))
  of 52:
    let left = l.leftMs
    if left.isNone:
      return ok(answer(ord(ecNotReady)))
    ok(answer(0, left.get))
  of 54:
    if request.slot == 0:
      return ok(answer(p.callCode.load, p.callValue.load))
    p.callCode.store(Pending)
    p.callChannel.store(request.channel)
    ok(answer(0))
  else:
    err(failure(ecInvalidParams, "no op " & $request.op))

proc probe(
    m: Watch, request: WatchProbeRequest
): Result[WatchProbeResponse, InvocationFailure] =
  let s = m.shared
  case request.op
  of 1:
    let r = s.open()
    if r.isErr:
      return ok(answer(codeOf(r.error), 0, r.error.message.get("")))
    var ids: seq[string]
    for o in r.get.routes:
      ids.add(o.record.route & (if o.handle.isOk: ""
        else: "!" & $codeOf(o.handle)))
    if r.get.partial:
      ids.add("partial")
    ok(answer(0, uint64(r.get.routes.len), ids.join(" ")))
  of 2:
    let h = ?s.routeAt(request.route)
    let count = (if request.value > 0: request.value else: 1'u64)
    var last: MeterReadResponse
    for _ in 0'u64 ..< count:
      let r = h.invoke(MeterReadRequest(channel: request.channel))
      if r.isErr:
        return ok(answer(codeOf(r), 0, r.error.message.get("")))
      last = r.get
    ok(answer(0, last.reading.value, last.label))
  of 3:
    s.prepared(request, cancelFirst = false)
  of 4:
    var n: int
    withLock s.lock:
      n = s.nCalls
    if int(request.slot) >= n:
      return err(failure(ecInvalidParams, "no slot"))
    s.calls[request.slot].call.cancel()
    ok(answer(0))
  of 5:
    var n: int
    withLock s.lock:
      n = s.nCalls
    if int(request.slot) >= n:
      return err(failure(ecInvalidParams, "no slot"))
    let r = s.set.release(s.calls[request.slot].call)
    ok(answer(codeOf(r)))
  of 6:
    let h = ?s.routeAt(request.route)
    let sub = h.subscribe(MeterChangedEvent, onHeard, onSubEnd, nil, s)
    if sub.isErr:
      return ok(answer(codeOf(sub)))
    var slot: int
    withLock s.lock:
      slot = s.nSubs
      s.subs[slot] = sub.get
      inc s.nSubs
    ok(answer(0, uint64(slot)))
  of 7:
    var n: int
    withLock s.lock:
      n = s.nSubs
    if int(request.slot) >= n:
      return err(failure(ecInvalidParams, "no subscription"))
    ok(answer(codeOf(s.subs[request.slot].unsubscribe())))
  of 8:
    s.held.store(true)
    ok(answer(0))
  of 9:
    s.held.store(false)
    ok(answer(0))
  of 10:
    if int(request.route) >= s.nRoutes:
      return err(failure(ecInvalidParams, "no route"))
    let r = s.set.closeRoute(text(s.routeIds[request.route]))
    ok(answer(codeOf(r)))
  of 11:
    if int(request.route) >= s.nRoutes:
      return err(failure(ecInvalidParams, "no route"))
    let r = s.set.renewRoute(text(s.routeIds[request.route]))
    ok(answer(codeOf(r), 0, (if r.isOk: r.get.route.route else: "")))
  of 12:
    s.reported.store(0)
    let c = s.set.prepareRc(
      "report_failure",
      LogosNSRuntimeControlReportFailureRequest(
        reason: Opt.some("watch-" & $request.value)
      ),
      LogosNSRuntimeControlReportFailureResponse,
      onReport,
      s,
    )
    if c.isErr:
      return ok(answer(codeOf(c)))
    c.get.submit()
    while s.reported.load == 0:
      sleep(1)
    let code = s.reported.load - 1
    discard s.set.release(c.get)
    ok(answer(code))
  of 13:
    ok(answer(0, s.last.load, countsNote(s)))
  of 14:
    var n: int
    withLock s.lock:
      n = s.nCalls
    if int(request.slot) >= n:
      return err(failure(ecInvalidParams, "no slot"))
    let c = addr s.calls[request.slot]
    let code = c.code.load(moAcquire)
    if code == Pending:
      return ok(answer(Pending))
    ok(answer(code, c.value.load, text(c.label)))
  of 15:
    let h = ?s.routeAt(request.route)
    s.routes[request.route] = nil
    ok(answer(codeOf(s.set.release(h))))
  of 16:
    s.prepared(request, cancelFirst = true)
  of 40 .. 46, 49, 51, 52, 54:
    s.leaseOp(request)
  of 48:
    s.leased.monotonic.store(request.value)
    ok(answer(0))
  of 50:
    ok(
      answer(
        s.leased.endCode.load,
        s.leased.endRuns.load,
        "subends=" & $s.leased.subEndsAtEnd.load,
      )
    )
  else:
    err(failure(ecInvalidParams, "no op " & $request.op))

exportWatchModule(Watch)
