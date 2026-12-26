## The route lease on a confined module's thread, `logos_sdk/kit/confinedlease`
## (logos-sdk-common docs/ROUTE-LEASE.md R8), over the mock of `support/leasemock` in a
## real confined instance: nothing waits on the module thread, every callback runs on it,
## and the module's stop leaves nothing behind.

import std/[atomics, os, typedthreads]
import unittest2
import chronos/[asyncloop, timer]
import logos_sdk/codegen/[confinedrt, consumert, kitrt]
import ./support/leaseinstance

const Renewed = Validity - 5_000 + 1

type S = ptr Seen

template soon(cond: untyped): bool =
  eventually(
    proc(): bool =
      {.cast(gcsafe).}:
        cond
  )

proc noteThread(s: S) {.nimcall, gcsafe, raises: [].} =
  must onConfinedThread()

proc made(manual = false): (Instance, ptr MockRc, S) =
  ## An instance with a lease; the mock answers prepared calls by itself unless `manual`.
  failures.store(0)
  let rc = newMock()
  rc.manual.store(manual)
  let i = newInstance(rc)
  i.seen.set = newRouteSet(i.services).expect("a set")
  discard leaseOn(i.seen.set, rc, i.seen)
  # Every callback of a confined instance runs on its module thread.
  i.seen.inEvent = noteThread
  i.seen.inReplaced = noteThread
  i.seen.inEnd = noteThread
  i.seen.inSubEnd = noteThread
  (i, rc, i.seen)

proc done(i: var Instance) =
  i.run(
    proc(s: S) {.nimcall, gcsafe, raises: [].} =
      if s.set != nil:
        must s.set.close().isOk
  )
  i.destroy()
  let rc = i.seen.rc
  for k in 0 ..< rc.made.load:
    check rc.handles[k].releases.load == 1
    check rc.handles[k].lateUses.load == 0
  for k in 0 ..< rc.prepared.load:
    check rc.calls[k].released.load
  check i.seen.overlaps.load == 0
  check failures.load == 0

proc noted(s: S, r: Result[MeterReadResponse, InvocationFailure]) =
  s.got.store(
    if r.isOk:
      int(r.unsafeGet.reading.value) + 1
    else:
      -ord(r.unsafeError.code)
  )

proc readOnce(s: S) {.async: (raises: [CancelledError]).} =
  s.noted(await s.lease.invokeAsync(MeterReadRequest(channel: 1)))

proc readSoon(s: S) {.async: (raises: [CancelledError]).} =
  ## With a deadline that a due handle does not have.
  s.noted(await s.lease.invokeAsync(MeterReadRequest(channel: 1), 10_000))

proc listenHere(s: S) =
  must s.lease.subscribe(MeterChangedEvent, seenEvent, seenSubEnd, seenInvalid, s).isOk

proc closeLease(s: S) {.async: (raises: [CancelledError]).} =
  must (await s.lease.closeAsync()).isOk

proc replaceNow(s: S) =
  ## One more handle, beside the one there is; made behind this.
  let h = s.lease.handle().expect("a handle")
  must s.lease.handleInstead(h).isErr

proc triesAfter(i: var Instance, ms: uint64): int =
  ## How often a resubscription was tried once `ms` more have passed, with a use at least
  ## every second.
  var left = ms
  while true:
    let step = min(left, 1_000)
    i.seen.rc.advance(step)
    i.run(
      proc(s: S) {.nimcall, gcsafe, raises: [].} =
        # [ROUTE-LEASE R8; G1417] A try may wait, so it is a task of its own, not a part of
        # the use.
        let asked = s.rc.subscribes.load
        discard s.lease.renewIfDue()
        must s.rc.subscribes.load == asked
    )
    # The renewal that it may have begun, and then that try, are over before the clock moves.
    let l = i.seen.lease
    check soon(l.isIdle)
    i.settle()
    left -= step
    if left == 0:
      return i.seen.rc.subscribes.load - 1

