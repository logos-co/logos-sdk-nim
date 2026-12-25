## Routes and Runtime Control subscriptions for module code [IMPL] (DECISIONS
## G339; INTERFACE §2.5, §2.9, §5.2; RUNTIME §9.3).
##
## Module code imports this module; generated code never does. It reaches the
## Runtime Control types through `rcclient`, which a generated `_calls.nim`
## must not import (`tools/lint/layers.toml`, `kit_facade`).
##
## - A `RouteSet` belongs to one module instance and its Runtime Control
##   binding. It holds the route handles and prepared calls the instance gives
##   it, and its Runtime Control subscriptions, and `close` releases all of
##   them: in `_MODULE_destroy` (INTERFACE l.1959-1960), and before
##   `_MODULE_init` returns a failure (l.1607, l.3892). A handle or call the set
##   holds is released through the set, never directly.
## - `openRoute` establishes routes to one contract (`establish_route`, RUNTIME
##   §9.3), then materializes and wraps each returned route
##   (`consumert.wrapRoute`). Each route has its own outcome: a failed
##   materialization or wrap does not release the others. The `request_key` is
##   fresh unless the caller gives one, so a retry after a lost response can
##   replay the result (R l.3072-3080). A replayed route record has no
##   invocation (R l.3080): `renewRoute` it, then `materialize` it.
## - `renewRoute` and `closeRoute` act on a route by its identifier.
## - `newRouteSet(binding)` makes a set over a binding that `connectRemote` gave
##   (`kit/remote`). Each operation holds the binding only while it runs, so the
##   binding's release waits for the operation and not for the set: it ends the set's
##   leases and empties the set, which answers NOT_READY from then on. Its owner still
##   `close`s it.
## - A set holds the route leases made over it (`kit/lease`), and closes them first.
## - In a confined kit a set is used on the module thread only, as its handles are
##   (`consumert`), and is closed there.
## - `prepareRc(set, method, request, <Response>, onDone, …)` prepares one
##   Runtime Control method's asynchronous call, typed as a route's
##   `prepareInvoke` is: the set holds it, and `onDone` runs where a route's
##   completion would (DECISIONS G464). No completion procedure of the
##   module's own reaches the binding.
## - `subscribe(set, eventId, <Event>, onEvent, …)` subscribes to one Runtime
##   Control event (INTERFACE l.3868), typed as a route's events are, with `onEnd` for a
##   subscription the binding ended (l.1476-1483). The binding's
##   `observe_subscription_end` is registered once, before the first one
##   (`consumert.BindingEvents`); a module uses these subscriptions or its own
##   registration, not both, and one `RouteSet` per binding.
##
## **On the module's own binding** the establishment response has no
## continuations and only ready routes (R l.3019-3020); anything else is a
## Runtime fault and fails MODULE_ERROR before any route is materialized.
## `partial` is returned as it is (R l.3047). Continuations through a
## `connect_remote` binding (R l.3031) are not handled here.
##
## **Inside the binding's subscription-end callback** every operation of this
## module through the same binding is refused NOT_READY (l.1480); a plain
## module defers its reaction to another thread.
##
## Operations through one Runtime Control binding may run concurrently
## (l.1911); the set's bookkeeping is locked. A module's own threads must be out of
## the set's operations when `close` begins. A handler or completion cannot keep
## that rule, so `close` provides for it: it waits for what the set holds, for a
## release of one of its items on another thread too, and releases what they add
## meanwhile. From then on every new operation on the set but `adopt` is refused
## NOT_READY. It does not wait for the handlers and completions of what the set does
## not hold: release those items first.

{.push raises: [], gcsafe.}

import std/[atomics, locks, monotimes, sysrand]
import results
import logos_sdk_common/abi/[checks, types]
import logos_sdk_common/base/ptrset
import ../codegen/consumert
import ./[rcclient, remote, remotereg]

export consumert, rcclient

