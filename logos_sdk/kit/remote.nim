## A module's bindings to other Runtimes, for Nim modules [IMPL] (INTERFACE §5.2
## l.3871-3899; RUNTIME l.224-230; Tier 5 step 5-7a-4, S1).
##
## `connectRemote(services, endpoint, root)` acquires, through the instance's
## own binding, a binding to the Runtime Control contract of the Runtime the
## endpoint names. The Runtime authenticates that Runtime and checks its
## Hello against `root` before it answers. The binding acts on that Runtime's
## records under its rules, and grants nothing by itself (l.3880-3882).
##
## The kit keeps the caller's duties of l.3885-3899:
##
## - **IFC-0501.** The output's two fields are null before the call. A failure
##   gives no binding. A success that leaves either field null is MODULE_ERROR
##   and the binding is never used (l.3886-3887).
## - **IFC-0503, IFC-0504.** The kit runtime (`codegen/kitrt`,
##   `codegen/confinedrt`) releases every binding the instance has not
##   released, once. It does so after the author's `destroyModule` and before
##   `_MODULE_destroy` returns, and before a failed `_MODULE_init` returns that
##   failure (`kit/remotereg.endRegistry`). `release` ends one earlier. A second
##   release is refused, NOT_READY, and reaches no Runtime.
## - **IFC-0505.** `release` first refuses new operations, NOT_READY, then waits
##   for every vtable operation on the binding that has not returned:
##   `call`, `prepare_call`, `subscribe`, `unsubscribe`,
##   `observe_subscription_end`, and whatever runs between `beginOp` and
##   `endOp`, `materialize_route` included. It does not wait for completions.
##   A prepared call is not released by binding release (l.2004-2005), and
##   the kit releases the calls still prepared on a remote binding before
##   `_MODULE_destroy` returns (l.2005). No response buffer is outstanding at
##   release: a response is copied and its buffer released inside the call
##   (`rcclient.callBytes`) and inside the completion that reads it
##   (`rcclient.readCompletion`). So release never frees a buffer the module
##   still reads.
## - **IFC-0506.** A release from a callback of that binding is refused,
##   NOT_READY. That covers the completion of a call prepared on it, and an
##   event or subscription-end handler of a subscription on it. The kit's
##   trampolines mark the thread around the native callback's entry, on
##   whichever thread it runs, inline before `submit` returns included
##   (l.2011). A release on another thread while such a callback runs is
##   allowed: the Runtime's release waits for that callback (l.3895).
##   **Invariant:** no native callback of the kit waits on the module thread,
##   or a release there would wait for a callback that waits for it.
## - **IFC-0507.** Once release begins, every operation on the binding is
##   refused, NOT_READY, and reaches no Runtime.
## - **A `RemoteBinding` is made only by `connectRemote`.** It cannot hold the
##   instance's own binding, which is borrowed and never released (l.3899).
##   Nor does it offer `connect_remote`, which a remote binding refuses
##   (l.3873).
## - **Route sets and leases over it end first** (docs/ROUTE-LEASE.md R11, in
##   logos-sdk-common). `release` ends every lease of a `RouteSet` made over the
##   binding (`kit/routes.newRouteSet(binding)`): its route is closed by name, its
##   handles are released, its subscriptions and then the lease hear the end,
##   NOT_READY. It empties the set, waits for what still runs, and only then calls the
##   Runtime's `release`. All of it has happened when it returns.
## - **On a confined module's thread, release with `releaseAsync`**
##   (`kit/confinedlease`). `release` cannot wait there: with a lease open, or an
##   operation of another thread running, it is refused, NOT_READY, changes nothing,
##   and writes one diagnostic line.
## - **A synchronous call a stop leaves running** is failed by the Runtime
##   shortly before the instance's stop deadline (DECISIONS G575). So the wait before
##   `_MODULE_destroy` never depends on a remote Runtime past it.
##
## Operations on one binding may run concurrently, from any thread. A release
## of one prepared call from that call's own completion is refused
## (l.2043).

{.push raises: [], gcsafe.}

import std/[locks, os]
import results
import logos_sdk_common/cbor
import logos_sdk_common/cbor/utf8
import logos_sdk_common/abi/[checks, types]
import logos_sdk_common/base/[entry, ptrset]
import logos_sdk_common/iface/outcome
import ../codegen/[consumert, handover, kitrt]
import ./[rcclient, remotereg]

