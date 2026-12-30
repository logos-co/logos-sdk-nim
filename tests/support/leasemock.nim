## Test support for the route lease (`test_kit_lease*`): a Runtime Control binding on a
## clock that the test moves, the route handles it makes, and prepared calls that the test
## completes, or that complete by themselves.
##
## A route ends at its `expires_at`, after which a renewal is refused NOT_AUTHORISED [SPEC
## RUNTIME l.3332]; a closed one is refused NOT_READY. Each `materialize_route` makes a
## handle of its own, which answers `meter.read` with its own number, so a test sees which
## handle served a call.
##
## Everything lives in shared memory with `nimcall` hooks: the mock runs on any thread, also
## under refc.

{.push raises: [], gcsafe.}

import std/[atomics, exitprocs, locks, os, strutils]
import results
import logos_sdk_common/abi/[cstatus, types]
import logos_sdk_common/base/entrymarks
import logos_sdk_common/contracts/rc_types
import logos_sdk_common/iface/outcome
import logos_sdk/codegen/kitrt
import logos_sdk/testing/generated/meter_module_types

export atomics, results, types, outcome

const
  T0* = 1_767_225_600_000'u64 ## 2026-01-01, Unix ms
  Validity* = 60_000'u64
  MaxHandles = 512
  MaxRoutes = 512
  MaxCalls = 1024
  Schema* = [0xa0'u8]

type
  Session* = enum
    seNone ## the renewed route only
    seContinued ## the session goes on, until the route's new end
    seNotContinued ## with a descriptor: one new handle (R2)
    seUnconfirmed

  MockSub = object
    id: LogosSubscriptionId
    handler: LogosEventHandler
    user: pointer

  MockHandle* = object
    rc: ptr MockRc
    index*: int
    route*: int
    code*: Atomic[int32] ## what its calls answer
    subscribeCode*, unsubscribeCode*: Atomic[int32]
    calls*, releases*, unsubscribes*: Atomic[int]
    lateUses*: Atomic[int] ## operations after its release
    lock: Lock
    endFn: LogosRouteEndHandler
    endUser: pointer
    subEndFn: LogosSubscriptionEndHandler
    subEndUser: pointer
    subs: array[16, MockSub]
    lastSub: LogosSubscriptionId

  MockCall* = object
    rc*: ptr MockRc
    handle*: ptr MockHandle ## nil: a Runtime Control call
    name: array[32, char]
    params: ptr UncheckedArray[uint8]
    paramsLen: int
    complete: LogosAsyncCompleteFn
    user: pointer
    submitted*, cancelled*, released*, completed*: Atomic[bool]

  MockHook* = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].}

  MockRc* = object
    binding*: LogosRuntimeControlBinding
    vtable: LogosRuntimeControlVtable
    lock: Lock
    publishing: Lock
      ## while an event goes to the subscriptions there are: none of them ends meanwhile
    publisher: Atomic[int] ## the thread that holds it, 0: none
    depth: int ## how often
    wall*, mono*: Atomic[uint64] ## the monotonic clock is `mono` before `wall - T0`
    validity*: Atomic[uint64] ## 0: routes without `expires_at`
    session*: Atomic[Session]
    establishCode*, renewCode*, materializeCode*: Atomic[int32]
    subscribeCode*: Atomic[int32] ## of every handle
    subscribes*: Atomic[int] ## how often one was asked for, on any handle
    establishes*, renews*, closes*, materializing*, releases*, connects*: Atomic[int]
    manual*: Atomic[bool]
      ## prepared Runtime Control calls wait for `finish`; else they complete in `submit`
    hookFn: Atomic[pointer]
      ## `hook`
      ## before a call is answered (its name), a handle made ("materialize"), a route's
      ## call answered ("route"), a subscription ended by its consumer ("unsubscribe"), a
      ## handle released ("route release"), and the binding released ("release"); after a
      ## subscription is made ("subscribe")
    hookUser*: pointer
    sent*: Atomic[int] ## for a test that publishes
    late*: Atomic[int] ## operations after the binding's release
    keys: array[MaxRoutes, array[132, char]] ## of each `establish_route`
    expiry: array[MaxRoutes, uint64] ## by route number, from 1
    closed*, revoked*: array[MaxRoutes, Atomic[bool]]
    routes*: Atomic[int]
    revision: uint64
    handles*: array[MaxHandles, MockHandle]
    made*: Atomic[int]
    calls*: array[MaxCalls, MockCall]
    prepared*: Atomic[int]
    peer*: ptr MockRc ## what `connect_remote` gives a binding to

