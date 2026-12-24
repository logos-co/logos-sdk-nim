## A route lease on a confined module's thread (logos-sdk-common docs/ROUTE-LEASE.md R8;
## DECISIONS G1404): the stand-in's consumer `watch_module` written against its confined
## kit with `_MODULE_async_api` (`tests/generated/confined/`), for `lcn-conform consumer
## --lease-confined` (`test_conform_kit`).
##
## `probe` runs on the module thread, where nothing may block, so the lease renews and
## opens there through prepared calls. By `op`, each at the time `value` (Unix ms, the
## stage's clock; 0 keeps the last):
## - 40 opens the lease with `renewNowAsync` (`value` its `expires_at`, `note` its route);
## - 41 reads `channel` with `invokeAsync` and a deadline of `slot` ms (0: none); 53 with
##   the blocking `invoke`, which that thread refuses (R7);
## - 13 answers what 43's subscription heard (`value` the last; `note` `heard N | subends
##   CODE:N …`); 43 subscribes to `meter.changed_event` through the lease (R6);
## - 44 answers `replaced=N reopens=N attempts=N`, `value` its `expiresAt`;
## - 47 asks the plain form once for a handle with `slot` ms left;
## - 49 closes, without waiting, the lease (`route` 0) or its set (1); with 2 nothing, and
##   neither does the module's destroy: what is left is the kit's;
## - 51 is `renewNowAsync`; 52 `leftMs`.

{.used.}
import std/[atomics, os, strutils]
import ../generated/confined/watch_module_kit
import logos_sdk/testing/generated/meter_module_calls
import logos_sdk/kit/confinedlease

type
  Now = object ## The lease reads its clock on its helper thread too.
    wall: Atomic[uint64]

  Watch = ref object ## The module thread's alone, but for `now`.
    set: RouteSet
    root: ContractRoot
    schema: seq[byte]
    lease: RouteLease
    now: ptr Now
    heard, last: uint64
    subEnds: array[16, int]
    replaced, reopens, attempts: int
    leaveOpen, closed: bool

func codeOf[T](r: Result[T, InvocationFailure]): int =
  if r.isOk:
    0
  else:
    ord(r.error.code)