export results, rcclient

type
  RemoteBinding* = object
    ## A binding `connectRemote` acquired. Copies share it: a release through
    ## one is seen by all.
    gate: ptr Gate

  RemoteBindingInput* = object
    ## [SPEC CAPABILITY AUTHORITY §3.7; INTERFACE §5.2]
    ## `logos.capability_authority.remote_binding_input`: deterministic-CBOR input
    ## passed to `connect_remote` (`admission` absent for Mutual Runtime Enrollment,
    ## present for Open Admission).
    runtimeInstanceId*: LogosNSRuntimeRuntimeInstanceId
    address*: LogosNSRuntimeRemoteListenerAddress
    admission*: Opt[LogosNSRuntimeExportReference]

  RemoteCall* = object ## A call prepared on a remote binding.
    node: ptr PreparedNode

  Frame = object ## One native callback of the kit's running on this thread.
    gate: ptr Gate
    node: pointer ## the call whose completion this is, or nil
    prev: ptr Frame

var frames {.threadvar.}: ptr Frame

func failureOf(f: AbiFailure): RcFailure =
  rcFailure(f.code, if f.message.isSome: f.message.get else: f.reason)

proc inCallbackOf(g: ptr Gate): bool =
  var f = frames
  while f != nil:
    if f.gate == g:
      return true
    f = f.prev

proc inCompletionOf(n: ptr PreparedNode): bool =
  var f = frames
  while f != nil:
    if f.node == n:
      return true
    f = f.prev

template framed(g: ptr Gate, n: pointer, body: untyped) =
  var f = Frame(gate: g, node: n, prev: frames)
  frames = addr f
  body
  frames = f.prev

# The trampolines: the kit's native callbacks around the author's ---------------------------

proc remoteComplete(
    userData: pointer,
    status: LogosResult,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
    owner: LogosResponseOwner,
) {.lcnCallback.} =
  let n = cast[ptr PreparedNode](userData)
  framed(n.gate, n):
    n.complete(n.userData, status, response, len, owner)

proc remoteEvent(
    eventName: cstring, data: ptr UncheckedArray[uint8], len: csize_t, userData: pointer
) {.lcnCallback.} =
  let h = cast[ptr HandlerNode](userData)
  framed(h.gate, nil):
    h.event(eventName, data, len, h.userData)

proc remoteEnded(
    id: LogosSubscriptionId, reason: CErrorCode, userData: pointer
) {.lcnCallback.} =
  let h = cast[ptr HandlerNode](userData)
  framed(h.gate, nil):
    h.ended(id, reason, h.userData)

# Acquisition ---------------------------------------------------------------------------------

proc encodeRemoteBindingInput*(input: RemoteBindingInput): Result[seq[byte], string] =
  ## [SPEC CAPABILITY AUTHORITY §3.7; INTERFACE §5.2] Encodes a
  ## `logos.capability_authority.remote_binding_input` as Logos deterministic CBOR.
  if input.runtimeInstanceId.len < 1 or input.runtimeInstanceId.len > 128 or
      '\0' in input.runtimeInstanceId or not isValidUtf8(input.runtimeInstanceId):
    return err("runtime_instance_id must be 1..128 bytes of UTF-8 without NUL")
  let addrBytes = ?encode(input.address)
  let addrVal = decodeCbor(addrBytes).valueOr:
    return err("address encoding failed: " & $error)
  var entries = @[
    (cbor("runtime_instance_id"), cbor(input.runtimeInstanceId)),
    (cbor("address"), addrVal),
  ]
  if input.admission.isSome:
    let admBytes = ?encode(input.admission.get)
    let admVal = decodeCbor(admBytes).valueOr:
      return err("admission encoding failed: " & $error)
    entries.add((cbor("admission"), admVal))
  ok(encodeCbor(cborMap(entries)))

const ReleaseWaitMs = 5_000
  ## [IMPL] The longest `connectRemote` waits for a release that is still finishing.

proc awaitReleases(reg: ptr Registry) =
  ## [ROUTE-LEASE R11] A binding of this instance whose release is still finishing
  ## keeps its admission, which a new binding would share for the time it has left. Not
  ## on a thread that such a release may be waiting for.
  if onConfinedThread() or insideAnyCallback() or frames != nil:
    return
  for _ in 0 ..< ReleaseWaitMs div 2:
    acquire(reg.lock)
    var g = reg.gates
    var closing = false
    while g != nil and not closing:
      acquire(g.lock)
      closing = g.state == gsClosing
      release(g.lock)
      g = g.next
    release(reg.lock)
    if not closing:
      return
    sleep(2)