type
  HeldKind = enum
    hkHandle
    hkCall

  Held = object
    next: ptr Held
    releasing: bool
      ## under `lock`: one `release` has it, which unlinks it or gives it back
    kind: HeldKind
    handle: RouteHandle ## `hkHandle`
    call: PreparedCall ## `hkCall`

  GuestOps* = object
    ## What a route set asks of a route lease it holds (`kit/lease`, which this module
    ## does not know). Never called under a lock.
    inside*: proc(lease: pointer): bool {.nimcall, gcsafe, raises: [].}
      ## a callback of one of its handles runs on this thread
    tells*: proc(lease: pointer): bool {.nimcall, gcsafe, raises: [].}
      ## its replacement hook or its end callback runs on this thread
    isOpen*: proc(lease: pointer): bool {.nimcall, gcsafe, raises: [].}
      ## ending it takes more than this thread
    close*: proc(lease: pointer) {.nimcall, gcsafe, raises: [].} ## with its set
    windDown*: proc(lease: pointer, wait: bool): bool {.nimcall, gcsafe, raises: [].}
      ## with its remote binding (`remotereg.GateUserOps.windDown`)
    forget*: proc(lease: pointer) {.nimcall, gcsafe, raises: [].} ## the set is gone

  Guest = object
    ops: ptr GuestOps
    lease: pointer
    next: ptr Guest

  RouteSetObj = object
    rc: ptr LogosRuntimeControlBinding
    gate: ptr Gate ## a remote binding's, or nil: the instance's own binding
    gateUser: GateUser ## `gate`'s record of this set
    registry: pointer
      ## the instance's (`kit/remotereg`); without one, made for the first lease
    ownRegistry: bool
    guests: ptr Guest ## under `lock`: its leases
    byBinding: bool ## under `setsLock`: its remote binding's release empties it
    emptied: bool ## under `setsLock`: and has done so
    ownerDone: bool ## under `setsLock`: and its owner closed it meanwhile
    lock: Lock ## `held`; never held across a binding call
    given: Cond ## with `lock`: a `release` unlinked its item or gave it back
    closing: bool ## under `setsLock`: `close` began
    held: ptr Held
    events: BindingEvents
    dispatch: Dispatcher ## a confined kit's module thread, or none (G339)

  RouteSet* = ptr RouteSetObj ## One module instance's routes; `close` it once.

  ClosingFrame = object ## A `close` that empties its set, on this thread's stack.
    set: RouteSet
    outer: ptr ClosingFrame

  OpenedRoute* = object ## One route `openRoute` established.
    record*: LogosNSRuntimeControlRouteRecord
      ## As the Runtime returned it, without its one-time `invocation`.
    handle*: Result[RouteHandle, InvocationFailure]
      ## The wrapped handle, held by the set; or why it could not be made.

  OpenedRoutes* = object
    partial*: bool ## a provider of `all-runtime-visible` was omitted (R l.3047)
    routes*: seq[OpenedRoute]

  Cardinality* = LogosNSRuntimeControlProviderRequirementCardinalityKind

# Helpers ---------------------------------------------------------------------------

func toFailure(f: RcFailure): InvocationFailure =
  failure(f.code, f.message)

func bindingReleased(): InvocationFailure =
  failure(ecNotReady, "the route set's remote binding is released")

var
  setsLock: Lock
  liveSets: RawPtrSet
  closingFrames {.threadvar.}: ptr ClosingFrame ## the innermost `close` on this thread

initLock(setsLock)

proc usable(s: RouteSet, what: static string): Result[void, InvocationFailure] =
  ## Whether an operation on `s` may begin. While `close` runs, NOT_READY without a
  ## misuse line: a handler cannot know of it. Afterwards `s` is gone.
  acquire(setsLock)
  let known = liveSets.contains(s)
  let closing = known and s.closing
  let byBinding = closing and s.byBinding
  release(setsLock)
  if byBinding:
    return err(bindingReleased())
  if closing:
    return err(failure(ecNotReady, "the route set is being closed"))
  if not known:
    writeDiagnostic(
      "[logos-sdk] misuse: " & what & " on already-closed or unknown RouteSet"
    )
    return err(failure(ecInvalidParams, "route set already closed"))
  ok()

proc admit(s: RouteSet): Result[void, InvocationFailure] =
  if s.isNil:
    return err(failure(ecInvalidParams, "a null route set"))
  ?s.usable("operation")
  if insideBindingEnd(s.rc):
    return err(
      failure(
        ecNotReady,
        "a Runtime Control operation from the binding's subscription-end callback (INTERFACE l.1484)",
      )
    )
  ok()