proc noteFailed(code: ErrorCode, user: pointer) {.nimcall, gcsafe, raises: [].} =
  let s = cast[S](user)
  s.invalid += 1
  s.got.store(-ord(code))

proc readBlocking(s: S) {.thread.} =
  kitEnter()
  must s.lease.invoke(MeterReadRequest(channel: 1), 10_000).isOk

proc publishMany(rc: ptr MockRc) {.thread.} =
  kitEnter()
  for v in 1'u64 .. 600:
    rc.publish(v)
    if v mod 20 == 0:
      sleep(1)

const
  Transport = -ord(ecTransport)
  NotReady = -ord(ecNotReady)
  Cancelled = -ord(ecCancelled)

var clockForLease: ptr OwnedClock ## of the test that gives its lease one

suite "confined route lease: opens and renewals in the background (ROUTE-LEASE R8)":
  test "the plain form never waits; a future waits for the handle":
    var (i, rc, s) = made(manual = true)
    i.run(
      proc(s: S) {.nimcall, gcsafe, raises: [].} =
        must s.lease.handle().error.code == ecNotReady
    )
    check rc.preparedOf("establish_route") == 1
    let first = i.start(readOnce)
    i.settle()
    check rc.preparedOf("establish_route") == 1 # it joins the open
    rc.pending("establish_route").finish()
    check soon(rc.pending("read") != nil)
    rc.pending("read").finish()
    check first.ended
    check s.got.load == 1
    rc.advance(Renewed)
    i.run(
      proc(s: S) {.nimcall, gcsafe, raises: [].} =
        # Due: the renewal runs behind it, and the handle serves what it has time for.
        must s.lease.handle().isOk
        must s.lease.handle(10_000).error.code == ecNotReady
    )
    check rc.preparedOf("renew_route") == 1
    let second = i.start(readSoon)
    i.settle()
    check rc.preparedOf("read") == 1
    rc.pending("renew_route").finish()
    check soon(rc.pending("read") != nil)
    rc.pending("read").finish()
    check second.ended
    check s.got.load == 1
    check rc.renews.load == 1 and rc.made.load == 1
    rc.manual.store(false)
    i.done()

  test "a failed renewal is the answer only where the handle has not the time":
    var (i, rc, s) = made()
    i.runAsync(readOnce)
    rc.advance(Renewed)
    rc.renewCode.store(int32(ord(ecTransport)))
    i.runAsync(readSoon)
    check s.got.load == Transport
    i.runAsync(readOnce)
    check s.got.load == 1
    i.done()

  test "a deadline that no renewal can give is refused after one [G1402]":
    var (i, rc, s) = made()
    i.runAsync(readOnce)
    for _ in 0 ..< 3:
      i.runAsync(
        proc(s: S) {.async: (raises: [CancelledError]).} =
          s.noted(await s.lease.invokeAsync(MeterReadRequest(channel: 1), Validity + 1))
      )
      check s.got.load == NotReady
    check rc.renews.load == 1
    check rc.preparedOf("read") == 1
    i.done()

  test "a handle's end: the route is renewed, then opened again":
    var (i, rc, s) = made()
    i.runAsync(readOnce)
    rc.handles[0].addr.endHandle(ecTransport)
    i.runAsync(readOnce)
    check s.got.load == 2
    check rc.establishes.load == 1
    rc.revoked[1].store(true)
    rc.handles[1].addr.endHandle(ecNotAuthorised)
    i.runAsync(readOnce)
    check s.got.load == 3
    check rc.establishes.load == 2
    check s.replaced.load == 2 and s.reopened.load == 1
    i.done()

  test "a handle is made on another thread [G1404]; one that cannot be is tried again":
    var (i, rc, s) = made()
    rc.hookUser = s
    rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "materialize":
        must not onConfinedThread()
        rc.late += 1
    rc.materializeCode.store(int32(ord(ecTransport)))
    i.runAsync(readOnce)
    check s.got.load == Transport
    rc.materializeCode.store(0)
    i.runAsync(readOnce)
    check s.got.load == 1
    check rc.establishes.load == 1
    check rc.late.load == 2 # the hook's own count
    rc.hook = nil
    i.done()

  test "a wait that a blocking renewal on another thread answers":
    var (i, rc, s) = made()
    i.runAsync(readOnce)
    rc.advance(Renewed)
    rc.hookUser = s
    rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "renew_route":
        let s = cast[S](rc.hookUser)
        s.invalid.store(1)
        s.awaitGate()
    var t: Thread[S]
    createThread(t, readBlocking, s)
    check soon(s.invalid.load == 1)
    s.invalid.store(0)
    s.got.store(0)
    let waits = i.start(readSoon)
    i.settle()
    check s.got.load == 0
    s.gate.store(true)
    joinThread(t)
    check waits.ended
    check s.got.load == 1
    check rc.renews.load == 1
    rc.hook = nil
    i.done()

  test "renewals on demand [G1411]":
    var (i, rc, s) = made(manual = true)
    let opens = i.start(
      proc(s: S) {.async: (raises: [CancelledError]).} =
        must (await s.lease.renewNowAsync()).isOk
    )
    i.settle()
    rc.pending("establish_route").finish()
    check opens.ended
    let both = i.start(
      proc(s: S) {.async: (raises: [CancelledError]).} =
        let a = s.lease.renewNowAsync()
        let b = s.lease.renewIfDueAsync() # joins none: nothing is due
        must b.finished() and (await b).isOk
        let c = s.lease.renewNowAsync() # joins the first
        await c.cancelAndWait() # which leaves the renewal alone
        must (await a).isOk
    )
    i.settle()
    check rc.preparedOf("renew_route") == 1
    check not rc.pending("renew_route").cancelled.load
    rc.pending("renew_route").finish()
    check both.ended
    rc.manual.store(false)
    rc.renewCode.store(int32(ord(ecTransport)))
    i.runAsync(
      proc(s: S) {.async: (raises: [CancelledError]).} =
        must (await s.lease.renewNowAsync()).error.code == ecTransport
    )
    i.done()

  test "keepRenewed goes on after a failure, and ends with the lease":
    var (i, rc, s) = made()
    i.runAsync(readOnce)
    let keeps = i.start(
      proc(s: S) {.async: (raises: [CancelledError]).} =
        await s.lease.keepRenewed(noteFailed, 1.milliseconds, s)
    )
    rc.advance(Renewed)
    check soon(rc.renews.load == 1) # counted before it is answered
    check soon(s.lease.isIdle)
    rc.renewCode.store(int32(ord(ecNotReady)))
    rc.advance(Renewed)
    check soon(s.invalid.load >= 1)
    check s.got.load == NotReady
    rc.renewCode.store(0)
    rc.advance(2_500)
    check soon(rc.renews.load >= 3 and s.lease.leftMs.get(0) > 5_000)
    check not keeps.ended(20)
    i.runAsync(closeLease)
    check keeps.ended
    i.done()