proc connectRemoteImpl(
    s: ModuleServices,
    endpoint: openArray[byte],
    expectedRoot: ContractRoot,
    openAdmission: Opt[bool],
): Result[RemoteBinding, RcFailure] =
  let reg = s.remoteRegistry
  if reg == nil:
    return err(rcFailure(ecModule, "these services were not made by the kit's init"))
  let local = s.runtimeControl
  ?checkBinding(local)
  awaitReleases(cast[ptr Registry](reg))
  let g = newGate()
  if g == nil:
    return err(rcFailure(ecModule, "out of memory for a remote binding"))
  g.dispatch = s.dispatcher
  g.registry = reg
  # [SPEC INTERFACE §5.2; IFC-0501, IFC-0998]
  g.binding.vtable = nil
  g.binding.state = nil
  var validUntil = 0'u64
  var root = expectedRoot
  let p =
    if endpoint.len == 0:
      nil
    else:
      cast[ptr UncheckedArray[uint8]](unsafeAddr endpoint[0])
  let r = local.vtable.connectRemote(
    local, p, csize_t(endpoint.len), addr root, addr g.binding, addr validUntil
  )
  let shape =
    if openAdmission.isSome:
      connectRemoteShape(
        g.binding.vtable, g.binding.state, validUntil, openAdmission.get
      )
    else:
      OutputShape(
        success: g.binding.vtable != nil and g.binding.state != nil,
        failure:
          g.binding.vtable == nil and g.binding.state == nil and validUntil == 0'u64,
      )
  let st = checkOutcome(r, shape)
  if st.isErr:
    # A failure or invalid output combination leaves no usable binding.
    freeGate(g)
    return err(failureOf(st.error))
  let shaped = checkRuntimeControl(addr g.binding, Opt.some(expectedRoot))
  if shaped.isErr:
    # [SPEC INTERFACE §5.2] A rejected binding is never used, not even to release it.
    freeGate(g)
    return err(
      rcFailure(
        shaped.error.code, "the remote binding fails the check: " & shaped.error.reason
      )
    )
  g.admissionValidUntil = validUntil
  register(reg, g)
  ok(RemoteBinding(gate: g))

proc connectRemote*(
    s: ModuleServices, endpoint: openArray[byte], expectedRoot: ContractRoot
): Result[RemoteBinding, RcFailure] =
  ## [SPEC INTERFACE §5.2] A binding to the Runtime that `endpoint` names: one
  ## deterministic-CBOR `logos.capability_authority.remote_binding_input`.
  ## `expectedRoot` is the Runtime Control schema root its Hello and returned
  ## vtable must carry. The Runtime's refusal keeps its code.
  connectRemoteImpl(s, endpoint, expectedRoot, Opt.none(bool))

proc connectRemote*(
    s: ModuleServices, input: RemoteBindingInput, expectedRoot: ContractRoot
): Result[RemoteBinding, RcFailure] =
  ## [SPEC INTERFACE §5.2] Connects using a typed `RemoteBindingInput`, checking
  ## `out_admission_valid_until` (> 0 for Open Admission, 0 for Mutual Enrollment).
  let bytes = encodeRemoteBindingInput(input).valueOr:
    return
      err(rcFailure(ecInvalidParams, "the binding input has no encoding: " & error))
  connectRemoteImpl(s, bytes, expectedRoot, Opt.some(input.admission.isSome))

proc admissionValidUntil*(rb: RemoteBinding): uint64 =
  ## [SPEC INTERFACE §5.2] The verified Open Admission deadline (Unix ms) returned
  ## by `connect_remote`, or `0` for Mutual Runtime Enrollment or an empty binding.
  if rb.gate == nil:
    return 0'u64
  rb.gate.admissionValidUntil

# Operations ----------------------------------------------------------------------------------

proc refusedReleased(): RcFailure =
  rcFailure(ecNotReady, "the remote binding is released")