template withBinding(s: RouteSet, body: untyped) =
  ## One operation on the set's binding, which its release waits for.
  if not beginGate(s.gate):
    return err(bindingReleased())
  defer:
    endGate(s.gate)
  body

var keyCounter: Atomic[int64]

proc freshKey*(): string =
  ## A fresh `request_key` (RUNTIME l.3072): 128 random bits, hex.
  var b: array[16, byte]
  if not urandom(b):
    # [IMPL] Without system randomness: a counter and the time, unique within
    # this process.
    let v = keyCounter.fetchAdd(1) + 1
    let t = getMonoTime().ticks
    for i in 0 ..< 8:
      b[i] = byte((v shr (8 * i)) and 0xff)
      b[8 + i] = byte((t shr (8 * i)) and 0xff)
  const hex = "0123456789abcdef"
  result = "lcn-"
  for x in b:
    result.add hex[int(x shr 4)]
    result.add hex[int(x and 0xf)]

# The set ------------------------------------------------------------------------------

proc newRouteSet*(
    rc: ptr LogosRuntimeControlBinding, dispatcher = Dispatcher()
): Result[RouteSet, InvocationFailure] =
  ## A set over the instance's binding, checked as INTERFACE §5.2 requires.
  ## With a confined kit's `dispatcher`, the handles and subscriptions it
  ## makes run their callbacks on the kit's module thread (G339).
  checkBinding(rc).isOkOr:
    return err(toFailure(error))
  let s = cast[RouteSet](allocShared0(sizeof(RouteSetObj)))
  s.rc = rc
  initLock(s.lock)
  initCond(s.given)
  s.dispatch = dispatcher
  s.events = newBindingEvents(rc, dispatcher)
  acquire(setsLock)
  discard liveSets.insert(s)
  release(setsLock)
  ok(s)

proc newRouteSet*(services: ModuleServices): Result[RouteSet, InvocationFailure] =
  ## The set of the instance `services` belong to: over its Runtime Control
  ## binding, with its dispatcher (a confined kit's module thread, or none).
  let s = ?newRouteSet(services.runtimeControl, services.dispatcher)
  s.registry = services.remoteRegistry
  ok(s)

proc binding*(s: RouteSet): ptr LogosRuntimeControlBinding =
  s.rc

proc dispatcher*(s: RouteSet): Dispatcher =
  ## Where the callbacks of what the set makes run (DECISIONS G339).
  s.dispatch

proc gateOf*(s: RouteSet): ptr Gate =
  ## For `kit/lease`: the remote binding's, or nil.
  s.gate

proc registryOf*(s: RouteSet): pointer =
  ## For `kit/lease`: the registry of the instance the set belongs to. A set that was
  ## made from a binding alone gets one of its own, which the module's stop does not
  ## reach: only the set's close ends it. With a dispatcher it gets none, and the result
  ## is nil.
  acquire(s.lock)
  if s.registry == nil and not s.dispatch.confined:
    s.registry = newRegistry()
    s.ownRegistry = s.registry != nil
  result = s.registry
  release(s.lock)

proc admitsLease*(s: RouteSet): Result[void, InvocationFailure] =
  ## For `kit/lease`: whether the set may be asked for what a new lease needs of it.
  if s.isNil:
    return err(failure(ecInvalidParams, "a null route set"))
  s.usable("a route lease")

proc addGuest*(
    s: RouteSet, ops: ptr GuestOps, lease: pointer
): Result[void, InvocationFailure] =
  ## For `kit/lease`: the set holds the lease from now on, and closes it.
  ?s.admitsLease
  let g = cast[ptr Guest](allocShared0(sizeof(Guest)))
  g.ops = ops
  g.lease = lease
  acquire(s.lock)
  g.next = s.guests
  s.guests = g
  release(s.lock)
  ok()

proc guestList(s: RouteSet): ptr Guest =
  ## Leases are only added while the set is open, at the head.
  acquire(s.lock)
  result = s.guests
  release(s.lock)