suite "confined route lease: calls (ROUTE-LEASE R7)":
  test "a blocking call or renewal is refused and starts nothing [G1413]":
    var (i, rc, s) = made()
    # No route yet, a renewal due, and a handle that ended.
    for state in 0 .. 2:
      if state == 1:
        i.runAsync(readOnce)
        rc.advance(Renewed)
      elif state == 2:
        rc.handles[0].addr.endHandle(ecTransport)
        i.settle()
      let calls = rc.prepared.load
      i.run(
        proc(s: S) {.nimcall, gcsafe, raises: [].} =
          must s.lease.invoke(MeterReadRequest(channel: 1)).error.code == ecNotReady
          must s.lease.renewNow().error.code == ecNotReady
      )
      i.settle()
      check rc.prepared.load == calls
      check rc.renews.load == 0 and rc.establishes.load == min(state, 1)
      check rc.made.load == min(state, 1) and s.replaced.load == 0
    i.done()

  test "once more on another handle, and only what is safe":
    var (i, rc, s) = made()
    i.runAsync(readOnce)
    rc.handles[0].code.store(int32(ord(ecNotAuthorised)))
    i.runAsync(readOnce)
    check s.got.load == 2
    check rc.renews.load == 1 and rc.establishes.load == 1
    rc.handles[1].code.store(int32(ord(ecTransport)))
    i.runAsync(readOnce)
    check s.got.load == Transport
    check rc.made.load == 2
    # The first failure stands when there is no other handle.
    rc.handles[1].code.store(int32(ord(ecNotAuthorised)))
    rc.renewCode.store(int32(ord(ecTransport)))
    i.runAsync(readOnce)
    check s.got.load == -ord(ecNotAuthorised)
    i.done()

  test "in a handler: the same handle once it returned, and no renewal":
    var (i, rc, s) = made()
    i.run(
      proc(s: S) {.nimcall, gcsafe, raises: [].} =
        discard s.lease.handle()
    )
    check soon(rc.made.load == 1)
    i.runAsync(readOnce)
    i.run(listenHere)
    s.got.store(0)
    s.inEvent = proc(s: S) {.nimcall, gcsafe, raises: [].} =
      proc call(s: S) {.async: (raises: []).} =
        try:
          await s.readOnce()
        except CancelledError:
          discard

      asyncSpawn call(s)
    rc.publish(1)
    check soon(s.got.load == 1)
    check rc.renews.load == 0 and rc.made.load == 1
    s.inEvent = noteThread
    i.done()

  test "a cancelled call: at once while it waits, and by the Runtime in flight":
    var (i, rc, s) = made(manual = true)
    i.runAsync(
      proc(s: S) {.async: (raises: [CancelledError]).} =
        let f = s.lease.invokeAsync(MeterReadRequest(channel: 1))
        f.cancelSoon()
        s.noted(await f)
    )
    check s.got.load == Cancelled
    rc.pending("establish_route").finish()
    check soon(rc.made.load == 1)
    check soon(s.lease.isIdle)
    i.settle()
    check rc.preparedOf("read") == 0
    let flies = i.start(
      proc(s: S) {.async: (raises: [CancelledError]).} =
        let f = s.lease.invokeAsync(MeterReadRequest(channel: 1))
        s.gate.store(true)
        await sleepAsync(20.milliseconds)
        f.cancelSoon()
        s.noted(await f)
    )
    check flies.ended
    check s.got.load == Cancelled
    check rc.preparedOf("read") == 1
    rc.manual.store(false)
    i.done()

  test "off the module thread a future is refused, and the blocking form works":
    var (i, rc, s) = made()
    check s.lease.invoke(MeterReadRequest(channel: 1)).isOk
    check rc.renews.load == 0
    let f = s.lease.invokeAsync(MeterReadRequest(channel: 1))
    check f.finished() and f.value.error.code == ecNotReady
    check s.lease.closeAsync().value.error.code == ecNotReady
    i.done()