# Memory that lives until the program ends --------------------------------------------------

type
  KeptHead = object
    next: ptr KeptHead

  Kept[T] = object
    head: KeptHead
    it: T

var kept: Atomic[ptr KeptHead]

proc keepBlock(size: int): ptr KeptHead =
  result = cast[ptr KeptHead](allocShared0(size))
  result.next = kept.load
  while not kept.compareExchangeWeak(result.next, result):
    discard

proc keep*(T: typedesc): ptr T =
  ## A zeroed `T` in shared memory that lives until the program ends: a late callback
  ## finds it. It is freed then, so what the kit forgot behind it is seen as a leak.
  addr cast[ptr Kept[T]](keepBlock(sizeof(Kept[T]))).it

proc keepBytes(p: ptr UncheckedArray[uint8], n: int): ptr UncheckedArray[uint8] =
  ## A copy of `n` bytes that lives as long.
  result = cast[ptr UncheckedArray[uint8]](addr cast[ptr Kept[uint8]](keepBlock(
    sizeof(Kept[uint8]) + n
  )).it)
  if n > 0:
    copyMem(result, p, n)

addExitProc(
  proc() {.noconv.} =
    var k = kept.exchange(nil)
    while k != nil:
      let next = k.next
      deallocShared(k)
      k = next
)

proc `hook=`*(rc: ptr MockRc, fn: MockHook) =
  ## Also while threads use the mock. `hookUser` goes before it.
  rc.hookFn.store(cast[pointer](fn))

proc callHook(rc: ptr MockRc, what: string) =
  let fn = cast[MockHook](rc.hookFn.load)
  if fn != nil:
    fn(rc, what)

func hex(route: int): string =
  "route-" & $route

func numberOf(route: string): int =
  try:
    parseInt(route["route-".len .. ^1])
  except ValueError:
    0

proc now*(rc: ptr MockRc): uint64 =
  rc.wall.load

proc beginPublish(rc: ptr MockRc) =
  if rc.publisher.load != getThreadId():
    acquire(rc.publishing)
    rc.publisher.store(getThreadId())
  inc rc.depth

proc endPublish(rc: ptr MockRc) =
  dec rc.depth
  if rc.depth == 0:
    rc.publisher.store(0)
    release(rc.publishing)

proc fail(code: int32): LogosResult =
  LogosResult(code: CErrorCode(code))

proc give(
    bytes: openArray[byte],
    outResponse: ptr ptr UncheckedArray[uint8],
    outLen: ptr csize_t,
) =
  let p = cast[ptr UncheckedArray[uint8]](allocShared(max(bytes.len, 1)))
  for i, b in bytes:
    p[i] = b
  outResponse[] = p
  outLen[] = csize_t(bytes.len)