proc beginOp*(rb: RemoteBinding): Result[ptr LogosRuntimeControlBinding, RcFailure] =
  ## [SPEC l.3893; IFC-0505, IFC-0507] One operation on the binding begins:
  ## refused once release has begun. Every `beginOp` that succeeds is paired
  ## with one `endOp`, after the vtable operation returns.
  let g = rb.gate
  if g == nil:
    return err(rcFailure(ecInvalidParams, "an empty remote binding"))
  if not beginGate(g):
    return err(refusedReleased())
  ok(addr g.binding)

proc endOp*(rb: RemoteBinding) =
  endGate(rb.gate)

proc gateOf*(rb: RemoteBinding): ptr Gate =
  ## For `kit/routes`: what a route set over the binding goes through.
  rb.gate

proc callBytes*(
    rb: RemoteBinding, bare: string, params: openArray[byte]
): Result[seq[byte], RcFailure] =
  ## One synchronous call on the remote binding: the response's bytes, copied
  ## before the buffer is released.
  let b = ?rb.beginOp()
  result = callBytes(b, bare, params)
  rb.endOp()

proc call*[Req, Resp](
    rb: RemoteBinding, bare: string, req: Req, resp: typedesc[Resp]
): Result[Resp, RcFailure] =
  ## One typed synchronous call on the remote binding.
  let b = ?rb.beginOp()
  result = call(b, bare, req, resp)
  rb.endOp()

proc prepareBytes*(
    rb: RemoteBinding,
    bare: string,
    params: openArray[byte],
    complete: Entered[LogosAsyncCompleteFn],
    userData: pointer,
    timeoutMs: uint64 = 0,
): Result[RemoteCall, RcFailure] =
  ## [SPEC INTERFACE §2.9.1] An asynchronous call on the remote binding,
  ## prepared and not yet submitted. Its completion runs inside the kit's
  ## trampoline (IFC-0506).
  let n = newNode[PreparedNode]()
  if n == nil:
    return err(rcFailure(ecModule, "out of memory for a remote call"))
  let b = rb.beginOp().valueOr:
    freeNode(n)
    return err(error)
  n.gate = rb.gate
  n.complete = complete.fn
  n.userData = userData
  let r = prepareBytes(b, bare, params, entered(remoteComplete), n, n.call, timeoutMs)
  if r.isErr:
    rb.endOp()
    freeNode(n)
    return err(r.error)
  acquire(rb.gate.lock)
  n.next = rb.gate.calls
  rb.gate.calls = n
  release(rb.gate.lock)
  rb.endOp()
  ok(RemoteCall(node: n))

proc prepare*[Req](
    rb: RemoteBinding,
    bare: string,
    req: Req,
    complete: Entered[LogosAsyncCompleteFn],
    userData: pointer,
    timeoutMs: uint64 = 0,
): Result[RemoteCall, RcFailure] =
  ## A typed request, prepared asynchronously on the remote binding.
  let params = encode(req).valueOr:
    return err(rcFailure(ecInvalidParams, "the request has no encoding: " & error))
  prepareBytes(rb, bare, params, complete, userData, timeoutMs)

proc submit*(c: RemoteCall) =
  ## Its completion may run before this returns, on this thread (l.2011).
  c.node.call.vtable.submit(addr c.node.call)

proc cancel*(c: RemoteCall) =
  c.node.call.vtable.cancel(addr c.node.call)

proc release*(c: RemoteCall): Result[void, RcFailure] =
  ## [SPEC INTERFACE l.2038-2046] Ends the call, once: refused from its own
  ## completion (l.2043), and after a first release.
  let n = c.node
  if n == nil:
    return err(rcFailure(ecInvalidParams, "an empty remote call"))
  if inCompletionOf(n):
    return err(rcFailure(ecNotReady, "a call released from its own completion"))
  acquire(n.gate.lock)
  let first = not n.released
  n.released = true
  release(n.gate.lock)
  if not first:
    return err(rcFailure(ecNotReady, "the remote call is released"))
  n.call.vtable.release(addr n.call)
  ok()

proc subscribe*(
    rb: RemoteBinding,
    event: string,
    handler: Entered[LogosEventHandler],
    userData: pointer,
): Result[LogosSubscriptionId, RcFailure] =
  ## [SPEC INTERFACE l.3868] A Runtime Control event of the remote Runtime.
  ## The handler runs inside the kit's trampoline (IFC-0506).
  let h = newNode[HandlerNode]()
  if h == nil:
    return err(rcFailure(ecModule, "out of memory for a remote handler"))
  let b = rb.beginOp().valueOr:
    freeNode(h)
    return err(error)
  h.gate = rb.gate
  h.event = handler.fn
  h.userData = userData
  # Linked before the call: a delivery may run before `subscribe` returns.
  acquire(rb.gate.lock)
  h.next = rb.gate.handlers
  rb.gate.handlers = h
  release(rb.gate.lock)
  result = subscribe(b, event, entered(remoteEvent), h)
  rb.endOp()