proc answer(code: int, value = 0'u64, note = ""): WatchProbeResponse =
  WatchProbeResponse(code: uint32(code), value: value, note: note)

proc clock(user: pointer): uint64 {.nimcall, gcsafe, raises: [].} =
  cast[ptr Now](user).wall.load

proc onReplaced(
    old, new: RouteHandle, reopened: bool, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let m = cast[Watch](user)
  inc m.replaced
  if reopened:
    inc m.reopens

proc onHeard(ev: MeterChangedEvent, user: pointer) {.nimcall, gcsafe, raises: [].} =
  let m = cast[Watch](user)
  inc m.heard
  m.last = ev.value

proc onSubEnd(
    sub: LeaseSubscription, reason: ErrorCode, user: pointer
) {.nimcall, gcsafe, raises: [].} =
  inc cast[Watch](user).subEnds[min(ord(reason), 15)]

proc unhex(s: string): seq[byte] =
  try:
    let raw = parseHexStr(s.strip)
    @(raw.toOpenArrayByte(0, raw.high))
  except ValueError:
    @[]

proc initModule(_: type Watch, init: ModuleInit): Result[Watch, InvocationFailure] =
  let words =
    try:
      readFile(init.stateDir.get("") / "watch.cmd").splitLines()
    except IOError as e:
      return err(failure(ecInvalidParams, "watch.cmd: " & e.msg))
  if words.len < 2:
    return err(failure(ecInvalidParams, "watch.cmd: a root and a schema"))
  let root = unhex(words[0])
  let m = Watch(schema: unhex(words[1]))
  if root.len != 32 or m.schema.len == 0:
    return err(failure(ecInvalidParams, "watch.cmd: a 32-byte root and a schema"))
  for i, b in root:
    m.root[i] = b
  m.set = ?newRouteSet(init.services)
  m.now = cast[ptr Now](allocShared0(sizeof(Now)))
  ok(m)

proc destroyModule(m: Watch) =
  if m.leaveOpen:
    return # `now` too: the kit closes the lease after this
  if not m.closed:
    discard m.set.close()
  deallocShared(m.now)

proc openLease(
    m: Watch
): Future[Result[WatchProbeResponse, InvocationFailure]] {.async: (raises: []).} =
  let l = m.set.newLease(
    m.root,
    m.schema,
    onReplaced = onReplaced,
    user = cast[pointer](m),
    clock = LeaseClock(wallMs: clock, user: m.now),
  )
  if l.isErr:
    return Result[WatchProbeResponse, InvocationFailure].ok(answer(codeOf(l)))
  m.lease = l.get
  let first =
    try:
      await m.lease.renewIfDueAsync()
    except CancelledError:
      Result[void, InvocationFailure].err(
        failure(ecCancelled, "the probe was cancelled")
      )
  Result[WatchProbeResponse, InvocationFailure].ok(
    answer(codeOf(first), m.lease.expiresAt.get(0), m.lease.routeId)
  )

proc probe(
    m: Watch, request: WatchProbeRequest, inv: Invocation
): Future[Result[WatchProbeResponse, InvocationFailure]] {.async: (raises: []).} =
  type R = Result[WatchProbeResponse, InvocationFailure]
  if request.value > 0 and request.op != 44:
    m.now.wall.store(request.value)
  if request.op == 40:
    return await m.openLease()
  if request.op == 13:
    var note = "heard " & $m.heard & " | subends"
    for i, n in m.subEnds:
      if n > 0:
        note.add(" " & $i & ":" & $n)
    return R.ok(answer(0, m.last, note))
  if m.lease.isNil:
    return R.err(failure(ecInvalidParams, "no lease"))
  let l = m.lease
  let read = MeterReadRequest(channel: request.channel)
  case request.op
  of 41, 53:
    m.attempts = 1
    let r =
      if request.op == 53:
        l.invoke(read)
      else:
        try:
          await l.invokeAsync(read, uint64(request.slot))
        except CancelledError:
          Result[MeterReadResponse, InvocationFailure].err(
            failure(ecCancelled, "the probe was cancelled")
          )
    if r.isErr:
      R.ok(answer(codeOf(r), 0, l.routeId))
    else:
      R.ok(answer(0, r.get.reading.value, l.routeId))
  of 43:
    R.ok(
      answer(
        codeOf(l.subscribe(MeterChangedEvent, onHeard, onSubEnd, nil, cast[pointer](m)))
      )
    )
  of 44:
    R.ok(
      answer(
        0,
        l.expiresAt.get(0),
        "replaced=" & $m.replaced & " reopens=" & $m.reopens & " attempts=" & $m.attempts,
      )
    )
  of 47:
    let h = l.handle(uint64(request.slot))
    if h.isErr:
      R.ok(answer(codeOf(h)))
    else:
      R.ok(answer(0, l.expiresAt.get(0), l.routeId))
  of 49:
    case request.route
    of 0:
      discard l.close()
    of 1:
      m.closed = true
      discard m.set.close()
    else:
      m.leaveOpen = true
    R.ok(answer(0))
  of 51:
    let r =
      try:
        await l.renewNowAsync()
      except CancelledError:
        Result[void, InvocationFailure].err(
          failure(ecCancelled, "the probe was cancelled")
        )
    R.ok(answer(codeOf(r), l.expiresAt.get(0), l.routeId))
  of 52:
    let left = l.leftMs
    if left.isNone:
      R.ok(answer(ord(ecNotReady)))
    else:
      R.ok(answer(0, left.get))
  else:
    R.err(failure(ecInvalidParams, "no op " & $request.op))

exportWatchModule(Watch)