proc hold(s: RouteSet, x: Held) =
  let n = cast[ptr Held](allocShared0(sizeof(Held)))
  n[] = x
  acquire(s.lock)
  n.next = s.held
  s.held = n
  release(s.lock)

proc take(
    s: RouteSet, h: RouteHandle, c: PreparedCall
): Result[ptr Held, InvocationFailure] =
  ## The item that holds `h` (or `c`), if any, for one release of it. It stays in
  ## the list meanwhile, where `insideItem` and `close` see it.
  acquire(s.lock)
  var n = s.held
  while n != nil:
    let same =
      case n.kind
      of hkHandle:
        not h.isNil and n.handle == h
      of hkCall:
        not c.isNil and n.call == c
    if same:
      break
    n = n.next
  let busy = n != nil and n.releasing
  if n != nil:
    n.releasing = true
  release(s.lock)
  if busy:
    return err(failure(ecNotReady, "another release of it is in progress"))
  ok(n)

proc give(s: RouteSet, n: ptr Held, released: bool) =
  ## Ends what `take` began. `s` may be gone once its lock is.
  acquire(s.lock)
  n.releasing = false
  if released:
    var at = addr s.held
    while at[] != n:
      at = addr at[].next
    at[] = n.next
  broadcast(s.given)
  release(s.lock)
  if released:
    deallocShared(n)

proc adopted(s: RouteSet, h: RouteHandle): bool =
  ## Whether `s` holds `h` now. A set whose `close` runs takes it too, and
  ## releases it: an operation of a handler may have begun before that.
  acquire(setsLock)
  result = liveSets.contains(s) and adoptHandle(h, cast[pointer](s))
  if result:
    s.hold(Held(kind: hkHandle, handle: h))
  release(setsLock)

proc adopted(s: RouteSet, c: PreparedCall): bool =
  ## The same for a prepared call.
  acquire(setsLock)
  result = liveSets.contains(s) and adoptCall(c, cast[pointer](s))
  if result:
    s.hold(Held(kind: hkCall, call: c))
  release(setsLock)

proc closedMeanwhile(): InvocationFailure =
  failure(ecNotReady, "the route set was closed on another thread meanwhile")

proc adopt*(s: RouteSet, h: RouteHandle) =
  ## The set holds `h` from now on; release it with `s.release(h)`.
  if s.isNil or h.isNil:
    return
  if not s.adopted(h):
    writeDiagnostic(
      "[logos-sdk] misuse: RouteSet.adopt on a closed RouteSet, or of a dead or already-adopted RouteHandle"
    )

proc adopt*(s: RouteSet, c: PreparedCall) =
  ## The set holds `c` from now on; release it with `s.release(c)`.
  if s.isNil or c.isNil:
    return
  if not s.adopted(c):
    writeDiagnostic(
      "[logos-sdk] misuse: RouteSet.adopt on a closed RouteSet, or of a dead or already-adopted PreparedCall"
    )

proc release*(s: RouteSet, h: RouteHandle): Result[void, InvocationFailure] =
  ## Releases a handle the set holds (`consumert.releaseFromSet`). A refused
  ## release leaves it held. NOT_READY while another release of it runs.
  if h.isNil:
    return ok()
  if s.isNil:
    return err(failure(ecInvalidParams, "a null route set"))
  ?s.usable("release")
  let n = ?s.take(h, PreparedCall())
  let r = h.releaseFromSet(cast[pointer](s))
  if n != nil:
    s.give(n, released = r.isOk)
  r

proc release*(s: RouteSet, c: PreparedCall): Result[void, InvocationFailure] =
  ## Releases a prepared call the set holds (`consumert.releaseFromSet`). A
  ## refused release leaves it held. NOT_READY while another release of it runs.
  if c.isNil:
    return ok()
  if s.isNil:
    return err(failure(ecInvalidParams, "a null route set"))
  ?s.usable("release")
  let n = ?s.take(nil, c)
  let r = c.releaseFromSet(cast[pointer](s))
  if n != nil:
    s.give(n, released = r.isOk)
  r