proc unsubscribe*(rb: RemoteBinding, id: LogosSubscriptionId): Result[void, RcFailure] =
  let b = ?rb.beginOp()
  result = unsubscribe(b, id)
  rb.endOp()

proc observeSubscriptionEnd*(
    rb: RemoteBinding, handler: Entered[LogosSubscriptionEndHandler], userData: pointer
): Result[void, RcFailure] =
  ## [SPEC INTERFACE §2.5 l.1476-1484] The binding's one subscription-end
  ## registration, run inside the kit's trampoline (IFC-0506).
  let h = newNode[HandlerNode]()
  if h == nil:
    return err(rcFailure(ecModule, "out of memory for a remote handler"))
  let b = rb.beginOp().valueOr:
    freeNode(h)
    return err(error)
  h.gate = rb.gate
  h.ended = handler.fn
  h.userData = userData
  acquire(rb.gate.lock)
  h.next = rb.gate.handlers
  rb.gate.handlers = h
  release(rb.gate.lock)
  let r = b.vtable.observeSubscriptionEnd(b, remoteEnded, h)
  rb.endOp()
  readStatus(r).mapErr(failureOf)

# Release -------------------------------------------------------------------------------------

proc firstUser(g: ptr Gate): ptr GateUser =
  acquire(g.lock)
  result = g.users
  release(g.lock)

proc anyUser(
    g: ptr Gate, ask: proc(u: ptr GateUser): bool {.nimcall, gcsafe, raises: [].}
): bool =
  ## Asks each route set over `g`. None of them goes meanwhile (`removeUser`).
  acquire(g.lock)
  inc g.asking
  var u = g.users
  release(g.lock)
  while u != nil and not result:
    result = ask(u)
    acquire(g.lock)
    u = u.next
    release(g.lock)
  acquire(g.lock)
  dec g.asking
  if g.asking == 0:
    broadcast(g.idle)
  release(g.lock)

proc insideUser(u: ptr GateUser): bool {.nimcall.} =
  u.ops.inside(u.user)

proc holdsLeases(u: ptr GateUser): bool {.nimcall.} =
  u.ops.holdsLeases(u.user)

proc close(g: ptr Gate): Result[void, RcFailure] =
  ## From now on the app's operations are refused.
  acquire(g.lock)
  let first = g.state == gsOpen
  if first:
    g.state = gsClosing
  release(g.lock)
  if first:
    ok()
  else:
    err(refusedReleased())

proc releaseNow(g: ptr Gate) =
  ## The Runtime's release: everything over the binding has ended, and nothing runs.
  g.binding.vtable.release(addr g.binding)
  acquire(g.lock)
  g.state = gsReleased
  release(g.lock)

proc stepRelease(t: ptr TaskNode, drop: bool) {.nimcall, gcsafe, raises: [].} =
  ## One step of a release that runs as tasks of the module thread: it goes as far as
  ## it can, and `pokeGate` posts it again when what it waits for has ended. Dropped
  ## when the module's stop came first, which releases the binding (`endRegistry`).
  let r = cast[ptr GateRelease](t)
  let g = r.gate
  if g == nil:
    freeNode(r) # posted once more before its end
    return
  acquire(g.lock)
  r.posted = false
  release(g.lock)
  if not drop:
    while true:
      var left = false
      let u = nextUser(g, mayWait = false, left)
      if u == nil:
        if left:
          return
        break
      if not u.ops.windDown(u.user, wait = false):
        return
    acquire(g.lock)
    let idle = g.active == 0
    release(g.lock)
    if not idle:
      return
    releaseNow(g)
  let (onDone, user) = (r.onDone, r.user)
  acquire(g.lock)
  g.release = nil
  let again = r.posted
  r.gate = nil
  release(g.lock)
  if not again:
    freeNode(r)
  onDone(user, not drop)

