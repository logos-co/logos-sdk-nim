## The route lease of a plain module, `logos_sdk/kit/lease` (logos-sdk-common
## docs/ROUTE-LEASE.md), over the mock of `support/leasemock`. The rules a whole module
## shows are rows of `lcn-conform` (`test_conform_lease`); here are the lease's own: its
## clock, its threads, and what happens between two of its steps.

import std/[atomics, importutils, locks, os, sequtils, sets, typedthreads]
import unittest2
import logos_sdk/codegen/[consumert, kitrt]
import logos_sdk/kit/remotereg
import ./support/leaseseen

const Renewed = Validity - 5_000 + 1
  ## after it, less than the floor of five seconds is left

type Rig = object
  rc: ptr MockRc
  set: RouteSet
  seen: ptr Seen
  lease: RouteLease

proc rig(key = "", validity = Validity): Rig =
  result.rc = newMock()
  result.rc.validity.store(validity)
  result.set = newRouteSet(addr result.rc.binding).expect("a set")
  result.seen = newSeen(result.rc)
  result.lease = leaseOn(result.set, result.rc, result.seen, key)

proc done(r: Rig) =
  ## The set's close, and that nothing was used after its release.
  check r.set.close().isOk
  for i in 0 ..< r.rc.made.load:
    check r.rc.handles[i].releases.load == 1
    check r.rc.handles[i].lateUses.load == 0
    check r.rc.handles[i].addr.subscriptions == 0
  check r.seen.overlaps.load == 0

template soon(cond: untyped): bool =
  eventually(
    proc(): bool =
      {.cast(gcsafe).}:
        cond
  )