proc insideItem(s: RouteSet): bool =
  ## Whether a callback of something the set holds runs on this thread, or a
  ## `submit` or `cancel` of a call it holds.
  acquire(s.lock)
  var n = s.held
  while n != nil and not result:
    result =
      case n.kind
      of hkHandle:
        insideCallbackOf(n.handle)
      of hkCall:
        insideCallOf(n.call)
    n = n.next
  release(s.lock)
  var g = s.guestList
  while g != nil and not result:
    result = g.ops.inside(g.lease)
    g = g.next

proc drain(s: RouteSet, first: var Result[void, InvocationFailure]) =
  ## Releases the set's items, calls before handles, until it has none: a handler
  ## that still ran may have added one, and a `release` on another thread may give
  ## one back. Each item stays in the list until it is released, as in `release`.
  while true:
    acquire(s.lock)
    var n: ptr Held
    while true:
      var m = s.held
      while m != nil:
        if not m.releasing and (n == nil or (m.kind == hkCall and n.kind != hkCall)):
          n = m
        m = m.next
      if n != nil or s.held == nil:
        break
      wait(s.given, s.lock)
    if n != nil:
      n.releasing = true
    release(s.lock)
    if n == nil:
      return
    let r =
      case n.kind
      of hkCall:
        n.call.releaseFromSet(cast[pointer](s))
      of hkHandle:
        n.handle.releaseFromSet(cast[pointer](s))
    if r.isErr and first.isOk:
      first = r
    s.give(n, released = true)

proc empty(s: RouteSet, initFailed: bool): Result[void, InvocationFailure] =
  ## Ends everything the set holds: `closing` is set, so nothing but `adopted` adds to
  ## it. Afterwards it has nothing.
  result = Result[void, InvocationFailure].ok()
  var g = s.guestList
  while g != nil:
    # First, so that no callback of a lease finds the rest gone.
    g.ops.close(g.lease)
    g = g.next
  s.drain(result)
  let r = s.events.close(keepRegistration = initFailed)
  acquire(s.lock) # for `userInside`
  s.events = nil
  release(s.lock)
  if r.isErr and result.isOk:
    result = r

proc free(s: RouteSet) =
  ## The set is in no list any more.
  var g = s.guests
  while g != nil:
    let next = g.next
    g.ops.forget(g.lease)
    deallocShared(g)
    g = next
  if s.ownRegistry and joinHelpers(s.registry):
    # On one of its own threads it stays: nothing could join that one.
    endRegistry(s.registry)
  deinitCond(s.given)
  deinitLock(s.lock)
  deallocShared(s)

proc finish(s: RouteSet, first: var Result[void, InvocationFailure], keep: bool) =
  ## After `empty`: what a Runtime Control handler added before it returned, and then
  ## the set itself. `keep` leaves it to its owner's `close`, unless that has come.
  while true:
    s.drain(first)
    acquire(setsLock)
    let over = s.held == nil
    var gone = over
    if over and keep:
      s.emptied = true
      gone = s.ownerDone
    if gone:
      discard liveSets.remove(s)
    release(setsLock)
    if over:
      if gone:
        s.free()
      return