proc releaseLater*(
    rb: RemoteBinding, onDone: GateDone, user: pointer
): Result[void, RcFailure] =
  ## [ROUTE-LEASE R11] In a confined module: `release` as tasks of the module thread,
  ## which holds no thread and may begin in any callback. The app's operations are
  ## refused at once; `onDone(user, true)` runs on the module thread once the Runtime's
  ## release has. When the module stops first, `onDone(user, false)` may run on any
  ## thread. After a failure it does not run. `releaseAsync` (`kit/confinedlease`) is
  ## this as a future.
  let g = rb.gate
  if g == nil:
    return err(rcFailure(ecInvalidParams, "an empty remote binding"))
  if not g.dispatch.confined:
    return err(rcFailure(ecNotReady, "only a confined module releases later"))
  let r = newNode[GateRelease]()
  if r == nil:
    return err(rcFailure(ecModule, "out of memory for a release"))
  r.gate = g
  r.onDone = onDone
  r.user = user
  r.task.run = stepRelease
  r.task.duringDestroy = true
  let closed = close(g)
  if closed.isErr:
    freeNode(r)
    return closed
  acquire(g.lock)
  g.release = r
  release(g.lock)
  pokeGate(g)
  ok()

type Awaited = object ## A release on the module thread that another thread waits for.
  lock: Lock
  cond: Cond
  over, done: bool

proc awaited(user: pointer, done: bool) {.nimcall, gcsafe, raises: [].} =
  let w = cast[ptr Awaited](user)
  acquire(w.lock)
  w.over = true
  w.done = done
  signal(w.cond)
  release(w.lock)

proc releaseThere(rb: RemoteBinding): Result[void, RcFailure] =
  ## The callbacks of what ends run on the module thread, so the release does too.
  var w: Awaited
  initLock(w.lock)
  initCond(w.cond)
  result = rb.releaseLater(awaited, addr w)
  if result.isOk:
    acquire(w.lock)
    while not w.over:
      wait(w.cond, w.lock)
    release(w.lock)
    if not w.done:
      result = err(rcFailure(ecNotReady, "the module was destroyed meanwhile"))
  deinitCond(w.cond)
  deinitLock(w.lock)

proc release*(rb: RemoteBinding): Result[void, RcFailure] =
  ## [SPEC INTERFACE l.3955-3961; IFC-0503, IFC-0505 to IFC-0507; ROUTE-LEASE R11]
  ## Ends the binding, once: new operations are refused from now on; the leases of
  ## each route set over it end, and their consumer hears it (NOT_READY); each such
  ## set is emptied, and answers NOT_READY from then on, though its owner still
  ## `close`s it; the operations running are waited for; then the Runtime's `release`
  ## runs. Of what the module made without a set, provider sessions, route handles and
  ## logical routes stay (l.3961).
  ##
  ## Refused after a first release, and, with nothing changed, from a callback of this
  ## binding or of what a route set over it holds. On a confined module's thread it is
  ## refused too while it would have to wait: use `releaseAsync` there.
  let g = rb.gate
  if g == nil:
    return err(rcFailure(ecInvalidParams, "an empty remote binding"))
  if inCallbackOf(g) or g.anyUser(insideUser):
    if firstUser(g) != nil:
      writeDiagnostic(
        "[logos-sdk] a remote binding's release from a callback of it: refused, nothing released"
      )
    return err(rcFailure(ecNotReady, "a release from a callback of this binding"))
  if g.dispatch.confined and onConfinedThread():
    acquire(g.lock)
    var waits = g.active > 0
    release(g.lock)
    if waits or g.anyUser(holdsLeases):
      writeDiagnostic(
        "[logos-sdk] a remote binding's release on the module thread would have to wait: refused, nothing released; use releaseAsync"
      )
      return err(
        rcFailure(
          ecNotReady,
          "a release on a confined module's thread, while something of the binding runs: use releaseAsync",
        )
      )
  elif g.dispatch.confined and firstUser(g) != nil:
    return rb.releaseThere()
  ?close(g)
  while true:
    var left = false
    let u = nextUser(g, mayWait = true, left)
    if u == nil:
      break
    discard u.ops.windDown(u.user, wait = true)
  acquire(g.lock)
  while g.active > 0:
    wait(g.idle, g.lock)
  release(g.lock)
  releaseNow(g)
  ok()

proc isReleased*(rb: RemoteBinding): bool =
  ## Whether release has begun.
  let g = rb.gate
  if g == nil:
    return true
  acquire(g.lock)
  result = g.state != gsOpen
  release(g.lock)

{.pop.}