proc read(l: RouteLease, needsMs = 0'u64): int =
  ## The number of the handle that served a call; minus the code of a failure.
  let r = l.invoke(MeterReadRequest(channel: 1), needsMs)
  if r.isOk:
    int(r.get.reading.value)
  else:
    -ord(r.error.code)

proc replace(r: Rig) =
  ## One more handle, beside the one there is.
  let h = r.lease.handle().expect("a handle")
  check r.lease.handleInstead(h).expect("another handle") != h

const
  NotAuthorised = -ord(ecNotAuthorised)
  NotReady = -ord(ecNotReady)
  Transport = -ord(ecTransport)

suite "route lease: opens and renewals (ROUTE-LEASE R1-R4)":
  test "one route to a contract with a schema":
    let r = rig()
    check newLease(RouteSet(nil), rcSchema().root, Schema).error.code == ecInvalidParams
    check newLease(r.set, rcSchema().root, []).error.code == ecInvalidParams
    check RouteLease(nil).handle().error.code == ecInvalidParams
    check RouteLease(nil).read == -ord(ecInvalidParams)
    check RouteLease(nil).close().error.code == ecInvalidParams
    r.done()

  test "opens at its first use, with the request key for that open only":
    let r = rig("my-key")
    check r.rc.establishes.load == 0
    check r.lease.routeId == ""
    check r.lease.leftMs.isNone and r.lease.expiresAt.isNone
    check r.lease.read == 0
    check r.lease.routeId == "route-1"
    check r.lease.leftMs == Opt.some(Validity)
    check r.lease.expiresAt == Opt.some(T0 + Validity)
    check r.rc.keyAt(0) == "my-key"
    r.rc.revoked[1].store(true)
    r.rc.handles[0].addr.endHandle(ecNotAuthorised)
    check r.lease.read == 1
    check r.rc.keyAt(1).len > 0 and r.rc.keyAt(1) != "my-key"
    check r.lease.routeId == "route-2"
    r.done()
    check r.rc.closes.load == 1 # the ended route has no name to close

  test "renews ahead of the expiry and keeps the handle":
    let r = rig()
    check r.lease.read == 0
    r.rc.advance(Validity - 6_000) # a tenth of the validity is left, and more than 5 s
    check r.lease.read == 0
    check r.rc.renews.load == 0
    r.rc.advance(1)
    check r.lease.read == 0
    check r.rc.renews.load == 1
    check r.rc.materializing.load == 1
    check r.lease.leftMs == Opt.some(Validity)
    # A call that needs more than what is left, and one whose need no renewal can meet:
    # the blocking form then takes the handle for what it has.
    r.rc.advance(30_000)
    check r.lease.read(30_001) == 0
    check r.rc.renews.load == 2
    check r.lease.read(Validity + 1) == 0
    check r.rc.renews.load == 3
    check r.seen.replaced.load == 0
    r.done()
    check r.rc.closes.load == 1

  test "without expires_at it never renews":
    let r = rig(validity = 0)
    check r.lease.read == 0
    r.rc.advance(1_000_000_000)
    check r.lease.read(high(uint64)) == 0
    check r.lease.leftMs == Opt.some(high(uint64))
    check r.lease.renewIfDue().isOk
    check r.rc.renews.load == 0
    r.done()

  test "a failed renewal keeps the handle, and pauses [G1402]":
    let r = rig()
    check r.lease.read == 0
    r.rc.advance(Renewed)
    r.rc.renewCode.store(int32(ord(ecTransport)))
    check r.lease.renewIfDue().error.code == ecTransport
    check r.lease.read == 0
    check r.lease.read == 0
    check r.rc.renews.load == 1
    # Half of what is left has passed.
    r.rc.advance(2_500)
    check r.lease.read == 0
    check r.rc.renews.load == 2
    # A call that needs more than what is left has the renewal's failure.
    r.rc.advance(2_000)
    check r.lease.read(10_000) == Transport
    r.rc.renewCode.store(0)
    r.rc.advance(400)
    check r.lease.read(10_000) == 0
    r.done()

  test "a renewal that gains nothing pauses, and a gain ends the pause":
    let r = rig()
    check r.lease.read == 0
    r.rc.advance(Renewed)
    r.rc.session.store(seUnconfirmed)
    r.rc.validity.store(4_999) # the same end once more
    check r.lease.read == 0
    let first = r.rc.renews.load
    for _ in 0 ..< 5:
      check r.lease.read == 0
    check r.rc.renews.load == first
    r.rc.session.store(seNone)
    r.rc.validity.store(Validity)
    r.rc.advance(2_501)
    check r.lease.read == 0
    check r.rc.renews.load == first + 1
    check r.lease.leftMs == Opt.some(Validity)
    r.done()

  test "renews on demand, also in the pause [G1411]":
    let r = rig()
    check r.lease.renewNow().isOk # the open is its answer
    check r.rc.establishes.load == 1 and r.rc.renews.load == 0
    r.rc.advance(1_000)
    check r.lease.renewNow().isOk
    check r.rc.renews.load == 1
    check r.lease.leftMs == Opt.some(Validity)
    r.rc.renewCode.store(int32(ord(ecTransport)))
    check r.lease.renewNow().error.code == ecTransport
    check r.lease.renewNow().error.code == ecTransport
    check r.rc.renews.load == 3
    check r.lease.read == 0
    # It begins no pause: a renewal that comes due soon after is not held back.
    r.rc.advance(Validity - 7_000)
    check r.lease.renewNow().error.code == ecTransport
    r.rc.advance(1_100)
    r.rc.renewCode.store(0)
    check r.lease.read == 0
    check r.rc.renews.load == 5
    r.done()

  test "renewed on demand, and the new handle cannot be made [G1411]":
    let r = rig()
    check r.lease.read == 0
    r.rc.session.store(seNotContinued)
    r.rc.materializeCode.store(int32(ord(ecTransport)))
    r.rc.advance(1_000)
    # The Runtime renewed the route, and the lease has a handle.
    check r.lease.renewNow().isOk
    check r.rc.renews.load == 1 and r.rc.made.load == 1
    # A use that needs more than that one has left hears why there is no other.
    check r.lease.handle(Validity).error.code == ecTransport
    check r.lease.read == 0
    check r.rc.renews.load == 2 and r.rc.made.load == 1
    r.rc.materializeCode.store(0)
    r.done()

  test "after the handle's end the route is renewed first [G1400]":
    let r = rig()
    check r.lease.read == 0
    r.rc.handles[0].addr.endHandle(ecTransport)
    check r.lease.leftMs.isNone
    r.rc.advance(1)
    check r.lease.read == 1
    check r.rc.renews.load == 1
    check r.rc.establishes.load == 1 # the route went on
    check r.seen.replaced.load == 1 and r.seen.reopened.load == 0
    # Refused NOT_AUTHORISED or NOT_READY: the route is over too.
    r.rc.revoked[1].store(true)
    r.rc.handles[1].addr.endHandle(ecNotAuthorised)
    check r.lease.read == 2
    check r.rc.establishes.load == 2
    r.rc.closed[2].store(true)
    r.rc.handles[2].addr.endHandle(ecNotReady)
    check r.lease.read == 3
    check r.rc.establishes.load == 3
    # Any other failure opens nothing.
    r.rc.renewCode.store(int32(ord(ecTransport)))
    r.rc.handles[3].addr.endHandle(ecNotReady)
    check r.lease.read == Transport
    check r.rc.establishes.load == 3
    r.done()

  test "a late renewal that is refused opens a new route":
    let r = rig()
    check r.lease.read == 0
    r.rc.advance(Validity + 1)
    check r.lease.read == 1
    check r.rc.renews.load == 1
    check r.rc.establishes.load == 2
    check r.seen.reopened.load == 1
    r.done()

  test "an open that is refused is asked again by the next use":
    let r = rig()
    r.rc.establishCode.store(int32(ord(ecNotAuthorised)))
    check r.lease.read == NotAuthorised
    r.rc.establishCode.store(0)
    check r.lease.read == 0
    check r.rc.establishes.load == 2
    # A handle that cannot be made: the route stays, and is renewed for one.
    r.rc.materializeCode.store(int32(ord(ecTransport)))
    r.rc.handles[0].addr.endHandle(ecTransport)
    check r.lease.read == Transport
    r.rc.materializeCode.store(0)
    check r.lease.read == 1
    check r.rc.establishes.load == 2
    r.done()

  test "a new route whose handle cannot be made does not bring back the old route's":
    let r = rig()
    let h = r.lease.handle().expect("a handle")
    # It refused a call, so the refused renewal opens a new route (R4).
    r.rc.renewCode.store(int32(ord(ecNotReady)))
    r.rc.materializeCode.store(int32(ord(ecTransport)))
    check r.lease.handleInstead(h).error.code == ecTransport
    check r.lease.routeId == "route-2"
    r.rc.renewCode.store(0)
    r.rc.materializeCode.store(0)
    check r.lease.handle().expect("the new route's handle") != h
    check r.rc.establishes.load == 2
    r.done()

  test "what a renewal says of the session [SPEC RUNTIME l.3598-3643]":
    let r = rig()
    check r.lease.read == 0
    r.rc.session.store(seContinued)
    r.rc.advance(Renewed)
    check r.lease.read == 0
    check r.lease.leftMs == Opt.some(Validity)
    check r.rc.made.load == 1
    r.rc.session.store(seNotContinued)
    r.rc.advance(Renewed)
    check r.lease.read == 1 # the renewal gave a descriptor, for one new handle
    check r.rc.establishes.load == 1
    # Beside a live handle it may be on the old session, so the end stays. The same
    # answer once more makes no other handle; the link lives, so it is a success.
    check r.lease.leftMs == Opt.some(Validity - Renewed)
    check r.lease.renewNow().isOk
    check r.lease.read == 1
    check r.rc.made.load == 2
    r.rc.session.store(seUnconfirmed)
    check r.lease.renewNow().isOk
    check r.lease.read == 1 # nothing is known of a new end
    check r.lease.leftMs == Opt.some(Validity - Renewed)
    r.rc.handles[1].addr.endHandle(ecTransport)
    check r.lease.read == NotReady # no handle to give
    r.rc.session.store(seNotContinued)
    check r.lease.read == 2
    check r.lease.leftMs == Opt.some(Validity)
    r.done()

# Handles -------------------------------------------------------------------------------

proc noted(
    outcome: Result[MeterReadResponse, InvocationFailure], user: pointer
) {.nimcall, gcsafe, raises: [].} =
  let s = cast[ptr Seen](user)
  s.got.store(
    if outcome.isOk:
      int(outcome.unsafeGet.reading.value) + 1
    else:
      -1
  )

suite "route lease: handles (ROUTE-LEASE R5)":
  test "a replaced handle stays until its own end":
    let r = rig()
    check r.lease.read == 0
    r.replace()
    check r.lease.read == 1
    check r.rc.handles[0].releases.load == 0
    r.rc.handles[0].addr.endHandle(ecNotReady)
    check r.lease.read == 1
    check r.rc.handles[0].releases.load == 1
    # At most four that have not ended: the oldest goes.
    for i in 2 .. 8:
      r.replace()
      check r.lease.read == i
    for i in 0 .. 8:
      check r.rc.handles[i].releases.load == (if i <= 3: 1 else: 0)
    check LeaseRetiredKept == 4
    r.done()

  test "a prepared call keeps its handle":
    let r = rig()
    r.rc.manual.store(true)
    let c = r.lease.prepareInvoke(MeterReadRequest(channel: 1), noted, r.seen).expect(
        "a call"
      )
    c.submit()
    r.replace()
    check r.lease.read == 1
    r.rc.handles[0].addr.endHandle(ecNotReady)
    check r.lease.read == 1
    check r.rc.handles[0].releases.load == 0
    r.rc.pending("read").finish()
    check r.seen.got.load == 1
    check c.release().isOk
    check r.lease.read == 1
    check r.rc.handles[0].releases.load == 1
    r.done()

  test "the consumer does not release a lease's handle":
    let r = rig()
    let h = r.lease.handle().expect("a handle")
    check h.release().error.code == ecInvalidParams
    check r.set.release(h).error.code == ecInvalidParams
    check r.lease.read == 0
    r.done()

  test "closes its route and its handles once, and nothing works after it":
    let r = rig()
    let sub = r.lease.listen(r.seen)
    check r.lease.read == 0
    check r.lease.close().isOk
    check r.rc.closes.load == 1
    check r.rc.handles[0].releases.load == 1
    check r.lease.close().isOk
    check r.lease.isDone
    check r.lease.read == NotReady
    check r.lease.handle().error.code == ecNotReady
    check r.lease.renewNow().error.code == ecNotReady
    check r.lease.renewIfDue().error.code == ecNotReady
    check r.lease.leftMs.isNone
    check r.lease.subscribe(MeterChangedEvent, seenEvent, user = r.seen).error.code ==
      ecNotReady
    check sub.unsubscribe().isOk
    check r.seen.subEnded.load == 0 and r.seen.ended.load == 0
    check r.rc.closes.load == 1
    r.done()
    check r.rc.closes.load == 1

  test "a set closes its leases, and a use after that finds a closed one":
    let r = rig()
    let other = leaseOn(r.set, r.rc, newSeen(r.rc))
    check r.lease.read == 0
    check other.read == 1
    r.done()
    check r.rc.closes.load == 2
    check r.lease.read == NotReady
    check r.lease.handle().error.code == ecNotReady
    check r.lease.renewNow().error.code == ecNotReady
    check r.lease.subscribe(MeterChangedEvent, seenEvent, user = r.seen).error.code ==
      ecNotReady
    check r.lease.leftMs.isNone and r.lease.isDone
    check r.lease.close().isOk
    # The set's memory is gone: only an AddressSanitizer run sees a read of it.
    check newLease(r.set, rcSchema().root, Schema).error.code == ecInvalidParams

# Retries -------------------------------------------------------------------------------

suite "route lease: calls once more (ROUTE-LEASE R7)":
  test "once, on another handle, and only what never reached the provider":
    let r = rig()
    check r.lease.read == 0
    for code in [ecNotAuthorised, ecNotReady]:
      let n = r.rc.made.load - 1
      r.rc.handles[n].code.store(int32(ord(code)))
      check r.lease.read == n + 1
      check r.rc.handles[n + 1].calls.load == 1
    let n = r.rc.made.load - 1
    for code in [ecTransport, ecTimeout, ecModule, ecInvalidParams, ecCancelled]:
      let before = r.rc.handles[n].calls.load
      r.rc.handles[n].code.store(int32(ord(code)))
      check r.lease.read == -ord(code)
      check r.rc.handles[n].calls.load == before + 1
      check r.rc.made.load == n + 1
    r.done()

  test "the second answer stands":
    let r = rig()
    r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "route":
        for i in 0 ..< rc.made.load:
          rc.handles[i].code.store(int32(ord(ecNotReady)))
    check r.lease.read == NotReady
    check r.rc.made.load == 2
    check r.rc.handles[0].calls.load == 1 and r.rc.handles[1].calls.load == 1
    r.rc.hook = nil
    r.done()

  test "the first failure stands when there is no other handle":
    let r = rig()
    check r.lease.read == 0
    r.rc.handles[0].code.store(int32(ord(ecNotAuthorised)))
    r.rc.renewCode.store(int32(ord(ecTransport)))
    check r.lease.read == NotAuthorised
    check r.rc.handles[0].calls.load == 2
    r.done()

  test "handleInstead by hand":
    let r = rig()
    let h = r.lease.handle().expect("a handle")
    let other = r.lease.handleInstead(h).expect("another handle")
    check other != h
    check r.rc.renews.load == 1 and r.rc.establishes.load == 1
    # The lease has replaced `h` already: no renewal more.
    check r.lease.handleInstead(h).expect("the current one") == other
    check r.rc.renews.load == 1
    r.done()

  test "in a handler of its route: another handle, no second route, no event lost [G1413]":
    let r = rig()
    let sub = r.lease.listen(r.seen)
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      if s.count == 1:
        for v in [2'u64, 3]:
          s.rc.publish(v)
        let a = s.lease.invoke(MeterReadRequest(channel: 1))
        s.got.store(
          if a.isOk:
            int(a.unsafeGet.reading.value) + 1
          else:
            -1
        )
        s.rc.publish(4)
    r.rc.handles[0].addr.deliver(1)
    check soon(r.seen.count >= 4)
    # The last one twice, when it came while both parts were there.
    check r.seen.events.deduplicate(isSorted = true) == @[1'u64, 2, 3, 4]
    check r.seen.got.load == 2 # the second handle served it
    check r.rc.establishes.load == 1
    check r.rc.renews.load == 1
    check r.seen.subEnded.load == 0
    check sub.unsubscribe().isOk
    r.done()

  test "in a handler, a refused renewal opens nothing and the first failure stands":
    let r = rig()
    discard r.lease.listen(r.seen)
    r.rc.renewCode.store(int32(ord(ecNotAuthorised)))
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      let a = s.lease.invoke(MeterReadRequest(channel: 1))
      s.got.store(
        if a.isOk:
          1
        else:
          -ord(a.unsafeError.code)
      )
    r.rc.handles[0].addr.deliver(1)
    check r.seen.got.load == NotReady # the SDK's own refusal, not the renewal's
    check r.rc.establishes.load == 1
    check r.rc.made.load == 1
    check r.lease.read == 0 # and the handle does not count as ended
    check r.rc.establishes.load == 1
    r.done()

  test "in a handler, a handle that ends during the renewal has ended: a new route":
    let r = rig()
    discard r.lease.listen(r.seen)
    r.rc.renewCode.store(int32(ord(ecNotReady)))
    r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "renew_route":
        rc.handles[0].addr.endHandle(ecNotReady)
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      let a = s.lease.invoke(MeterReadRequest(channel: 1))
      s.got.store(
        if a.isOk:
          int32(a.unsafeGet.reading.value)
        else:
          -1
      )
    r.rc.handles[0].addr.deliver(1)
    check r.seen.got.load == 1
    check r.rc.renews.load == 1
    check r.rc.establishes.load == 2
    r.rc.hook = nil
    r.done()

# Subscriptions ----------------------------------------------------------------------------

type Work = object
  r: Rig
  lease: RouteLease
  stop: ptr Atomic[bool]
  bad: ptr Atomic[int]
  served: ptr Atomic[int]

proc publishRest(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    for v in 2'u64 .. 2_001:
      w.r.rc.publish(v)
      w.r.rc.sent += 1

var slowSub = LeaseSubscription()
var providerRuns, gaveUp: Atomic[bool]

proc provide(w: Work) {.thread.} =
  ## A run of the provider's thread, which answers a call only after it.
  providerRuns.store(true)
  w.publishRest()
  providerRuns.store(false)

const Kept = uint64(LeaseEventsKept)

proc inOrder(s: ptr Seen, last: uint64): bool =
  ## It heard 1 to `last`, each once.
  s.events == toSeq(1'u64 .. last)

proc different(s: ptr Seen): int =
  s.events.toHashSet.len

proc publishOne(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    w.r.rc.handles[0].addr.deliver(1)

proc isIdle(l: RouteLease): bool =
  ## Nothing that a use has begun is still to be told or tried. For a test that moves the
  ## clock while a thread of the lease's tries: the next pause is set at the end of a try.
  privateAccess(typeof(l[]))
  acquire(l.lock)
  result = l.tellFirst == nil and not l.telling
  release(l.lock)

proc refuse(rc: ptr MockRc, code: ErrorCode) =
  ## What every `subscribe` answers from now on.
  rc.subscribeCode.store(int32(ord(code)))

proc triesAfter(r: Rig, ms: uint64): int =
  ## How often a resubscription was tried once `ms` more have passed, with a use at least
  ## every second.
  var left = ms
  while true:
    let step = min(left, 1_000)
    r.rc.advance(step)
    check r.lease.renewIfDue().isOk
    left -= step
    if left == 0:
      return r.rc.subscribes.load - 1

proc goesOn(r: Rig): bool =
  ## Its subscription's end was not told, nor will be.
  sleep(20)
  r.seen.subEnded.load == 0

proc endedWith(r: Rig, code: ErrorCode): bool =
  ## Its subscription's end was told, once.
  soon(r.seen.subEnded.load == 1) and r.seen.subEndCode.load == ord(code)

suite "route lease: subscriptions it carries (ROUTE-LEASE R6)":
  test "stays on its handle across a renewal, and moves before the hook":
    let r = rig()
    let sub = r.lease.listen(r.seen)
    r.rc.advance(Renewed)
    check r.lease.renewIfDue().isOk
    check r.rc.handles[0].addr.subscriptions == 1
    r.replace()
    check r.rc.made.load == 2
    check r.seen.replaced.load == 1 and r.seen.movedFirst.load == 1
    check r.seen.oldIndex.load == 0 and r.seen.newIndex.load == 1
    check r.rc.handles[0].addr.subscriptions == 0
    check r.rc.handles[1].addr.subscriptions == 1
    r.rc.handles[1].addr.deliver(7)
    check r.seen.events == @[7'u64]
    # A handle's end is not the subscription's.
    r.rc.handles[1].addr.endHandle(ecTransport)
    check r.seen.subEnded.load == 0
    r.rc.advance(1)
    check r.lease.renewIfDue().isOk
    r.rc.last.deliver(8)
    check r.seen.events == @[7'u64, 8]
    check sub.unsubscribe().isOk
    check r.rc.last.subscriptions == 0
    check sub.unsubscribe().isErr
    r.done()

  test "ends by its own end, once":
    let r = rig()
    let sub = r.lease.listen(r.seen)
    r.rc.last.endSubscriptions(ecNotAuthorised)
    check r.seen.subEnded.load == 1
    check r.seen.subEndCode.load == ord(ecNotAuthorised)
    r.replace()
    check r.rc.last.subscriptions == 0
    check r.seen.subEnded.load == 1
    check sub.unsubscribe().isOk
    r.done()

  test "a resubscription that is refused is tried at the next move, unless for good":
    let r = rig()
    discard r.lease.listen(r.seen)
    proc refuseWith(r: Rig, code: ErrorCode) =
      r.rc.hookUser = cast[pointer](ord(code))
      r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
        if what == "materialize":
          rc.handles[rc.made.load].subscribeCode.store(int32(cast[int](rc.hookUser)))

    r.refuseWith(ecNotReady)
    r.replace()
    check r.seen.subEnded.load == 0
    r.rc.handles[0].addr.deliver(1) # the old part goes on
    check r.seen.events == @[1'u64]
    r.rc.hook = nil
    r.replace()
    check r.rc.handles[0].addr.subscriptions == 0
    r.rc.handles[2].addr.deliver(2)
    check r.seen.events == @[1'u64, 2]
    r.refuseWith(ecMethodNotFound)
    r.replace()
    check soon(r.seen.subEnded.load == 1)
    check r.seen.subEndCode.load == ord(ecMethodNotFound)
    r.rc.hook = nil
    r.done()

  test "a refused resubscription is tried again on a handle that stays [G1417]":
    let r = rig()
    discard r.lease.listen(r.seen)
    r.rc.refuse(ecNotReady)
    r.rc.handles[0].addr.endHandle(ecNotReady)
    check r.triesAfter(0) == 1
    check r.triesAfter(999) == 1
    check r.triesAfter(1) == 2
    check r.triesAfter(1_999) == 2
    check r.triesAfter(1) == 3
    check r.rc.handles[0].releases.load == 1
    r.rc.subscribeCode.store(0)
    check r.triesAfter(3_999) == 3
    check r.triesAfter(1) == 4
    check r.rc.handles[1].addr.subscriptions == 1
    r.rc.handles[1].addr.deliver(1)
    check r.seen.events == @[1'u64]
    check r.triesAfter(100_000) == 4
    check r.rc.made.load == 2
    # The next time begins with the short pause again, and with the count.
    r.rc.refuse(ecTransport)
    r.rc.handles[1].addr.endHandle(ecTransport)
    check r.triesAfter(0) == 5
    check r.triesAfter(1_000) == 6 # the fifth refusal, but only the second in a row
    r.rc.subscribeCode.store(0)
    check r.triesAfter(2_000) == 7
    r.rc.handles[2].addr.deliver(2)
    check r.seen.events == @[1'u64, 2]
    check r.goesOn
    r.done()

  test "a refusal that stays ends it, at the fifth in a row and after 15 s [G1417]":
    for (code, last) in [
      (ecNotAuthorised, ecNotReady),
      (ecNotReady, ecTransport),
      (ecTransport, ecNotAuthorised),
    ]:
      let r = rig()
      discard r.lease.listen(r.seen)
      r.rc.refuse(code)
      r.rc.handles[0].addr.endHandle(ecNotReady)
      for (ms, tries) in [(0, 1), (1_000, 2), (2_000, 3), (4_000, 4), (7_999, 4)]:
        check r.triesAfter(uint64(ms)) == tries
      check r.goesOn
      r.rc.refuse(last)
      check r.triesAfter(1) == 5
      check r.endedWith(last)
      check r.triesAfter(100_000) == 5
      r.rc.subscribeCode.store(0)
      check r.triesAfter(100_000) == 5
      check r.endedWith(last)
      r.done()

  test "a refusal that stays, beside an old handle that ended and is kept [G1417]":
    # A call keeps it, so it is not released, and the tries are made on a thread of the
    # lease's. Nothing comes from it any more all the same.
    let r = rig()
    discard r.lease.listen(r.seen)
    r.rc.manual.store(true)
    let user = newSeen(r.rc)
    let c =
      r.lease.prepareInvoke(MeterReadRequest(channel: 1), noted, user).expect("a call")
    r.rc.refuse(ecNotReady)
    r.rc.handles[0].addr.endHandle(ecNotReady)
    check soon(
      block:
        r.rc.advance(1_000)
        r.lease.renewIfDue().isOk and r.seen.subEnded.load == 1
    )
    check r.rc.subscribes.load - 1 == 5
    check r.rc.handles[0].releases.load == 0
    check r.endedWith(ecNotReady)
    check c.release().isOk
    r.done()

  test "a refusal that stays, with a use every 10 s [G1417]":
    let r = rig()
    discard r.lease.listen(r.seen)
    r.rc.refuse(ecNotReady)
    r.rc.handles[0].addr.endHandle(ecNotReady)
    check r.triesAfter(0) == 1
    for tries in 2 .. 5:
      check r.goesOn
      r.rc.advance(10_000)
      check r.lease.renewIfDue().isOk
      check r.rc.subscribes.load - 1 == tries
    check r.endedWith(ecNotReady)
    r.done()

  test "refusals at replacements in a moment end nothing before the 15 s [G1417]":
    for atAUse in [true, false]:
      let r = rig()
      discard r.lease.listen(r.seen)
      r.rc.refuse(ecNotReady)
      r.rc.handles[0].addr.endHandle(ecNotReady)
      check r.triesAfter(0) == 1
      for tries in 2 .. 6:
        r.rc.advance(100)
        r.replace()
        check r.rc.subscribes.load - 1 == tries
      check r.rc.handles[0].releases.load == 1
      check r.goesOn
      if atAUse:
        check r.triesAfter(29_999) == 6 # each of the six doubled the pause
        check r.goesOn
        check r.triesAfter(1) == 7
      else:
        r.rc.advance(14_499)
        r.replace()
        check r.rc.subscribes.load - 1 == 7
        check r.goesOn
        r.rc.advance(1)
        r.replace()
        check r.rc.subscribes.load - 1 == 8
      check r.endedWith(ecNotReady)
      r.done()

  test "one try is for all that wait, and doubles the pause once [G1417]":
    let r = rig()
    discard r.lease.listen(r.seen)
    var others: seq[ptr Seen]
    for _ in 0 ..< 8:
      others.add newSeen(r.rc)
      discard r.lease.listen(others[^1])
    r.rc.refuse(ecNotReady)
    r.rc.handles[0].addr.endHandle(ecNotReady)
    for (ms, tries) in [(0, 9), (999, 9), (1, 18), (1_999, 18), (1, 27), (3_999, 27)]:
      check r.triesAfter(uint64(ms)) - 8 == tries
    r.rc.subscribeCode.store(0)
    check r.triesAfter(1) - 8 == 36
    check r.rc.handles[1].addr.subscriptions == 9
    r.rc.handles[1].addr.deliver(1)
    check r.goesOn
    for s in others & r.seen:
      check s.events == @[1'u64]
      check s.subEnded.load == 0
    r.done()

  test "a refused open makes no try, and counts nothing [G1417]":
    let r = rig()
    discard r.lease.listen(r.seen)
    r.rc.refuse(ecNotReady)
    r.rc.handles[0].addr.endHandle(ecNotReady)
    check r.triesAfter(0) == 1
    r.rc.renewCode.store(int32(ord(ecNotReady)))
    r.rc.establishCode.store(int32(ord(ecNotReady)))
    r.rc.handles[1].addr.endHandle(ecNotReady)
    for _ in 0 ..< 100:
      r.rc.advance(1_000)
      check r.lease.renewIfDue().isErr
    check r.rc.subscribes.load - 1 == 1
    check r.goesOn
    r.rc.renewCode.store(0)
    r.rc.establishCode.store(0)
    check r.triesAfter(0) == 2
    check r.triesAfter(1_999) == 2
    r.rc.subscribeCode.store(0)
    check r.triesAfter(1) == 3
    r.rc.last.deliver(1)
    check r.seen.events == @[1'u64]
    check r.goesOn
    r.done()

  test "a close in the pause is the last of it [G1417]":
    let r = rig()
    discard r.lease.listen(r.seen)
    r.rc.refuse(ecNotReady)
    r.rc.handles[0].addr.endHandle(ecNotReady)
    check r.triesAfter(0) == 1
    check r.triesAfter(1_000) == 2
    check r.lease.close().isOk
    for _ in 0 ..< 100:
      r.rc.advance(1_000)
      check r.lease.renewIfDue().isErr
    check r.rc.subscribes.load - 1 == 2
    check r.goesOn
    r.done()

  test "with uses in a handler only, the tries are made outside it and count [G1417]":
    # [ROUTE-LEASE R7] Inside it this SDK would refuse them.
    for stays in [false, true]:
      let r = rig()
      let user = newSeen(r.rc)
      user.lease = r.lease
      discard r.lease.listen(r.seen)
      r.rc.refuse(ecNotReady)
      r.rc.handles[0].addr.endHandle(ecNotReady)
      check r.triesAfter(0) == 1
      r.rc.subscribeCode.store(0)
      discard r.lease.listen(user)
      check r.rc.subscribes.load == 3
      if stays:
        r.rc.refuse(ecTransport)
      user.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
        for _ in 0 ..< 15:
          s.rc.advance(1_000)
          if s.lease.renewIfDue().isErr:
            s.got.store(-1)
          if not soon(s.lease.isIdle):
            s.got.store(-2)
      r.rc.handles[1].addr.deliver(1)
      check user.got.load == 0
      if stays:
        check soon(r.rc.subscribes.load == 7)
        check r.endedWith(ecTransport)
      else:
        check soon(r.rc.handles[1].addr.subscriptions == 2)
        check r.rc.subscribes.load == 4
        user.inEvent = nil
        r.rc.handles[1].addr.deliver(2)
        check soon(r.seen.events == @[2'u64])
        check r.goesOn
      r.done()

  test "a refused resubscription waits while the old part delivers [G1417]":
    let r = rig()
    discard r.lease.listen(r.seen)
    r.rc.refuse(ecNotReady)
    r.replace()
    var tries = 1
    for pause in [1_000'u64, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000]:
      check r.triesAfter(pause - 1) == tries
      inc tries
      check r.triesAfter(1) == tries
    check r.rc.handles[0].addr.subscriptions == 1
    r.rc.handles[0].addr.deliver(1)
    check r.seen.events == @[1'u64]
    r.rc.handles[0].addr.endHandle(ecNotAuthorised)
    check r.triesAfter(29_999) == tries
    check r.goesOn
    check r.triesAfter(1) == tries + 1
    check r.endedWith(ecNotReady)
    r.done()

  test "one that has its end, and a handler that runs, is not tried again [G1417]":
    let r = rig()
    let other = newSeen(r.rc)
    discard r.lease.listen(r.seen)
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      s.got.store(1)
      s.awaitGate()
    var t: Thread[Work]
    createThread(t, publishOne, Work(r: r))
    check soon(r.seen.got.load == 1)
    r.rc.refuse(ecMethodNotFound)
    r.replace()
    check soon(r.lease.isIdle)
    check r.rc.subscribes.load == 2
    r.rc.subscribeCode.store(0)
    # Another one is tried again meanwhile, on a thread of the lease's while that runs.
    discard r.lease.listen(other)
    r.rc.refuse(ecNotReady)
    r.replace()
    check soon(r.lease.isIdle)
    check r.rc.subscribes.load == 5 # both, as at each move
    discard r.triesAfter(1_000)
    check soon(r.lease.isIdle)
    check r.rc.subscribes.load == 6
    discard r.triesAfter(2_000)
    check soon(r.lease.isIdle)
    check r.rc.subscribes.load == 7
    check r.seen.subEnded.load == 0
    r.seen.gate.store(true)
    joinThread(t)
    check soon(r.seen.subEnded.load == 1)
    check r.seen.subEndCode.load == ord(ecMethodNotFound)
    check r.rc.subscribes.load == 7
    check other.subEnded.load == 0
    r.done()

  test "an unsubscribe inside its own handler is the last of it":
    let r = rig()
    var sub {.global.}: LeaseSubscription
    {.cast(gcsafe).}:
      sub = r.lease.listen(r.seen)
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        s.got.store(if sub.unsubscribe().isOk: 1 else: -1)
    r.rc.last.deliver(1)
    check r.seen.got.load == 1
    r.rc.last.deliver(2)
    check r.seen.events == @[1'u64]
    r.done()

  test "what waits for a handler moves with it: each event once, in order [G1412]":
    let r = rig()
    let sub = r.lease.listen(r.seen)
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      s.got.store(1)
      s.awaitGate()
    var t: Thread[Work]
    createThread(t, publishOne, Work(r: r))
    check soon(r.seen.got.load == 1)
    r.rc.handles[0].addr.deliver(2)
    r.rc.handles[0].addr.deliver(3)
    r.replace() # returns, with the handler still in 1
    check r.seen.count == 1
    check soon(r.rc.handles[1].addr.subscriptions == 1)
    r.rc.handles[1].addr.deliver(4)
    r.replace()
    check soon(r.rc.handles[2].addr.subscriptions == 1)
    r.rc.handles[2].addr.deliver(5)
    r.seen.gate.store(true)
    joinThread(t)
    check soon(r.seen.count == 5)
    check r.seen.events == @[1'u64, 2, 3, 4, 5]
    check sub.unsubscribe().isOk
    r.done()

  test "what the new part brings during a move comes after what the old one had left":
    let r = rig()
    let sub = r.lease.listen(r.seen)
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      s.got.store(1)
      s.awaitGate()
    r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "unsubscribe" and rc.made.load == 2:
        rc.handles[1].addr.deliver(4)
        rc.handles[0].addr.deliver(3)
    var t: Thread[Work]
    createThread(t, publishOne, Work(r: r))
    check soon(r.seen.got.load == 1)
    r.rc.handles[0].addr.deliver(2)
    r.replace()
    check soon(r.rc.handles[0].addr.subscriptions == 0)
    r.seen.gate.store(true)
    joinThread(t)
    check soon(r.seen.count == 4)
    check r.seen.events == @[1'u64, 2, 3, 4]
    r.rc.hook = nil
    check sub.unsubscribe().isOk
    r.done()

  test "an end that waits is told once, after the events, whichever part it came to":
    for own in [true, false]:
      let r = rig()
      discard r.lease.listen(r.seen)
      r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
        s.got.store(1)
        s.awaitGate()
      r.seen.inSubEnd = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
        s.endCode.store(s.count)
      var t: Thread[Work]
      createThread(t, publishOne, Work(r: r))
      check soon(r.seen.got.load == 1)
      r.rc.handles[0].addr.deliver(2)
      if own:
        r.rc.handles[0].addr.endSubscriptions(ecNotAuthorised)
      r.replace()
      if not own:
        check soon(r.rc.handles[1].addr.subscriptions == 1)
        r.rc.handles[1].addr.endSubscriptions(ecNotAuthorised)
      check r.seen.subEnded.load == 0
      r.seen.gate.store(true)
      joinThread(t)
      check soon(r.seen.subEnded.load == 1)
      check r.seen.endCode.load == 2 # events heard before it
      r.replace()
      check r.seen.subEnded.load == 1
      check r.rc.last.subscriptions == 0
      r.done()

  test "one event past the bound ends the subscription, and only that one (G339)":
    # What the slow handler does after them: nothing, a close, an unsubscribe, or a call.
    for what in 0 .. 3:
      let r = rig()
      let beside = newSeen(r.rc)
      discard r.lease.listen(beside)
      {.cast(gcsafe).}:
        slowSub = r.lease.listen(r.seen)
      r.seen.endCode.store(what)
      r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
        s.got += 1
        if s.got.load > 1:
          return
        s.awaitGate()
        case s.endCode.load
        of 1:
          discard s.lease.close()
        of 2:
          {.cast(gcsafe).}:
            s.invalid.store(1 + ord(slowSub.unsubscribe().isOk))
        of 3:
          s.invalid.store(1 + ord(s.lease.invoke(MeterReadRequest(channel: 1)).isOk))
        else:
          discard
      var t, more: Thread[Work]
      createThread(t, publishOne, Work(r: r))
      check soon(r.seen.got.load == 1)
      # Its events now come from another handle's thread, which the handler does not hold.
      r.replace()
      check soon(r.rc.handles[0].addr.subscriptions == 0)
      createThread(more, publishRest, Work(r: r))
      check soon(r.rc.sent.load == 2_000) # nothing holds the sender
      check r.seen.count == 1 and r.seen.subEnded.load == 0
      r.seen.gate.store(true)
      joinThread(t)
      joinThread(more)
      if what in [0, 3]:
        check soon(r.seen.subEnded.load == 1)
        check r.seen.subEndCode.load == ord(ecModule)
        check r.seen.inOrder(1 + Kept)
        # The binding was asked to end it, and the lease and the other one go on.
        check r.lease.read >= 0
        r.rc.last.deliver(2_002)
        check soon(beside.inOrder(2_002))
        check beside.subEnded.load == 0
        check r.rc.last.subscriptions == 1
        check r.seen.count == 1 + LeaseEventsKept and r.seen.subEnded.load == 1
      else:
        check r.seen.count == 1 and r.seen.subEnded.load == 0
      if what > 1:
        check r.seen.invalid.load == 2
      r.done()

  test "a handler may call the provider whose thread brings events past the bound":
    # [SPEC INTERFACE l.1929-1931] A provider that publishes and answers on one thread: a
    # call waits until its run of events is over.
    for byHandle in [false, true]:
      let r = rig()
      discard r.lease.listen(r.seen)
      providerRuns.store(false)
      gaveUp.store(false)
      r.seen.endCode.store(ord(byHandle))
      r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
        s.got += 1
        if s.got.load > 1:
          return
        s.awaitGate()
        if s.endCode.load == 1:
          let h = s.lease.handle()
          s.invalid.store(
            1 + ord(h.isOk and invoke(h.unsafeGet, MeterReadRequest(channel: 1)).isOk)
          )
        else:
          s.invalid.store(1 + ord(s.lease.invoke(MeterReadRequest(channel: 1)).isOk))
      r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
        if what == "unsubscribe" and rc.made.load == 2:
          # During the move, so that a thread of the lease's has the handler.
          rc.handles[0].addr.deliver(1)
        elif what == "route":
          gaveUp.store(
            not eventually(
              proc(): bool =
                not providerRuns.load
            )
          )
      r.replace()
      check soon(r.seen.got.load == 1)
      r.rc.sent.store(0)
      var provider: Thread[Work]
      createThread(provider, provide, Work(r: r))
      check soon(providerRuns.load or r.rc.sent.load == 2_000)
      r.seen.gate.store(true)
      joinThread(provider)
      check not gaveUp.load
      check soon(r.seen.subEnded.load == 1)
      check r.seen.subEndCode.load == ord(ecModule)
      check r.seen.inOrder(1 + Kept)
      check r.seen.invalid.load == 2
      check r.rc.last.subscriptions == 0
      r.rc.hook = nil
      r.done()

  test "each part has a bound of its own, so a move ends nothing":
    let r = rig()
    discard r.lease.listen(r.seen)
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      s.got += 1
      if s.got.load == 1:
        s.awaitGate()
    var t: Thread[Work]
    createThread(t, publishOne, Work(r: r))
    check soon(r.seen.got.load == 1)
    for v in 2'u64 .. Kept + 1:
      r.rc.handles[0].addr.deliver(v)
    r.replace()
    check soon(r.rc.handles[0].addr.subscriptions == 0)
    for v in Kept + 2 .. 2 * Kept + 1:
      r.rc.handles[1].addr.deliver(v)
    check r.seen.count == 1
    r.seen.gate.store(true)
    joinThread(t)
    check soon(r.seen.count == int(2 * Kept) + 1)
    check r.seen.inOrder(2 * Kept + 1)
    check r.seen.subEnded.load == 0
    check r.rc.handles[1].addr.subscriptions == 1
    r.done()

  test "while one handler call is held, all parts together have one limit (G1412)":
    # `late`: the event past it comes from the old part, when the new one has some too.
    const Each = 600'u64 # for each handle: under its own bound
    for late in [false, true]:
      let r = rig()
      discard r.lease.listen(r.seen)
      r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
        s.got += 1
        if s.got.load == 2:
          s.awaitGate()
      r.rc.handles[0].addr.deliver(1)
      # Held on a thread of the lease's own, which no handle's end waits for.
      r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
        if what == "unsubscribe" and rc.handles[0].unsubscribes.load == 1 and
            rc.handles[1].unsubscribes.load == 0:
          rc.handles[0].addr.deliver(2)
      r.replace()
      r.rc.hook = nil
      check soon(r.seen.got.load == 2)
      proc move(r: Rig) =
        ## Behind the use, on another thread of the lease's, as the handler is held.
        let old = r.rc.last
        r.replace()
        check soon(old.subscriptions == 0)

      var sent = 2'u64
      proc deliver(r: Rig, sent: var uint64, count: uint64) =
        for _ in 1'u64 .. count:
          inc sent
          r.rc.last.deliver(sent)

      for _ in 1 .. 3:
        r.deliver(sent, Each)
        r.move()
      if late:
        # 1,800 wait. Each part brings 200 during the move: 248 fit, the old one's first.
        r.rc.hookUser = r.seen
        r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
          if what != "unsubscribe" or rc.handles[4].unsubscribes.load != 1 or
              rc.handles[5].unsubscribes.load != 0:
            return
          for v in 2_003'u64 .. 2_202:
            rc.handles[5].addr.deliver(v)
          for v in 1_803'u64 .. 2_002:
            rc.handles[4].addr.deliver(v)
        r.move()
        r.rc.hook = nil
      else:
        r.deliver(sent, Each)
        r.move()
      check r.seen.count == 2 and r.seen.subEnded.load == 0
      r.seen.gate.store(true)
      check soon(r.seen.subEnded.load == 1)
      check r.seen.subEndCode.load == ord(ecModule)
      check r.seen.inOrder(
        if late:
          1_802'u64 + 48
        else:
          2 + 2 * Kept
      )
      r.replace()
      check r.rc.last.subscriptions == 0
      check r.seen.subEnded.load == 1
      r.done()

  test "an end that comes first during a move keeps its code":
    for ofOld in [true, false]:
      let r = rig()
      discard r.lease.listen(r.seen)
      r.seen.endCode.store(ord(ofOld))
      r.rc.hookUser = r.seen
      r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
        # Then the other part passes its bound.
        if what != "unsubscribe" or rc.handles[0].unsubscribes.load != 1 or
            rc.handles[1].unsubscribes.load != 0:
          return
        let ofOld = cast[ptr Seen](rc.hookUser).endCode.load == 1
        rc.handles[if ofOld: 0 else: 1].addr.endSubscriptions(ecNotAuthorised)
        for v in 1'u64 .. Kept + 5:
          rc.handles[if ofOld: 1 else: 0].addr.deliver(v)
      r.replace()
      check soon(r.seen.subEnded.load == 1)
      check r.seen.subEndCode.load == ord(ecNotAuthorised)
      check r.seen.inOrder(Kept)
      r.rc.hook = nil
      check r.rc.handles[0].addr.subscriptions == 0
      check r.rc.handles[1].addr.subscriptions == 0
      r.done()

  test "past a part's bound during the move, nothing that came later is heard":
    for ofOld in [true, false]:
      let r = rig()
      discard r.lease.listen(r.seen)
      r.seen.endCode.store(ord(ofOld))
      r.rc.hookUser = r.seen
      r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
        # The old part is about to end: both bring events.
        if what != "unsubscribe" or rc.handles[0].unsubscribes.load != 1 or
            rc.handles[1].unsubscribes.load != 0:
          return
        let old = rc.handles[0].addr
        let new = rc.handles[1].addr
        if cast[ptr Seen](rc.hookUser).endCode.load == 1:
          new.deliver(5_000)
          for v in 1'u64 .. Kept + 5:
            old.deliver(v)
          new.deliver(5_001)
        else:
          for v in 11'u64 .. Kept + 15:
            new.deliver(v)
          for v in 1'u64 .. 10:
            old.deliver(v) # these came in time
      r.replace()
      check soon(r.seen.subEnded.load == 1)
      check r.seen.subEndCode.load == ord(ecModule)
      check r.seen.inOrder(
        if ofOld:
          Kept
        else:
          Kept + 10
      )
      check r.rc.handles[0].addr.subscriptions == 0
      check r.rc.handles[1].addr.subscriptions == 0
      r.rc.hook = nil
      r.done()

  test "past the bound the end is told also when the part cannot be given up":
    # The binding refuses, or the handle has ended meanwhile.
    for refuses in [true, false]:
      let r = rig()
      discard r.lease.listen(r.seen)
      r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
        s.got += 1
        if s.got.load == 1:
          s.awaitGate()
      var t: Thread[Work]
      createThread(t, publishOne, Work(r: r))
      check soon(r.seen.got.load == 1)
      for v in 2'u64 .. Kept + 50:
        r.rc.handles[0].addr.deliver(v)
      if refuses:
        r.rc.handles[0].unsubscribeCode.store(int32(ord(ecTransport)))
      else:
        r.rc.handles[0].addr.endHandle(ecTransport)
      r.seen.gate.store(true)
      joinThread(t)
      check soon(r.seen.subEnded.load == 1)
      check r.seen.subEndCode.load == ord(ecModule)
      check r.seen.inOrder(1 + Kept)
      if refuses:
        # It is still the binding's, whose events are dropped.
        check r.rc.handles[0].unsubscribes.load == 1
        check r.rc.handles[0].addr.subscriptions == 1
        for v in 1'u64 .. 10:
          r.rc.handles[0].addr.deliver(v)
      # The lease goes on, and takes nothing of it along.
      r.replace()
      check r.rc.last.subscriptions == 0
      check r.seen.count == int(Kept) + 1 and r.seen.subEnded.load == 1
      r.done()

  test "a refused unsubscription, while the bound ends the subscription, frees nothing":
    let r = rig()
    let sub = r.lease.listen(r.seen)
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      s.got += 1
      if s.got.load == 1:
        s.awaitGate()
    var t: Thread[Work]
    createThread(t, publishOne, Work(r: r))
    check soon(r.seen.got.load == 1)
    for v in 2'u64 .. Kept + 2:
      r.rc.handles[0].addr.deliver(v)
    r.rc.handles[0].unsubscribeCode.store(int32(ord(ecTransport)))
    r.rc.hookUser = r.seen
    r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      let seen = cast[ptr Seen](rc.hookUser)
      if what == "unsubscribe" and not seen.gate.load:
        seen.gate.store(true)
        discard eventually(
          proc(): bool =
            seen.subEnded.load == 1
        )
    check sub.unsubscribe().error.code == ecTransport
    joinThread(t)
    check r.seen.subEnded.load == 1
    check r.seen.subEndCode.load == ord(ecModule)
    check r.seen.inOrder(1 + Kept)
    check sub.unsubscribe().isOk
    # The binding has kept the part. Only an AddressSanitizer run sees a use of what is gone.
    r.rc.handles[0].addr.deliver(Kept + 3)
    check r.seen.count == int(Kept) + 1
    r.rc.hook = nil
    r.done()

  test "one that a move has ended may be unsubscribed while its events still wait":
    let r = rig()
    {.cast(gcsafe).}:
      slowSub = r.lease.listen(r.seen)
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      s.got += 1
      if s.got.load == 1:
        s.awaitGate()
        {.cast(gcsafe).}:
          s.invalid.store(1 + ord(slowSub.unsubscribe().isOk))
    var t: Thread[Work]
    createThread(t, publishOne, Work(r: r))
    check soon(r.seen.got.load == 1)
    r.rc.handles[0].addr.deliver(2)
    r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "materialize":
        rc.handles[rc.made.load].subscribeCode.store(int32(ord(ecMethodNotFound)))
    r.replace()
    check soon(r.rc.handles[0].addr.subscriptions == 0)
    r.seen.gate.store(true)
    joinThread(t)
    check r.seen.invalid.load == 2
    check r.seen.events == @[1'u64]
    check r.seen.subEnded.load == 0
    r.rc.hook = nil
    r.done()

# Callbacks -----------------------------------------------------------------------------

suite "route lease: callbacks (ROUTE-LEASE R6, R12)":
  test "the hook uses the lease, renews nothing, and runs outside its lock":
    let r = rig()
    check r.lease.read == 0
    r.seen.inReplaced = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      # Elsewhere this deadline asks for a renewal.
      let a = s.lease.invoke(MeterReadRequest(channel: 1), 2 * Validity)
      if a.isOk:
        s.got.store(int(a.unsafeGet.reading.value) + 1)
      # Another thread uses the lease meanwhile.
      var t: Thread[ptr Seen]
      proc other(s: ptr Seen) {.thread.} =
        kitEnter()
        if s.lease.routeId == "route-1" and s.lease.leftMs.isSome:
          s.gate.store(true)

      try:
        createThread(t, other, s)
        joinThread(t)
      except ResourceExhaustedError:
        discard
    r.rc.advance(1_000) # so that a renewal gains, and no pause holds the next one back
    r.replace()
    check r.seen.got.load == 2
    check r.seen.gate.load
    check r.rc.renews.load == 1
    check r.seen.replaced.load == 1
    r.done()

  test "the hook may close the lease, and its set":
    for whole in [false, true]:
      let r = rig()
      check r.lease.read == 0
      r.seen.gate.store(whole)
      r.seen.inReplaced = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
        let c =
          if s.gate.load:
            s.set.close()
          else:
            s.lease.close()
        s.got.store(if c.isOk: 1 else: -1)
      discard r.lease.handleInstead(r.lease.handle().expect("a handle"))
      check r.seen.got.load == 1
      check r.seen.replaced.load == 1
      if whole:
        for i in 0 ..< r.rc.made.load:
          check r.rc.handles[i].releases.load == 1
      else:
        r.done()
      check r.rc.closes.load == 1

  test "an event handler may close the lease":
    let r = rig()
    discard r.lease.listen(r.seen)
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      s.got.store(if s.lease.close().isOk: 1 else: -1)
    r.rc.last.deliver(1)
    check r.seen.got.load == 1
    r.rc.last.deliver(2)
    check r.seen.events == @[1'u64]
    check soon(r.rc.handles[0].releases.load == 1)
    r.done()
    check r.rc.closes.load == 1

# Threads --------------------------------------------------------------------------------

proc caller(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    while not w.stop[].load:
      let r = w.lease.invoke(MeterReadRequest(channel: 1))
      if r.isErr:
        w.bad[] += 1
      else:
        w.served[] += 1

proc publisher(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    for v in 1'u64 .. 1_000:
      w.r.rc.publish(v)
      if v mod 20 == 0:
        sleep(1)
    w.stop[].store(true)

proc oneCall(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    let r = w.lease.invoke(MeterReadRequest(channel: 1))
    if r.isOk:
      w.served[] += 1
    else:
      w.bad[] += 1

proc replaceOnce(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    let h = w.lease.handle()
    if h.isOk:
      discard w.lease.handleInstead(h.get)

proc endTheSubscription(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    w.r.rc.last.endSubscriptions(ecNotAuthorised)

proc closeLease(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    if w.lease.close().isOk:
      w.served[] += 1

proc closeSet(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    if w.r.set.close().isOk:
      w.served[] += 1

proc askLeft(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    if w.lease.leftMs.isSome:
      w.served[] += 1

proc holds(h: RouteHandle): tuple[uses, refs: int] =
  ## What keeps the handle's memory: the uses, and all references with them.
  privateAccess(typeof(h[]))
  (h.busy.load, h.refs.load)

proc listenOnce(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    if w.lease.subscribe(
      MeterChangedEvent, seenEvent, seenSubEnd, seenInvalid, w.r.seen
    ).isOk:
      w.served[] += 1

proc renewNow(w: Work) {.thread.} =
  kitEnter()
  {.cast(gcsafe).}:
    discard w.lease.renewNow()

var pauses: tuple[entering, go: Atomic[bool], freed, uses: Atomic[int]]
  ## What a pause has seen: a use before it takes its reference, how often a last
  ## reference went, and how many uses came.

proc reset(p: var typeof(pauses)) =
  p.entering.store(false)
  p.go.store(false)
  p.freed.store(0)
  p.uses.store(0)

suite "route lease: threads (ROUTE-LEASE R8) [G348]":
  test "one renewal serves every use that waits for it":
    let r = rig()
    check r.lease.read == 0
    r.rc.advance(Validity + 1) # nothing but a new route helps
    r.seen.gate.store(false)
    r.rc.hookUser = r.seen
    r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "establish_route":
        let s = cast[ptr Seen](rc.hookUser)
        s.awaitGate()
    var stop: Atomic[bool]
    var bad, served: Atomic[int]
    var ts: array[6, Thread[Work]]
    let w =
      Work(r: r, lease: r.lease, stop: addr stop, bad: addr bad, served: addr served)
    for t in ts.mitems:
      createThread(t, oneCall, w)
    sleep(50)
    check served.load == 0
    r.seen.gate.store(true)
    for t in ts.mitems:
      joinThread(t)
    check bad.load == 0 and served.load == 6
    check r.rc.establishes.load == 2
    check r.rc.made.load == 2
    r.rc.hook = nil
    r.done()

  test "calls, events and moves on many threads lose no call and no order":
    let r = rig()
    discard r.lease.listen(r.seen)
    var stop: Atomic[bool]
    var bad, served: Atomic[int]
    let w =
      Work(r: r, lease: r.lease, stop: addr stop, bad: addr bad, served: addr served)
    var callers: array[4, Thread[Work]]
    var events: Thread[Work]
    for t in callers.mitems:
      createThread(t, caller, w)
    createThread(events, publisher, w)
    var moves = 0
    while moves <= 5 or not stop.load:
      # a busy machine may be done with the events first
      if moves < 300: # the mock has 512 handles, and a sanitizer's run is slow
        let h = r.lease.handle().expect("a handle")
        discard r.lease.handleInstead(h).expect("another handle")
        inc moves
      sleep(2)
    for t in callers.mitems:
      joinThread(t)
    joinThread(events)
    check bad.load == 0
    check served.load > 0
    # The moves that are still to be told: many, when a sanitizer slows them.
    for _ in 0 ..< 10:
      if soon(r.seen.replaced.load >= r.rc.made.load - 1):
        break
    check r.seen.replaced.load == r.rc.made.load - 1
    check r.rc.establishes.load == 1
    # Each event came, and first in its order. One may come twice at a move, and a helper
    # delivers what waited for the last one.
    check soon(r.seen.different == 1_000)
    var next = 1'u64
    for v in r.seen.events:
      check v <= next
      if v == next:
        inc next
    check next == 1_001
    r.done()

  test "a refused call joins a renewal that a handler began, and may still open":
    let r = rig()
    discard r.lease.listen(r.seen)
    r.rc.hookUser = r.seen
    r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      let s = cast[ptr Seen](rc.hookUser)
      if what == "renew_route":
        s.gate.store(true)
        sleep(100) # until the other call waits for it
      elif what == "route":
        # The other call has its handle before the renewal begins, and is refused
        # while that runs.
        s.invalid.store(1)
        s.awaitGate()
        rc.handles[0].code.store(int32(ord(ecNotReady)))
    r.rc.renewCode.store(int32(ord(ecNotReady)))
    r.seen.inEvent = proc(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
      let a = s.lease.invoke(MeterReadRequest(channel: 1))
      s.got.store(
        if a.isOk:
          1
        else:
          -ord(a.unsafeError.code)
      )
    var stop: Atomic[bool]
    var bad, served: Atomic[int]
    var t: Thread[Work]
    createThread(
      t,
      oneCall,
      Work(r: r, lease: r.lease, stop: addr stop, bad: addr bad, served: addr served),
    )
    check soon(r.seen.invalid.load == 1)
    r.rc.handles[0].addr.deliver(1)
    joinThread(t)
    check bad.load == 0 and served.load == 1
    check r.seen.got.load == 1 # the handler's call has the new route too
    check r.rc.renews.load == 1
    check r.rc.establishes.load == 2
    r.rc.hook = nil
    r.done()

  test "a close while other threads use it":
    for _ in 0 ..< 10:
      let r = rig()
      discard r.lease.listen(r.seen)
      r.rc.session.store(seNotContinued)
      var stop: Atomic[bool]
      var bad, served: Atomic[int]
      let w =
        Work(r: r, lease: r.lease, stop: addr stop, bad: addr bad, served: addr served)
      var ts: array[4, Thread[Work]]
      for t in ts.mitems:
        createThread(t, caller, w)
      sleep(2)
      r.rc.advance(Renewed)
      check r.lease.close().isOk
      sleep(2)
      stop.store(true)
      for t in ts.mitems:
        joinThread(t)
      r.done()
      check r.rc.closes.load <= 1

  test "a close answers the uses that wait before it releases anything":
    let r = rig()
    check r.lease.read == 0
    r.rc.hookUser = r.seen
    r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      let s = cast[ptr Seen](rc.hookUser)
      if what == "renew_route":
        s.got.store(1)
        s.awaitGate()
      elif what == "route release" and s.got.load == 1:
        let served = eventually(
          proc(): bool =
            s.invalid.load == 1
        )
        s.got.store(if served: 2 else: 3)
    r.rc.advance(Renewed)
    var stop: Atomic[bool]
    var bad, served: Atomic[int]
    var t, u: Thread[Work]
    let w =
      Work(r: r, lease: r.lease, stop: addr stop, bad: addr bad, served: addr served)
    createThread(t, oneCall, w)
    check soon(r.seen.got.load == 1)
    var waiting = w
    waiting.bad = addr r.seen.invalid
    createThread(u, oneCall, waiting)
    sleep(20)
    check r.lease.close().isOk
    check r.seen.got.load == 2
    r.seen.gate.store(true)
    joinThread(t)
    joinThread(u)
    r.rc.hook = nil
    r.done()

  test "after its set's close a lease reads the consumer's clock no more":
    let rc = newMock()
    let seen = newSeen(rc)
    var c: OwnedClock
    c.rc = rc
    var r = Rig(rc: rc, set: newRouteSet(addr rc.binding).expect("a set"), seen: seen)
    r.lease =
      r.set.newLease(rcSchema().root, Schema, clock = clockOf(addr c)).expect("a lease")
    rc.hookUser = seen
    rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "materialize":
        let s = cast[ptr Seen](rc.hookUser)
        s.got.store(1)
        s.awaitGate()
    var stop: Atomic[bool]
    var bad, served: Atomic[int]
    var t: Thread[Work]
    createThread(
      t,
      oneCall,
      Work(r: r, lease: r.lease, stop: addr stop, bad: addr bad, served: addr served),
    )
    check soon(seen.got.load == 1)
    check r.set.close().isOk
    c.freed.store(true)
    seen.gate.store(true)
    joinThread(t)
    check bad.load == 1
    check c.late.load == 0
    rc.hook = nil

  test "a set's close waits for a reading of the consumer's clock":
    let rc = newMock()
    let seen = newSeen(rc)
    var c: OwnedClock
    c.rc = rc
    var r = Rig(rc: rc, set: newRouteSet(addr rc.binding).expect("a set"), seen: seen)
    r.lease =
      r.set.newLease(rcSchema().root, Schema, clock = clockOf(addr c)).expect("a lease")
    c.holds.store(true)
    var stop: Atomic[bool]
    var bad, served, closed: Atomic[int]
    var t, u: Thread[Work]
    let w =
      Work(r: r, lease: r.lease, stop: addr stop, bad: addr bad, served: addr served)
    createThread(t, oneCall, w)
    check soon(c.reading.load)
    var closes = w
    closes.served = addr closed
    createThread(u, closeSet, closes)
    check not eventually(
      proc(): bool =
        {.cast(gcsafe).}:
          closed.load == 1,
      60,
    )
    c.holds.store(false)
    joinThread(u)
    c.freed.store(true)
    joinThread(t)
    check closed.load == 1
    check c.late.load == 0

  test "a use beside its set's close has the lease, or finds a closed one":
    # The use has seen that the set still has the lease, and the set gives it up then.
    let r = rig()
    check r.lease.read == 0
    pauses.reset()
    finalsPause = proc(what: cstring) {.nimcall, gcsafe, raises: [].} =
      if what == "enter" and not pauses.entering.exchange(true):
        discard soon(pauses.freed.load > 0)
      elif what == "last":
        pauses.freed += 1
    var closed, served: Atomic[int]
    var t, u: Thread[Work]
    createThread(t, askLeft, Work(r: r, lease: r.lease, served: addr served))
    check soon(pauses.entering.load)
    createThread(u, closeSet, Work(r: r, lease: r.lease, served: addr closed))
    joinThread(t)
    joinThread(u)
    finalsPause = nil
    check closed.load == 1 and served.load == 0
    check pauses.freed.load == 1
    check r.rc.handles[0].releases.load == 1

  test "a subscription beside its set's close gives its handle back":
    # It has a handle for its use, and the lease goes before the subscription holds it.
    let r = rig()
    let mine = r.lease.take(Need()).expect("a handle") # keeps the memory to look at
    check mine.holds.uses == 1
    pauses.reset()
    finalsPause = proc(what: cstring) {.nimcall, gcsafe, raises: [].} =
      if what == "enter" and pauses.uses.fetchAdd(1) == 1: # the first took the handle
        pauses.entering.store(true)
        discard soon(pauses.freed.load > 0)
      elif what == "last":
        pauses.freed += 1
    var closed, served: Atomic[int]
    var t, u: Thread[Work]
    createThread(t, listenOnce, Work(r: r, lease: r.lease, served: addr served))
    check soon(pauses.entering.load)
    check mine.holds.uses == 2 # the paused subscription has its handle
    createThread(u, closeSet, Work(r: r, lease: r.lease, served: addr closed))
    joinThread(t)
    joinThread(u)
    finalsPause = nil
    check closed.load == 1 and served.load == 0
    check pauses.freed.load == 1
    check r.rc.handles[0].releases.load == 1
    check mine.holds == (uses: 1, refs: 1)
    untake(mine)

  test "an unsubscribe beside the end of its lease's last use finds nothing":
    let r = rig()
    let sub = r.lease.listen(r.seen)
    pauses.reset()
    r.rc.hookUser = r.seen
    r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "renew_route":
        let s = cast[ptr Seen](rc.hookUser)
        s.got.store(77)
        s.awaitGate()
    finalsPause = proc(what: cstring) {.nimcall, gcsafe, raises: [].} =
      if what == "last" and pauses.freed.fetchAdd(1) == 0:
        discard soon(pauses.go.load)
    var t: Thread[Work]
    createThread(t, renewNow, Work(r: r, lease: r.lease))
    check soon(r.seen.got.load == 77)
    check r.set.close().isOk
    r.seen.gate.store(true)
    check soon(pauses.freed.load == 1)
    let a = sub.unsubscribe()
    check a.isErr and a.error.code == ecInvalidParams
    check pauses.freed.load == 1
    pauses.go.store(true)
    joinThread(t)
    finalsPause = nil

  test "a set's close waits for each callback on another thread, its lease's own for handlers":
    # Whoever closes the set may go on to free what the callback uses (R12). The lease's
    # own close releases the handle, whose release waits for a subscription's handler
    # [SPEC INTERFACE l.1472; G225], and for no hook.
    for ofSub in [false, true]:
      for leaseFirst in [false, true]:
        let r = rig()
        discard r.lease.listen(r.seen)
        proc held(s: ptr Seen) {.nimcall, gcsafe, raises: [].} =
          s.got.store(1)
          s.awaitGate()
          s.got.store(2)

        if ofSub:
          r.seen.inSubEnd = held
        else:
          r.seen.inReplaced = held
        var closed, leaseClosed: Atomic[int]
        var t, u, v: Thread[Work]
        createThread(
          t, if ofSub: endTheSubscription else: replaceOnce, Work(r: r, lease: r.lease)
        )
        check soon(r.seen.got.load == 1)
        if leaseFirst:
          createThread(
            v, closeLease, Work(r: r, lease: r.lease, served: addr leaseClosed)
          )
          if ofSub:
            check not eventually(
              proc(): bool =
                {.cast(gcsafe).}:
                  leaseClosed.load == 1,
              60,
            )
          else:
            check soon(leaseClosed.load == 1)
          check r.seen.got.load == 1
        createThread(u, closeSet, Work(r: r, served: addr closed))
        check not eventually(
          proc(): bool =
            {.cast(gcsafe).}:
              closed.load == 1,
          60,
        )
        r.seen.gate.store(true)
        joinThread(u)
        check closed.load == 1
        check r.seen.got.load == 2
        joinThread(t)
        if leaseFirst:
          joinThread(v)
          check leaseClosed.load == 1

  test "a close while it opens closes the new route too":
    let r = rig()
    r.rc.hookUser = r.seen
    r.rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "establish_route":
        let s = cast[ptr Seen](rc.hookUser)
        s.got.store(1)
        s.awaitGate()
    var stop: Atomic[bool]
    var bad, served: Atomic[int]
    var t: Thread[Work]
    createThread(
      t,
      oneCall,
      Work(r: r, lease: r.lease, stop: addr stop, bad: addr bad, served: addr served),
    )
    check soon(r.seen.got.load == 1)
    # One that waits for that open is not held by it past the close.
    var waited: Atomic[int]
    var u: Thread[Work]
    createThread(
      u,
      oneCall,
      Work(r: r, lease: r.lease, stop: addr stop, bad: addr waited, served: addr served),
    )
    sleep(20)
    check waited.load == 0
    check r.lease.close().isOk
    check soon(waited.load == 1)
    check bad.load == 0
    r.seen.gate.store(true)
    joinThread(t)
    joinThread(u)
    check bad.load == 1
    check r.rc.closes.load == 1
    r.done()