suite "confined route lease: callbacks (ROUTE-LEASE R6, R12)":
  test "moves its subscriptions and calls the hook as a task of its own":
    var (i, rc, s) = made()
    i.runAsync(readOnce)
    i.run(listenHere)
    s.inEvent = proc(s: S) {.nimcall, gcsafe, raises: [].} =
      if s.count == 1:
        # What this handler starts is not told inside it.
        s.replaceNow()
        sleep(30)
        must s.replaced.load == 0
    rc.publish(1)
    check soon(s.replaced.load == 1)
    check s.movedFirst.load == 1
    check rc.handles[0].addr.subscriptions == 0
    s.inEvent = noteThread
    rc.publish(2)
    check soon(s.count == 2)
    check s.events == @[1'u64, 2]
    check s.subEnded.load == 0
    i.done()

  test "a refused resubscription is tried again, and a refusal that stays is told [G1417]":
    var (i, rc, s) = made()
    i.runAsync(readOnce)
    i.run(listenHere)
    rc.subscribeCode.store(int32(ord(ecNotReady)))
    rc.handles[0].addr.endHandle(ecNotReady)
    check i.triesAfter(0) == 1
    check i.triesAfter(999) == 1
    check i.triesAfter(1) == 2
    check i.triesAfter(2_000) == 3
    rc.subscribeCode.store(0)
    check i.triesAfter(4_000) == 4
    check rc.handles[1].addr.subscriptions == 1
    rc.publish(1)
    check soon(s.count == 1)
    check i.triesAfter(100_000) == 4
    rc.subscribeCode.store(int32(ord(ecTransport)))
    rc.handles[1].addr.endHandle(ecNotReady)
    for (ms, tries) in [(0, 5), (1_000, 6), (2_000, 7), (4_000, 8), (7_999, 8)]:
      check i.triesAfter(uint64(ms)) == tries
    check s.subEnded.load == 0
    rc.subscribeCode.store(int32(ord(ecNotAuthorised)))
    check i.triesAfter(1) == 9
    check soon(s.subEnded.load == 1)
    check s.subEndCode.load == ord(ecNotAuthorised)
    check i.triesAfter(100_000) == 9
    rc.subscribeCode.store(0)
    check i.triesAfter(100_000) == 9
    check s.subEnded.load == 1
    i.done()

  test "events in order across many moves, none lost":
    var (i, rc, s) = made()
    i.runAsync(readOnce)
    i.run(listenHere)
    var t: Thread[ptr MockRc]
    createThread(t, publishMany, rc)
    for _ in 0 ..< 30:
      i.runAsync(
        proc(s: S) {.async: (raises: [CancelledError]).} =
          let n = s.replaced.load
          s.replaceNow()
          while s.replaced.load == n:
            await sleepAsync(1.milliseconds)
      )
    joinThread(t)
    i.settle()
    check rc.made.load == 31
    var next = 1'u64
    for v in s.events:
      check v <= next
      if v == next:
        inc next
    check next == 601
    i.done()

  test "a callback may close the lease, and its set":
    for whole in [false, true]:
      var (i, rc, s) = made()
      i.runAsync(readOnce)
      s.gate.store(whole)
      s.inReplaced = proc(s: S) {.nimcall, gcsafe, raises: [].} =
        if s.gate.load:
          must s.set.close().isOk
          s.set = nil
        else:
          must s.lease.close().isOk
      i.run(replaceNow)
      check soon(s.replaced.load == 1)
      check soon(rc.closes.load == 1)
      if not whole:
        i.run(
          proc(s: S) {.nimcall, gcsafe, raises: [].} =
            must s.lease.handle().error.code == ecNotReady
        )
      i.done()
      check s.replaced.load == 1

  test "a close drops what is not told yet":
    var (i, rc, s) = made()
    i.runAsync(readOnce)
    i.run(listenHere)
    i.run(
      proc(s: S) {.nimcall, gcsafe, raises: [].} =
        s.rc.last.endSubscriptions(ecNotAuthorised) # queued behind this
        s.rc.last.deliver(1)
        must s.lease.close().isOk
    )
    i.settle()
    check s.subEnded.load == 0
    check s.count == 0
    i.done()

suite "confined route lease: ends (ROUTE-LEASE R4, R8)":
  test "closeAsync waits for an open, whose route it closes":
    var (i, rc, s) = made(manual = true)
    let waits = i.start(readOnce)
    i.settle()
    let closes = i.start(closeLease)
    check waits.ended # a use that waited is answered at once
    check s.got.load == NotReady
    check not closes.ended(30)
    rc.pending("establish_route").finish()
    check soon(rc.pending("close_route") != nil)
    check not closes.ended(30)
    rc.pending("close_route").finish()
    check closes.ended
    check rc.closes.load == 1 and rc.made.load == 0
    rc.manual.store(false)
    i.done()

  test "closeAsync waits for a handle that is being made":
    var (i, rc, s) = made()
    rc.hookUser = s
    rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "materialize":
        let s = cast[S](rc.hookUser)
        s.invalid.store(1)
        s.awaitGate()
    let waits = i.start(readOnce)
    check soon(s.invalid.load == 1)
    s.invalid.store(0)
    let closes = i.start(closeLease)
    check waits.ended
    check s.got.load == NotReady
    check not closes.ended(30)
    s.gate.store(true)
    check closes.ended
    check rc.handles[0].releases.load == 1
    check rc.closes.load == 1
    rc.hook = nil
    i.done()

  test "a set's close ends a use that waits":
    var (i, rc, s) = made(manual = true)
    let waits = i.start(readOnce)
    i.settle()
    i.run(
      proc(s: S) {.nimcall, gcsafe, raises: [].} =
        must s.set.close().isOk
        s.set = nil
    )
    check waits.ended
    check s.got.load == NotReady
    rc.pending("establish_route").finish()
    rc.manual.store(false)
    i.settle()
    i.done()

  test "after its set's close a lease reads the module's clock no more":
    var (i, rc, s) = made()
    var c: OwnedClock
    c.rc = rc
    clockForLease = addr c
    i.run(
      proc(s: S) {.nimcall, gcsafe, raises: [].} =
        must s.lease.close().isOk
        let l = s.set.newLease(rcSchema().root, Schema, clock = clockOf(clockForLease))
        must l.isOk
        if l.isOk:
          s.lease = l.unsafeGet
    )
    rc.hookUser = s
    rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
      if what == "materialize":
        let s = cast[S](rc.hookUser)
        s.invalid.store(1)
        s.awaitGate()
    let waits = i.start(readOnce)
    check soon(s.invalid.load == 1)
    s.invalid.store(0)
    i.run(
      proc(s: S) {.nimcall, gcsafe, raises: [].} =
        must s.set.close().isOk
        s.set = nil
    )
    c.freed.store(true)
    s.gate.store(true)
    check waits.ended
    check s.got.load == NotReady
    rc.hook = nil
    i.settle()
    i.done()
    check c.late.load == 0

  test "the module's stop with nothing closed":
    # An open that is never answered, a handle being made, and a lease in use.
    for state in 0 .. 2:
      var (i, rc, s) = made(manual = state == 0)
      s.got.store(0)
      if state == 0:
        i.run(
          proc(s: S) {.nimcall, gcsafe, raises: [].} =
            discard s.lease.handle()
        )
        check rc.pending("establish_route") != nil
      elif state == 1:
        rc.hookUser = s
        rc.hook = proc(rc: ptr MockRc, what: string) {.nimcall, gcsafe, raises: [].} =
          if what == "materialize":
            cast[S](rc.hookUser).invalid.store(1)
            sleep(60)
        i.run(
          proc(s: S) {.nimcall, gcsafe, raises: [].} =
            discard s.lease.handle()
        )
        check soon(s.invalid.load == 1)
        s.invalid.store(0)
      else:
        i.runAsync(readOnce)
        i.run(listenHere)
        i.run(replaceNow)
      i.destroy()
      for k in 0 ..< rc.made.load:
        check rc.handles[k].releases.load == 1
        check rc.handles[k].lateUses.load == 0
      for k in 0 ..< rc.prepared.load:
        check rc.calls[k].released.load
      let told = s.replaced.load
      rc.publish(9)
      sleep(5)
      check s.count == 0 and s.replaced.load == told and s.ended.load == 0
      check failures.load == 0