proc close*(s: RouteSet, initFailed = false): Result[void, InvocationFailure] =
  ## Releases everything the set still holds: its route leases first (`kit/lease`),
  ## then prepared calls (each waits for a running completion), then route handles
  ## (each waits for its handlers), then the Runtime Control subscriptions (each waits
  ## for its handlers), then what any of those added meanwhile. It waits for a release
  ## of one of its items on another thread too. In `_MODULE_destroy` (l.1970-1971)
  ## and, with `initFailed`, before `_MODULE_init` returns a failure, when the
  ## binding's end registration is kept (l.1954). Every item is released; the
  ## first failure is returned. `s` is not used again. A set that its remote
  ## binding's release has emptied has nothing left to release.
  ##
  ## Refused NOT_READY where an item could not be released: from a handler or
  ## end callback of a handle the set holds (l.1485), from the completion, a
  ## `submit` or a `cancel` of a call it holds (l.2043, l.2039), and from a handler
  ## or the end callback of its Runtime Control subscriptions. Nothing is released
  ## then, one diagnostic line says so, and `s` stays usable: `close` it again from
  ## outside. A lease's replacement hook and its end callback are outside: they may
  ## close the set. One that runs on another thread is waited for [ROUTE-LEASE R12].
  ## NOT_READY too while another `close` runs, which this one does not wait for; nothing
  ## is left to do then. In a confined kit, call it on the module thread.
  if s.isNil:
    return ok()
  proc refusal(what: string): InvocationFailure =
    writeDiagnostic("[logos-sdk] a route set's close, refused, nothing closed: " & what)
    failure(ecNotReady, what)

  acquire(setsLock)
  if not liveSets.contains(s):
    release(setsLock)
    writeDiagnostic("[logos-sdk] misuse: double close of RouteSet")
    return err(failure(ecInvalidParams, "route set already closed"))
  if s.byBinding and not s.ownerDone:
    # [ROUTE-LEASE R11] Its remote binding's release empties it, or has.
    s.ownerDone = true
    let emptied = s.emptied
    if emptied:
      discard liveSets.remove(s)
    release(setsLock)
    if emptied:
      s.free()
    return ok()
  if s.closing:
    release(setsLock)
    return err(failure(ecNotReady, "the route set is being closed"))
  if insideBindingEnd(s.rc):
    release(setsLock)
    return err(
      refusal(
        "a Runtime Control operation from the binding's subscription-end callback (INTERFACE l.1484)"
      )
    )
  if insideHandlerOf(s.events):
    release(setsLock)
    return err(refusedInHandler())
  if s.insideItem:
    release(setsLock)
    return err(
      refusal(
        "closing a route set from a callback of a handle or call it holds (INTERFACE l.1490, l.2054)"
      )
    )
  if s.gate != nil and not closeUser(s.gate, addr s.gateUser):
    # [ROUTE-LEASE R11] Its remote binding's release has come to it at this moment.
    s.byBinding = true
    s.ownerDone = true
    release(setsLock)
    return ok()
  s.closing = true
  release(setsLock)
  var frame = ClosingFrame(set: s, outer: closingFrames)
  closingFrames = addr frame
  var first = s.empty(initFailed)
  closingFrames = frame.outer
  if s.gate != nil:
    # [ROUTE-LEASE R11] Only now: a release of the binding waits until then.
    removeUser(s.gate, addr s.gateUser)
  s.finish(first, keep = false)
  first

# Over a remote binding (ROUTE-LEASE R11) --------------------------------------------------

proc userInside(user: pointer): bool {.nimcall, gcsafe, raises: [].} =
  let s = cast[RouteSet](user)
  var f = closingFrames
  while f != nil:
    if f.set == s:
      return true # the release would wait for the `close` below it on the stack
    f = f.outer
  acquire(s.lock) # its owner's `close` may run on another thread
  let events = s.events
  release(s.lock)
  if insideBindingEnd(s.rc) or s.insideItem or
      (events != nil and not s.dispatch.confined and insidePlainHandlerOf(events)):
    return true
  var g = s.guestList
  while g != nil and not result:
    result = g.ops.tells(g.lease)
    g = g.next

proc userHoldsLeases(user: pointer): bool {.nimcall, gcsafe, raises: [].} =
  var g = cast[RouteSet](user).guestList
  while g != nil and not result:
    result = g.ops.isOpen(g.lease)
    g = g.next

proc userWindDown(user: pointer, wait: bool): bool {.nimcall, gcsafe, raises: [].} =
  let s = cast[RouteSet](user)
  acquire(setsLock)
  s.closing = true
  s.byBinding = true
  release(setsLock)
  var g = s.guestList
  while g != nil:
    if not g.ops.windDown(g.lease, wait):
      return false
    g = g.next
  removeUser(s.gate, addr s.gateUser)
  var first = s.empty(initFailed = false)
  s.finish(first, keep = true)
  true

var gateUserOps =
  GateUserOps(inside: userInside, holdsLeases: userHoldsLeases, windDown: userWindDown)