proc bytesAt(p: ptr UncheckedArray[uint8], n: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = p[i]

# The Runtime's answers ------------------------------------------------------------------

proc record(
    rc: ptr MockRc, route: int, descriptor = false
): LogosNSRuntimeControlRouteRecord =
  result = LogosNSRuntimeControlRouteRecord(
    route: hex(route),
    consumer: LogosNSRuntimeConsumerReference(
      kind: LogosNSRuntimeConsumerReferenceKind.logos_NS_runtime_Module_instance_address,
      arm_logos_NS_runtime_Module_instance_address: LogosNSRuntimeModuleInstanceAddress(
        runtime_instance_id: "rt", module_instance_id: "consumer"
      ),
    ),
    target_provider: LogosNSRuntimeModuleProviderAddress(
      runtime_instance_id: Opt.some("rt"), provider: "meter"
    ),
    module: "meter_module",
    state:
      LogosNSRuntimeControlRouteState(kind: LogosNSRuntimeControlRouteStateKind.Ready),
  )
  if rc.expiry[route] > 0:
    result.expires_at = Opt.some(rc.expiry[route])
  if descriptor:
    result.invocation = Opt.some(
      LogosNSRuntimeControlInvocationDescriptor(
        kind: LogosNSRuntimeControlInvocationDescriptorKind.Case0,
        arm_0: LogosNSRuntimeControlInvocationDescriptorAR0Map(
          path: "/x", ticket: newSeq[byte](32)
        ),
      )
    )

proc renewed(rc: ptr MockRc, route: int): LogosNSRuntimeControlRenewRouteResponse =
  let s = rc.session.load
  result = LogosNSRuntimeControlRenewRouteResponse(
    route: rc.record(route, descriptor = s == seNotContinued)
  )
  case s
  of seNone:
    discard
  of seContinued:
    inc rc.revision
    result.session = Opt.some(
      LogosNSRuntimeControlRenewalSessionOutcome(
        kind:
          LogosNSRuntimeControlRenewalSessionOutcomeKind.logos_NS_runtime_control_Renewal_session_continued,
        arm_logos_NS_runtime_control_Renewal_session_continued: LogosNSRuntimeControlRenewalSessionContinued(
          revision: rc.revision,
          expires_at: rc.expiry[route],
          valid_for_ms: rc.expiry[route] - rc.now,
        ),
      )
    )
  of seNotContinued:
    result.session = Opt.some(
      LogosNSRuntimeControlRenewalSessionOutcome(
        kind:
          LogosNSRuntimeControlRenewalSessionOutcomeKind.logos_NS_runtime_control_Renewal_session_not_continued
      )
    )
  of seUnconfirmed:
    result.session = Opt.some(
      LogosNSRuntimeControlRenewalSessionOutcome(
        kind:
          LogosNSRuntimeControlRenewalSessionOutcomeKind.logos_NS_runtime_control_Renewal_session_unconfirmed
      )
    )

proc answer(rc: ptr MockRc, name: string, params: openArray[byte]): (int32, seq[byte]) =
  ## The answer to a Runtime Control call now.
  rc.callHook(name)
  acquire(rc.lock)
  defer:
    release(rc.lock)
  const bad = int32(ord(ecInvalidParams))
  case name
  of "establish_route":
    let req = LogosNSRuntimeControlEstablishRouteRequest.decode(params).valueOr:
      return (bad, @[])
    let n = rc.establishes.fetchAdd(1)
    for i in 0 ..< min(req.request_key.len, 131):
      rc.keys[n][i] = req.request_key[i]
    if rc.establishCode.load != 0:
      return (rc.establishCode.load, @[])
    let route = rc.routes.fetchAdd(1) + 1
    if rc.validity.load > 0:
      rc.expiry[route] = rc.now + rc.validity.load
    (
      0'i32,
      encode(LogosNSRuntimeControlEstablishRouteResponse(routes: @[rc.record(route)]))
        .valueOr(@[]),
    )
  of "renew_route":
    let req = LogosNSRuntimeControlRenewRouteRequest.decode(params).valueOr:
      return (bad, @[])
    rc.renews += 1
    let route = numberOf(req.route)
    if rc.renewCode.load != 0:
      return (rc.renewCode.load, @[])
    if rc.revoked[route].load or (rc.expiry[route] > 0 and rc.now >= rc.expiry[route]):
      return (int32(ord(ecNotAuthorised)), @[])
    if rc.closed[route].load:
      return (int32(ord(ecNotReady)), @[])
    if rc.validity.load > 0:
      rc.expiry[route] = rc.now + rc.validity.load
    (0'i32, encode(rc.renewed(route)).valueOr(@[]))
  of "close_route":
    let req = LogosNSRuntimeControlCloseRouteRequest.decode(params).valueOr:
      return (bad, @[])
    rc.closes += 1
    rc.closed[numberOf(req.route)].store(true)
    (
      0'i32,
      encode(
        LogosNSRuntimeControlCloseRouteResponse(
          route: req.route,
          state: LogosNSRuntimeControlRouteState(
            kind: LogosNSRuntimeControlRouteStateKind.Closed
          ),
        )
      )
        .valueOr(@[]),
    )
  else:
    (int32(ord(ecMethodNotFound)), @[])

# Prepared calls -------------------------------------------------------------------------

proc nameOf*(c: ptr MockCall): string =
  for ch in c.name:
    if ch == '\0':
      break
    result.add ch

proc release(state: pointer) {.cdecl, gcsafe, raises: [].} =
  deallocShared(state)

proc readAnswer(h: ptr MockHandle): seq[byte] =
  encode(MeterReadResponse(label: "m", reading: MeterReading(value: uint64(h.index))))
    .valueOr(@[])

proc finish*(c: ptr MockCall, code = high(int32)) {.raises: [], gcsafe.} =
  ## Completes the call on this thread, answered now, or with `code`.
  if c.completed.exchange(true):
    return
  kitEnter()
  var (status, bytes) =
    if code != high(int32):
      (code, newSeq[byte]())
    elif c.handle != nil:
      let own = c.handle.code.load
      (own, (if own == 0: c.handle.readAnswer else: @[]))
    else:
      c.rc.answer(c.nameOf, c.params.bytesAt(c.paramsLen))
  var
    buffer: ptr UncheckedArray[uint8]
    n: csize_t
    owner: LogosResponseOwner
  if status == 0:
    give(bytes, addr buffer, addr n)
    owner = LogosResponseOwner(state: buffer, release: release)
  c.complete(c.user, fail(status), buffer, n, owner)

proc failOnC*(
    c: ptr MockCall, code: ErrorCode, text: cstring
) {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "C strings and atomics only".} =
  ## Fails the call with `text` as a Runtime in C does: nothing here registers the thread
  ## with a Nim runtime, so the kit's callback may be the first that does.
  if not c.completed.exchange(true):
    c.complete(
      c.user,
      LogosResult(code: CErrorCode(ord(code)), message: text),
      nil,
      0,
      LogosResponseOwner(),
    )

proc callSubmit(call: ptr LogosAsyncCall) {.cdecl, gcsafe, raises: [].} =
  let c = cast[ptr MockCall](call.state)
  c.submitted.store(true)
  if not c.rc.manual.load:
    c.finish()

proc callCancel(call: ptr LogosAsyncCall) {.cdecl, gcsafe, raises: [].} =
  let c = cast[ptr MockCall](call.state)
  c.cancelled.store(true)
  if c.submitted.load:
    c.finish(int32(ord(ecCancelled)))

proc callRelease(call: ptr LogosAsyncCall) {.cdecl, gcsafe, raises: [].} =
  cast[ptr MockCall](call.state).released.store(true)

var callVtable = LogosAsyncCallVtable(
  abiVersion: AsyncCallAbiVersion,
  structSize: csize_t(sizeof(LogosAsyncCallVtable)),
  submit: callSubmit,
  cancel: callCancel,
  release: callRelease,
)

proc prepare(
    rc: ptr MockRc,
    h: ptr MockHandle,
    name: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
) =
  let c = addr rc.calls[rc.prepared.load]
  c.rc = rc
  c.handle = h
  let text = $name
  for i in 0 ..< min(text.len, 31):
    c.name[i] = text[i]
  c.params = keepBytes(params, int(paramsLen))
  c.paramsLen = int(paramsLen)
  c.complete = callbacks.complete
  c.user = callbacks.userData
  {.cast(gcsafe).}:
    outCall[] = LogosAsyncCall(vtable: addr callVtable, state: c)
  rc.prepared += 1

proc preparedOf*(rc: ptr MockRc, name: string): int =
  for i in 0 ..< rc.prepared.load:
    if rc.calls[i].addr.nameOf == name:
      inc result

proc pending*(rc: ptr MockRc, name: string): ptr MockCall =
  ## The oldest call of `name` that was submitted and has not completed; nil: none.
  for i in 0 ..< rc.prepared.load:
    let c = addr rc.calls[i]
    if c.submitted.load and not c.completed.load and c.nameOf == name:
      return c

# Route handles --------------------------------------------------------------------------

proc handleOf(r: ptr LogosRouteHandle): ptr MockHandle =
  result = cast[ptr MockHandle](r.state)
  if result.releases.load > 0:
    result.lateUses += 1

proc routeCall(
    route: ptr LogosRouteHandle,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    outResponse: ptr ptr UncheckedArray[uint8],
    outResponseLen: ptr csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let h = handleOf(route)
  h.calls += 1
  h.rc.callHook("route")
  let code = h.code.load
  if code != 0:
    return fail(code)
  give(h.readAnswer, outResponse, outResponseLen)
  LogosResult()

proc routeReleaseResponse(
    route: ptr LogosRouteHandle, response: ptr UncheckedArray[uint8], len: csize_t
) {.cdecl, gcsafe, raises: [].} =
  deallocShared(response)

proc routeSubscribe(
    route: ptr LogosRouteHandle,
    event: cstring,
    handler: LogosEventHandler,
    user: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let h = handleOf(route)
  h.rc.subscribes += 1
  for code in [h.subscribeCode.load, h.rc.subscribeCode.load]:
    if code != 0:
      return fail(code)
  acquire(h.lock)
  inc h.lastSub
  outId[] = h.lastSub
  for s in h.subs.mitems:
    if s.id == 0:
      s = MockSub(id: h.lastSub, handler: handler, user: user)
      break
  release(h.lock)
  h.rc.callHook("subscribe")
  LogosResult()

proc routeUnsubscribe(
    route: ptr LogosRouteHandle, id: LogosSubscriptionId
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let h = handleOf(route)
  h.unsubscribes += 1
  h.rc.callHook("unsubscribe")
  if h.unsubscribeCode.load != 0:
    return fail(h.unsubscribeCode.load)
  h.rc.beginPublish()
  acquire(h.lock)
  for s in h.subs.mitems:
    if s.id == id:
      s = MockSub()
  release(h.lock)
  h.rc.endPublish()
  LogosResult()

proc routeRelease(route: ptr LogosRouteHandle) {.cdecl, gcsafe, raises: [].} =
  let h = cast[ptr MockHandle](route.state)
  if h.rc.releases.load > 0:
    h.rc.late += 1
  h.rc.callHook("route release")
  # Its subscriptions end with it, and it waits for the events under way [SPEC INTERFACE
  # l.1434].
  h.rc.beginPublish()
  acquire(h.lock)
  for s in h.subs.mitems:
    s = MockSub()
  release(h.lock)
  h.rc.endPublish()
  h.releases += 1

proc routePrepare(
    route: ptr LogosRouteHandle,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    options: ptr LogosAsyncOptions,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let h = handleOf(route)
  acquire(h.rc.lock)
  h.rc.prepare(h, `method`, params, paramsLen, callbacks, outCall)
  release(h.rc.lock)
  LogosResult()

proc routeObserveEnd(
    route: ptr LogosRouteHandle, handler: LogosRouteEndHandler, user: pointer
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let h = handleOf(route)
  h.endFn = handler
  h.endUser = user
  LogosResult()

proc routeObserveSubEnd(
    route: ptr LogosRouteHandle, handler: LogosSubscriptionEndHandler, user: pointer
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let h = handleOf(route)
  h.subEndFn = handler
  h.subEndUser = user
  LogosResult()

var routeVtable = LogosRouteVtable(
  abiVersion: RouteVtableAbiVersion,
  structSize: csize_t(sizeof(LogosRouteVtable)),
  call: routeCall,
  releaseResponse: routeReleaseResponse,
  subscribe: routeSubscribe,
  unsubscribe: routeUnsubscribe,
  release: routeRelease,
  prepareCall: routePrepare,
  observeEnd: routeObserveEnd,
  observeSubscriptionEnd: routeObserveSubEnd,
)

proc subscriptions*(h: ptr MockHandle): int =
  acquire(h.lock)
  for s in h.subs:
    if s.id != 0:
      inc result
  release(h.lock)

proc deliver*(h: ptr MockHandle, value: uint64, valid = true) =
  ## An event to each subscription, on this thread, as the binding delivers one.
  kitEnter()
  let bytes =
    if valid:
      encode(MeterChangedEvent(value: value)).valueOr(@[])
    else:
      @[0xff'u8]
  acquire(h.lock)
  let subs = h.subs
  release(h.lock)
  for s in subs:
    if s.id != 0:
      s.handler(
        "meter.changed_event",
        cast[ptr UncheckedArray[uint8]](unsafeAddr bytes[0]),
        csize_t(bytes.len),
        s.user,
      )

proc publish*(rc: ptr MockRc, value: uint64) =
  ## An event of the provider, to each subscription there is on any handle.
  rc.beginPublish()
  for i in 0 ..< rc.made.load:
    rc.handles[i].addr.deliver(value)
  rc.endPublish()

proc endHandle*(h: ptr MockHandle, reason: ErrorCode) =
  ## The handle's end, its own only [SPEC INTERFACE l.1477]: its subscriptions hear
  ## nothing more.
  kitEnter()
  acquire(h.lock)
  for s in h.subs.mitems:
    s = MockSub()
  release(h.lock)
  h.endFn(CErrorCode(ord(reason)), h.endUser)

proc endSubscriptions*(h: ptr MockHandle, reason: ErrorCode) =
  ## Each subscription's own end. The handle's release waits for the callback, whose
  ## state is valid only until then [SPEC INTERFACE l.1472], as the core's does (G225).
  kitEnter()
  h.rc.beginPublish()
  acquire(h.lock)
  let subs = h.subs
  for s in h.subs.mitems:
    s = MockSub()
  release(h.lock)
  for s in subs:
    if s.id != 0:
      h.subEndFn(s.id, CErrorCode(ord(reason)), h.subEndUser)
  h.rc.endPublish()

proc endAdmission*(rc: ptr MockRc) =
  ## [ROUTE-LEASE R11] The Runtime ends the admission: its routes are revoked, their
  ## handles end, and a renewal and an open are refused.
  for n in 1 .. rc.routes.load:
    rc.revoked[n].store(true)
  rc.establishCode.store(int32(ord(ecNotAuthorised)))
  for k in 0 ..< rc.made.load:
    if rc.handles[k].releases.load == 0:
      endHandle(addr rc.handles[k], ecNotAuthorised)

# The Runtime Control binding --------------------------------------------------------------

proc rcOf(b: ptr LogosRuntimeControlBinding): ptr MockRc =
  result = cast[ptr MockRc](b.state)
  if result.releases.load > 0:
    result.late += 1

proc rcCall(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    outResponse: ptr ptr UncheckedArray[uint8],
    outResponseLen: ptr csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let (code, bytes) = rcOf(binding).answer($`method`, params.bytesAt(int(paramsLen)))
  if code != 0:
    return fail(code)
  give(bytes, outResponse, outResponseLen)
  LogosResult()

proc rcReleaseResponse(
    binding: ptr LogosRuntimeControlBinding,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
) {.cdecl, gcsafe, raises: [].} =
  deallocShared(response)

proc rcSubscribe(
    binding: ptr LogosRuntimeControlBinding,
    event: cstring,
    handler: LogosEventHandler,
    user: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  fail(int32(ord(ecNotReady)))

proc rcUnsubscribe(
    binding: ptr LogosRuntimeControlBinding, id: LogosSubscriptionId
): LogosResult {.cdecl, gcsafe, raises: [].} =
  LogosResult()

proc rcMaterialize(
    binding: ptr LogosRuntimeControlBinding,
    routeId: cstring,
    root: ptr ContractRoot,
    schema: ptr UncheckedArray[uint8],
    schemaLen: csize_t,
    outRoute: ptr LogosRouteHandle,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let rc = rcOf(binding)
  rc.materializing += 1
  rc.callHook("materialize")
  if rc.materializeCode.load != 0:
    return fail(rc.materializeCode.load)
  acquire(rc.lock)
  let i = rc.made.load
  let h = addr rc.handles[i]
  h.rc = rc
  h.index = i
  h.route = numberOf($routeId)
  initLock(h.lock)
  rc.made.store(i + 1)
  release(rc.lock)
  {.cast(gcsafe).}:
    outRoute[] = LogosRouteHandle(vtable: addr routeVtable, state: h)
  LogosResult()

proc rcConnectRemote(
    binding: ptr LogosRuntimeControlBinding,
    endpoint: ptr UncheckedArray[uint8],
    endpointLen: csize_t,
    root: ptr ContractRoot,
    outBinding: ptr LogosRuntimeControlBinding,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let rc = rcOf(binding)
  rc.connects += 1
  if rc.peer == nil:
    return fail(int32(ord(ecNotReady)))
  outBinding[] = rc.peer.binding
  LogosResult()

proc rcRelease(binding: ptr LogosRuntimeControlBinding) {.cdecl, gcsafe, raises: [].} =
  let rc = cast[ptr MockRc](binding.state)
  rc.callHook("release")
  rc.releases += 1

proc rcPrepare(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    options: ptr LogosAsyncOptions,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  let rc = rcOf(binding)
  acquire(rc.lock)
  rc.prepare(nil, `method`, params, paramsLen, callbacks, outCall)
  release(rc.lock)
  LogosResult()

proc rcObserveEnd(
    binding: ptr LogosRuntimeControlBinding,
    handler: LogosSubscriptionEndHandler,
    user: pointer,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  LogosResult()

proc newMock*(): ptr MockRc =
  ## A mock of its own.
  result = keep(MockRc)
  initLock(result.lock)
  initLock(result.publishing)
  result.wall.store(T0)
  result.validity.store(Validity)
  result.vtable = LogosRuntimeControlVtable(
    abiVersion: RuntimeControlVtableAbiVersion,
    structSize: csize_t(sizeof(LogosRuntimeControlVtable)),
    schemaRoot: rcSchema().root,
    call: rcCall,
    releaseResponse: rcReleaseResponse,
    subscribe: rcSubscribe,
    unsubscribe: rcUnsubscribe,
    materializeRoute: rcMaterialize,
    connectRemote: rcConnectRemote,
    release: rcRelease,
    prepareCall: rcPrepare,
    observeSubscriptionEnd: rcObserveEnd,
  )
  result.binding = LogosRuntimeControlBinding(vtable: addr result.vtable, state: result)

proc keyAt*(rc: ptr MockRc, i: int): string =
  ## The request key of the open `i`.
  for ch in rc.keys[i]:
    if ch == '\0':
      break
    result.add ch

proc last*(rc: ptr MockRc): ptr MockHandle =
  addr rc.handles[rc.made.load - 1]

proc advance*(rc: ptr MockRc, ms: uint64) =
  rc.wall += ms

proc mockClock*(user: pointer): uint64 {.nimcall, gcsafe, raises: [].} =
  cast[ptr MockRc](user).wall.load

proc mockMono*(user: pointer): uint64 {.nimcall, gcsafe, raises: [].} =
  let rc = cast[ptr MockRc](user)
  rc.mono.load + (rc.wall.load - T0)

proc eventually*(done: proc(): bool {.gcsafe, raises: [].}, ms = 5_000): bool =
  for _ in 0 ..< ms div 2:
    if done():
      return true
    sleep(2)
  done()

{.pop.}