proc newRouteSet*(binding: RemoteBinding): Result[RouteSet, InvocationFailure] =
  ## [ROUTE-LEASE R11] A set over a binding that `connectRemote` gave, whose Runtime
  ## Control contract must be this SDK's. In a confined module its callbacks run on the
  ## module's thread.
  let g = binding.gateOf
  if g == nil:
    return err(failure(ecInvalidParams, "an empty remote binding"))
  if not g.isOpen:
    return err(bindingReleased())
  let s = ?newRouteSet(addr g.binding, g.dispatch)
  s.gate = g
  s.registry = g.registry
  s.gateUser = GateUser(ops: addr gateUserOps, user: s)
  if not addUser(g, addr s.gateUser):
    s.gate = nil
    discard s.close()
    return err(bindingReleased())
  ok(s)

# Opening routes -------------------------------------------------------------------------

proc materializeRaw*(
    rc: ptr LogosRuntimeControlBinding,
    route: string,
    root: ContractRoot,
    schema: openArray[byte],
): Result[LogosRouteHandle, InvocationFailure] =
  ## For the kit's own code: `materialize_route`, not wrapped yet. It waits for as long
  ## as a connection takes [SPEC RUNTIME l.741].
  if schema.len == 0:
    return err(failure(ecInvalidParams, "an empty schema"))
  var expected = root
  var raw = LogosRouteHandle()
  let r = rc.vtable.materializeRoute(
    rc,
    cstring(route),
    addr expected,
    cast[ptr UncheckedArray[uint8]](unsafeAddr schema[0]),
    csize_t(schema.len),
    addr raw,
  )
  readStatus(r).isOkOr:
    let f = error
    return err(InvocationFailure(code: f.code, message: f.message, detail: f.detail))
  ok(raw)

proc materialize*(
    s: RouteSet,
    route: string,
    root: ContractRoot,
    schema: openArray[byte],
    onRouteEnd: RouteEndProc = nil,
    user: pointer = nil,
): Result[RouteHandle, InvocationFailure] =
  ## [SPEC INTERFACE §5.2; RUNTIME l.722] Materializes a ready route as
  ## a handle, wraps it and holds it. `root` is the contract the caller
  ## expects and `schema` its construction input. With no dispatcher,
  ## `onRouteEnd` may run before this returns, and also when it then fails
  ## (INTERFACE l.1450, l.1467).
  ?s.admit()
  var raw = LogosRouteHandle()
  s.withBinding:
    raw = ?materializeRaw(s.rc, route, root, schema)
  let h = ?wrapRoute(raw, onRouteEnd, user, s.dispatch)
  if not s.adopted(h):
    discard h.release()
    return err(closedMeanwhile())
  ok(h)

proc openRoute*(
    s: RouteSet,
    root: ContractRoot,
    schema: openArray[byte],
    access = LogosNSRuntimeControlRouteAccess(),
    cardinality = Cardinality.Single,
    provider = Opt.none(LogosNSRuntimeModuleProviderAddress),
    requestKey = "",
    onRouteEnd: RouteEndProc = nil,
    user: pointer = nil,
): Result[OpenedRoutes, InvocationFailure] =
  ## [SPEC RUNTIME §9.3] Establishes routes to the contract `root` and
  ## materializes each one (`materialize`). `requestKey` is fresh when empty.
  ## The establishment's own failure fails the whole; after it, each route has
  ## its own outcome in `routes`.
  ?s.admit()
  let req = LogosNSRuntimeControlEstablishRouteRequest(
    request_key:
      if requestKey.len == 0:
        freshKey()
      else:
        requestKey,
    contract: SchemaCommitment(schema_root: @root),
    cardinality: LogosNSRuntimeControlProviderRequirementCardinality(kind: cardinality),
    provider: provider,
    access: access,
  )
  var resp: LogosNSRuntimeControlEstablishRouteResponse
  s.withBinding:
    resp = call(
      s.rc, "establish_route", req, LogosNSRuntimeControlEstablishRouteResponse
    ).valueOr:
      return err(toFailure(error))
  # [SPEC RUNTIME l.3019-3020] The module-facing response.
  if resp.continuations.len > 0:
    return err(
      moduleError(
        "establish_route returned continuations to a module's own binding (RUNTIME l.3020)"
      )
    )
  for rec in resp.routes:
    if rec.state.kind != LogosNSRuntimeControlRouteStateKind.Ready:
      return err(
        moduleError(
          "establish_route returned route " & rec.route & " in state " & $rec.state.kind &
            " (RUNTIME l.3020)"
        )
      )
  var opened = OpenedRoutes(partial: resp.partial)
  for rec in resp.routes:
    var o = OpenedRoute(
      record: rec, handle: s.materialize(rec.route, root, schema, onRouteEnd, user)
    )
    o.record.invocation = Opt.none(LogosNSRuntimeControlInvocationDescriptor)
    opened.routes.add o
  ok(opened)

proc renewRoute*(
    s: RouteSet, route: string, requestKey = ""
): Result[LogosNSRuntimeControlRenewRouteResponse, InvocationFailure] =
  ## [SPEC RUNTIME §9.3] Renews a route; `requestKey` is fresh when empty.
  ## Returns the renewed route record and, for remote routes, its optional
  ## `session: renewal_session_outcome`.
  ?s.admit()
  let req = LogosNSRuntimeControlRenewRouteRequest(
    request_key:
      if requestKey.len == 0:
        freshKey()
      else:
        requestKey,
    route: route,
  )
  s.withBinding:
    result = call(s.rc, "renew_route", req, LogosNSRuntimeControlRenewRouteResponse)
      .mapErr(toFailure)

proc closeRoute*(
    s: RouteSet, route: string, reason = Opt.none(string)
): Result[LogosNSRuntimeControlCloseRouteResponse, InvocationFailure] =
  ## [SPEC RUNTIME §9.3] Closes a route. Its handle, if the set holds one,
  ## reports the end (`onRouteEnd`, NOT_READY, l.1455) and is still released
  ## through the set.
  ?s.admit()
  let req = LogosNSRuntimeControlCloseRouteRequest(route: route, reason: reason)
  s.withBinding:
    result = call(s.rc, "close_route", req, LogosNSRuntimeControlCloseRouteResponse)
      .mapErr(toFailure)

# Runtime Control calls --------------------------------------------------------------------

proc prepareRc*[Req, R](
    s: RouteSet,
    bare: string,
    req: Req,
    T: typedesc[R],
    onDone: CallDone[R],
    user: pointer = nil,
    timeoutMs: uint64 = 0,
    marked = false,
): Result[PreparedCall, InvocationFailure] =
  ## [DECISIONS G339, G464] A Runtime Control method's asynchronous call by its
  ## bare name, such as `get_self` (INTERFACE §2.9.1; RUNTIME §9.3), prepared
  ## through the set's binding (`consumert.prepareRc`): `req` is encoded, and
  ## the completion is decoded as `R` and handed to `onDone`, on the kit's
  ## module thread for a confined kit. A nonzero `timeoutMs` is its deadline.
  ## The set holds the call: `submit` it, and release it with `s.release(c)`
  ## or `close`, never from `onDone` (INTERFACE l.2043).
  mixin encode
  ?s.admit()
  let params = encode(req).valueOr:
    return err(failure(ecInvalidParams, "the request has no encoding: " & error))
  if not beginGate(gateOf(s)):
    return err(bindingReleased())
  let c = prepareRc(s.events, bare, params, T, onDone, user, timeoutMs, marked)
  endGate(gateOf(s))
  if c.isOk and not s.adopted(c.unsafeGet):
    discard c.unsafeGet.release()
    return err(closedMeanwhile())
  c

# Runtime Control subscriptions ------------------------------------------------------------

proc subscribe*[E](
    s: RouteSet,
    event: string,
    T: typedesc[E],
    onEvent: EventProc[E],
    onEnd: SubscriptionEndProc = nil,
    onInvalid: InvalidEventProc = nil,
    user: pointer = nil,
): Result[Subscription, InvocationFailure] =
  ## A Runtime Control event (INTERFACE l.3868) by its schema event identifier,
  ## such as `logos.runtime_control.module_state_changed_event`, decoded as `E`.
  ## `unsubscribe` it, or `close` the set.
  ?s.admit()
  if not beginGate(gateOf(s)):
    return err(bindingReleased())
  result = subscribeTyped(s.events, event, T, onEvent, onEnd, onInvalid, user)
  endGate(gateOf(s))
